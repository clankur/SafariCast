import Foundation
import Network
import SafariServices

/// Persists discovered Cast devices and an optional Direct-Cast session inside the Safari extension process.
private final class ExtensionCastManager {
    static let shared = ExtensionCastManager()

    private let discoveryQueue = DispatchQueue(label: "com.ankur.safaricast.ext.discovery")
    private let lock = NSLock()

    private var cachedDevices: [String: CastDevice] = [:]
    private let client = CastClient()
    private var connectedDevice: CastDevice?
    private var isConnected = false
    private var lastTitle: String = ""
    private var lastStatus = CastMediaStatus()

    private init() {}

    func discoverDevices(timeout: TimeInterval = 1.0, completion: @escaping ([CastDevice], String?) -> Void) {
        let params = NWParameters()
        params.includePeerToPeer = true
        let descriptor = NWBrowser.Descriptor.bonjourWithTXTRecord(type: "_googlecast._tcp", domain: "local.")
        let browser = NWBrowser(for: descriptor, using: params)

        var found: [String: CastDevice] = [:]
        var lastError: String?
        var completed = false

        let finish: () -> Void = { [weak self] in
            guard !completed else { return }
            completed = true
            browser.cancel()
            guard let self else {
                completion([], lastError)
                return
            }
            self.lock.lock()
            for (k, v) in found { self.cachedDevices[k] = v }
            let list = (found.isEmpty ? Array(self.cachedDevices.values) : Array(found.values))
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            self.lock.unlock()
            completion(list, lastError)
        }

        browser.stateUpdateHandler = { state in
            switch state {
            case .failed(let err):
                lastError = err.localizedDescription
                finish()
            case .waiting(let err):
                lastError = err.localizedDescription
            default:
                break
            }
        }

        browser.browseResultsChangedHandler = { results, _ in
            for result in results {
                let txt: [String: String]
                if case .bonjour(let record) = result.metadata {
                    txt = record.dictionary
                } else {
                    txt = [:]
                }
                let serviceName: String
                if case .service(let name, _, _, _) = result.endpoint {
                    serviceName = name
                } else {
                    serviceName = "Chromecast"
                }
                let id = txt["id"] ?? serviceName
                let name = txt["fn"] ?? serviceName
                let model = txt["md"] ?? "Google Cast"
                found[id] = CastDevice(id: id, name: name, model: model, endpoint: result.endpoint)
            }
        }

        browser.start(queue: discoveryQueue)
        discoveryQueue.asyncAfter(deadline: .now() + timeout) {
            finish()
        }
    }

    func activeCastSummary() -> [String: Any]? {
        lock.lock()
        defer { lock.unlock() }
        guard isConnected, let dev = connectedDevice,
              lastStatus.playerState == .playing || lastStatus.playerState == .paused || lastStatus.playerState == .buffering else {
            return nil
        }
        return [
            "deviceId": dev.id,
            "deviceName": dev.name,
            "title": lastTitle,
            "playerState": lastStatus.playerState.rawValue,
            "currentTime": lastStatus.currentTime,
            "duration": lastStatus.duration
        ]
    }

    func directCast(
        deviceId: String?,
        deviceName: String?,
        url: String,
        contentType: String,
        title: String,
        subtitles: [(id: Int, url: String, label: String, language: String)],
        completion: @escaping ([String: Any]) -> Void
    ) {
        let resolveDevice: (@escaping (CastDevice?) -> Void) -> Void = { [weak self] done in
            guard let self else { done(nil); return }
            if let dev = self.findCachedDevice(id: deviceId, name: deviceName) {
                done(dev)
                return
            }
            self.discoverDevices(timeout: 1.2) { devices, _ in
                let match = devices.first(where: { $0.id == deviceId })
                    ?? devices.first(where: { d in
                        guard let n = deviceName, !n.isEmpty else { return false }
                        return d.name.caseInsensitiveCompare(n) == .orderedSame
                    })
                    ?? devices.first
                done(match)
            }
        }

        resolveDevice { [weak self] device in
            guard let self else {
                completion(["ok": false, "fallbackToApp": true, "reason": "Extension unavailable"])
                return
            }
            guard let device else {
                completion(["ok": false, "fallbackToApp": true, "reason": "No Cast device found on Wi-Fi"])
                return
            }

            var finished = false
            let finish: ([String: Any]) -> Void = { payload in
                guard !finished else { return }
                finished = true
                completion(payload)
            }

            self.lock.lock()
            self.lastTitle = title
            let sameDeviceConnected = (self.connectedDevice?.id == device.id && self.isConnected)
            self.lock.unlock()

            let sendLoad = { [weak self] in
                self?.client.loadMedia(
                    contentURL: url,
                    contentType: contentType,
                    title: title,
                    subtitles: subtitles,
                    startTime: 0
                )
            }

            self.client.onConnectionStateChange = { [weak self] connected, error in
                guard let self else { return }
                self.lock.lock()
                self.isConnected = connected
                if connected { self.connectedDevice = device }
                self.lock.unlock()

                if connected {
                    sendLoad()
                } else if let error {
                    finish(["ok": false, "fallbackToApp": true, "reason": error])
                }
            }

            self.client.onMediaStatus = { [weak self] status in
                guard let self else { return }
                self.lock.lock()
                self.lastStatus = status
                self.lock.unlock()

                if status.playerState == .playing || status.playerState == .buffering {
                    finish([
                        "ok": true,
                        "status": status.playerState.rawValue,
                        "deviceId": device.id,
                        "deviceName": device.name,
                        "title": title,
                        "currentTime": status.currentTime,
                        "duration": status.duration
                    ])
                }
            }

            self.client.onLoadError = { reason in
                finish(["ok": false, "fallbackToApp": true, "reason": reason])
            }

            if sameDeviceConnected {
                sendLoad()
            } else {
                self.lock.lock()
                self.connectedDevice = device
                self.isConnected = false
                self.lock.unlock()
                self.client.connect(to: device)
            }

            // Timeout if Chromecast doesn't enter PLAYING/BUFFERING within 7 seconds
            DispatchQueue.main.asyncAfter(deadline: .now() + 7.0) {
                finish(["ok": false, "fallbackToApp": true, "reason": "Direct cast timed out — needs Local Proxy"])
            }
        }
    }

    func handleControl(command: String) -> [String: Any] {
        switch command {
        case "play":
            client.play()
            lock.lock(); lastStatus.playerState = .playing; lock.unlock()
        case "pause":
            client.pause()
            lock.lock(); lastStatus.playerState = .paused; lock.unlock()
        case "toggle":
            lock.lock()
            let playing = (lastStatus.playerState == .playing)
            lastStatus.playerState = playing ? .paused : .playing
            lock.unlock()
            if playing { client.pause() } else { client.play() }
        case "back15":
            lock.lock()
            let t = max(0, lastStatus.currentTime - 15)
            lastStatus.currentTime = t
            lock.unlock()
            client.seek(to: t)
        case "fwd15":
            lock.lock()
            let t = lastStatus.currentTime + 15
            lastStatus.currentTime = t
            lock.unlock()
            client.seek(to: t)
        case "stop":
            client.stop()
            lock.lock()
            lastStatus.playerState = .idle
            lock.unlock()
        default:
            break
        }
        var resp: [String: Any] = ["ok": true]
        if let summary = activeCastSummary() {
            resp["activeCast"] = summary
        }
        return resp
    }

    private func findCachedDevice(id: String?, name: String?) -> CastDevice? {
        lock.lock()
        defer { lock.unlock() }
        if let id, !id.isEmpty, let match = cachedDevices[id] { return match }
        if let name, !name.isEmpty,
           let match = cachedDevices.values.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            return match
        }
        return nil
    }
}

final class SafariWebExtensionHandler: NSObject, NSExtensionRequestHandling {
    func beginRequest(with context: NSExtensionContext) {
        let item = context.inputItems.first as? NSExtensionItem
        let message = item?.userInfo?[SFExtensionMessageKey] as? [String: Any]
        let action = message?["action"] as? String ?? "ping"

        let reply: ([String: Any]) -> Void = { payload in
            let response = NSExtensionItem()
            response.userInfo = [SFExtensionMessageKey: payload]
            context.completeRequest(returningItems: [response], completionHandler: nil)
        }

        switch action {
        case "discover_devices":
            ExtensionCastManager.shared.discoverDevices(timeout: 1.0) { devices, errorMsg in
                let serialized: [[String: String]] = devices.map {
                    ["id": $0.id, "name": $0.name, "model": $0.model]
                }
                var payload: [String: Any] = ["ok": true, "devices": serialized]
                if let errorMsg { payload["error"] = errorMsg }
                if let active = ExtensionCastManager.shared.activeCastSummary() {
                    payload["activeCast"] = active
                }
                reply(payload)
            }

        case "direct_cast":
            guard let url = message?["url"] as? String, !url.isEmpty else {
                reply(["ok": false, "fallbackToApp": true, "reason": "Missing stream URL"])
                return
            }
            let deviceId = message?["deviceId"] as? String
            let deviceName = message?["deviceName"] as? String
            let contentType = (message?["contentType"] as? String) ?? (url.lowercased().contains(".m3u8") ? "application/x-mpegurl" : "video/mp4")
            let title = (message?["title"] as? String) ?? "Web Video"

            var subs: [(id: Int, url: String, label: String, language: String)] = []
            if let rawSubs = message?["subtitles"] as? [[String: Any]] {
                for (i, s) in rawSubs.enumerated() {
                    if let sUrl = s["url"] as? String, !sUrl.isEmpty {
                        subs.append((
                            id: i + 1,
                            url: sUrl,
                            label: (s["label"] as? String) ?? "Subtitles",
                            language: (s["language"] as? String) ?? "en"
                        ))
                    }
                }
            }

            ExtensionCastManager.shared.directCast(
                deviceId: deviceId,
                deviceName: deviceName,
                url: url,
                contentType: contentType,
                title: title,
                subtitles: subs,
                completion: reply
            )

        case "media_control":
            let cmd = (message?["command"] as? String) ?? ""
            reply(ExtensionCastManager.shared.handleControl(command: cmd))

        default:
            var payload: [String: Any] = ["ok": true, "app": "SafariCast"]
            if let active = ExtensionCastManager.shared.activeCastSummary() {
                payload["activeCast"] = active
            }
            reply(payload)
        }
    }
}
