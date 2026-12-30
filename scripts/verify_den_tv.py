#!/usr/bin/env python3
"""
Automated end-to-end verification of SafariCast casting & mid-playback video overwrite
against a real Chromecast / Google TV on the LAN (default: "Den TV").

Modes:
  1. --target device    Drives the installed com.ankur.safaricast app on a physical iOS/iPadOS
                        device (e.g. valhalla) via `xcrun devicectl device process launch --payload-url`.
                        Requires the device to be unlocked (iOS blocks foreground launch when locked).
  2. --target sim-probe Builds a disposable probe app under /tmp/DenTVSimProbe linking SafariCast's
                        REAL production Swift sources (CastController, CastClient, CastDiscovery,
                        LocalMediaProxy, CastModels, BackgroundKeepAlive, SkipPlaybackEngine),
                        runs it on an iOS Simulator against the REAL Chromecast over LAN, and
                        independently verifies every transition on the TV over CastV2 TLS (8009).
                        Automatically cleans up Den TV (STOP), uninstalls the probe, and deletes /tmp artifacts.

Assertions verified directly on the Chromecast via CastV2 TLS:
  - Phase 1: Video 1 reaches PLAYING with expected title, proxied contentId, and advancing currentTime.
  - Phase 2: Video 2 overwrites active Video 1 WITHOUT stopping first:
      * mediaSessionId changes (#2 != #1)
      * title and contentId update to Video 2
      * playerState reaches PLAYING
      * currentTime starts fresh near 0s (did not inherit Video 1's timestamp) and advances
  - Phase 3 (sim-probe): Stale-socket disconnect (`disconnect(stopActiveApp: false)`) while Video 2 is
    actively playing on Den TV, immediately followed by casting Video 3:
      * CastController reconnects, overwrites Video 2 with Video 3 (mediaSessionId #3 != #2)
      * title/contentId update to Video 3, PLAYING, fresh currentTime near 0s
  - Cleanup: Den TV receives STOP and returns to idle/Backdrop.
"""

import argparse
import base64
import json
import os
import re
import shutil
import socket
import ssl
import struct
import subprocess
import sys
import threading
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Dict, List, Optional, Tuple


REPO_ROOT = Path(__file__).resolve().parent.parent

DEFAULT_DEVICE_NAME = "Den TV"
DEFAULT_DEVICE_ID = ""
DEFAULT_BUNDLE_ID = "com.ankur.safaricast"
DEFAULT_SIM_NAME = "iPad Pro 11-inch (M5)"

# Two distinct, publicly playable HLS streams (both exercise SafariCast's LocalMediaProxy)
DEFAULT_VIDEO1_URL = "https://test-streams.mux.dev/x36xhzz/x36xhzz.m3u8"
DEFAULT_VIDEO1_TITLE = "SafariCast Verification - Episode 1"
DEFAULT_VIDEO1_REFERER = "https://example.com/watch/show/1"

DEFAULT_VIDEO2_URL = "https://devstreaming-cdn.apple.com/videos/streaming/examples/bipbop_16x9/bipbop_16x9_variant.m3u8"
DEFAULT_VIDEO2_TITLE = "SafariCast Verification - Episode 2"
DEFAULT_VIDEO2_REFERER = "https://example.com/watch/show/2"

DEFAULT_VIDEO3_URL = "https://test-streams.mux.dev/x36xhzz/x36xhzz.m3u8"
DEFAULT_VIDEO3_TITLE = "SafariCast Verification - Episode 3"
DEFAULT_VIDEO3_REFERER = "https://example.com/watch/show/3"


def log(msg: str) -> None:
    ts = time.strftime("%H:%M:%S")
    print(f"[{ts}] {msg}", flush=True)


# ---------------------------------------------------------------------------
# Bonjour (_googlecast._tcp) Discovery
# ---------------------------------------------------------------------------

@dataclass
class CastTarget:
    instance: str
    friendly_name: str
    model: str
    device_id: str
    hostname: str
    ip: str
    port: int


def _run_dns_sd(args: List[str], wait_sec: float) -> str:
    proc = subprocess.Popen(
        ["dns-sd"] + args,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
    )
    time.sleep(wait_sec)
    proc.terminate()
    try:
        out, _ = proc.communicate(timeout=2)
    except subprocess.TimeoutExpired:
        proc.kill()
        out, _ = proc.communicate()
    return out


def _parse_txt_kv(line: str) -> Dict[str, str]:
    kv: Dict[str, str] = {}
    tokens = re.findall(r"(?:\\.|[^\s])+", line)
    for tok in tokens:
        if "=" in tok:
            k, v = tok.split("=", 1)
            kv[k] = v.replace("\\ ", " ")
    return kv


def discover_cast_device(target_name: str, browse_sec: float = 2.5) -> CastTarget:
    browse_out = _run_dns_sd(["-B", "_googlecast._tcp", "local."], browse_sec)
    instances: List[str] = []
    for line in browse_out.splitlines():
        if "Add" in line and "_googlecast._tcp." in line:
            parts = line.split("_googlecast._tcp.", 1)
            if len(parts) == 2:
                inst = parts[1].strip()
                if inst and inst not in instances:
                    instances.append(inst)

    if not instances:
        raise RuntimeError("No _googlecast._tcp devices discovered via Bonjour.")

    found_names: List[str] = []
    for inst in instances:
        lookup_out = _run_dns_sd(["-L", inst, "_googlecast._tcp", "local."], 1.5)
        host_match = re.search(r"can be reached at\s+([^\s:]+):(\d+)", lookup_out)
        if not host_match:
            continue
        hostname = host_match.group(1)
        port = int(host_match.group(2))

        txt_kv: Dict[str, str] = {}
        for line in lookup_out.splitlines():
            if "id=" in line and "fn=" in line:
                txt_kv = _parse_txt_kv(line)
                break

        fn = txt_kv.get("fn", "")
        if fn:
            found_names.append(fn)
        if fn.lower() == target_name.lower():
            addr_out = _run_dns_sd(["-G", "v4", hostname], 1.5)
            ip_match = re.search(r"\b(\d{1,3}(?:\.\d{1,3}){3})\b", addr_out)
            if not ip_match:
                raise RuntimeError(f"Could not resolve IPv4 for {hostname}")
            return CastTarget(
                instance=inst,
                friendly_name=fn,
                model=txt_kv.get("md", "Unknown"),
                device_id=txt_kv.get("id", ""),
                hostname=hostname,
                ip=ip_match.group(1),
                port=port,
            )

    raise RuntimeError(
        f"Cast device '{target_name}' not found. Discovered: {', '.join(found_names) or '(none)'}"
    )


# ---------------------------------------------------------------------------
# Pure-Python CastV2 TLS Observer / Controller
# ---------------------------------------------------------------------------

def _encode_varint(n: int) -> bytes:
    out = bytearray()
    while True:
        b = n & 0x7F
        n >>= 7
        out.append((b | 0x80) if n else b)
        if not n:
            break
    return bytes(out)


def _encode_cast_message(src: str, dst: str, namespace: str, payload: Dict[str, Any]) -> bytes:
    def f_varint(field: int, val: int) -> bytes:
        return _encode_varint((field << 3) | 0) + _encode_varint(val)

    def f_str(field: int, val: str) -> bytes:
        raw = val.encode("utf-8")
        return _encode_varint((field << 3) | 2) + _encode_varint(len(raw)) + raw

    body = (
        f_varint(1, 0)
        + f_str(2, src)
        + f_str(3, dst)
        + f_str(4, namespace)
        + f_varint(5, 0)
        + f_str(6, json.dumps(payload))
    )
    return struct.pack(">I", len(body)) + body


def _decode_cast_message(data: bytes) -> Dict[int, Any]:
    i, n = 0, len(data)
    res: Dict[int, Any] = {}
    while i < n:
        tag = shift = 0
        while i < n:
            b = data[i]
            i += 1
            tag |= (b & 0x7F) << shift
            if not (b & 0x80):
                break
            shift += 7
        field, wire = tag >> 3, tag & 7
        if wire == 0:
            v = shift = 0
            while i < n:
                b = data[i]
                i += 1
                v |= (b & 0x7F) << shift
                if not (b & 0x80):
                    break
                shift += 7
            res[field] = v
        elif wire == 2:
            ln = shift = 0
            while i < n:
                b = data[i]
                i += 1
                ln |= (b & 0x7F) << shift
                if not (b & 0x80):
                    break
                shift += 7
            res[field] = data[i : i + ln].decode("utf-8", "replace")
            i += ln
        else:
            break
    return res


@dataclass
class MediaSnapshot:
    timestamp: float
    app_id: str
    transport_id: str
    session_id: str
    media_session_id: int
    player_state: str
    current_time: float
    duration: float
    content_id: str
    title: str
    idle_reason: str


class CastV2Observer:
    NS_CONN = "urn:x-cast:com.google.cast.tp.connection"
    NS_HEARTBEAT = "urn:x-cast:com.google.cast.tp.heartbeat"
    NS_RECEIVER = "urn:x-cast:com.google.cast.receiver"
    NS_MEDIA = "urn:x-cast:com.google.cast.media"

    def __init__(self, host: str, port: int = 8009) -> None:
        self.host = host
        self.port = port
        self.sender_id = f"sender-verify-{os.getpid()}"
        self.sock: Optional[ssl.SSLSocket] = None
        self.req_id = 0
        self.joined_transport: Optional[str] = None

    def connect(self) -> None:
        self.close()
        ctx = ssl.create_default_context()
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        raw = socket.create_connection((self.host, self.port), timeout=5)
        self.sock = ctx.wrap_socket(raw, server_hostname=self.host)
        self.sock.settimeout(2.5)
        self.joined_transport = None
        self._send("receiver-0", self.NS_CONN, {"type": "CONNECT"})

    def close(self) -> None:
        if self.sock:
            try:
                self.sock.close()
            except OSError:
                pass
            self.sock = None
        self.joined_transport = None

    def _next_req(self) -> int:
        self.req_id += 1
        return self.req_id

    def _send(self, dst: str, ns: str, payload: Dict[str, Any]) -> None:
        if not self.sock:
            self.connect()
        assert self.sock is not None
        self.sock.sendall(_encode_cast_message(self.sender_id, dst, ns, payload))

    def _recv_exact(self, n: int) -> bytes:
        assert self.sock is not None
        buf = bytearray()
        while len(buf) < n:
            chunk = self.sock.recv(n - len(buf))
            if not chunk:
                raise EOFError("CastV2 socket closed")
            buf.extend(chunk)
        return bytes(buf)

    def _recv_msg(self) -> Tuple[str, Dict[str, Any]]:
        hdr = self._recv_exact(4)
        length = struct.unpack(">I", hdr)[0]
        raw = self._recv_exact(length)
        parsed = _decode_cast_message(raw)
        ns = str(parsed.get(4, ""))
        payload_str = str(parsed.get(6, "{}"))
        try:
            payload = json.loads(payload_str)
        except json.JSONDecodeError:
            payload = {"raw": payload_str}
        if ns == self.NS_HEARTBEAT and payload.get("type") == "PING":
            self._send("receiver-0", self.NS_HEARTBEAT, {"type": "PONG"})
        return ns, payload

    def get_receiver_apps(self) -> List[Dict[str, Any]]:
        rid = self._next_req()
        self._send("receiver-0", self.NS_RECEIVER, {"type": "GET_STATUS", "requestId": rid})
        deadline = time.time() + 3.0
        while time.time() < deadline:
            try:
                ns, payload = self._recv_msg()
            except socket.timeout:
                break
            if ns == self.NS_RECEIVER and payload.get("type") == "RECEIVER_STATUS":
                return payload.get("status", {}).get("applications", []) or []
        return []

    def poll_media(self, target_app_id: str = "CC1AD845") -> Optional[MediaSnapshot]:
        try:
            apps = self.get_receiver_apps()
        except Exception:
            self.connect()
            apps = self.get_receiver_apps()

        app = next((a for a in apps if a.get("appId") == target_app_id), None)
        if not app:
            self.joined_transport = None
            return None

        transport_id = app.get("transportId", "")
        session_id = app.get("sessionId", "")
        if not transport_id:
            return None

        if self.joined_transport != transport_id:
            self._send(transport_id, self.NS_CONN, {"type": "CONNECT"})
            self.joined_transport = transport_id

        rid = self._next_req()
        self._send(transport_id, self.NS_MEDIA, {"type": "GET_STATUS", "requestId": rid})
        deadline = time.time() + 2.0
        while time.time() < deadline:
            try:
                ns, payload = self._recv_msg()
            except socket.timeout:
                break
            if ns == self.NS_MEDIA and payload.get("type") == "MEDIA_STATUS":
                statuses = payload.get("status", []) or []
                if not statuses:
                    return MediaSnapshot(
                        timestamp=time.time(),
                        app_id=target_app_id,
                        transport_id=transport_id,
                        session_id=session_id,
                        media_session_id=0,
                        player_state="IDLE",
                        current_time=0.0,
                        duration=0.0,
                        content_id="",
                        title="",
                        idle_reason="EMPTY",
                    )
                st = statuses[0]
                media = st.get("media") or {}
                meta = media.get("metadata") or {}
                return MediaSnapshot(
                    timestamp=time.time(),
                    app_id=target_app_id,
                    transport_id=transport_id,
                    session_id=session_id,
                    media_session_id=int(st.get("mediaSessionId", 0) or 0),
                    player_state=str(st.get("playerState", "UNKNOWN")),
                    current_time=float(st.get("currentTime", 0.0) or 0.0),
                    duration=float(media.get("duration", 0.0) or 0.0),
                    content_id=str(media.get("contentId", "")),
                    title=str(meta.get("title", "")),
                    idle_reason=str(st.get("idleReason", "")),
                )
        return None

    def stop_active_app(self, target_app_id: str = "CC1AD845") -> bool:
        try:
            apps = self.get_receiver_apps()
        except Exception:
            self.connect()
            apps = self.get_receiver_apps()
        app = next((a for a in apps if a.get("appId") == target_app_id), None)
        if not app:
            return False
        sid = app.get("sessionId")
        if not sid:
            return False
        rid = self._next_req()
        self._send("receiver-0", self.NS_RECEIVER, {"type": "STOP", "sessionId": sid, "requestId": rid})
        time.sleep(1.0)
        return True


# ---------------------------------------------------------------------------
# Helpers for Physical Device & Disposable Simulator Probe
# ---------------------------------------------------------------------------

def build_safaricast_url(
    url: str,
    title: str,
    referer: str,
    device_id: str,
    device_name: str,
    content_type: str = "application/x-mpegurl",
) -> str:
    payload = {
        "url": url,
        "title": title,
        "artworkURL": None,
        "contentType": content_type,
        "referer": referer,
        "userAgent": "Mozilla/5.0 (iPad; CPU OS 18_0 like Mac OS X) AppleWebKit/605.1.15",
        "cookies": None,
        "subtitles": None,
        "audioTracks": None,
        "duration": None,
        "resolution": "1080p",
        "deviceId": device_id,
        "deviceName": device_name,
        "inlineManifest": None,
        "inlineAudioManifest": None,
        "audioBaseURL": None,
        "audioPlaylistURL": None,
    }
    raw = json.dumps(payload, separators=(",", ":")).encode("utf-8")
    b64 = base64.urlsafe_b64encode(raw).decode("ascii").rstrip("=")
    return f"safaricast://cast?p={b64}"


def check_physical_device_lock_state(device_id: str) -> bool:
    out = subprocess.check_output(
        ["xcrun", "devicectl", "device", "info", "lockState", "--device", device_id],
        text=True,
    )
    return "passcodeRequired: true" in out


def check_physical_device_crashes(device_id: str) -> List[str]:
    out = subprocess.check_output(
        ["xcrun", "devicectl", "device", "info", "files", "--device", device_id, "--domain-type", "systemCrashLogs"],
        text=True,
    )
    return [
        line.strip()
        for line in out.splitlines()
        if re.search(r"SafariCast|mediadevice", line, re.IGNORECASE) and not line.strip().startswith("Retired/")
    ]


def trigger_on_physical_device(device_id: str, bundle_id: str, deep_link: str, terminate_existing: bool) -> None:
    cmd = ["xcrun", "devicectl", "device", "process", "launch", "--device", device_id]
    if terminate_existing:
        cmd.append("--terminate-existing")
    cmd += ["--payload-url", deep_link, bundle_id]
    res = subprocess.run(cmd, capture_output=True, text=True)
    if res.returncode != 0:
        raise RuntimeError(f"devicectl launch failed ({res.returncode}):\n{res.stdout}\n{res.stderr}")


def find_simulator_udid(preferred_name: str) -> str:
    raw = subprocess.check_output(["xcrun", "simctl", "list", "devices", "available", "-j"], text=True)
    data = json.loads(raw)
    devices = [d for runtime_devs in data.get("devices", {}).values() for d in runtime_devs if d.get("isAvailable")]
    for d in devices:
        if d.get("name") == preferred_name:
            return d["udid"]
    for d in devices:
        if d.get("name", "").startswith("iPad"):
            return d["udid"]
    if devices:
        return devices[0]["udid"]
    raise RuntimeError("No available iOS Simulator found.")


def build_sim_probe_app(probe_dir: Path, derived_dir: Path, sim_udid: str) -> Path:
    probe_dir.mkdir(parents=True, exist_ok=True)
    info_plist = probe_dir / "Info.plist"
    info_plist.write_text(
        """<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key><string>en</string>
	<key>CFBundleDisplayName</key><string>DenTVSimProbe</string>
	<key>CFBundleExecutable</key><string>$(EXECUTABLE_NAME)</string>
	<key>CFBundleIdentifier</key><string>$(PRODUCT_BUNDLE_IDENTIFIER)</string>
	<key>CFBundleInfoDictionaryVersion</key><string>6.0</string>
	<key>CFBundleName</key><string>$(PRODUCT_NAME)</string>
	<key>CFBundlePackageType</key><string>APPL</string>
	<key>CFBundleShortVersionString</key><string>1.0</string>
	<key>CFBundleVersion</key><string>1</string>
	<key>LSRequiresIPhoneOS</key><true/>
	<key>NSAppTransportSecurity</key><dict><key>NSAllowsArbitraryLoads</key><true/></dict>
	<key>NSBonjourServices</key><array><string>_googlecast._tcp</string></array>
	<key>NSLocalNetworkUsageDescription</key><string>Verify SafariCast casting against Den TV.</string>
	<key>UIApplicationSceneManifest</key>
	<dict>
		<key>UIApplicationSupportsMultipleScenes</key><false/>
		<key>UISceneConfigurations</key>
		<dict>
			<key>UIWindowSceneSessionRoleApplication</key>
			<array>
				<dict>
					<key>UISceneConfigurationName</key><string>Default Configuration</string>
					<key>UISceneDelegateClassName</key><string>$(PRODUCT_MODULE_NAME).ProbeSceneDelegate</string>
				</dict>
			</array>
		</dict>
	</dict>
	<key>UIBackgroundModes</key><array><string>audio</string></array>
	<key>UILaunchScreen</key><dict/>
</dict>
</plist>
""",
        encoding="utf-8",
    )

    project_yml = probe_dir / "project.yml"
    project_yml.write_text(
        f"""name: DenTVSimProbe
options:
  bundleIdPrefix: com.ankur.safaricast
  deploymentTarget:
    iOS: "17.0"
settings:
  base:
    SWIFT_VERSION: "5.9"
    TARGETED_DEVICE_FAMILY: "1,2"
targets:
  DenTVSimProbe:
    type: application
    platform: iOS
    sources:
      - path: DenTVSimProbeApp.swift
      - path: {REPO_ROOT}/SafariCast/Sources/Audio
      - path: {REPO_ROOT}/SafariCast/Sources/Cast
      - path: {REPO_ROOT}/SafariCast/Sources/Metadata
      - path: {REPO_ROOT}/SafariCast/Sources/Models
      - path: {REPO_ROOT}/SafariCast/Sources/Proxy
      - path: {REPO_ROOT}/SafariCast/Sources/SharePlay
      - path: {REPO_ROOT}/SafariCast/Sources/ViewModels
    settings:
      base:
        PRODUCT_BUNDLE_IDENTIFIER: com.ankur.safaricast.dentvsimprobe
        PRODUCT_NAME: DenTVSimProbe
        INFOPLIST_FILE: Info.plist
        GENERATE_INFOPLIST_FILE: NO
""",
        encoding="utf-8",
    )

    probe_swift = probe_dir / "DenTVSimProbeApp.swift"
    probe_swift.write_text(
        r"""import UIKit
import Combine
import Network

class ProbeSceneDelegate: UIResponder, UIWindowSceneDelegate {
    var window: UIWindow?
}

@main
class ProbeAppDelegate: UIResponder, UIApplicationDelegate {
    private var controller: CastController?
    private var cancellables = Set<AnyCancellable>()
    private var lastTopLog = ""

    private func emit(_ line: String) {
        print("[PROBE] \(line)")
        fflush(stdout)
    }

    private func finish(_ code: Int32, summary: String) {
        emit("VERDICT \(code == 0 ? "PASS" : "FAIL"): \(summary)")
        fflush(stdout)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            exit(code)
        }
    }

    private func makeDeepLink(url: String, title: String, referer: String, deviceId: String, deviceName: String) -> URL {
        let payload = CastPayload(
            url: url,
            title: title,
            artworkURL: nil,
            contentType: "application/x-mpegurl",
            referer: referer,
            userAgent: "Mozilla/5.0 (iPad; CPU OS 18_0 like Mac OS X) AppleWebKit/605.1.15",
            cookies: nil,
            subtitles: nil,
            audioTracks: nil,
            duration: nil,
            resolution: "1080p",
            deviceId: deviceId,
            deviceName: deviceName,
            inlineManifest: nil,
            inlineAudioManifest: nil,
            audioBaseURL: nil,
            audioPlaylistURL: nil
        )
        let data = try! JSONEncoder().encode(payload)
        let b64 = data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return URL(string: "safaricast://cast?p=\(b64)")!
    }

    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        let cfg = UISceneConfiguration(name: "Default Configuration", sessionRole: connectingSceneSession.role)
        cfg.delegateClass = ProbeSceneDelegate.self
        return cfg
    }

    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        emit("Launched DenTVSimProbe")
        Task { @MainActor [weak self] in
            await self?.runProbe()
        }
        return true
    }

    @MainActor
    private func waitPlaying(
        ctrl: CastController,
        phase: String,
        excludeSession: Int,
        minAdvance: Double,
        timeout: Double = 30.0
    ) async -> (session: Int, firstTime: Double, finalTime: Double)? {
        let start = Date()
        var sid = 0
        var firstT: Double = -1
        var lastT: Double = 0
        while Date().timeIntervalSince(start) < timeout {
            let st = ctrl.mediaStatus
            if st.mediaSessionId != 0 && st.mediaSessionId != excludeSession && st.playerState == .playing {
                if sid == 0 {
                    sid = st.mediaSessionId
                    firstT = st.currentTime
                    emit("\(phase)_PLAYING session=\(sid) firstTime=\(String(format: "%.2f", firstT))s dur=\(String(format: "%.1f", st.duration))s")
                }
                lastT = st.currentTime
                if (lastT - firstT) >= minAdvance || lastT >= max(minAdvance, firstT + minAdvance) {
                    return (sid, firstT, lastT)
                }
            }
            if let err = ctrl.errorMessage {
                emit("\(phase)_ERROR \(err)")
                return nil
            }
            try? await Task.sleep(nanoseconds: 400_000_000)
        }
        let st = ctrl.mediaStatus
        emit("\(phase)_TIMEOUT connected=\(ctrl.isConnected) state=\(st.playerState.rawValue) session=\(st.mediaSessionId) t=\(String(format: "%.2f", st.currentTime))s")
        return nil
    }

    @MainActor
    private func runProbe() async {
        let env = ProcessInfo.processInfo.environment
        let deviceId = env["PROBE_DEVICE_ID"] ?? ""
        let deviceName = env["PROBE_DEVICE_NAME"] ?? "Den TV"
        let v1URL = env["PROBE_VIDEO1_URL"] ?? ""
        let v1Title = env["PROBE_VIDEO1_TITLE"] ?? "Video 1"
        let v1Referer = env["PROBE_VIDEO1_REFERER"] ?? "https://lunarx.cz/anime/171642/1/8"
        let v2URL = env["PROBE_VIDEO2_URL"] ?? ""
        let v2Title = env["PROBE_VIDEO2_TITLE"] ?? "Video 2"
        let v2Referer = env["PROBE_VIDEO2_REFERER"] ?? "https://lunarx.cz/anime/171642/1/9"
        let v3URL = env["PROBE_VIDEO3_URL"] ?? ""
        let v3Title = env["PROBE_VIDEO3_TITLE"] ?? "Video 3"
        let v3Referer = env["PROBE_VIDEO3_REFERER"] ?? "https://lunarx.cz/anime/171642/1/10"

        let ctrl = CastController()
        self.controller = ctrl
        ctrl.clearAllHistory()

        ctrl.$debugLogs.sink { [weak self] logs in
            guard let self, let first = logs.first, first != self.lastTopLog else { return }
            self.lastTopLog = first
            self.emit("CTRL \(first)")
        }.store(in: &cancellables)

        // Wait for real Bonjour discovery of Den TV
        emit("Waiting for Bonjour discovery of \(deviceName) (\(deviceId))...")
        var found = false
        for _ in 0..<30 {
            if ctrl.discovery.videoDevices.contains(where: { $0.id == deviceId || $0.name.caseInsensitiveCompare(deviceName) == .orderedSame }) {
                found = true
                break
            }
            try? await Task.sleep(nanoseconds: 200_000_000)
        }
        emit("Bonjour found=\(found) videoDevices=\(ctrl.discovery.videoDevices.map { $0.name })")
        guard found else {
            finish(1, summary: "Bonjour did not discover \(deviceName)")
            return
        }

        // Phase 1: Cast Video 1 via real handleIncomingURL
        let link1 = makeDeepLink(url: v1URL, title: v1Title, referer: v1Referer, deviceId: deviceId, deviceName: deviceName)
        emit("PHASE1_START title='\(v1Title)'")
        ctrl.handleIncomingURL(link1)
        guard let r1 = await waitPlaying(ctrl: ctrl, phase: "PHASE1", excludeSession: 0, minAdvance: 4.0) else {
            ctrl.stopCasting()
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            finish(1, summary: "Phase 1 Video 1 failed to play")
            return
        }
        emit("PHASE1_OK session=\(r1.session) t=\(String(format: "%.2f", r1.firstTime))s->\(String(format: "%.2f", r1.finalTime))s")

        // Phase 2: Overwrite active Video 1 with Video 2 WITHOUT stopping!
        let link2 = makeDeepLink(url: v2URL, title: v2Title, referer: v2Referer, deviceId: deviceId, deviceName: deviceName)
        emit("PHASE2_START overwrite WITHOUT stop title='\(v2Title)'")
        ctrl.handleIncomingURL(link2)
        guard let r2 = await waitPlaying(ctrl: ctrl, phase: "PHASE2", excludeSession: r1.session, minAdvance: 4.0) else {
            ctrl.stopCasting()
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            finish(1, summary: "Phase 2 Video 2 failed to overwrite Video 1")
            return
        }
        guard r2.firstTime < 6.0 else {
            ctrl.stopCasting()
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            finish(1, summary: "Phase 2 Video 2 inherited stale start time: \(r2.firstTime)s")
            return
        }
        emit("PHASE2_OK session=\(r1.session)->\(r2.session) t=\(String(format: "%.2f", r2.firstTime))s->\(String(format: "%.2f", r2.finalTime))s")

        // Phase 3: Simulate real peer-closed / stale Cast TCP socket drop while Video 2 is still playing on TV,
        // then immediately cast Video 3 to verify reconnect + overwrite!
        if !v3URL.isEmpty {
            emit("PHASE3_START simulate peer-closed stale socket + cast '\(v3Title)'")
            ctrl.client.injectIncomingMessageForTesting(
                namespace: "urn:x-cast:com.google.cast.tp.connection",
                sourceId: "receiver-0",
                payload: ["type": "CLOSE"]
            )
            try? await Task.sleep(nanoseconds: 500_000_000)
            let link3 = makeDeepLink(url: v3URL, title: v3Title, referer: v3Referer, deviceId: deviceId, deviceName: deviceName)
            ctrl.handleIncomingURL(link3)
            guard let r3 = await waitPlaying(ctrl: ctrl, phase: "PHASE3", excludeSession: r2.session, minAdvance: 3.0) else {
                ctrl.stopCasting()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                finish(1, summary: "Phase 3 stale-socket reconnect overwrite failed")
                return
            }
            guard r3.firstTime < 6.0 else {
                ctrl.stopCasting()
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                finish(1, summary: "Phase 3 Video 3 inherited stale start time: \(r3.firstTime)s")
                return
            }
            emit("PHASE3_OK session=\(r2.session)->\(r3.session) t=\(String(format: "%.2f", r3.firstTime))s->\(String(format: "%.2f", r3.finalTime))s")
        }

        // Phase 4: Stop & Clean up
        emit("PHASE4_STOP sending stopCasting()")
        ctrl.stopCasting()
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        finish(0, summary: "All phases passed")
    }
}
""",
        encoding="utf-8",
    )

    subprocess.run(["xcodegen", "generate"], cwd=str(probe_dir), check=True, stdout=subprocess.DEVNULL)
    subprocess.run(
        [
            "xcodebuild",
            "-project",
            str(probe_dir / "DenTVSimProbe.xcodeproj"),
            "-scheme",
            "DenTVSimProbe",
            "-configuration",
            "Debug",
            "-destination",
            f"platform=iOS Simulator,id={sim_udid}",
            "-derivedDataPath",
            str(derived_dir),
            "CODE_SIGNING_ALLOWED=NO",
            "build",
        ],
        check=True,
        stdout=subprocess.DEVNULL,
    )
    return derived_dir / "Build/Products/Debug-iphonesimulator/DenTVSimProbe.app"


def wait_for_playing(
    observer: CastV2Observer,
    expected_title: str,
    exclude_session_id: int = 0,
    min_advance_sec: float = 3.0,
    timeout_sec: float = 35.0,
) -> Tuple[MediaSnapshot, MediaSnapshot]:
    deadline = time.time() + timeout_sec
    first_snap: Optional[MediaSnapshot] = None
    last_snap: Optional[MediaSnapshot] = None

    while time.time() < deadline:
        snap = observer.poll_media()
        if snap:
            log(
                f"  TV MEDIA_STATUS: state={snap.player_state} session={snap.media_session_id} "
                f"t={snap.current_time:.2f}s/{snap.duration:.1f}s title={snap.title!r} "
                f"contentId={snap.content_id}"
            )
            title_ok = (not expected_title) or (expected_title.lower() in snap.title.lower())
            session_ok = snap.media_session_id != 0 and snap.media_session_id != exclude_session_id
            if snap.player_state == "PLAYING" and session_ok and title_ok:
                if first_snap is None:
                    first_snap = snap
                last_snap = snap
                if (snap.current_time - first_snap.current_time) >= min_advance_sec:
                    return first_snap, last_snap
        else:
            log("  TV RECEIVER_STATUS: CC1AD845 not active yet...")
        time.sleep(1.2)

    raise TimeoutError(
        f"Timed out waiting for PLAYING (expected_title={expected_title!r}, "
        f"exclude_session={exclude_session_id}, first={first_snap}, last={last_snap})"
    )


def run_sim_probe_mode(args: argparse.Namespace, tv: CastTarget) -> int:
    sim_udid = args.sim_udid or find_simulator_udid(DEFAULT_SIM_NAME)
    probe_dir = Path("/tmp/DenTVSimProbe")
    derived_dir = Path("/tmp/DenTVSimProbeDerived")
    probe_bundle_id = "com.ankur.safaricast.dentvsimprobe"

    log(f"Building disposable Simulator probe (using real SafariCast sources) for Simulator {sim_udid}...")
    app_path = build_sim_probe_app(probe_dir, derived_dir, sim_udid)

    subprocess.run(["xcrun", "simctl", "boot", sim_udid], capture_output=True, text=True)
    subprocess.run(["xcrun", "simctl", "bootstatus", sim_udid, "-b"], check=True, stdout=subprocess.DEVNULL)
    subprocess.run(["xcrun", "simctl", "install", sim_udid, str(app_path)], check=True)

    observer = CastV2Observer(tv.ip, tv.port)
    observer.connect()
    observed_snapshots: List[MediaSnapshot] = []
    stop_obs = threading.Event()

    def observer_loop() -> None:
        while not stop_obs.is_set():
            try:
                snap = observer.poll_media()
                if snap and snap.media_session_id != 0:
                    observed_snapshots.append(snap)
                    log(
                        f"  [TV OBSERVER] state={snap.player_state} session={snap.media_session_id} "
                        f"t={snap.current_time:.2f}s/{snap.duration:.1f}s title={snap.title!r} "
                        f"contentId={snap.content_id}"
                    )
            except Exception:
                pass
            stop_obs.wait(1.2)

    try:
        if observer.stop_active_app():
            log("Cleared previous CC1AD845 session on Den TV.")

        obs_thread = threading.Thread(target=observer_loop, daemon=True)
        obs_thread.start()

        env = os.environ.copy()
        env["SIMCTL_CHILD_PROBE_DEVICE_ID"] = tv.device_id
        env["SIMCTL_CHILD_PROBE_DEVICE_NAME"] = tv.friendly_name
        env["SIMCTL_CHILD_PROBE_VIDEO1_URL"] = args.video1_url
        env["SIMCTL_CHILD_PROBE_VIDEO1_TITLE"] = args.video1_title
        env["SIMCTL_CHILD_PROBE_VIDEO1_REFERER"] = args.video1_referer
        env["SIMCTL_CHILD_PROBE_VIDEO2_URL"] = args.video2_url
        env["SIMCTL_CHILD_PROBE_VIDEO2_TITLE"] = args.video2_title
        env["SIMCTL_CHILD_PROBE_VIDEO2_REFERER"] = args.video2_referer
        env["SIMCTL_CHILD_PROBE_VIDEO3_URL"] = args.video3_url
        env["SIMCTL_CHILD_PROBE_VIDEO3_TITLE"] = args.video3_title
        env["SIMCTL_CHILD_PROBE_VIDEO3_REFERER"] = args.video3_referer

        log("Launching DenTVSimProbe against real Den TV...")
        proc = subprocess.run(
            ["xcrun", "simctl", "launch", "--terminate-running-process", "--console-pty", sim_udid, probe_bundle_id],
            env=env,
            text=True,
            timeout=110,
        )
        stop_obs.set()
        obs_thread.join(timeout=3)

        if proc.returncode != 0:
            log(f"Probe exited with code {proc.returncode}")
            return proc.returncode

        # Independently verify observed CastV2 snapshots on Den TV across all 3 phases!
        def playing_for(title_substr: str) -> List[MediaSnapshot]:
            return [
                s for s in observed_snapshots
                if s.player_state == "PLAYING" and title_substr.lower() in s.title.lower()
            ]

        p1 = playing_for(args.video1_title)
        p2 = playing_for(args.video2_title)
        p3 = playing_for(args.video3_title) if args.video3_url else []

        assert p1, "TV observer never saw Video 1 PLAYING!"
        assert p2, "TV observer never saw Video 2 PLAYING!"
        if args.video3_url:
            assert p3, "TV observer never saw Video 3 PLAYING (after stale-socket reconnect)!"

        s1, s2 = p1[0].media_session_id, p2[0].media_session_id
        assert s1 != s2, f"Video 2 did not change mediaSessionId ({s1} == {s2})"
        assert p1[0].content_id != p2[0].content_id, "Video 2 contentId did not change!"
        assert p2[0].current_time < 6.0, f"Video 2 started late at {p2[0].current_time:.2f}s"

        summary_lines = [
            f"  Phase 1 (V1): session={s1} title={p1[0].title!r} t={p1[0].current_time:.2f}s->{p1[-1].current_time:.2f}s contentId={p1[0].content_id}",
            f"  Phase 2 (V2 overwrite): session={s2} title={p2[0].title!r} t={p2[0].current_time:.2f}s->{p2[-1].current_time:.2f}s contentId={p2[0].content_id}",
        ]
        if args.video3_url:
            s3 = p3[0].media_session_id
            assert s2 != s3, f"Video 3 did not change mediaSessionId ({s2} == {s3})"
            assert p2[0].content_id != p3[0].content_id, "Video 3 contentId did not change!"
            assert p3[0].current_time < 6.0, f"Video 3 started late at {p3[0].current_time:.2f}s"
            summary_lines.append(
                f"  Phase 3 (V3 stale-socket reconnect): session={s3} title={p3[0].title!r} t={p3[0].current_time:.2f}s->{p3[-1].current_time:.2f}s contentId={p3[0].content_id}"
            )

        log("INDEPENDENT TV OBSERVER VERIFIED:\n" + "\n".join(summary_lines))
        log("OVERALL VERDICT: PASS")
        return 0
    finally:
        stop_obs.set()
        log("=== CLEANUP: Stopping Den TV & removing temporary probe ===")
        try:
            stopped = observer.stop_active_app()
            apps = observer.get_receiver_apps()
            idle = all(a.get("appId") != "CC1AD845" for a in apps)
            log(f"Den TV STOP sent={stopped}, CC1AD845 cleared={idle}")
        except Exception as exc:
            log(f"Den TV cleanup error: {exc}")
        observer.close()
        subprocess.run(["xcrun", "simctl", "uninstall", sim_udid, probe_bundle_id], capture_output=True)
        shutil.rmtree(probe_dir, ignore_errors=True)
        shutil.rmtree(derived_dir, ignore_errors=True)


def run_device_mode(args: argparse.Namespace, tv: CastTarget) -> int:
    if check_physical_device_lock_state(args.device):
        log(
            f"BLOCKED: Physical device {args.device} is passcode-locked (passcodeRequired: true). "
            "iOS blocks foreground launch (`FBSOpenApplicationErrorDomain error 7: Locked`) and "
            "blocks Local Network permission for new probe bundle IDs while locked. "
            "Unlock the device and re-run with `--target device`, or run `--target sim-probe`."
        )
        return 2

    observer = CastV2Observer(tv.ip, tv.port)
    observer.connect()
    try:
        if observer.stop_active_app():
            log("Cleared previous active CC1AD845 session on Den TV before test.")

        link1 = build_safaricast_url(
            url=args.video1_url,
            title=args.video1_title,
            referer=args.video1_referer,
            device_id=tv.device_id,
            device_name=tv.friendly_name,
        )
        link2 = build_safaricast_url(
            url=args.video2_url,
            title=args.video2_title,
            referer=args.video2_referer,
            device_id=tv.device_id,
            device_name=tv.friendly_name,
        )

        log(f"=== PHASE 1: Casting Video 1 ({args.video1_title!r}) via physical device {args.device} ===")
        trigger_on_physical_device(args.device, args.bundle_id, link1, terminate_existing=True)
        v1_first, v1_last = wait_for_playing(observer, args.video1_title, exclude_session_id=0, min_advance_sec=4.0)
        log(
            f"PHASE 1 PASS: session={v1_first.media_session_id} title={v1_first.title!r} "
            f"contentId={v1_first.content_id} t={v1_first.current_time:.2f}s -> {v1_last.current_time:.2f}s"
        )

        log(f"=== PHASE 2: Overwriting active Video 1 with Video 2 ({args.video2_title!r}) WITHOUT stopping ===")
        trigger_on_physical_device(args.device, args.bundle_id, link2, terminate_existing=False)
        v2_first, v2_last = wait_for_playing(
            observer, args.video2_title, exclude_session_id=v1_first.media_session_id, min_advance_sec=3.0
        )
        assert v2_first.media_session_id != v1_first.media_session_id
        assert v2_first.content_id != v1_first.content_id
        assert v2_first.current_time < 6.0, f"Video 2 started late at {v2_first.current_time:.2f}s"
        log(
            f"PHASE 2 PASS: session {v1_first.media_session_id} -> {v2_first.media_session_id} "
            f"title={v2_first.title!r} contentId={v2_first.content_id} "
            f"t={v2_first.current_time:.2f}s -> {v2_last.current_time:.2f}s"
        )

        crashes = check_physical_device_crashes(args.device)
        if crashes:
            log(f"WARNING: Active crash logs found on {args.device}: {crashes}")
        else:
            log(f"Crash check PASS: 0 active SafariCast/mediadevice crash logs on {args.device}.")

        log("OVERALL VERDICT: PASS")
        return 0
    finally:
        log("=== CLEANUP: Sending STOP to Den TV ===")
        try:
            stopped = observer.stop_active_app()
            log(f"Den TV STOP sent={stopped}")
        except Exception as exc:
            log(f"Den TV cleanup error: {exc}")
        observer.close()


def main() -> int:
    parser = argparse.ArgumentParser(description="End-to-end Den TV overwrite verification for SafariCast.")
    parser.add_argument("--target", choices=["device", "sim-probe"], default="device")
    parser.add_argument("--device", default=DEFAULT_DEVICE_ID, help="Physical device identifier or name (devicectl, required for --target device)")
    parser.add_argument("--sim-udid", default="", help="Optional Simulator UDID for --target sim-probe")
    parser.add_argument("--bundle-id", default=DEFAULT_BUNDLE_ID)
    parser.add_argument("--tv-name", default=DEFAULT_DEVICE_NAME)
    parser.add_argument("--video1-url", default=DEFAULT_VIDEO1_URL)
    parser.add_argument("--video1-title", default=DEFAULT_VIDEO1_TITLE)
    parser.add_argument("--video1-referer", default=DEFAULT_VIDEO1_REFERER)
    parser.add_argument("--video2-url", default=DEFAULT_VIDEO2_URL)
    parser.add_argument("--video2-title", default=DEFAULT_VIDEO2_TITLE)
    parser.add_argument("--video2-referer", default=DEFAULT_VIDEO2_REFERER)
    parser.add_argument("--video3-url", default=DEFAULT_VIDEO3_URL)
    parser.add_argument("--video3-title", default=DEFAULT_VIDEO3_TITLE)
    parser.add_argument("--video3-referer", default=DEFAULT_VIDEO3_REFERER)
    args = parser.parse_args()

    log(f"Discovering Chromecast '{args.tv_name}' via Bonjour (_googlecast._tcp)...")
    tv = discover_cast_device(args.tv_name)
    log(f"Discovered: fn={tv.friendly_name!r} model={tv.model!r} id={tv.device_id} ip={tv.ip}:{tv.port}")

    if args.target == "device":
        if not args.device:
            parser.error("--device is required when --target device is used")
        return run_device_mode(args, tv)
    return run_sim_probe_mode(args, tv)


if __name__ == "__main__":
    sys.exit(main())
