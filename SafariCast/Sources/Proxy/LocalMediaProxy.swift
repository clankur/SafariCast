import CryptoKit
import Foundation
import Network
import Darwin
import Security

/// Lightweight local HTTP/1.1 reverse proxy on the device's Wi-Fi LAN IP.
/// - Rewrites HLS (.m3u8) master & media playlists (even when child playlists or segments use disguised extensions like .jpg/.html or no extension)
/// - Rewrites #EXT-X-KEY, #EXT-X-MAP, and #EXT-X-MEDIA URIs
/// - Auto-retries upstream 403/401 with fallback Referer/Origin header strategies and remembers the winning strategy per session
/// - Forces proper video/mp2t or video/iso.segment MIME types on disguised/encrypted HLS segments
/// - Converts .srt -> .vtt on the fly and injects permissive CORS headers
final class LocalMediaProxy {
    enum HeaderStrategy: Int, CaseIterable {
        case full = 0                // Full Referer + Origin + Cookie + UA
        case originReferer = 1       // Origin-only Referer (strict-origin-when-cross-origin) + Origin + UA
        case originRefererOnly = 2   // Origin-only Referer + UA (matches native <video src> cross-origin)
        case noOrigin = 3            // Full Referer + Cookie + UA
        case refererOnly = 4         // Full Referer + UA
        case bareUA = 5              // UA only
    }

    struct SegmentEncryption {
        let keyURL: String
        let iv: Data
    }

    struct SessionConfig {
        let hmacKey: SymmetricKey
        let referer: String?
        let origin: String?
        let userAgent: String?
        let cookies: String?
        let cookieDomain: String?
        let inlineManifest: String?
        let inlineBaseURL: URL?
        let inlineAudioManifest: String?
        let inlineAudioBaseURL: URL?
        let audioPlaylistURL: String?
        let audioTracks: [(label: String, language: String, url: String, inlineManifest: String?)]
        let subtitles: [(label: String, language: String, url: String)]
        let useLoopback: Bool
        var winningStrategy: HeaderStrategy = .full
        var playlists: [[(url: String, kind: String)]] = []
        var segmentIndexByURL: [String: (playlistIdx: Int, segIdx: Int)] = [:]
        var segmentEncryptionByURL: [String: SegmentEncryption] = [:]
        var encryptionKeysByURL: [String: Data] = [:]
        var spsPpsByPlaylist: [Int: Data] = [:]
        var loggedSpsRepairPlaylists: Set<Int> = []
    }

    private let queue = DispatchQueue(label: "com.ankur.safaricast.proxy", attributes: .concurrent)
    private let stateLock = NSLock()
    private var listener: NWListener?
    private var sessions: [String: SessionConfig] = [:]
    private var sessionOrder: [String] = []
    private var pendingKeyFetches: [String: [(Data?) -> Void]] = [:]
    private var pendingSpsProbes: [String: [(Data?) -> Void]] = [:]
    private let maxActiveSessions = 4
    private let maxSubtitleBytes = 24 * 1024 * 1024
    private var _allowLocalNetworkStreams: Bool = false

    /// Opt-in flag allowing upstream fetches from private LAN / home servers (e.g. jellyfin.local, 192.168.x.x, Tailscale).
    var allowLocalNetworkStreams: Bool {
        get {
            stateLock.lock()
            let val = _allowLocalNetworkStreams
            stateLock.unlock()
            return val
        }
        set {
            stateLock.lock()
            _allowLocalNetworkStreams = newValue
            stateLock.unlock()
            relayRouter.setAllowLocalNetworkStreams(newValue)
        }
    }

    // Shared HTTP/2 + Keep-Alive URLSession pool (eliminates per-segment TCP/TLS handshakes!)
    private let relayRouter = PooledRelayRouter()
    private lazy var relaySession: URLSession = {
        let config = URLSessionConfiguration.default
        config.httpMaximumConnectionsPerHost = 10
        config.networkServiceType = .responsiveAV
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.timeoutIntervalForRequest = 20
        config.timeoutIntervalForResource = 60
        return URLSession(configuration: config, delegate: relayRouter, delegateQueue: nil)
    }()

    // Bounded in-memory LRU cache & 5-segment lookahead prefetcher for HLS video/audio segments
    private let cacheLock = NSLock()
    private var segmentCache: [String: CachedSegmentRelay] = [:]
    private var cacheOrder: [String] = []
    private let maxCacheBytes = 64 * 1024 * 1024
    private let maxCacheEntries = 18
    let prefetchAheadCount = 5

    deinit {
        clearSegmentCache()
        relaySession.invalidateAndCancel()
    }

    private(set) var port: UInt16 = 0
    private(set) var lanIP: String?
    private var desiredPort: UInt16 = 0
    private var isExplicitlyStopped = false

    var onLog: ((String) -> Void)?
    var onUpstreamAuthFailure: ((String, Int) -> Void)?
    var onHeuristicSkipSegments: ((String, [SkipSegment]) -> Void)?
    var onListenerEndpointChanged: (() -> Void)?

    var baseURLString: String? {
        guard let ip = lanIP, port > 0 else { return nil }
        return "http://\(ip):\(port)"
    }

    var loopbackBaseURLString: String? {
        guard port > 0 else { return nil }
        return "http://127.0.0.1:\(port)"
    }

    private func sessionBaseURLString(for sessionId: String) -> String? {
        stateLock.lock()
        let loopback = sessions[sessionId]?.useLoopback ?? false
        stateLock.unlock()
        return loopback ? loopbackBaseURLString : baseURLString
    }

    private func notifyAuthFailure(sessionId: String, statusCode: Int) {
        DispatchQueue.main.async { [weak self] in
            self?.onUpstreamAuthFailure?(sessionId, statusCode)
        }
    }

    private func log(_ msg: String) {
        DispatchQueue.main.async { [weak self] in
            self?.onLog?("[Proxy] \(msg)")
        }
    }

    func ensureListening() {
        stateLock.lock()
        let prevIP = lanIP
        let prevPort = port
        let alive = (listener != nil && port > 0)
        stateLock.unlock()

        let currentIP = Self.currentWiFiIPv4()
        if alive, let currentIP, currentIP == prevIP {
            return
        }
        if startIfNeeded(preferredPort: prevPort) {
            stateLock.lock()
            let newIP = lanIP
            let newPort = port
            stateLock.unlock()
            if prevPort > 0 && (newIP != prevIP || newPort != prevPort) {
                DispatchQueue.main.async { [weak self] in
                    self?.onListenerEndpointChanged?()
                }
            }
        }
    }

    func startIfNeeded(allowLoopbackFallback: Bool = false, preferredPort: UInt16 = 0) -> Bool {
        stateLock.lock()
        isExplicitlyStopped = false
        if listener != nil, port > 0 {
            if let ip = Self.currentWiFiIPv4() {
                lanIP = ip
                stateLock.unlock()
                return true
            } else if allowLoopbackFallback {
                lanIP = "127.0.0.1"
                stateLock.unlock()
                return true
            }
        }
        stateLock.unlock()

        stopListenerOnly()
        let resolvedIP = Self.currentWiFiIPv4() ?? (allowLoopbackFallback ? "127.0.0.1" : nil)
        guard let ip = resolvedIP else {
            log("No Wi-Fi IPv4 address available")
            return false
        }

        let candidatePorts: [NWEndpoint.Port] = {
            if preferredPort > 0, let p = NWEndpoint.Port(rawValue: preferredPort) {
                return [p, .any]
            }
            return [.any]
        }()

        for targetPort in candidatePorts {
            do {
                let tcpOptions = NWProtocolTCP.Options()
                tcpOptions.noDelay = true
                let params = NWParameters(tls: nil, tcp: tcpOptions)
                params.allowLocalEndpointReuse = true
                params.serviceClass = .interactiveVideo
                let listener = try NWListener(using: params, on: targetPort)
                let sem = DispatchSemaphore(value: 0)
                var startedPort: UInt16 = 0
                var signaled = false

                listener.stateUpdateHandler = { [weak self] state in
                    switch state {
                    case .ready:
                        startedPort = listener.port?.rawValue ?? 0
                        if !signaled { signaled = true; sem.signal() }
                    case .failed(let err):
                        self?.log("Listener failed: \(err.localizedDescription)")
                        self?.handleUnexpectedListenerDrop(listener)
                        if !signaled { signaled = true; sem.signal() }
                    case .waiting(let err):
                        self?.log("Listener waiting: \(err.localizedDescription)")
                    case .cancelled:
                        self?.handleUnexpectedListenerDrop(listener)
                        if !signaled { signaled = true; sem.signal() }
                    default:
                        break
                    }
                }

                listener.newConnectionHandler = { [weak self] conn in
                    self?.handleConnection(conn)
                }

                listener.start(queue: queue)
                _ = sem.wait(timeout: .now() + 2.0)

                if startedPort > 0 {
                    stateLock.lock()
                    self.listener = listener
                    self.port = startedPort
                    self.desiredPort = startedPort
                    self.lanIP = ip
                    stateLock.unlock()
                    log("Listening on \(ip):\(startedPort) (HTTP/2 pool + prefetch)")
                    return true
                }
                listener.cancel()
            } catch {
                log("Listener error: \(error.localizedDescription)")
            }
        }
        return false
    }

    private func handleUnexpectedListenerDrop(_ dropped: NWListener) {
        stateLock.lock()
        guard listener === dropped else {
            stateLock.unlock()
            return
        }
        listener = nil
        port = 0
        let shouldRestart = !isExplicitlyStopped
        let retryPort = desiredPort
        let prevIP = lanIP
        stateLock.unlock()

        guard shouldRestart else { return }
        queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let stillNeeded = !self.isExplicitlyStopped && self.listener == nil
            self.stateLock.unlock()
            guard stillNeeded else { return }
            if self.startIfNeeded(preferredPort: retryPort) {
                self.stateLock.lock()
                let newIP = self.lanIP
                let newPort = self.port
                self.stateLock.unlock()
                if retryPort > 0 && (newIP != prevIP || newPort != retryPort) {
                    DispatchQueue.main.async { [weak self] in
                        self?.onListenerEndpointChanged?()
                    }
                }
            }
        }
    }

    private func stopListenerOnly() {
        stateLock.lock()
        let old = listener
        listener = nil
        port = 0
        stateLock.unlock()
        old?.stateUpdateHandler = nil
        old?.cancel()
    }

    func stop() {
        stateLock.lock()
        isExplicitlyStopped = true
        let old = listener
        listener = nil
        port = 0
        desiredPort = 0
        stateLock.unlock()
        old?.stateUpdateHandler = nil
        old?.cancel()
        clearSegmentCache()
    }

    func registerSession(
        referer: String?,
        userAgent: String?,
        cookies: String?,
        inlineManifest: String? = nil,
        inlineBaseURL: String? = nil,
        inlineAudioManifest: String? = nil,
        inlineAudioBaseURL: String? = nil,
        audioPlaylistURL: String? = nil,
        audioTracks: [(label: String, language: String, url: String, inlineManifest: String?)] = [],
        subtitles: [(label: String, language: String, url: String)] = [],
        useLoopback: Bool = false
    ) -> String {
        let sid = Self.randomSessionToken()
        let hmacKey = SymmetricKey(size: .bits256)
        var origin: String?
        var cookieDomain: String?
        if let ref = referer, let u = URL(string: ref), let scheme = u.scheme, let host = u.host {
            cookieDomain = host.lowercased()
            if let port = u.port {
                origin = "\(scheme)://\(host):\(port)"
            } else {
                origin = "\(scheme)://\(host)"
            }
        }
        let baseURL = inlineBaseURL.flatMap { URL(string: $0) }
        let audioBase = inlineAudioBaseURL.flatMap { URL(string: $0) } ?? baseURL

        stateLock.lock()
        sessions[sid] = SessionConfig(
            hmacKey: hmacKey,
            referer: referer,
            origin: origin,
            userAgent: userAgent,
            cookies: cookies,
            cookieDomain: cookieDomain,
            inlineManifest: inlineManifest,
            inlineBaseURL: baseURL,
            inlineAudioManifest: inlineAudioManifest,
            inlineAudioBaseURL: audioBase,
            audioPlaylistURL: audioPlaylistURL,
            audioTracks: audioTracks,
            subtitles: subtitles,
            useLoopback: useLoopback
        )
        sessionOrder.removeAll { $0 == sid }
        sessionOrder.append(sid)
        while sessionOrder.count > maxActiveSessions {
            let expired = sessionOrder.removeFirst()
            sessions.removeValue(forKey: expired)
        }
        stateLock.unlock()
        clearSegmentCache()
        return sid
    }

    func inlinePlaylistURL(sessionId: String) -> String? {
        guard let base = sessionBaseURLString(for: sessionId) else { return nil }
        return "\(base)/inline.m3u8?s=\(sessionId)"
    }

    func inlineAudioPlaylistURL(sessionId: String) -> String? {
        guard let base = sessionBaseURLString(for: sessionId) else { return nil }
        return "\(base)/inline_audio.m3u8?s=\(sessionId)&i=0"
    }

    /// Builds a loopback (`127.0.0.1`) playback URL for in-app `AVPlayer` / SharePlay (works on Wi-Fi and 5G).
    func localPlaybackURL(for payload: CastPayload) -> (url: URL, sessionId: String)? {
        guard startIfNeeded(allowLoopbackFallback: true), let base = loopbackBaseURLString else { return nil }
        let cleanBaseURL = payload.url.components(separatedBy: "#").first ?? payload.url
        let proxyAudioTracks: [(label: String, language: String, url: String, inlineManifest: String?)] = (payload.audioTracks ?? []).map {
            (label: $0.label, language: $0.language ?? "und", url: $0.url, inlineManifest: $0.inlineManifest)
        }
        let proxySubs: [(label: String, language: String, url: String)] = SubtitleTrack.rankedForEnglishDefault(payload.subtitles ?? []).map {
            (label: $0.label, language: $0.language ?? "und", url: $0.url)
        }
        let sid = registerSession(
            referer: payload.referer,
            userAgent: payload.userAgent,
            cookies: payload.cookies,
            inlineManifest: payload.inlineManifest,
            inlineBaseURL: cleanBaseURL,
            inlineAudioManifest: payload.inlineAudioManifest,
            inlineAudioBaseURL: payload.audioBaseURL,
            audioPlaylistURL: payload.audioPlaylistURL,
            audioTracks: proxyAudioTracks,
            subtitles: proxySubs,
            useLoopback: true
        )

        if let inline = payload.inlineManifest, !inline.isEmpty,
           let inlineStr = inlinePlaylistURL(sessionId: sid),
           let u = URL(string: inlineStr) {
            return (u, sid)
        }

        if payload.isHLS {
            if !proxySubs.isEmpty {
                let encoded = Self.base64URLEncode(Data(payload.url.utf8))
                if let sig = signature(forSession: sid, parts: ["local_master", sid, payload.url]),
                   let u = URL(string: "\(base)/local_master.m3u8?s=\(sid)&u=\(encoded)&sig=\(sig)") {
                    return (u, sid)
                }
            }
            if let proxied = proxiedURL(for: payload.url, sessionId: sid, kind: "m3u8"),
               let u = URL(string: proxied) {
                return (u, sid)
            }
        }

        if let proxied = proxiedURL(for: payload.url, sessionId: sid, kind: "media"),
           let u = URL(string: proxied) {
            return (u, sid)
        }
        return nil
    }

    /// `kind`: "m3u8" | "seg_ts" | "seg_fmp4" | "key" | "map" | "vtt" | "media"
    func proxiedURL(for upstreamURL: String, sessionId: String, kind: String = "media") -> String? {
        guard let base = sessionBaseURLString(for: sessionId),
              let sig = signature(forSession: sessionId, parts: [sessionId, kind, upstreamURL]) else { return nil }
        let encoded = Self.base64URLEncode(Data(upstreamURL.utf8))
        let path: String
        switch kind {
        case "m3u8", "m3u8_raw": path = "/playlist.m3u8"
        case "seg_ts", "seg_ts_br": path = "/segment.ts"
        case "seg_fmp4": path = "/segment.m4s"
        case "key": path = "/key.bin"
        case "map": path = "/init.mp4"
        case "vtt": path = "/subtitles.vtt"
        default:
            let lower = upstreamURL.lowercased()
            if lower.contains(".m3u8") { path = "/playlist.m3u8" }
            else if lower.contains(".vtt") || lower.contains(".srt") { path = "/subtitles.vtt" }
            else if lower.contains(".mp4") { path = "/video.mp4" }
            else { path = "/media" }
        }
        return "\(base)\(path)?s=\(sessionId)&k=\(kind)&u=\(encoded)&sig=\(sig)"
    }

    // Backwards-compatible helper
    func proxiedURL(for upstreamURL: String, sessionId: String, forceExtension: String?) -> String? {
        if let ext = forceExtension {
            if ext == "m3u8" { return proxiedURL(for: upstreamURL, sessionId: sessionId, kind: "m3u8") }
            if ext == "vtt" { return proxiedURL(for: upstreamURL, sessionId: sessionId, kind: "vtt") }
        }
        return proxiedURL(for: upstreamURL, sessionId: sessionId, kind: "media")
    }

    // MARK: - Connection Handling

    private func handleConnection(_ conn: NWConnection) {
        conn.start(queue: queue)
        readHTTPRequest(conn: conn, buffer: Data())
    }

    private func readHTTPRequest(conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            var acc = buffer
            if let data { acc.append(data) }

            let headerDelimiter = Data("\r\n\r\n".utf8)
            if let range = acc.range(of: headerDelimiter) {
                let headerData = acc.subdata(in: 0..<range.lowerBound)
                self.dispatchHTTPRequest(headerData: headerData, conn: conn)
                return
            }

            if isComplete || error != nil || acc.count > 65536 {
                conn.cancel()
                return
            }
            self.readHTTPRequest(conn: conn, buffer: acc)
        }
    }

    private func buildSynthesizedAudioMediaLines(for session: SessionConfig, sid: String, proxyBase: String) -> [String] {
        var mediaLines: [String] = []
        if !session.audioTracks.isEmpty {
            var usedNames = Set<String>()
            for (idx, trk) in session.audioTracks.enumerated() {
                let norm = Self.normalizeAudioTrackMeta(label: trk.label, language: trk.language, index: idx)
                var finalName = norm.name
                if usedNames.contains(finalName.lowercased()) {
                    finalName = "\(norm.name) (\(idx + 1))"
                }
                usedNames.insert(finalName.lowercased())
                let safeName = finalName.replacingOccurrences(of: "\"", with: "")
                let safeLang = norm.language.replacingOccurrences(of: "\"", with: "")
                let uri: String
                if let im = trk.inlineManifest, !im.isEmpty {
                    uri = "\(proxyBase)/inline_audio.m3u8?s=\(sid)&i=\(idx)"
                } else if let p = proxiedURL(for: trk.url, sessionId: sid, kind: "m3u8_raw") {
                    uri = p
                } else {
                    continue
                }
                let defFlag = mediaLines.isEmpty ? "YES" : "NO"
                // Set AUTOSELECT only on the default track so Chromecast/Google TV (en-US locale)
                // doesn't override a Japanese DEFAULT=YES track with English Dub automatically!
                mediaLines.append("#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"sc-audio\",NAME=\"\(safeName)\",LANGUAGE=\"\(safeLang)\",DEFAULT=\(defFlag),AUTOSELECT=\(defFlag),URI=\"\(uri)\"")
            }
        }
        let hasSeparateAudio = (session.inlineAudioManifest?.isEmpty == false) || (session.audioPlaylistURL?.isEmpty == false) || !session.audioTracks.isEmpty
        if mediaLines.isEmpty && hasSeparateAudio {
            let audioURI: String
            if session.inlineAudioManifest?.isEmpty == false {
                audioURI = "\(proxyBase)/inline_audio.m3u8?s=\(sid)"
            } else if let extAudio = session.audioPlaylistURL,
                      let proxiedAudio = proxiedURL(for: extAudio, sessionId: sid, kind: "m3u8_raw") {
                audioURI = proxiedAudio
            } else {
                audioURI = ""
            }
            if !audioURI.isEmpty {
                mediaLines.append("#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"sc-audio\",NAME=\"Audio\",LANGUAGE=\"und\",DEFAULT=YES,AUTOSELECT=YES,URI=\"\(audioURI)\"")
            }
        }
        return mediaLines
    }

    private func isAudioTrackURL(_ url: URL, in session: SessionConfig) -> Bool {
        let canon = Self.canonicalMediaURL(url.absoluteString)
        if let aud = session.audioPlaylistURL, Self.canonicalMediaURL(aud) == canon { return true }
        if let audBase = session.inlineAudioBaseURL?.absoluteString, Self.canonicalMediaURL(audBase) == canon { return true }
        return session.audioTracks.contains { Self.canonicalMediaURL($0.url) == canon }
    }

    private func dispatchHTTPRequest(headerData: Data, conn: NWConnection) {
        guard let headerText = String(data: headerData, encoding: .utf8) else {
            sendSimple(conn: conn, status: "400 Bad Request", body: "Invalid request")
            return
        }
        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            sendSimple(conn: conn, status: "400 Bad Request", body: "Missing request line")
            return
        }
        let parts = requestLine.split(separator: " ")
        guard parts.count >= 2 else {
            sendSimple(conn: conn, status: "400 Bad Request", body: "Malformed request line")
            return
        }
        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])

        if method == "OPTIONS" {
            let resp = [
                "HTTP/1.1 204 No Content",
                "Access-Control-Allow-Origin: *",
                "Access-Control-Allow-Methods: GET, HEAD, OPTIONS",
                "Access-Control-Allow-Headers: *",
                "Access-Control-Expose-Headers: *",
                "Connection: close",
                "", ""
            ].joined(separator: "\r\n")
            sendAndClose(conn: conn, data: Data(resp.utf8))
            return
        }

        var reqHeaders: [String: String] = [:]
        for line in lines.dropFirst() {
            if let idx = line.firstIndex(of: ":") {
                let k = line[..<idx].trimmingCharacters(in: .whitespaces).lowercased()
                let v = line[line.index(after: idx)...].trimmingCharacters(in: .whitespaces)
                reqHeaders[k] = v
            }
        }

        guard let comps = URLComponents(string: "http://localhost" + rawTarget),
              let qItems = comps.queryItems,
              let sid = qItems.first(where: { $0.name == "s" })?.value else {
            sendSimple(conn: conn, status: "400 Bad Request", body: "Missing session parameter")
            return
        }

        stateLock.lock()
        let activeSession = sessions[sid]
        stateLock.unlock()

        guard let session = activeSession else {
            sendSimple(conn: conn, status: "403 Forbidden", body: "Invalid or expired proxy session")
            return
        }

        // Loopback sessions (on-device AVPlayer / SharePlay) must never accept connections from LAN peers
        if session.useLoopback && !Self.isLoopbackEndpoint(conn.endpoint) {
            log("Blocked non-loopback peer accessing local playback session")
            sendSimple(conn: conn, status: "403 Forbidden", body: "Loopback only")
            return
        }

        // Serve client-side decrypted inline M3U8 playlists and AVPlayer subtitle/master wrappers
        let lowerPath = comps.path.lowercased()
        if lowerPath == "/sub_playlist.m3u8" {
            guard let idx = qItems.first(where: { $0.name == "i" })?.value.flatMap(Int.init),
                  idx >= 0, idx < session.subtitles.count,
                  let vttURL = proxiedURL(for: session.subtitles[idx].url, sessionId: sid, kind: "vtt") else {
                sendSimple(conn: conn, status: "404 Not Found", body: "Subtitle playlist not found")
                return
            }
            let body = [
                "#EXTM3U",
                "#EXT-X-VERSION:3",
                "#EXT-X-TARGETDURATION:14400",
                "#EXT-X-MEDIA-SEQUENCE:0",
                "#EXT-X-PLAYLIST-TYPE:VOD",
                "#EXTINF:14400.0,",
                vttURL,
                "#EXT-X-ENDLIST"
            ].joined(separator: "\n")
            let bodyData = Data(body.utf8)
            let headers = [
                "HTTP/1.1 200 OK",
                "Content-Type: application/vnd.apple.mpegurl; charset=utf-8",
                "Content-Length: \(bodyData.count)",
                "Access-Control-Allow-Origin: *",
                "Cache-Control: no-cache",
                "Connection: close",
                "", ""
            ].joined(separator: "\r\n")
            var resp = Data(headers.utf8)
            if method != "HEAD" { resp.append(bodyData) }
            sendAndClose(conn: conn, data: resp)
            return
        }

        if lowerPath == "/local_master.m3u8" {
            let sig = qItems.first(where: { $0.name == "sig" })?.value
            guard let proxyBase = sessionBaseURLString(for: sid),
                  let uEncoded = qItems.first(where: { $0.name == "u" })?.value,
                  let uData = Self.base64URLDecode(uEncoded),
                  let uString = String(data: uData, encoding: .utf8),
                  Self.verifySignature(sig, key: session.hmacKey, parts: ["local_master", sid, uString]),
                  let videoURI = proxiedURL(for: uString, sessionId: sid, kind: "m3u8") else {
                sendSimple(conn: conn, status: "403 Forbidden", body: "Invalid local master signature")
                return
            }
            var lines = ["#EXTM3U", "#EXT-X-VERSION:6"]
            let subLines = Self.subtitleMediaLines(for: session, sid: sid, proxyBase: proxyBase)
            lines.append(contentsOf: subLines)
            let subAttr = subLines.isEmpty ? "" : ",SUBTITLES=\"sc-subs\""
            lines.append("#EXT-X-STREAM-INF:BANDWIDTH=4500000\(subAttr)")
            lines.append(videoURI)
            let body = lines.joined(separator: "\n")
            let bodyData = Data(body.utf8)
            let headers = [
                "HTTP/1.1 200 OK",
                "Content-Type: application/vnd.apple.mpegurl; charset=utf-8",
                "Content-Length: \(bodyData.count)",
                "Access-Control-Allow-Origin: *",
                "Cache-Control: no-cache",
                "Connection: close",
                "", ""
            ].joined(separator: "\r\n")
            var resp = Data(headers.utf8)
            if method != "HEAD" { resp.append(bodyData) }
            sendAndClose(conn: conn, data: resp)
            return
        }

        if lowerPath == "/inline.m3u8" || lowerPath == "/inline_video.m3u8" || lowerPath == "/inline_audio.m3u8" {
            if method == "HEAD" {
                let resp = [
                    "HTTP/1.1 200 OK",
                    "Content-Type: application/vnd.apple.mpegurl; charset=utf-8",
                    "Access-Control-Allow-Origin: *",
                    "Connection: close",
                    "", ""
                ].joined(separator: "\r\n")
                sendAndClose(conn: conn, data: Data(resp.utf8))
                return
            }

            let rewritten: String
            let label: String
            if lowerPath == "/inline_audio.m3u8" {
                let idxParam = qItems.first(where: { $0.name == "i" })?.value.flatMap(Int.init)
                let aud: String?
                let base: URL
                if let idx = idxParam, idx >= 0, idx < session.audioTracks.count,
                   let trackManifest = session.audioTracks[idx].inlineManifest, !trackManifest.isEmpty {
                    aud = trackManifest
                    base = URL(string: session.audioTracks[idx].url) ?? session.inlineAudioBaseURL ?? session.inlineBaseURL ?? URL(string: "https://localhost/")!
                } else {
                    aud = session.inlineAudioManifest
                    base = session.inlineAudioBaseURL ?? session.inlineBaseURL ?? URL(string: "https://localhost/")!
                }
                guard let aud, !aud.isEmpty else {
                    sendSimple(conn: conn, status: "404 Not Found", body: "Inline audio playlist not found")
                    return
                }
                rewritten = rewriteM3U8(aud, baseURL: base, sessionId: sid)
                let segCount = aud.components(separatedBy: "#EXTINF:").count - 1
                label = "inline audio m3u8 (\(rewritten.count)B, segs=\(segCount))"
            } else if lowerPath == "/inline_video.m3u8" {
                guard let vid = session.inlineManifest, !vid.isEmpty else {
                    sendSimple(conn: conn, status: "404 Not Found", body: "Inline video playlist not found")
                    return
                }
                let base = session.inlineBaseURL ?? URL(string: "https://localhost/")!
                rewritten = rewriteM3U8(vid, baseURL: base, sessionId: sid)
                let segCount = vid.components(separatedBy: "#EXTINF:").count - 1
                label = "inline video m3u8 (\(rewritten.count)B, segs=\(segCount))"
            } else {
                guard let manifest = session.inlineManifest, !manifest.isEmpty else {
                    sendSimple(conn: conn, status: "404 Not Found", body: "Inline playlist not found")
                    return
                }
                let hasSeparateAudio = (session.inlineAudioManifest?.isEmpty == false) || (session.audioPlaylistURL?.isEmpty == false) || !session.audioTracks.isEmpty
                let hasLocalSubs = session.useLoopback && !session.subtitles.isEmpty
                if (hasSeparateAudio || hasLocalSubs), !manifest.contains("#EXT-X-STREAM-INF"), let proxyBase = sessionBaseURLString(for: sid) {
                    let mediaLines = buildSynthesizedAudioMediaLines(for: session, sid: sid, proxyBase: proxyBase)
                    let subLines = hasLocalSubs ? Self.subtitleMediaLines(for: session, sid: sid, proxyBase: proxyBase) : []
                    let videoURI = "\(proxyBase)/inline_video.m3u8?s=\(sid)"
                    if !mediaLines.isEmpty || !subLines.isEmpty {
                        var lines = [
                            "#EXTM3U",
                            "#EXT-X-VERSION:6"
                        ]
                        if manifest.contains("#EXT-X-INDEPENDENT-SEGMENTS") {
                            lines.append("#EXT-X-INDEPENDENT-SEGMENTS")
                        }
                        lines.append(contentsOf: mediaLines)
                        lines.append(contentsOf: subLines)
                        let audioAttr = mediaLines.isEmpty ? "" : ",AUDIO=\"sc-audio\""
                        let subAttr = subLines.isEmpty ? "" : ",SUBTITLES=\"sc-subs\""
                        lines.append("#EXT-X-STREAM-INF:BANDWIDTH=4500000\(audioAttr)\(subAttr)")
                        lines.append(videoURI)
                        rewritten = lines.joined(separator: "\n")
                        label = "synthesized master m3u8 (\(rewritten.count)B, \(mediaLines.count) audio, \(subLines.count) sub)"
                    } else {
                        let base = session.inlineBaseURL ?? URL(string: "https://localhost/")!
                        rewritten = rewriteM3U8(manifest, baseURL: base, sessionId: sid)
                        label = "inline decrypted m3u8 (\(rewritten.count)B)"
                    }
                } else {
                    let base = session.inlineBaseURL ?? URL(string: "https://localhost/")!
                    rewritten = rewriteM3U8(manifest, baseURL: base, sessionId: sid)
                    let isMaster = manifest.contains("#EXT-X-STREAM-INF")
                    let segCount = manifest.components(separatedBy: "#EXTINF:").count - 1
                    label = "inline decrypted \(isMaster ? "master" : "media") m3u8 (\(rewritten.count)B, segs=\(segCount))"
                }
            }

            log("Served \(label)")
            let bodyData = Data(rewritten.utf8)
            let headers = [
                "HTTP/1.1 200 OK",
                "Content-Type: application/vnd.apple.mpegurl; charset=utf-8",
                "Content-Length: \(bodyData.count)",
                "Access-Control-Allow-Origin: *",
                "Access-Control-Allow-Headers: *",
                "Access-Control-Expose-Headers: *",
                "Cache-Control: no-cache",
                "Connection: close",
                "", ""
            ].joined(separator: "\r\n")
            var payload = Data(headers.utf8)
            payload.append(bodyData)
            sendAndClose(conn: conn, data: payload)
            return
        }

        guard let uEncoded = qItems.first(where: { $0.name == "u" })?.value,
              let uData = Self.base64URLDecode(uEncoded),
              let uString = String(data: uData, encoding: .utf8),
              let upstreamURL = URL(string: uString) else {
            sendSimple(conn: conn, status: "400 Bad Request", body: "Missing proxy URL parameter")
            return
        }

        let kind = qItems.first(where: { $0.name == "k" })?.value ?? "media"
        let sig = qItems.first(where: { $0.name == "sig" })?.value
        guard Self.verifySignature(sig, key: session.hmacKey, parts: [sid, kind, uString]) else {
            log("Blocked unsigned/tampered proxy URL request")
            sendSimple(conn: conn, status: "403 Forbidden", body: "Invalid proxy signature")
            return
        }

        guard Self.isAllowedUpstreamURL(upstreamURL, allowPrivateLAN: allowLocalNetworkStreams) else {
            log("Blocked disallowed upstream URL: \(upstreamURL.scheme ?? "nil")://\(upstreamURL.host ?? "nil")")
            sendSimple(conn: conn, status: "403 Forbidden", body: "Disallowed upstream target")
            return
        }
        let pathLower = comps.path.lowercased()
        let urlLower = uString.lowercased()
        let isExplicitBinary = (kind == "seg_ts" || kind == "seg_ts_br" || kind == "seg_fmp4" || kind == "key" || kind == "map")
        let isPlaylist = !isExplicitBinary && ((kind == "m3u8") || (kind == "m3u8_raw") || pathLower.hasSuffix(".m3u8") || urlLower.contains(".m3u8"))
        let isSubtitle = !isExplicitBinary && !isPlaylist && ((kind == "vtt") || pathLower.hasSuffix(".vtt") || urlLower.contains(".srt") || urlLower.contains(".vtt") || urlLower.contains(".ass") || urlLower.contains(".ssa"))

        let rangeHeader = reqHeaders["range"]

        if isPlaylist {
            if method == "HEAD" {
                let resp = [
                    "HTTP/1.1 200 OK",
                    "Content-Type: application/vnd.apple.mpegurl; charset=utf-8",
                    "Access-Control-Allow-Origin: *",
                    "Access-Control-Allow-Headers: *",
                    "Access-Control-Expose-Headers: *",
                    "Connection: close",
                    "", ""
                ].joined(separator: "\r\n")
                sendAndClose(conn: conn, data: Data(resp.utf8))
            } else {
                proxyPlaylistWithFallback(url: upstreamURL, sessionId: sid, attemptIdx: 0, conn: conn, allowSynthesizedMaster: kind != "m3u8_raw")
            }
        } else if isSubtitle {
            if method == "HEAD" {
                let resp = [
                    "HTTP/1.1 200 OK",
                    "Content-Type: text/vtt; charset=utf-8",
                    "Access-Control-Allow-Origin: *",
                    "Access-Control-Allow-Headers: *",
                    "Connection: close",
                    "", ""
                ].joined(separator: "\r\n")
                sendAndClose(conn: conn, data: Data(resp.utf8))
            } else {
                proxySubtitleWithFallback(url: upstreamURL, sessionId: sid, attemptIdx: 0, conn: conn)
            }
        } else if method == "GET" && isExplicitBinary && (kind == "seg_ts" || (rangeHeader == nil && kind != "seg_ts_br")) {
            serveCachedOrStreamSegment(
                url: upstreamURL,
                sessionId: sid,
                kind: kind,
                rangeHeader: rangeHeader,
                conn: conn
            )
        } else {
            streamBinaryWithFallback(
                url: upstreamURL,
                method: method == "HEAD" ? "HEAD" : "GET",
                sessionId: sid,
                kind: kind,
                range: rangeHeader,
                attemptIdx: 0,
                conn: conn
            )
        }
    }

    private func setWinningStrategy(_ strategy: HeaderStrategy, for sid: String) {
        stateLock.lock()
        sessions[sid]?.winningStrategy = strategy
        stateLock.unlock()
    }

    private func headerTuple(for strategy: HeaderStrategy, session: SessionConfig?, allowCookies: Bool) -> (referer: String?, origin: String?, cookie: String?) {
        let fullRef = (session?.referer?.isEmpty == false) ? session?.referer : nil
        let orig = (session?.origin?.isEmpty == false) ? session?.origin : nil
        let origRef = orig.map { "\($0)/" }
        let ck = (allowCookies && session?.cookies?.isEmpty == false) ? session?.cookies : nil

        switch strategy {
        case .full:
            return (fullRef, orig, ck)
        case .originReferer:
            return (origRef, orig, nil)
        case .originRefererOnly:
            return (origRef, nil, nil)
        case .noOrigin:
            return (fullRef, nil, ck)
        case .refererOnly:
            return (fullRef, nil, nil)
        case .bareUA:
            return (nil, nil, nil)
        }
    }

    private func strategyOrder(for sessionId: String, targetURL: URL) -> [HeaderStrategy] {
        stateLock.lock()
        let session = sessions[sessionId]
        stateLock.unlock()

        let baseStrategy = session?.winningStrategy ?? .full
        let allowCookies = Self.shouldSendCookies(
            to: targetURL,
            cookieDomain: session?.cookieDomain,
            allowPrivateLAN: allowLocalNetworkStreams
        )

        var candidates: [HeaderStrategy] = [baseStrategy]
        for s in HeaderStrategy.allCases where s != baseStrategy { candidates.append(s) }

        // Deduplicate strategies that produce identical effective (Referer, Origin, Cookie) headers
        var seen = Set<String>()
        var order: [HeaderStrategy] = []
        for s in candidates {
            let t = headerTuple(for: s, session: session, allowCookies: allowCookies)
            let sig = "\(t.referer ?? "")|\(t.origin ?? "")|\(t.cookie ?? "")"
            if seen.insert(sig).inserted {
                order.append(s)
            }
        }
        return order.isEmpty ? [.bareUA] : order
    }

    func strategyOrderForTesting(sessionId: String, url: URL) -> [HeaderStrategy] {
        strategyOrder(for: sessionId, targetURL: url)
    }

    func makeRequestForTesting(url: URL, sessionId: String, strategy: HeaderStrategy) -> URLRequest {
        makeRequest(url: url, method: "GET", sessionId: sessionId, strategy: strategy, range: nil)
    }

    private func makeRequest(url: URL, method: String, sessionId: String, strategy: HeaderStrategy, range: String?, timeout: TimeInterval = 12) -> URLRequest {
        stateLock.lock()
        let session = sessions[sessionId]
        stateLock.unlock()

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = timeout
        if let range {
            request.setValue(range, forHTTPHeaderField: "Range")
        }
        let ua = (session?.userAgent?.isEmpty == false)
            ? session!.userAgent!
            : "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
        request.setValue(ua, forHTTPHeaderField: "User-Agent")

        let allowCookies = Self.shouldSendCookies(
            to: url,
            cookieDomain: session?.cookieDomain,
            allowPrivateLAN: allowLocalNetworkStreams
        )

        let headers = headerTuple(for: strategy, session: session, allowCookies: allowCookies)
        if let ref = headers.referer { request.setValue(ref, forHTTPHeaderField: "Referer") }
        if let orig = headers.origin { request.setValue(orig, forHTTPHeaderField: "Origin") }
        if let ck = headers.cookie { request.setValue(ck, forHTTPHeaderField: "Cookie") }
        return request
    }

    /// Tries header strategies in order starting from the session's winning strategy so strict CDNs don't 403.
    private func proxyPlaylistWithFallback(url: URL, sessionId: String, attemptIdx: Int, conn: NWConnection, strategies: [HeaderStrategy]? = nil, allowSynthesizedMaster: Bool = true) {
        let order = strategies ?? strategyOrder(for: sessionId, targetURL: url)

        guard attemptIdx < order.count else {
            sendSimple(conn: conn, status: "502 Bad Gateway", body: "All upstream playlist header strategies failed")
            return
        }

        let strategy = order[attemptIdx]
        let req = makeRequest(url: url, method: "GET", sessionId: sessionId, strategy: strategy, range: nil)

        let task = relaySession.dataTask(with: req) { [weak self] data, response, error in
            guard let self else { return }
            if let http = response as? HTTPURLResponse {
                if (http.statusCode == 403 || http.statusCode == 401 || http.statusCode == 400) && attemptIdx + 1 < order.count {
                    self.log("m3u8 HTTP \(http.statusCode) with \(strategy) -> retrying \(order[attemptIdx + 1])")
                    self.proxyPlaylistWithFallback(url: url, sessionId: sessionId, attemptIdx: attemptIdx + 1, conn: conn, strategies: order, allowSynthesizedMaster: allowSynthesizedMaster)
                    return
                }
                guard http.statusCode >= 200 && http.statusCode < 300,
                      let data,
                      let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
                    self.log("m3u8 upstream failed: HTTP \(http.statusCode) (\(url.host ?? ""))")
                    if http.statusCode == 401 || http.statusCode == 403 {
                        self.notifyAuthFailure(sessionId: sessionId, statusCode: http.statusCode)
                    }
                    self.sendSimple(conn: conn, status: "502 Bad Gateway", body: "Upstream returned HTTP \(http.statusCode)")
                    return
                }

                if !text.contains("#EXTM3U") {
                    let preview = text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80)
                    if attemptIdx + 1 < order.count {
                        self.log("m3u8 non-EXTM3U (\(preview)) -> retrying \(order[attemptIdx + 1])")
                        self.proxyPlaylistWithFallback(url: url, sessionId: sessionId, attemptIdx: attemptIdx + 1, conn: conn, strategies: order, allowSynthesizedMaster: allowSynthesizedMaster)
                        return
                    }
                    self.log("m3u8 invalid body (\(data.count)B): \(preview)")
                    self.sendSimple(conn: conn, status: "502 Bad Gateway", body: "Upstream did not return a valid M3U8 playlist")
                    return
                }

                self.setWinningStrategy(strategy, for: sessionId)
                let baseURL = http.url ?? url
                let isMaster = text.contains("#EXT-X-STREAM-INF")
                let segCount = text.components(separatedBy: "#EXTINF:").count - 1
                let hasKey = text.contains("#EXT-X-KEY:")

                // If a non-inline child video playlist is requested on a session with separate audio tracks
                // (e.g. after switching quality on a non-tokenized HLS master), wrap it in a synthesized master
                // so all separate #EXT-X-MEDIA:TYPE=AUDIO tracks stay intact!
                if !isMaster && allowSynthesizedMaster {
                    self.stateLock.lock()
                    let sess = self.sessions[sessionId]
                    self.stateLock.unlock()
                    if let sess,
                       !self.isAudioTrackURL(baseURL, in: sess),
                       let proxyBase = self.sessionBaseURLString(for: sessionId) {
                        let mediaLines = self.buildSynthesizedAudioMediaLines(for: sess, sid: sessionId, proxyBase: proxyBase)
                        if !mediaLines.isEmpty,
                           let rawVideoURI = self.proxiedURL(for: baseURL.absoluteString, sessionId: sessionId, kind: "m3u8_raw") {
                            var synthLines = ["#EXTM3U", "#EXT-X-VERSION:6"]
                            if text.contains("#EXT-X-INDEPENDENT-SEGMENTS") {
                                synthLines.append("#EXT-X-INDEPENDENT-SEGMENTS")
                            }
                            synthLines.append(contentsOf: mediaLines)
                            synthLines.append("#EXT-X-STREAM-INF:BANDWIDTH=4500000,AUDIO=\"sc-audio\"")
                            synthLines.append(rawVideoURI)
                            let synthBody = Data(synthLines.joined(separator: "\n").utf8)
                            self.log("Served synthesized master for media m3u8 (\(mediaLines.count) audio track(s))")
                            let headers = [
                                "HTTP/1.1 200 OK",
                                "Content-Type: application/vnd.apple.mpegurl; charset=utf-8",
                                "Content-Length: \(synthBody.count)",
                                "Access-Control-Allow-Origin: *",
                                "Access-Control-Allow-Headers: *",
                                "Access-Control-Expose-Headers: *",
                                "Cache-Control: no-cache",
                                "Connection: close",
                                "", ""
                            ].joined(separator: "\r\n")
                            var payload = Data(headers.utf8)
                            payload.append(synthBody)
                            self.sendAndClose(conn: conn, data: payload)
                            return
                        }
                    }
                }

                let rewritten = self.rewriteM3U8(text, baseURL: baseURL, sessionId: sessionId)
                self.log("Served \(isMaster ? "master" : "media") m3u8 (\(http.statusCode), \(strategy), \(rewritten.count)B, segs=\(segCount), key=\(hasKey))")

                let bodyData = Data(rewritten.utf8)
                let headers = [
                    "HTTP/1.1 200 OK",
                    "Content-Type: application/vnd.apple.mpegurl; charset=utf-8",
                    "Content-Length: \(bodyData.count)",
                    "Access-Control-Allow-Origin: *",
                    "Access-Control-Allow-Headers: *",
                    "Access-Control-Expose-Headers: *",
                    "Cache-Control: no-cache",
                    "Connection: close",
                    "", ""
                ].joined(separator: "\r\n")

                var payload = Data(headers.utf8)
                payload.append(bodyData)
                self.sendAndClose(conn: conn, data: payload)
            } else {
                self.log("m3u8 network error: \(error?.localizedDescription ?? "unknown")")
                self.sendSimple(conn: conn, status: "502 Bad Gateway", body: "Upstream fetch error")
            }
        }
        task.resume()
    }

    func rewriteM3U8(_ content: String, baseURL: URL, sessionId: String) -> String {
        let lines = content.components(separatedBy: .newlines)
        let uriRegex = try? NSRegularExpression(pattern: #"URI="([^"]+)""#, options: [])
        let isMasterPlaylist = content.contains("#EXT-X-STREAM-INF:")
        let usesFMP4 = content.contains("#EXT-X-MAP:")
        let usesByteRange = content.contains("#EXT-X-BYTERANGE:")
        let isVODMedia = content.contains("#EXTINF:") && content.contains("#EXT-X-ENDLIST") && !content.contains("#EXT-X-PLAYLIST-TYPE:")
        var insertedPlaylistType = false

        stateLock.lock()
        let sessSnapshot = sessions[sessionId]
        stateLock.unlock()
        let proxyBase = sessionBaseURLString(for: sessionId)

        // For master playlists, pre-compute the single winning audio track per GROUP-ID so Chromecast/Google TV
        // never auto-switches languages due to multiple AUTOSELECT=YES tracks!
        var winningAudioLineByGroup: [String: Int] = [:]
        var audioIndexByGroup: [String: Int] = [:]
        var usedAudioNamesByGroup: [String: Set<String>] = [:]
        if isMasterPlaylist {
            let preferredAudioURL = sessSnapshot?.audioTracks.first?.url.components(separatedBy: "#").first
            var firstLineByGroup: [String: Int] = [:]
            var defaultLineByGroup: [String: Int] = [:]
            for (idx, rawLine) in lines.enumerated() {
                let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.hasPrefix("#EXT-X-MEDIA:"), trimmed.uppercased().contains("TYPE=AUDIO") else { continue }
                let group = Self.extractHLSAttribute("GROUP-ID", from: trimmed) ?? "default"
                if firstLineByGroup[group] == nil { firstLineByGroup[group] = idx }
                if trimmed.uppercased().contains("DEFAULT=YES"), defaultLineByGroup[group] == nil {
                    defaultLineByGroup[group] = idx
                }
                if let pref = preferredAudioURL,
                   let rawURI = Self.extractHLSAttribute("URI", from: trimmed),
                   let resolved = URL(string: rawURI, relativeTo: baseURL)?.absoluteURL.absoluteString,
                   Self.canonicalMediaURL(resolved) == Self.canonicalMediaURL(pref) {
                    winningAudioLineByGroup[group] = idx
                }
            }
            for (group, firstIdx) in firstLineByGroup {
                if winningAudioLineByGroup[group] == nil {
                    winningAudioLineByGroup[group] = defaultLineByGroup[group] ?? firstIdx
                }
            }
        }

        var expectVariantPlaylist = false
        var expectMediaSegment = false
        var mediaSequence: UInt64 = 0
        var segmentOrdinal: UInt64 = 0
        var activeAESKey: (keyURL: String, explicitIV: Data?)?
        var strippedAnyAESKey = false
        var emittedPassthroughKey = false
        var discoveredSegments: [(url: String, kind: String)] = []
        var discoveredAuxTags: [(url: String, kind: String)] = []
        var discoveredAESKeyURLs: [String] = []
        var discoveredSegmentEncryption: [String: SegmentEncryption] = [:]

        let out: [String] = lines.enumerated().compactMap { lineIdx, rawLine in
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return rawLine }

            if trimmed == "#EXTM3U" && isVODMedia && !insertedPlaylistType {
                insertedPlaylistType = true
                return "#EXTM3U\n#EXT-X-PLAYLIST-TYPE:VOD"
            }

            if trimmed.hasPrefix("#") {
                if trimmed.hasPrefix("#EXT-X-MEDIA-SEQUENCE:") {
                    let seqStr = trimmed.dropFirst("#EXT-X-MEDIA-SEQUENCE:".count).trimmingCharacters(in: .whitespaces)
                    if let parsedSeq = UInt64(seqStr) {
                        mediaSequence = parsedSeq
                    }
                    return rawLine
                }
                if trimmed.hasPrefix("#EXT-X-STREAM-INF:") {
                    expectVariantPlaylist = true
                    expectMediaSegment = false
                    return rawLine
                }
                if trimmed.hasPrefix("#EXTINF:") {
                    expectMediaSegment = true
                    expectVariantPlaylist = false
                    return rawLine
                }

                // Transparently decrypt standard AES-128 MPEG-TS playlists in LocalMediaProxy so we can
                // also inspect/repair mid-GOP H.264 segments missing SPS/PPS before delivering to Chromecast.
                // Leave SAMPLE-AES, FairPlay (non-identity KEYFORMAT), fMP4, and #EXT-X-BYTERANGE playlists untouched.
                if !isMasterPlaylist && !usesFMP4 && !usesByteRange && trimmed.hasPrefix("#EXT-X-KEY:") {
                    let methodUpper = (Self.extractHLSAttribute("METHOD", from: trimmed) ?? "").uppercased()
                    let keyFormat = (Self.extractHLSAttribute("KEYFORMAT", from: trimmed) ?? "identity").lowercased()
                    if methodUpper == "AES-128" && (keyFormat.isEmpty || keyFormat == "identity"),
                       let rawURI = Self.extractHLSAttribute("URI", from: trimmed),
                       let resolvedKeyURL = URL(string: rawURI, relativeTo: baseURL)?.absoluteURL,
                       Self.isAllowedUpstreamURL(resolvedKeyURL, allowPrivateLAN: allowLocalNetworkStreams) {
                        let rawIV = Self.extractHLSAttribute("IV", from: trimmed)
                        let parsedIV: Data?
                        if let rawIV {
                            guard let iv = AES128HLSDecryptor.parseIV(hexString: rawIV) else {
                                // Unparseable IV — fall back to passthrough key rewriting below
                                activeAESKey = nil
                                emittedPassthroughKey = true
                                return rewriteTagURI(rawLine, trimmed: trimmed)
                            }
                            parsedIV = iv
                        } else {
                            parsedIV = nil
                        }
                        let keyStr = resolvedKeyURL.absoluteString
                        activeAESKey = (keyURL: keyStr, explicitIV: parsedIV)
                        strippedAnyAESKey = true
                        if !discoveredAESKeyURLs.contains(keyStr) {
                            discoveredAESKeyURLs.append(keyStr)
                        }
                        // If an earlier unstripped key (e.g. SAMPLE-AES) was emitted in this playlist, explicitly reset
                        // the receiver to METHOD=NONE so it doesn't apply the earlier key to proxy-decrypted segments!
                        if emittedPassthroughKey {
                            emittedPassthroughKey = false
                            return "#EXT-X-KEY:METHOD=NONE"
                        }
                        return nil
                    } else if methodUpper == "NONE" {
                        activeAESKey = nil
                        if emittedPassthroughKey {
                            emittedPassthroughKey = false
                            return rawLine
                        }
                        if strippedAnyAESKey {
                            return nil
                        }
                        return rawLine
                    } else {
                        activeAESKey = nil
                        emittedPassthroughKey = true
                    }
                }

                // Normalize #EXT-X-MEDIA:TYPE=AUDIO attributes & substitute inline-cached audio manifests
                if isMasterPlaylist && trimmed.hasPrefix("#EXT-X-MEDIA:") && trimmed.uppercased().contains("TYPE=AUDIO") {
                    let group = Self.extractHLSAttribute("GROUP-ID", from: trimmed) ?? "default"
                    let isWinner = (winningAudioLineByGroup[group] == lineIdx)
                    let idxInGroup = audioIndexByGroup[group, default: 0]
                    audioIndexByGroup[group] = idxInGroup + 1
                    let rawName = Self.extractHLSAttribute("NAME", from: trimmed) ?? ""
                    let rawLang = Self.extractHLSAttribute("LANGUAGE", from: trimmed) ?? ""
                    let norm = Self.normalizeAudioTrackMeta(label: rawName, language: rawLang, index: idxInGroup)
                    var used = usedAudioNamesByGroup[group, default: []]
                    var finalName = norm.name
                    if used.contains(finalName.lowercased()) {
                        finalName = "\(norm.name) (\(idxInGroup + 1))"
                    }
                    used.insert(finalName.lowercased())
                    usedAudioNamesByGroup[group] = used

                    var mutable = rawLine
                    let defFlag = isWinner ? "YES" : "NO"
                    mutable = Self.upsertHLSAttribute("NAME", value: finalName.replacingOccurrences(of: "\"", with: ""), quoted: true, in: mutable)
                    mutable = Self.upsertHLSAttribute("LANGUAGE", value: norm.language.replacingOccurrences(of: "\"", with: ""), quoted: true, in: mutable)
                    mutable = Self.upsertHLSAttribute("DEFAULT", value: defFlag, quoted: false, in: mutable)
                    mutable = Self.upsertHLSAttribute("AUTOSELECT", value: defFlag, quoted: false, in: mutable)

                    if let rawURI = Self.extractHLSAttribute("URI", from: mutable),
                       let resolved = URL(string: rawURI, relativeTo: baseURL)?.absoluteURL.absoluteString {
                        var replacementURI: String?
                        if let proxyBase, let tracks = sessSnapshot?.audioTracks,
                           let matchIdx = tracks.firstIndex(where: {
                               let clean = $0.url.components(separatedBy: "#").first ?? $0.url
                               return ($0.inlineManifest?.isEmpty == false) && Self.canonicalMediaURL(clean) == Self.canonicalMediaURL(resolved)
                           }) {
                            replacementURI = "\(proxyBase)/inline_audio.m3u8?s=\(sessionId)&i=\(matchIdx)"
                        } else {
                            replacementURI = self.proxiedURL(for: resolved, sessionId: sessionId, kind: "m3u8_raw")
                        }
                        if let replacementURI {
                            mutable = Self.upsertHLSAttribute("URI", value: replacementURI, quoted: true, in: mutable)
                        }
                    }
                    return mutable
                }

                // Prevent embedded non-English (e.g. Chinese) HLS subtitle tracks from auto-enabling on Chromecast!
                if isMasterPlaylist && trimmed.hasPrefix("#EXT-X-MEDIA:") && trimmed.uppercased().contains("TYPE=SUBTITLES") {
                    var mutable = rawLine
                    mutable = Self.upsertHLSAttribute("DEFAULT", value: "NO", quoted: false, in: mutable)
                    mutable = Self.upsertHLSAttribute("AUTOSELECT", value: "NO", quoted: false, in: mutable)
                    if let rawURI = Self.extractHLSAttribute("URI", from: mutable),
                       let resolved = URL(string: rawURI, relativeTo: baseURL)?.absoluteURL.absoluteString {
                        let lower = resolved.lowercased()
                        let subKind = (lower.contains(".vtt") || lower.contains(".srt") || lower.contains(".ass") || lower.contains(".ssa")) ? "vtt" : "m3u8_raw"
                        if let proxied = self.proxiedURL(for: resolved, sessionId: sessionId, kind: subKind) {
                            mutable = Self.upsertHLSAttribute("URI", value: proxied, quoted: true, in: mutable)
                        }
                    }
                    return mutable
                }

                return rewriteTagURI(rawLine, trimmed: trimmed)
            } else {
                // Non-comment URI line: child variant playlist or media segment!
                let lineLower = trimmed.lowercased()
                let lineKind: String
                let tsSegmentKind = usesByteRange ? "seg_ts_br" : "seg_ts"
                if expectVariantPlaylist {
                    lineKind = "m3u8_raw"
                    expectVariantPlaylist = false
                } else if expectMediaSegment {
                    let pathOnly = lineLower.components(separatedBy: "?").first ?? lineLower
                    if pathOnly.hasSuffix(".webvtt") {
                        lineKind = "vtt"
                    } else {
                        lineKind = usesFMP4 ? "seg_fmp4" : tsSegmentKind
                    }
                    expectMediaSegment = false
                } else if lineLower.contains(".m3u8") {
                    lineKind = "m3u8_raw"
                } else {
                    lineKind = usesFMP4 ? "seg_fmp4" : tsSegmentKind
                }

                if let resolvedURL = URL(string: trimmed, relativeTo: baseURL)?.absoluteURL,
                   let proxied = self.proxiedURL(for: resolvedURL.absoluteString, sessionId: sessionId, kind: lineKind) {
                    let resolved = resolvedURL.absoluteString
                    if lineKind == "seg_ts" || lineKind == "seg_fmp4" {
                        if Self.isAllowedUpstreamURL(resolvedURL, allowPrivateLAN: allowLocalNetworkStreams) {
                            discoveredSegments.append((url: resolved, kind: lineKind))
                            if lineKind == "seg_ts", let keyInfo = activeAESKey {
                                let iv = keyInfo.explicitIV ?? AES128HLSDecryptor.sequenceIV(mediaSequence: mediaSequence &+ segmentOrdinal)
                                discoveredSegmentEncryption[resolved] = SegmentEncryption(keyURL: keyInfo.keyURL, iv: iv)
                            }
                        }
                        segmentOrdinal &+= 1
                    }
                    return proxied
                }
                return rawLine
            }
        }

        func rewriteTagURI(_ rawLine: String, trimmed: String) -> String {
            let tagKind: String
            if trimmed.hasPrefix("#EXT-X-KEY:") {
                tagKind = "key"
            } else if trimmed.hasPrefix("#EXT-X-MAP:") {
                tagKind = "map"
            } else if trimmed.hasPrefix("#EXT-X-MEDIA:") || trimmed.hasPrefix("#EXT-X-I-FRAME-STREAM-INF:") {
                tagKind = "m3u8_raw"
            } else {
                tagKind = "media"
            }

            guard let regex = uriRegex else { return rawLine }
            let nsLine = rawLine as NSString
            let matches = regex.matches(in: rawLine, range: NSRange(location: 0, length: nsLine.length))
            guard !matches.isEmpty else { return rawLine }

            var mutable = rawLine
            for match in matches.reversed() {
                let uriRange = match.range(at: 1)
                let rawURI = nsLine.substring(with: uriRange)
                if let resolvedURL = URL(string: rawURI, relativeTo: baseURL)?.absoluteURL,
                   let proxied = self.proxiedURL(for: resolvedURL.absoluteString, sessionId: sessionId, kind: tagKind) {
                    if (tagKind == "key" || tagKind == "map"),
                       Self.isAllowedUpstreamURL(resolvedURL, allowPrivateLAN: allowLocalNetworkStreams) {
                        discoveredAuxTags.append((url: resolvedURL.absoluteString, kind: tagKind))
                    }
                    if let swiftRange = Range(uriRange, in: mutable) {
                        mutable.replaceSubrange(swiftRange, with: proxied)
                    }
                }
            }
            return mutable
        }

        if !discoveredSegments.isEmpty {
            stateLock.lock()
            if var sess = sessions[sessionId] {
                let existingIdx = discoveredSegments.first.flatMap { sess.segmentIndexByURL[$0.url]?.playlistIdx }
                let pIdx: Int
                if let existingIdx, existingIdx < sess.playlists.count {
                    pIdx = existingIdx
                    sess.playlists[pIdx] = discoveredSegments
                } else {
                    pIdx = sess.playlists.count
                    sess.playlists.append(discoveredSegments)
                }
                for (sIdx, item) in discoveredSegments.enumerated() {
                    sess.segmentIndexByURL[item.url] = (playlistIdx: pIdx, segIdx: sIdx)
                }
                for (segURL, enc) in discoveredSegmentEncryption {
                    sess.segmentEncryptionByURL[segURL] = enc
                }
                sessions[sessionId] = sess
            }
            stateLock.unlock()

            // Warm encryption keys & first 2 segments immediately!
            for aesKeyStr in discoveredAESKeyURLs.prefix(2) {
                if let keyURL = URL(string: aesKeyStr) {
                    fetchEncryptionKey(url: keyURL, sessionId: sessionId) { _ in }
                }
            }
            for aux in discoveredAuxTags.prefix(2) {
                if let auxURL = URL(string: aux.url) {
                    startPrefetchIfNeeded(url: auxURL, sessionId: sessionId, kind: aux.kind)
                }
            }
            for item in discoveredSegments.prefix(2) {
                if let segURL = URL(string: item.url) {
                    startPrefetchIfNeeded(url: segURL, sessionId: sessionId, kind: item.kind)
                }
            }
        }

        return out.joined(separator: "\n")
    }

    private func proxySubtitleWithFallback(url: URL, sessionId: String, attemptIdx: Int, conn: NWConnection, strategies: [HeaderStrategy]? = nil) {
        let order = strategies ?? strategyOrder(for: sessionId, targetURL: url)

        guard attemptIdx < order.count else {
            sendSimple(conn: conn, status: "502 Bad Gateway", body: "Subtitle fetch failed")
            return
        }

        let strategy = order[attemptIdx]
        let req = makeRequest(url: url, method: "GET", sessionId: sessionId, strategy: strategy, range: nil)
        let task = relaySession.dataTask(with: req) { [weak self] data, response, error in
            guard let self else { return }
            if let http = response as? HTTPURLResponse {
                if (http.statusCode == 403 || http.statusCode == 401 || http.statusCode == 400) && attemptIdx + 1 < order.count {
                    self.proxySubtitleWithFallback(url: url, sessionId: sessionId, attemptIdx: attemptIdx + 1, conn: conn, strategies: order)
                    return
                }
                guard http.statusCode >= 200 && http.statusCode < 300,
                      let data,
                      data.count <= self.maxSubtitleBytes,
                      let text = Self.decodeSubtitleData(data) else {
                    self.log("Subtitle failed: HTTP \(http.statusCode)")
                    self.sendSimple(conn: conn, status: "502 Bad Gateway", body: "Subtitle HTTP \(http.statusCode)")
                    return
                }

                let cleanedText = text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
                let trimmed = cleanedText.trimmingCharacters(in: .whitespacesAndNewlines)
                let headLower = trimmed.prefix(256).lowercased()
                if headLower.contains("<!doctype html") || headLower.hasPrefix("<html") || headLower.contains("<script") {
                    self.log("Subtitle rejected: upstream returned HTML instead of captions")
                    self.sendSimple(conn: conn, status: "502 Bad Gateway", body: "Invalid subtitle payload")
                    return
                }

                let rawVTT: String
                let isASS = trimmed.contains("[Script Info]") ||
                    trimmed.contains("[V4+ Styles]") ||
                    trimmed.range(of: #"(?m)^\s*Dialogue\s*:"#, options: .regularExpression) != nil
                if trimmed.hasPrefix("WEBVTT") {
                    rawVTT = cleanedText
                } else if isASS {
                    let heuristics = Self.extractASSSkipHeuristics(cleanedText)
                    if !heuristics.isEmpty {
                        DispatchQueue.main.async { [weak self] in
                            self?.onHeuristicSkipSegments?(sessionId, heuristics)
                        }
                    }
                    rawVTT = Self.convertASSToVTT(cleanedText)
                } else {
                    rawVTT = Self.convertSRTToVTT(cleanedText)
                }
                let vtt = Self.sanitizeVTT(rawVTT)

                self.log("Served VTT subtitles (\(vtt.count)B)")
                let bodyData = Data(vtt.utf8)
                let headers = [
                    "HTTP/1.1 200 OK",
                    "Content-Type: text/vtt; charset=utf-8",
                    "Content-Length: \(bodyData.count)",
                    "Access-Control-Allow-Origin: *",
                    "Access-Control-Allow-Headers: *",
                    "Connection: close",
                    "", ""
                ].joined(separator: "\r\n")
                var payload = Data(headers.utf8)
                payload.append(bodyData)
                self.sendAndClose(conn: conn, data: payload)
            } else {
                self.log("Subtitle network error: \(error?.localizedDescription ?? "unknown")")
                self.sendSimple(conn: conn, status: "502 Bad Gateway", body: "Subtitle fetch error")
            }
        }
        task.resume()
    }

    // MARK: - Pooled Segment Cache & Lookahead Prefetching

    private func cacheKey(sessionId: String, url: URL) -> String {
        "\(sessionId)|\(url.absoluteString)"
    }

    private func clearSegmentCache() {
        cacheLock.lock()
        let entries = Array(segmentCache.values)
        segmentCache.removeAll()
        cacheOrder.removeAll()
        cacheLock.unlock()
        for entry in entries {
            entry.cancelPrefetchIfUnattached()
        }
    }

    private func evictCacheIfNeededLocked() {
        var totalBytes = segmentCache.values.reduce(0) { $0 + $1.approximateByteCount }
        // Pass 1: Evict completed unattached entries first (oldest LRU) so in-flight high-bitrate prefetches aren't cancelled needlessly
        var scanIdx = 0
        while (segmentCache.count > maxCacheEntries || totalBytes > maxCacheBytes), scanIdx < cacheOrder.count {
            let candidateKey = cacheOrder[scanIdx]
            guard let entry = segmentCache[candidateKey] else {
                cacheOrder.remove(at: scanIdx)
                continue
            }
            if entry.hasActiveWaiters || !entry.isFinished {
                scanIdx += 1
                continue
            }
            cacheOrder.remove(at: scanIdx)
            if let removed = segmentCache.removeValue(forKey: candidateKey) {
                totalBytes -= removed.approximateByteCount
                removed.cancelPrefetchIfUnattached()
            }
        }
        // Pass 2: Only cancel unattached in-flight prefetches if RAM still exceeds maxCacheBytes after all completed entries are evicted
        scanIdx = 0
        while (segmentCache.count > maxCacheEntries || totalBytes > maxCacheBytes), scanIdx < cacheOrder.count {
            let candidateKey = cacheOrder[scanIdx]
            if let entry = segmentCache[candidateKey], entry.hasActiveWaiters {
                // Never evict a segment relay that Chromecast is actively waiting on!
                scanIdx += 1
                continue
            }
            cacheOrder.remove(at: scanIdx)
            if let removed = segmentCache.removeValue(forKey: candidateKey) {
                totalBytes -= removed.approximateByteCount
                removed.cancelPrefetchIfUnattached()
            }
        }
    }

    private func triggerLookaheadPrefetch(for url: URL, sessionId: String) {
        var upcoming: [(url: URL, kind: String)] = []
        stateLock.lock()
        if let sess = sessions[sessionId],
           let pos = sess.segmentIndexByURL[url.absoluteString],
           pos.playlistIdx < sess.playlists.count {
            let list = sess.playlists[pos.playlistIdx]
            let start = pos.segIdx + 1
            let end = min(list.count, start + prefetchAheadCount)
            if start < end {
                for idx in start..<end {
                    if let u = URL(string: list[idx].url) {
                        upcoming.append((url: u, kind: list[idx].kind))
                    }
                }
            }
        }
        stateLock.unlock()

        for item in upcoming {
            startPrefetchIfNeeded(url: item.url, sessionId: sessionId, kind: item.kind)
        }
    }

    private func startPrefetchIfNeeded(url: URL, sessionId: String, kind: String) {
        guard Self.isAllowedUpstreamURL(url, allowPrivateLAN: allowLocalNetworkStreams) else { return }
        let key = cacheKey(sessionId: sessionId, url: url)
        cacheLock.lock()
        if let existing = segmentCache[key], !existing.hasFailed {
            cacheLock.unlock()
            return
        }
        let relay = makeSegmentRelay(url: url, sessionId: sessionId, kind: kind, key: key)
        segmentCache[key] = relay
        cacheOrder.removeAll { $0 == key }
        cacheOrder.append(key)
        evictCacheIfNeededLocked()
        cacheLock.unlock()

        relay.start(attemptIdx: 0, netRetryCount: 0)
    }

    private func serveCachedOrStreamSegment(
        url: URL,
        sessionId: String,
        kind: String,
        rangeHeader: String? = nil,
        conn: NWConnection
    ) {
        let key = cacheKey(sessionId: sessionId, url: url)
        var relayToStart: CachedSegmentRelay?

        // Attach the TV connection UNDER cacheLock BEFORE triggering lookahead or eviction so the requested segment
        // is pinned with hasActiveWaiters == true and can never be evicted/cancelled mid-attach!
        cacheLock.lock()
        if let existing = segmentCache[key], existing.attach(connection: conn, rangeHeader: rangeHeader) {
            cacheOrder.removeAll { $0 == key }
            cacheOrder.append(key)
        } else {
            let created = makeSegmentRelay(url: url, sessionId: sessionId, kind: kind, key: key)
            _ = created.attach(connection: conn, rangeHeader: rangeHeader)
            segmentCache[key] = created
            cacheOrder.removeAll { $0 == key }
            cacheOrder.append(key)
            evictCacheIfNeededLocked()
            relayToStart = created
        }
        cacheLock.unlock()

        relayToStart?.start(attemptIdx: 0, netRetryCount: 0)
        // Kick off 5-segment lookahead prefetch in the background for smooth playback
        triggerLookaheadPrefetch(for: url, sessionId: sessionId)
    }

    private func makeSegmentRelay(url: URL, sessionId: String, kind: String, key: String) -> CachedSegmentRelay {
        let transformer: ((Data, @escaping (Data?) -> Void) -> Void)? = (kind == "seg_ts")
            ? { [weak self] rawBody, completion in
                guard let self else { completion(rawBody); return }
                self.transformTSSegment(rawBody: rawBody, url: url, sessionId: sessionId, completion: completion)
            }
            : nil

        let snapshottedOrder = strategyOrder(for: sessionId, targetURL: url)

        return CachedSegmentRelay(
            url: url,
            kind: kind,
            queue: queue,
            router: relayRouter,
            session: relaySession,
            requestBuilder: { [weak self] attemptIdx -> (URLRequest, HeaderStrategy, Bool)? in
                guard let self, attemptIdx < snapshottedOrder.count else { return nil }
                let strategy = snapshottedOrder[attemptIdx]
                let req = self.makeRequest(url: url, method: "GET", sessionId: sessionId, strategy: strategy, range: nil, timeout: 25)
                return (req, strategy, attemptIdx + 1 < snapshottedOrder.count)
            },
            onSuccessStrategy: { [weak self] strategy in
                self?.setWinningStrategy(strategy, for: sessionId)
            },
            onAuthFailure: { [weak self] statusCode in
                self?.notifyAuthFailure(sessionId: sessionId, statusCode: statusCode)
            },
            segmentTransformer: transformer,
            onCacheFailed: { [weak self] failedRelay in
                guard let self else { return }
                self.cacheLock.lock()
                if self.segmentCache[key] === failedRelay {
                    self.segmentCache.removeValue(forKey: key)
                    self.cacheOrder.removeAll { $0 == key }
                }
                self.cacheLock.unlock()
            },
            onCacheCompleted: { [weak self] in
                guard let self else { return }
                self.cacheLock.lock()
                self.evictCacheIfNeededLocked()
                self.cacheLock.unlock()
            },
            log: { [weak self] msg in
                self?.log(msg)
            }
        )
    }

    // MARK: - AES-128 Key Cache & H.264 MPEG-TS SPS/PPS Repair

    private func fetchEncryptionKey(url: URL, sessionId: String, completion: @escaping (Data?) -> Void) {
        let keyURLStr = url.absoluteString
        let pendingKey = "\(sessionId)|\(keyURLStr)"

        stateLock.lock()
        if let cached = sessions[sessionId]?.encryptionKeysByURL[keyURLStr] {
            stateLock.unlock()
            completion(cached)
            return
        }
        if var waiters = pendingKeyFetches[pendingKey] {
            waiters.append(completion)
            pendingKeyFetches[pendingKey] = waiters
            stateLock.unlock()
            return
        }
        pendingKeyFetches[pendingKey] = [completion]
        stateLock.unlock()

        fetchEncryptionKeyWithFallback(url: url, sessionId: sessionId, pendingKey: pendingKey, attemptIdx: 0, netRetry: 0)
    }

    private func completeKeyFetch(_ keyData: Data?, url: URL, sessionId: String, pendingKey: String) {
        stateLock.lock()
        if let keyData {
            sessions[sessionId]?.encryptionKeysByURL[url.absoluteString] = keyData
        }
        let callbacks = pendingKeyFetches.removeValue(forKey: pendingKey) ?? []
        stateLock.unlock()
        for cb in callbacks {
            cb(keyData)
        }
    }

    private func fetchEncryptionKeyWithFallback(
        url: URL,
        sessionId: String,
        pendingKey: String,
        attemptIdx: Int,
        netRetry: Int,
        strategies: [HeaderStrategy]? = nil
    ) {
        guard Self.isAllowedUpstreamURL(url, allowPrivateLAN: allowLocalNetworkStreams) else {
            completeKeyFetch(nil, url: url, sessionId: sessionId, pendingKey: pendingKey)
            return
        }

        let order = strategies ?? strategyOrder(for: sessionId, targetURL: url)

        guard attemptIdx < order.count else {
            log("AES-128 key fetch failed for \(url.lastPathComponent)")
            completeKeyFetch(nil, url: url, sessionId: sessionId, pendingKey: pendingKey)
            return
        }

        let strategy = order[attemptIdx]
        let req = makeRequest(url: url, method: "GET", sessionId: sessionId, strategy: strategy, range: nil, timeout: 10)
        let task = relaySession.dataTask(with: req) { [weak self] data, response, error in
            guard let self else { return }
            if let http = response as? HTTPURLResponse {
                if (http.statusCode == 403 || http.statusCode == 401 || http.statusCode == 400) && attemptIdx + 1 < order.count {
                    self.fetchEncryptionKeyWithFallback(url: url, sessionId: sessionId, pendingKey: pendingKey, attemptIdx: attemptIdx + 1, netRetry: 0, strategies: order)
                    return
                }
                if (http.statusCode == 429 || (http.statusCode >= 500 && http.statusCode <= 504)) && netRetry < 2 {
                    self.queue.asyncAfter(deadline: .now() + 0.25) {
                        self.fetchEncryptionKeyWithFallback(url: url, sessionId: sessionId, pendingKey: pendingKey, attemptIdx: attemptIdx, netRetry: netRetry + 1, strategies: order)
                    }
                    return
                }
                if http.statusCode >= 200 && http.statusCode < 300, let data, data.count == 16 {
                    self.setWinningStrategy(strategy, for: sessionId)
                    self.completeKeyFetch(data, url: url, sessionId: sessionId, pendingKey: pendingKey)
                    return
                }
                self.log("AES-128 key invalid response: HTTP \(http.statusCode), \(data?.count ?? 0)B")
                self.completeKeyFetch(nil, url: url, sessionId: sessionId, pendingKey: pendingKey)
            } else {
                if netRetry < 2 {
                    self.queue.asyncAfter(deadline: .now() + 0.25) {
                        self.fetchEncryptionKeyWithFallback(url: url, sessionId: sessionId, pendingKey: pendingKey, attemptIdx: attemptIdx, netRetry: netRetry + 1, strategies: order)
                    }
                    return
                }
                self.log("AES-128 key network error: \(error?.localizedDescription ?? "unknown")")
                self.completeKeyFetch(nil, url: url, sessionId: sessionId, pendingKey: pendingKey)
            }
        }
        task.resume()
    }

    private func transformTSSegment(
        rawBody: Data,
        url: URL,
        sessionId: String,
        completion: @escaping (Data?) -> Void
    ) {
        let urlStr = url.absoluteString
        stateLock.lock()
        let encryption = sessions[sessionId]?.segmentEncryptionByURL[urlStr]
        let playlistIdx = sessions[sessionId]?.segmentIndexByURL[urlStr]?.playlistIdx
        stateLock.unlock()

        let finalizePlaintextTS: (Data) -> Void = { [weak self] plainData in
            guard let self else { completion(plainData); return }
            self.queue.async {
                let (cleanBody, _) = ProxyHeaderHelper.stripDisguisedTSPrefix(chunk: plainData, kind: "seg_ts", log: self.log)
                guard let videoPID = MpegTSSpsInjector.findH264VideoPID(in: cleanBody) else {
                    completion(cleanBody)
                    return
                }

                let inspection = MpegTSSpsInjector.inspectH264Parameters(in: cleanBody, videoPID: videoPID)
                var cachedSpsPps: Data?
                if let pIdx = playlistIdx {
                    self.stateLock.lock()
                    if let found = inspection.spsPpsAnnexB {
                        self.sessions[sessionId]?.spsPpsByPlaylist[pIdx] = found
                    }
                    cachedSpsPps = self.sessions[sessionId]?.spsPpsByPlaylist[pIdx]
                    self.stateLock.unlock()
                } else {
                    cachedSpsPps = inspection.spsPpsAnnexB
                }

                if inspection.firstAUHasSPSPPS {
                    completion(cleanBody)
                    return
                }

                let applyRepair: (Data?) -> Void = { spsPps in
                    guard let spsPps, !spsPps.isEmpty else {
                        completion(cleanBody)
                        return
                    }
                    let repaired = MpegTSSpsInjector.injectSPSPPS(spsPps, into: cleanBody, videoPID: videoPID)
                    if repaired.count != cleanBody.count, let pIdx = playlistIdx {
                        self.stateLock.lock()
                        let shouldLog = self.sessions[sessionId]?.loggedSpsRepairPlaylists.insert(pIdx).inserted ?? false
                        self.stateLock.unlock()
                        if shouldLog {
                            self.log("Repaired mid-GOP H.264 TS segment (injected \(spsPps.count)B SPS+PPS)")
                        }
                    }
                    completion(repaired)
                }

                if let available = inspection.spsPpsAnnexB ?? cachedSpsPps {
                    applyRepair(available)
                } else if let pIdx = playlistIdx {
                    // Cold-start seek directly to a mid-GOP segment before seg-0 finished warming SPS/PPS
                    self.resolvePlaylistSPSPPS(sessionId: sessionId, playlistIdx: pIdx, excludingURL: urlStr) { probed in
                        applyRepair(probed)
                    }
                } else {
                    completion(cleanBody)
                }
            }
        }

        if let encryption, let keyURL = URL(string: encryption.keyURL) {
            fetchEncryptionKey(url: keyURL, sessionId: sessionId) { [weak self] keyData in
                guard let self else { completion(nil); return }
                guard let keyData else {
                    completion(nil)
                    return
                }
                guard let decrypted = AES128HLSDecryptor.decrypt(ciphertext: rawBody, key: keyData, iv: encryption.iv) else {
                    self.log("AES-128 decrypt failed for \(url.lastPathComponent) (\(rawBody.count)B)")
                    completion(nil)
                    return
                }
                finalizePlaintextTS(decrypted)
            }
        } else {
            finalizePlaintextTS(rawBody)
        }
    }

    private func completeSpsProbe(_ spsPps: Data?, sessionId: String, playlistIdx: Int, probeKey: String) {
        stateLock.lock()
        if let spsPps {
            sessions[sessionId]?.spsPpsByPlaylist[playlistIdx] = spsPps
        }
        let callbacks = pendingSpsProbes.removeValue(forKey: probeKey) ?? []
        stateLock.unlock()
        for cb in callbacks {
            cb(spsPps)
        }
    }

    private func resolvePlaylistSPSPPS(
        sessionId: String,
        playlistIdx: Int,
        excludingURL: String,
        completion: @escaping (Data?) -> Void
    ) {
        let probeKey = "\(sessionId)|\(playlistIdx)"
        var candidates: [(url: URL, encryption: SegmentEncryption?)] = []

        stateLock.lock()
        if let cached = sessions[sessionId]?.spsPpsByPlaylist[playlistIdx] {
            stateLock.unlock()
            completion(cached)
            return
        }
        if var waiters = pendingSpsProbes[probeKey] {
            waiters.append(completion)
            pendingSpsProbes[probeKey] = waiters
            stateLock.unlock()
            return
        }
        if let sess = sessions[sessionId], playlistIdx < sess.playlists.count {
            let allowLAN = _allowLocalNetworkStreams
            for item in sess.playlists[playlistIdx] where item.kind == "seg_ts" && item.url != excludingURL {
                if let u = URL(string: item.url), Self.isAllowedUpstreamURL(u, allowPrivateLAN: allowLAN) {
                    candidates.append((url: u, encryption: sess.segmentEncryptionByURL[item.url]))
                    if candidates.count >= 3 { break }
                }
            }
            if !candidates.isEmpty {
                pendingSpsProbes[probeKey] = [completion]
            }
        }
        stateLock.unlock()

        guard !candidates.isEmpty else {
            completion(nil)
            return
        }

        probeSpsCandidate(
            candidates: candidates,
            candidateIdx: 0,
            attemptIdx: 0,
            netRetry: 0,
            sessionId: sessionId,
            playlistIdx: playlistIdx,
            probeKey: probeKey
        )
    }

    private func probeSpsCandidate(
        candidates: [(url: URL, encryption: SegmentEncryption?)],
        candidateIdx: Int,
        attemptIdx: Int,
        netRetry: Int,
        sessionId: String,
        playlistIdx: Int,
        probeKey: String,
        strategies: [HeaderStrategy]? = nil
    ) {
        guard candidateIdx < candidates.count else {
            completeSpsProbe(nil, sessionId: sessionId, playlistIdx: playlistIdx, probeKey: probeKey)
            return
        }
        let candidate = candidates[candidateIdx]
        guard Self.isAllowedUpstreamURL(candidate.url, allowPrivateLAN: allowLocalNetworkStreams) else {
            probeSpsCandidate(
                candidates: candidates,
                candidateIdx: candidateIdx + 1,
                attemptIdx: 0,
                netRetry: 0,
                sessionId: sessionId,
                playlistIdx: playlistIdx,
                probeKey: probeKey
            )
            return
        }

        let order = strategies ?? strategyOrder(for: sessionId, targetURL: candidate.url)

        guard attemptIdx < order.count else {
            probeSpsCandidate(
                candidates: candidates,
                candidateIdx: candidateIdx + 1,
                attemptIdx: 0,
                netRetry: 0,
                sessionId: sessionId,
                playlistIdx: playlistIdx,
                probeKey: probeKey
            )
            return
        }

        let strategy = order[attemptIdx]
        let req = makeRequest(url: candidate.url, method: "GET", sessionId: sessionId, strategy: strategy, range: nil, timeout: 10)
        let task = relaySession.dataTask(with: req) { [weak self] data, response, _ in
            guard let self else { return }
            let advanceCandidate = {
                self.probeSpsCandidate(
                    candidates: candidates,
                    candidateIdx: candidateIdx + 1,
                    attemptIdx: 0,
                    netRetry: 0,
                    sessionId: sessionId,
                    playlistIdx: playlistIdx,
                    probeKey: probeKey
                )
            }

            if let http = response as? HTTPURLResponse {
                if (http.statusCode == 403 || http.statusCode == 401 || http.statusCode == 400) && attemptIdx + 1 < order.count {
                    self.probeSpsCandidate(
                        candidates: candidates,
                        candidateIdx: candidateIdx,
                        attemptIdx: attemptIdx + 1,
                        netRetry: 0,
                        sessionId: sessionId,
                        playlistIdx: playlistIdx,
                        probeKey: probeKey,
                        strategies: order
                    )
                    return
                }
                if (http.statusCode == 429 || (http.statusCode >= 500 && http.statusCode <= 504)) && netRetry < 2 {
                    self.queue.asyncAfter(deadline: .now() + 0.25) {
                        self.probeSpsCandidate(
                            candidates: candidates,
                            candidateIdx: candidateIdx,
                            attemptIdx: attemptIdx,
                            netRetry: netRetry + 1,
                            sessionId: sessionId,
                            playlistIdx: playlistIdx,
                            probeKey: probeKey,
                            strategies: order
                        )
                    }
                    return
                }
                guard http.statusCode >= 200 && http.statusCode < 300, let data else {
                    advanceCandidate()
                    return
                }
                self.setWinningStrategy(strategy, for: sessionId)

                let extractFromPlain: (Data) -> Void = { plain in
                    let (clean, _) = ProxyHeaderHelper.stripDisguisedTSPrefix(chunk: plain, kind: "seg_ts", log: self.log)
                    if let vpid = MpegTSSpsInjector.findH264VideoPID(in: clean),
                       let found = MpegTSSpsInjector.inspectH264Parameters(in: clean, videoPID: vpid).spsPpsAnnexB {
                        self.completeSpsProbe(found, sessionId: sessionId, playlistIdx: playlistIdx, probeKey: probeKey)
                    } else {
                        advanceCandidate()
                    }
                }

                if let enc = candidate.encryption, let keyURL = URL(string: enc.keyURL) {
                    self.fetchEncryptionKey(url: keyURL, sessionId: sessionId) { keyData in
                        guard let keyData,
                              let decrypted = AES128HLSDecryptor.decrypt(ciphertext: data, key: keyData, iv: enc.iv) else {
                            advanceCandidate()
                            return
                        }
                        extractFromPlain(decrypted)
                    }
                } else {
                    extractFromPlain(data)
                }
            } else {
                if netRetry < 2 {
                    self.queue.asyncAfter(deadline: .now() + 0.25) {
                        self.probeSpsCandidate(
                            candidates: candidates,
                            candidateIdx: candidateIdx,
                            attemptIdx: attemptIdx,
                            netRetry: netRetry + 1,
                            sessionId: sessionId,
                            playlistIdx: playlistIdx,
                            probeKey: probeKey,
                            strategies: order
                        )
                    }
                    return
                }
                advanceCandidate()
            }
        }
        task.resume()
    }

    private func streamBinaryWithFallback(
        url: URL,
        method: String,
        sessionId: String,
        kind: String,
        range: String?,
        attemptIdx: Int,
        conn: NWConnection,
        strategies: [HeaderStrategy]? = nil
    ) {
        let order = strategies ?? strategyOrder(for: sessionId, targetURL: url)

        guard attemptIdx < order.count else {
            sendSimple(conn: conn, status: "502 Bad Gateway", body: "All upstream segment header strategies failed")
            return
        }

        let strategy = order[attemptIdx]
        let request = makeRequest(url: url, method: method, sessionId: sessionId, strategy: strategy, range: range)
        let canRetry = attemptIdx + 1 < order.count

        let handler = StreamingRelayHandler(
            connection: conn,
            kind: kind,
            canRetryFallback: canRetry,
            queue: queue,
            onSuccessStrategy: { [weak self] in
                self?.setWinningStrategy(strategy, for: sessionId)
            },
            onRetryFallback: { [weak self] statusCode in
                guard let self else { return }
                self.log("\(kind) HTTP \(statusCode) with \(strategy) -> retrying \(order[attemptIdx + 1])")
                self.streamBinaryWithFallback(
                    url: url,
                    method: method,
                    sessionId: sessionId,
                    kind: kind,
                    range: range,
                    attemptIdx: attemptIdx + 1,
                    conn: conn,
                    strategies: order
                )
            },
            onAuthFailure: { [weak self] statusCode in
                self?.notifyAuthFailure(sessionId: sessionId, statusCode: statusCode)
            },
            log: { [weak self] msg in
                self?.log(msg)
            }
        )

        let task = relaySession.dataTask(with: request)
        relayRouter.register(handler, for: task.taskIdentifier)
        conn.stateUpdateHandler = { [weak relayRouter] state in
            if case .cancelled = state {
                task.cancel()
                relayRouter?.unregister(task.taskIdentifier)
            } else if case .failed = state {
                task.cancel()
                relayRouter?.unregister(task.taskIdentifier)
            }
        }
        task.resume()
    }

    private func sendAndClose(conn: NWConnection, data: Data) {
        ProxyHeaderHelper.finishConnectionGracefully(conn, finalData: data, queue: queue)
    }

    private func sendSimple(conn: NWConnection, status: String, body: String) {
        let bodyData = Data(body.utf8)
        let resp = [
            "HTTP/1.1 \(status)",
            "Content-Type: text/plain; charset=utf-8",
            "Content-Length: \(bodyData.count)",
            "Access-Control-Allow-Origin: *",
            "Connection: close",
            "", ""
        ].joined(separator: "\r\n")
        var data = Data(resp.utf8)
        data.append(bodyData)
        sendAndClose(conn: conn, data: data)
    }

    // MARK: - Helpers

    private static func subtitleMediaLines(for session: SessionConfig, sid: String, proxyBase: String) -> [String] {
        session.subtitles.enumerated().map { idx, sub in
            let safeName = sub.label.replacingOccurrences(of: "\"", with: "")
            let safeLang = sub.language.isEmpty ? "und" : sub.language.replacingOccurrences(of: "\"", with: "")
            let defFlag = idx == 0 ? "YES" : "NO"
            let uri = "\(proxyBase)/sub_playlist.m3u8?s=\(sid)&i=\(idx)"
            return "#EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID=\"sc-subs\",NAME=\"\(safeName.isEmpty ? "Subtitles \(idx + 1)" : safeName)\",LANGUAGE=\"\(safeLang)\",DEFAULT=\(defFlag),AUTOSELECT=\(defFlag),URI=\"\(uri)\""
        }
    }

    private static func canonicalMediaURL(_ raw: String) -> String {
        let noFrag = raw.components(separatedBy: "#").first ?? raw
        guard var comps = URLComponents(string: noFrag), let items = comps.queryItems, !items.isEmpty else {
            return noFrag
        }
        let ephemeral: Set<String> = ["token", "sig", "signature", "expires", "exp", "auth", "key", "hdnts", "t", "e", "h", "hash", "nonce"]
        let kept = items
            .filter { !ephemeral.contains($0.name.lowercased()) }
            .sorted { ($0.name, $0.value ?? "") < ($1.name, $1.value ?? "") }
        comps.queryItems = kept.isEmpty ? nil : kept
        return comps.url?.absoluteString ?? noFrag
    }

    private static func extractHLSAttribute(_ key: String, from line: String) -> String? {
        guard let re = try? NSRegularExpression(pattern: "(?:^|[,:])\(key)=(?:\"([^\"]*)\"|([^,\\s]+))", options: [.caseInsensitive]) else { return nil }
        let ns = line as NSString
        guard let m = re.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { return nil }
        if m.range(at: 1).location != NSNotFound { return ns.substring(with: m.range(at: 1)) }
        if m.range(at: 2).location != NSNotFound { return ns.substring(with: m.range(at: 2)) }
        return nil
    }

    private static func upsertHLSAttribute(_ key: String, value: String, quoted: Bool, in line: String) -> String {
        let formatted = quoted ? "\(key)=\"\(value)\"" : "\(key)=\(value)"
        if let re = try? NSRegularExpression(pattern: "([,:])\(key)=(?:\"[^\"]*\"|[^,\\s]+)", options: [.caseInsensitive]) {
            let ns = line as NSString
            if let m = re.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) {
                let prefix = ns.substring(with: m.range(at: 1))
                if let range = Range(m.range, in: line) {
                    var copy = line
                    copy.replaceSubrange(range, with: "\(prefix)\(formatted)")
                    return copy
                }
            }
        }
        return "\(line),\(formatted)"
    }

    static func decodeSubtitleData(_ data: Data) -> String? {
        if data.count >= 2 {
            let b0 = data[data.startIndex]
            let b1 = data[data.startIndex + 1]
            if (b0 == 0xFF && b1 == 0xFE) || (b0 == 0xFE && b1 == 0xFF) {
                if let s = String(data: data, encoding: .utf16) { return s }
            }
        }
        return String(data: data, encoding: .utf8)
            ?? String(data: data, encoding: .windowsCP1252)
            ?? String(data: data, encoding: .isoLatin1)
    }

    static func normalizeAudioTrackMeta(label: String, language: String, index: Int) -> (name: String, language: String) {
        let rawLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawLang = language.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let baseLang = rawLang.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? rawLang
        let combined = "\(rawLabel) \(rawLang)".lowercased()

        let iso: String
        let canonicalName: String
        if baseLang == "ja" || baseLang == "jpn" || baseLang == "jp" || combined.contains("japanese") || combined.contains("日本語") {
            iso = "ja"; canonicalName = "Japanese"
        } else if baseLang == "zh" || baseLang == "zho" || baseLang == "chi" || baseLang == "cmn" || baseLang == "yue" ||
                    combined.contains("chinese") || combined.contains("mandarin") || combined.contains("cantonese") ||
                    combined.contains("中文") || combined.contains("国语") || combined.contains("國語") || combined.contains("粵語") {
            iso = "zh"; canonicalName = "Chinese"
        } else if baseLang == "es" || baseLang == "spa" || combined.contains("spanish") || combined.contains("español") {
            iso = "es"; canonicalName = "Spanish"
        } else if baseLang == "fr" || baseLang == "fre" || baseLang == "fra" || combined.contains("french") || combined.contains("français") {
            iso = "fr"; canonicalName = "French"
        } else if baseLang == "de" || baseLang == "ger" || baseLang == "deu" || combined.contains("german") || combined.contains("deutsch") {
            iso = "de"; canonicalName = "German"
        } else if baseLang == "pt" || baseLang == "por" || combined.contains("portuguese") || combined.contains("português") {
            iso = "pt"; canonicalName = "Portuguese"
        } else if baseLang == "it" || baseLang == "ita" || combined.contains("italian") || combined.contains("italiano") {
            iso = "it"; canonicalName = "Italian"
        } else if baseLang == "ko" || baseLang == "kor" || combined.contains("korean") || combined.contains("한국어") {
            iso = "ko"; canonicalName = "Korean"
        } else if baseLang == "ru" || baseLang == "rus" || combined.contains("russian") || combined.contains("русский") {
            iso = "ru"; canonicalName = "Russian"
        } else if baseLang == "ar" || baseLang == "ara" || combined.contains("arabic") {
            iso = "ar"; canonicalName = "Arabic"
        } else if baseLang == "hi" || baseLang == "hin" || combined.contains("hindi") {
            iso = "hi"; canonicalName = "Hindi"
        } else if baseLang == "id" || baseLang == "ind" || combined.contains("indonesian") {
            iso = "id"; canonicalName = "Indonesian"
        } else if baseLang == "vi" || baseLang == "vie" || combined.contains("vietnamese") {
            iso = "vi"; canonicalName = "Vietnamese"
        } else if baseLang == "th" || baseLang == "tha" || combined.contains("thai") {
            iso = "th"; canonicalName = "Thai"
        } else if baseLang == "tr" || baseLang == "tur" || combined.contains("turkish") {
            iso = "tr"; canonicalName = "Turkish"
        } else if baseLang == "pl" || baseLang == "pol" || combined.contains("polish") {
            iso = "pl"; canonicalName = "Polish"
        } else if baseLang == "en" || baseLang == "eng" || combined.contains("english") || combined.contains("dub") {
            iso = "en"; canonicalName = combined.contains("dub") ? "English (Dub)" : "English"
        } else {
            iso = (baseLang.count == 2 || baseLang.count == 3) ? baseLang : "und"
            let isGeneric = rawLabel.isEmpty || rawLabel.lowercased() == "und" || rawLabel.lowercased() == "default" || rawLabel.lowercased() == "audio"
            canonicalName = isGeneric ? "Audio \(index + 1)" : rawLabel
        }

        let lowerRaw = rawLabel.lowercased()
        let isOpaqueCode = rawLabel.isEmpty ||
            lowerRaw == "und" || lowerRaw == "default" || lowerRaw == "audio" || lowerRaw == "stereo" || lowerRaw == "aac" || lowerRaw == "mp4a" ||
            lowerRaw.range(of: #"^(?:[a-z]{2,3}(?:[-_][a-z0-9]{2,4})?|(?:track|audio|a)[-_ ]?\d+)$"#, options: .regularExpression) != nil
        let finalName = isOpaqueCode ? canonicalName : rawLabel
        return (finalName, iso)
    }

    static func convertSRTToVTT(_ srt: String) -> String {
        var normalized = srt
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        // Normalize timestamps: 0:01:02,300 or 00:01:02,300 -> 00:01:02.300
        if let tsRegex = try? NSRegularExpression(pattern: #"(?m)^(\d{1,2}):(\d{2}):(\d{2})[,.](\d{1,3})\s*-->\s*(\d{1,2}):(\d{2}):(\d{2})[,.](\d{1,3}).*$"#, options: []) {
            let ns = normalized as NSString
            let matches = tsRegex.matches(in: normalized, range: NSRange(location: 0, length: ns.length))
            var rebuilt = normalized
            for m in matches.reversed() {
                let h1 = String(format: "%02d", Int(ns.substring(with: m.range(at: 1))) ?? 0)
                let m1 = ns.substring(with: m.range(at: 2))
                let s1 = ns.substring(with: m.range(at: 3))
                let ms1 = ns.substring(with: m.range(at: 4)).padding(toLength: 3, withPad: "0", startingAt: 0)
                let h2 = String(format: "%02d", Int(ns.substring(with: m.range(at: 5))) ?? 0)
                let m2 = ns.substring(with: m.range(at: 6))
                let s2 = ns.substring(with: m.range(at: 7))
                let ms2 = ns.substring(with: m.range(at: 8)).padding(toLength: 3, withPad: "0", startingAt: 0)
                let repl = "\(h1):\(m1):\(s1).\(ms1) --> \(h2):\(m2):\(s2).\(ms2)"
                if let range = Range(m.range, in: rebuilt) {
                    rebuilt.replaceSubrange(range, with: repl)
                }
            }
            normalized = rebuilt
        } else {
            normalized = normalized.replacingOccurrences(of: #"(\d{2}:\d{2}:\d{2}),(\d{3})"#, with: "$1.$2", options: .regularExpression)
        }
        return "WEBVTT\n\n" + normalized
    }

    static func convertASSToVTT(_ ass: String) -> String {
        let normalized = ass
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var cues: [(startSec: Double, endSec: Double, start: String, end: String, text: String)] = []
        let tagRegex = try? NSRegularExpression(pattern: #"\{[^}]*\}"#, options: [])
        let drawingTagRegex = try? NSRegularExpression(pattern: #"\{[^}]*\\p[1-9][^}]*\}"#, options: [])

        // Dynamically parse [Events] Format: header (fallback to standard 10-column ASS order)
        var startIdx = 1
        var endIdx = 2
        var textIdx = 9
        var columnCount = 10
        var inEvents = false

        for rawLine in normalized.components(separatedBy: "\n") {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                inEvents = (line.lowercased() == "[events]")
                continue
            }
            if inEvents && line.lowercased().hasPrefix("format:") {
                let cols = line.dropFirst("format:".count)
                    .split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
                if let si = cols.firstIndex(of: "start"),
                   let ei = cols.firstIndex(of: "end"),
                   let ti = cols.firstIndex(of: "text") {
                    startIdx = si
                    endIdx = ei
                    textIdx = ti
                    columnCount = cols.count
                }
                continue
            }
            guard line.hasPrefix("Dialogue:") else { continue }
            let rest = line.dropFirst("Dialogue:".count).trimmingCharacters(in: .whitespaces)
            let maxSplits = max(1, columnCount - 1)
            let parts = rest.split(separator: ",", maxSplits: maxSplits, omittingEmptySubsequences: false)
            guard parts.count > max(startIdx, endIdx, textIdx) else { continue }
            var text = String(parts[textIdx])
            // Skip ASS vector drawing commands (\p1...\p9) which bloat anime subtitles to 15+ MB!
            if let drawingTagRegex,
               drawingTagRegex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil {
                continue
            }
            let rawStart = String(parts[startIdx]).trimmingCharacters(in: .whitespaces)
            let rawEnd = String(parts[endIdx]).trimmingCharacters(in: .whitespaces)
            let startSec = parseASSTimeSeconds(rawStart) ?? 0
            let endSec = parseASSTimeSeconds(rawEnd) ?? 0
            guard endSec > startSec else { continue }
            let start = formatASSTime(rawStart)
            let end = formatASSTime(rawEnd)
            if let tagRegex {
                text = text
                    .replacingOccurrences(of: "{\\i1}", with: "\u{E001}")
                    .replacingOccurrences(of: "{\\i0}", with: "\u{E002}")
                text = tagRegex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
            }
            text = text
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
                .replacingOccurrences(of: "\u{E001}", with: "<i>")
                .replacingOccurrences(of: "\u{E002}", with: "</i>")
                .replacingOccurrences(of: "\\N", with: "\n")
                .replacingOccurrences(of: "\\n", with: "\n")
                .replacingOccurrences(of: "\\h", with: " ")
                .replacingOccurrences(of: #"\n{2,}"#, with: "\n", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty && text.count <= 400 {
                cues.append((startSec, endSec, start, end, text))
            }
        }

        // Chromecast's WebVTT parser drops out-of-order cues; sort chronologically & deduplicate identical cues
        cues.sort { a, b in
            if abs(a.startSec - b.startSec) > 0.001 { return a.startSec < b.startSec }
            return a.endSec < b.endSec
        }

        var out = "WEBVTT\n\n"
        var lastKey = ""
        for cue in cues {
            let key = "\(cue.start)|\(cue.end)|\(cue.text)"
            if key == lastKey { continue }
            lastKey = key
            out += "\(cue.start) --> \(cue.end)\n\(cue.text)\n\n"
        }
        return out
    }

    /// Scans `.ass`/`.ssa` Dialogue styles for contiguous Opening / Ending lyric blocks (Tier 3 local fallback).
    static func extractASSSkipHeuristics(_ ass: String) -> [SkipSegment] {
        let normalized = ass
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")

        var opRanges: [(start: Double, end: Double)] = []
        var edRanges: [(start: Double, end: Double)] = []
        var maxEnd: Double = 0

        for line in normalized.components(separatedBy: "\n") {
            guard line.hasPrefix("Dialogue:") else { continue }
            let rest = line.dropFirst("Dialogue:".count).trimmingCharacters(in: .whitespaces)
            let parts = rest.split(separator: ",", maxSplits: 9, omittingEmptySubsequences: false)
            guard parts.count == 10 else { continue }
            guard let start = parseASSTimeSeconds(String(parts[1]).trimmingCharacters(in: .whitespaces)),
                  let end = parseASSTimeSeconds(String(parts[2]).trimmingCharacters(in: .whitespaces)),
                  end > start else { continue }
            if end > maxEnd { maxEnd = end }

            let style = String(parts[3]).trimmingCharacters(in: .whitespaces).lowercased()
            guard !style.isEmpty else { continue }

            let isOP = style.contains("opening") ||
                style.range(of: #"(^|[^a-z])op([0-9]*|[^a-z]|$)"#, options: .regularExpression) != nil
            let isED = style.contains("ending") ||
                style.range(of: #"(^|[^a-z])ed([0-9]*|[^a-z]|$)"#, options: .regularExpression) != nil

            if isOP && !isED {
                opRanges.append((start, end))
            } else if isED && !isOP {
                edRanges.append((start, end))
            }
        }

        func bestSongCluster(_ ranges: [(start: Double, end: Double)], kind: SkipSegmentKind) -> SkipSegment? {
            guard ranges.count >= 4 else { return nil }
            let sorted = ranges.sorted { $0.start < $1.start }
            var clusters: [(start: Double, end: Double, count: Int)] = []
            for r in sorted {
                if var last = clusters.last, r.start - last.end <= 22.0 {
                    last.end = max(last.end, r.end)
                    last.count += 1
                    clusters[clusters.count - 1] = last
                } else {
                    clusters.append((r.start, r.end, 1))
                }
            }
            // Pick the cluster closest to a standard 60-115s OP/ED song with at least 4 lyric lines
            let candidates = clusters.filter { c in
                let dur = c.end - c.start
                return c.count >= 4 && dur >= 50.0 && dur <= 125.0
            }
            guard let best = candidates.max(by: { a, b in
                let da = abs((a.end - a.start) - 88.0)
                let db = abs((b.end - b.start) - 88.0)
                return da > db
            }) else { return nil }

            // Positional sanity check when we know approximate episode length from subtitles
            if maxEnd > 600 {
                if kind == .opening && best.start > maxEnd * 0.45 { return nil }
                if kind == .ending && best.start < maxEnd * 0.55 { return nil }
            }

            return SkipSegment(
                kind: kind,
                startTime: best.start,
                endTime: best.end,
                title: kind.displayLabel,
                source: .subtitleHeuristic,
                confidence: 0.62,
                providerEpisodeLength: nil
            )
        }

        var out: [SkipSegment] = []
        if let op = bestSongCluster(opRanges, kind: .opening) { out.append(op) }
        if let ed = bestSongCluster(edRanges, kind: .ending) { out.append(ed) }
        return out
    }

    private static func parseASSTimeSeconds(_ raw: String) -> Double? {
        let parts = raw.split(separator: ":")
        guard parts.count == 3,
              let h = Double(parts[0]),
              let m = Double(parts[1]),
              let s = Double(parts[2]) else { return nil }
        return h * 3600.0 + m * 60.0 + s
    }

    private static func formatASSTime(_ raw: String) -> String {
        // ASS time: H:MM:SS.cc -> VTT: HH:MM:SS.cc0
        let parts = raw.split(separator: ":")
        guard parts.count == 3 else { return raw }
        let h = String(format: "%02d", Int(parts[0]) ?? 0)
        let m = String(format: "%02d", Int(parts[1]) ?? 0)
        let secParts = parts[2].split(separator: ".")
        let s = String(format: "%02d", Int(secParts.first ?? "0") ?? 0)
        let cs = secParts.count > 1 ? String(secParts[1]).padding(toLength: 3, withPad: "0", startingAt: 0) : "000"
        return "\(h):\(m):\(s).\(cs)"
    }

    // MARK: - Security & URL Validation Helpers

    enum HostClass {
        case publicInternet
        case privateLAN
        case loopbackOrMeta
    }

    private static func randomSessionToken() -> String {
        var bytes = [UInt8](repeating: 0, count: 16)
        if SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess {
            return bytes.map { String(format: "%02x", $0) }.joined()
        }
        return UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    private func signature(forSession sid: String, parts: [String]) -> String? {
        stateLock.lock()
        let key = sessions[sid]?.hmacKey
        stateLock.unlock()
        guard let key else { return nil }
        return Self.computeSignature(key: key, parts: parts)
    }

    private static func computeSignature(key: SymmetricKey, parts: [String]) -> String {
        let message = Data(parts.joined(separator: "\u{1F}").utf8)
        let mac = HMAC<SHA256>.authenticationCode(for: message, using: key)
        return base64URLEncode(Data(mac.prefix(16)))
    }

    private static func verifySignature(_ provided: String?, key: SymmetricKey, parts: [String]) -> Bool {
        guard let provided, !provided.isEmpty else { return false }
        let expected = computeSignature(key: key, parts: parts)
        let a = Array(provided.utf8)
        let b = Array(expected.utf8)
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count { diff |= a[i] ^ b[i] }
        return diff == 0
    }

    static func classifyHost(_ rawHost: String) -> HostClass {
        var host = rawHost.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if host.hasPrefix("[") && host.hasSuffix("]") {
            host = String(host.dropFirst().dropLast())
        }
        while host.hasSuffix(".") { host.removeLast() }

        if host.isEmpty || host == "localhost" || host.hasSuffix(".localhost") {
            return .loopbackOrMeta
        }

        var addr4 = in_addr()
        if inet_pton(AF_INET, host, &addr4) == 1 {
            let ip = UInt32(bigEndian: addr4.s_addr)
            return classifyIPv4(ip)
        }

        var addr6 = in6_addr()
        if inet_pton(AF_INET6, host, &addr6) == 1 {
            let bytes = withUnsafeBytes(of: &addr6) { Array($0) }
            // :: or ::1
            let first15Zero = bytes.prefix(15).allSatisfy { $0 == 0 }
            if first15Zero && (bytes[15] == 0 || bytes[15] == 1) {
                return .loopbackOrMeta
            }
            // IPv4-mapped IPv6 ::ffff:a.b.c.d
            let isV4Mapped = bytes.prefix(10).allSatisfy { $0 == 0 } && bytes[10] == 0xff && bytes[11] == 0xff
            if isV4Mapped {
                let ip = (UInt32(bytes[12]) << 24) | (UInt32(bytes[13]) << 16) | (UInt32(bytes[14]) << 8) | UInt32(bytes[15])
                return classifyIPv4(ip)
            }
            // Link-local fe80::/10
            if bytes[0] == 0xfe && (bytes[1] & 0xc0) == 0x80 {
                return .loopbackOrMeta
            }
            // Unique local fc00::/7
            if (bytes[0] & 0xfe) == 0xfc {
                return .privateLAN
            }
            return .publicInternet
        }

        if host.hasSuffix(".local") || !host.contains(".") {
            return .privateLAN
        }
        return .publicInternet
    }

    private static func classifyIPv4(_ ip: UInt32) -> HostClass {
        let b0 = (ip >> 24) & 0xff
        let b1 = (ip >> 16) & 0xff
        if b0 == 127 || b0 == 0 || (b0 == 169 && b1 == 254) {
            return .loopbackOrMeta
        }
        if b0 == 10 || (b0 == 172 && b1 >= 16 && b1 <= 31) || (b0 == 192 && b1 == 168) || (b0 == 100 && b1 >= 64 && b1 <= 127) {
            return .privateLAN
        }
        return .publicInternet
    }

    static func isPrivateLANURL(_ urlString: String?) -> Bool {
        guard let urlString, !urlString.isEmpty,
              let url = URL(string: urlString),
              let host = url.host?.lowercased(), !host.isEmpty else {
            return false
        }
        return classifyHost(host) == .privateLAN
    }

    static func isAllowedUpstreamURL(_ url: URL, allowPrivateLAN: Bool = false) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host?.lowercased(), !host.isEmpty else {
            return false
        }
        switch classifyHost(host) {
        case .publicInternet:
            return true
        case .privateLAN:
            return allowPrivateLAN
        case .loopbackOrMeta:
            return false
        }
    }

    private static func isLoopbackEndpoint(_ endpoint: NWEndpoint) -> Bool {
        guard case .hostPort(let host, _) = endpoint else { return false }
        switch host {
        case .ipv4(let v4):
            let raw = v4.rawValue
            return raw.count == 4 && raw[0] == 127
        case .ipv6(let v6):
            let raw = v6.rawValue
            guard raw.count == 16 else { return false }
            let isV6Loopback = raw.prefix(15).allSatisfy { $0 == 0 } && raw[15] == 1
            let isV4MappedLoopback = raw.prefix(10).allSatisfy { $0 == 0 } && raw[10] == 0xff && raw[11] == 0xff && raw[12] == 127
            return isV6Loopback || isV4MappedLoopback
        case .name(let name, _):
            let lower = name.lowercased()
            return lower == "localhost" || lower == "127.0.0.1" || lower == "::1"
        @unknown default:
            return false
        }
    }

    private static func shouldSendCookies(to url: URL, cookieDomain: String?, allowPrivateLAN: Bool) -> Bool {
        guard let scheme = url.scheme?.lowercased(),
              let targetHost = url.host?.lowercased(),
              let refHost = cookieDomain?.lowercased(), !refHost.isEmpty else {
            return false
        }
        if scheme == "http" {
            // Only allow same-host cookies over HTTP for opted-in local home servers (e.g. http://jellyfin.local:8096)
            return allowPrivateLAN && classifyHost(targetHost) == .privateLAN && targetHost == refHost
        }
        guard scheme == "https" else { return false }
        if targetHost == refHost || targetHost.hasSuffix("." + refHost) || refHost.hasSuffix("." + targetHost) {
            return true
        }
        let refParts = refHost.split(separator: ".")
        let targetParts = targetHost.split(separator: ".")
        guard refParts.count >= 2, targetParts.count >= 2 else { return false }
        let commonSecondLevel: Set<String> = ["co", "com", "org", "net", "gov", "edu", "ac"]
        let sld = String(refParts[refParts.count - 2])
        let neededLabels = (commonSecondLevel.contains(sld) && refParts.count >= 3) ? 3 : 2
        guard refParts.count >= neededLabels, targetParts.count >= neededLabels else { return false }
        return refParts.suffix(neededLabels).joined(separator: ".") == targetParts.suffix(neededLabels).joined(separator: ".")
    }

    /// Sanitizes and normalizes WebVTT so every upstream provider renders with the user's uniform SubtitleStylePreset:
    /// - Strips BOM, `<script>`/`<iframe>`, upstream `STYLE`/`REGION`/`NOTE` blocks
    /// - Strips cue-level `align:`/`position:`/`line:`/`size:`/`region:` overrides that scatter captions
    /// - Strips inline `<font>`, `<c.class>`, `<v speaker>`, and stray `{...}` ASS tags while preserving `<i>`/`<b>`/`<u>`
    static func sanitizeVTT(_ vtt: String) -> String {
        var cleaned = vtt
            .replacingOccurrences(of: "\u{FEFF}", with: "")
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            // Normalize whitespace-only lines so blank-line cue splitting never merges cues
            .replacingOccurrences(of: #"(?m)^[ \t]+$"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)

        // Remove unsafe HTML blocks, furigana <rt>, WebVTT karaoke timestamps, and inline style-override tags
        let regexPatterns: [(String, String)] = [
            (#"(?is)<\s*script\b[^>]*>.*?<\s*/\s*script\s*>"#, ""),
            (#"(?is)<\s*iframe\b[^>]*>.*?<\s*/\s*iframe\s*>"#, ""),
            (#"(?is)<\s*rt\b[^>]*>.*?<\s*/\s*rt\s*>"#, ""),
            (#"(?is)<\s*(script|iframe|object|embed)\b[^>]*>"#, ""),
            (#"(?is)<\s*br\s*/?\s*>"#, "\n"),
            (#"(?is)</?\s*(?:font|c|v|lang|ruby|rp|span|div)(?:\.[^>\s]*)?(?:\s[^>]*)?>"#, ""),
            (#"<\d{1,2}:\d{2}(?::\d{2})?\.\d{1,3}>"#, ""),
            (#"\{\\[^}]*\}"#, "")
        ]
        for (pattern, template) in regexPatterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: []) {
                cleaned = regex.stringByReplacingMatches(
                    in: cleaned,
                    options: [],
                    range: NSRange(location: 0, length: (cleaned as NSString).length),
                    withTemplate: template
                )
            }
        }

        // Normalize basic formatting tags to lowercase and decode common HTML entities
        cleaned = cleaned
            .replacingOccurrences(of: "<I>", with: "<i>").replacingOccurrences(of: "</I>", with: "</i>")
            .replacingOccurrences(of: "<B>", with: "<b>").replacingOccurrences(of: "</B>", with: "</b>")
            .replacingOccurrences(of: "<U>", with: "<u>").replacingOccurrences(of: "</U>", with: "</u>")
            .replacingOccurrences(of: "&amp;quot;", with: "\"")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&#x27;", with: "'")
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&nbsp;", with: " ")

        // Rebuild blocks cleanly: drop header/STYLE/REGION/NOTE blocks, normalize timestamps to HH:MM:SS.mmm, drop empty cues
        let blocks = cleaned.components(separatedBy: "\n\n")
        var outBlocks: [String] = ["WEBVTT"]
        let timingLineRegex = try? NSRegularExpression(
            pattern: #"^\s*(?:(\d{1,2}):)?(\d{1,2}):(\d{2})[.,](\d{1,3})\s*-->\s*(?:(\d{1,2}):)?(\d{1,2}):(\d{2})[.,](\d{1,3}).*$"#,
            options: []
        )

        func padTime(_ h: String?, _ m: String, _ s: String, _ ms: String) -> String {
            let hh = String(format: "%02d", Int(h ?? "0") ?? 0)
            let mm = String(format: "%02d", Int(m) ?? 0)
            let ss = String(format: "%02d", Int(s) ?? 0)
            let mmm = ms.padding(toLength: 3, withPad: "0", startingAt: 0)
            return "\(hh):\(mm):\(ss).\(mmm)"
        }

        for rawBlock in blocks {
            let trimmed = rawBlock.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }

            let lines = trimmed.components(separatedBy: "\n")
            guard let timingLineRegex else { continue }

            var timingIdx: Int?
            var normalizedTiming = ""
            for (idx, rawLine) in lines.enumerated() {
                let line = rawLine.trimmingCharacters(in: .whitespaces)
                if line.contains("-->") {
                    let ns = line as NSString
                    if let m = timingLineRegex.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) {
                        let h1 = m.range(at: 1).location != NSNotFound ? ns.substring(with: m.range(at: 1)) : nil
                        let m1 = ns.substring(with: m.range(at: 2))
                        let s1 = ns.substring(with: m.range(at: 3))
                        let ms1 = ns.substring(with: m.range(at: 4))
                        let h2 = m.range(at: 5).location != NSNotFound ? ns.substring(with: m.range(at: 5)) : nil
                        let m2 = ns.substring(with: m.range(at: 6))
                        let s2 = ns.substring(with: m.range(at: 7))
                        let ms2 = ns.substring(with: m.range(at: 8))
                        normalizedTiming = "\(padTime(h1, m1, s1, ms1)) --> \(padTime(h2, m2, s2, ms2))"
                        timingIdx = idx
                        break
                    }
                }
            }

            // No timing line -> header / STYLE / REGION / NOTE block -> skip
            guard let tIdx = timingIdx else { continue }
            let payloadLines = lines.dropFirst(tIdx + 1)
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            guard !payloadLines.isEmpty else { continue }

            outBlocks.append(([normalizedTiming] + payloadLines).joined(separator: "\n"))
        }

        return outBlocks.joined(separator: "\n\n") + "\n"
    }

    static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func base64URLDecode(_ str: String) -> Data? {
        var b64 = str.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let rem = b64.count % 4
        if rem > 0 { b64 += String(repeating: "=", count: 4 - rem) }
        return Data(base64Encoded: b64)
    }

    static func currentWiFiIPv4() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var fallback: String?
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let current = ptr {
            let flags = Int32(current.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0
            let isLoopback = (flags & IFF_LOOPBACK) != 0
            if isUp && !isLoopback, let sa = current.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) {
                var hostname = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &hostname, socklen_t(hostname.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let addr = String(cString: hostname)
                    let name = String(cString: current.pointee.ifa_name)
                    if name == "en0" { return addr }
                    if fallback == nil { fallback = addr }
                }
            }
            ptr = current.pointee.ifa_next
        }
        return fallback
    }
}

// MARK: - Pooled URLSession Relay Router & Segment Prefetch Relay

private protocol PooledTaskHandler: AnyObject {
    func handleResponse(_ response: URLResponse, task: URLSessionDataTask, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void)
    func handleData(_ data: Data, task: URLSessionDataTask)
    func handleCompletion(error: Error?, task: URLSessionTask)
}

private final class PooledRelayRouter: NSObject, URLSessionDataDelegate {
    private let lock = NSLock()
    private var handlers: [Int: PooledTaskHandler] = [:]
    private var allowLocalNetworkStreams: Bool = false

    func setAllowLocalNetworkStreams(_ allow: Bool) {
        lock.lock()
        allowLocalNetworkStreams = allow
        lock.unlock()
    }

    private func isLocalNetworkAllowed() -> Bool {
        lock.lock()
        let val = allowLocalNetworkStreams
        lock.unlock()
        return val
    }

    func register(_ handler: PooledTaskHandler, for taskId: Int) {
        lock.lock()
        handlers[taskId] = handler
        lock.unlock()
    }

    func unregister(_ taskId: Int) {
        lock.lock()
        handlers.removeValue(forKey: taskId)
        lock.unlock()
    }

    private func handler(for taskId: Int) -> PooledTaskHandler? {
        lock.lock()
        let h = handlers[taskId]
        lock.unlock()
        return h
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        if let h = handler(for: dataTask.taskIdentifier) {
            h.handleResponse(response, task: dataTask, completionHandler: completionHandler)
        } else {
            completionHandler(.allow)
        }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        handler(for: dataTask.taskIdentifier)?.handleData(data, task: dataTask)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        let origURL = task.originalRequest?.url
        guard let targetURL = request.url,
              LocalMediaProxy.isAllowedUpstreamURL(targetURL, allowPrivateLAN: isLocalNetworkAllowed()) else {
            completionHandler(nil)
            return
        }
        var sanitized = request
        let downgraded = origURL?.scheme?.lowercased() == "https" && targetURL.scheme?.lowercased() != "https"
        let changedHost = origURL?.host?.lowercased() != targetURL.host?.lowercased()
        if downgraded || changedHost {
            sanitized.setValue(nil, forHTTPHeaderField: "Cookie")
            sanitized.setValue(nil, forHTTPHeaderField: "Authorization")
        }
        completionHandler(sanitized)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let h = handlers.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
        h?.handleCompletion(error: error, task: task)
    }
}

private enum ProxyHeaderHelper {
    static func buildHTTPHeaders(http: HTTPURLResponse, kind: String, firstChunk: Data?, trimmedBytes: Int, exactBodyLength: Int? = nil) -> Data {
        let reason: String
        switch http.statusCode {
        case 200: reason = "OK"
        case 206: reason = "Partial Content"
        case 304: reason = "Not Modified"
        case 403: reason = "Forbidden"
        case 404: reason = "Not Found"
        default: reason = HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
        }

        // Normalize disguised streaming CDN MIME types for HLS segments (even when AES-128 encrypted!)
        var contentType = http.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream"
        let ctLower = contentType.lowercased()
        let isDisguised = ctLower.hasPrefix("image/") || ctLower.hasPrefix("text/") || ctLower.contains("octet-stream") || ctLower.isEmpty

        if (kind == "seg_ts" || kind == "seg_ts_br") && isDisguised {
            if let chunk = firstChunk, chunk.count >= 2, chunk[0] == 0xFF && (chunk[1] & 0xF6) == 0xF0 {
                contentType = "audio/aac"
            } else {
                contentType = "video/mp2t"
            }
        } else if kind == "seg_fmp4" && isDisguised {
            contentType = "video/iso.segment"
        } else if kind == "map" && isDisguised {
            contentType = "video/mp4"
        } else if kind == "key" {
            contentType = "application/octet-stream"
        } else if isDisguised, let chunk = firstChunk, chunk.count >= 4 {
            let b = [UInt8](chunk.prefix(8))
            if b[0] == 0x47 && (chunk.count < 189 || chunk[188] == 0x47) {
                contentType = "video/mp2t"
            } else if b.count >= 8 && b[4] == 0x66 && b[5] == 0x74 && b[6] == 0x79 && b[7] == 0x70 {
                contentType = "video/mp4"
            }
        }

        var lines = [
            "HTTP/1.1 \(http.statusCode) \(reason)",
            "Content-Type: \(contentType)",
            "Access-Control-Allow-Origin: *",
            "Access-Control-Allow-Headers: *",
            "Access-Control-Expose-Headers: *",
            "Accept-Ranges: bytes",
            "Connection: close"
        ]
        if let exactBodyLength {
            lines.append("Content-Length: \(exactBodyLength)")
        } else {
            let hasContentEncoding = http.value(forHTTPHeaderField: "Content-Encoding") != nil
            if !hasContentEncoding, let clStr = http.value(forHTTPHeaderField: "Content-Length"), let cl = Int(clStr) {
                lines.append("Content-Length: \(max(0, cl - trimmedBytes))")
            }
        }
        if let cr = http.value(forHTTPHeaderField: "Content-Range") {
            lines.append("Content-Range: \(cr)")
        }
        lines.append("")
        lines.append("")
        return Data(lines.joined(separator: "\r\n").utf8)
    }

    static func finishConnectionGracefully(_ conn: NWConnection, finalData: Data?, queue: DispatchQueue) {
        conn.send(content: finalData, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
            let lock = NSLock()
            var closed = false
            let closeOnce = {
                lock.lock()
                let shouldClose = !closed
                closed = true
                lock.unlock()
                if shouldClose {
                    conn.cancel()
                }
            }
            // Wait until the TV finishes reading every byte in the kernel TCP send buffer and sends FIN (avoiding premature TCP RST!)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 64) { _, _, isComplete, error in
                if isComplete || error != nil {
                    closeOnce()
                }
            }
            queue.asyncAfter(deadline: .now() + 30.0) {
                closeOnce()
            }
        })
    }

    static func stripDisguisedTSPrefix(chunk: Data, kind: String, log: (String) -> Void) -> (Data, Int) {
        guard kind == "seg_ts", chunk.count >= 400, chunk[0] != 0x47 else { return (chunk, 0) }
        // Only strip when the prefix matches a known fake image/HTML header (never risk stripping AES-128 ciphertext!)
        let isPNG = chunk[0] == 0x89 && chunk[1] == 0x50 && chunk[2] == 0x4E && chunk[3] == 0x47
        let isJPG = chunk[0] == 0xFF && chunk[1] == 0xD8 && chunk[2] == 0xFF
        let isGIF = chunk[0] == 0x47 && chunk[1] == 0x49 && chunk[2] == 0x46 && chunk[3] == 0x38
        let isRIFF = chunk[0] == 0x52 && chunk[1] == 0x49 && chunk[2] == 0x46 && chunk[3] == 0x46
        let isBMP = chunk[0] == 0x42 && chunk[1] == 0x4D
        let isHTML = chunk[0] == 0x3C
        guard isPNG || isJPG || isGIF || isRIFF || isBMP || isHTML else { return (chunk, 0) }

        let searchLimit = min(64, chunk.count - 377)
        if searchLimit > 0 {
            for offset in 1..<searchLimit {
                if chunk[offset] == 0x47 && chunk[offset + 188] == 0x47 && chunk[offset + 376] == 0x47 {
                    log("Stripped \(offset)B disguised header from TS segment")
                    return (chunk.subdata(in: offset..<chunk.count), offset)
                }
            }
        }
        return (chunk, 0)
    }
}

/// Fetches an HLS segment once over the pooled HTTP/2 session, caches it in RAM (up to 24MB),
/// and streams live to any attached Chromecast connections (both instant cache hits and in-flight prefetches).
private final class CachedSegmentRelay: PooledTaskHandler {
    private let lock = NSLock()
    private let url: URL
    private let kind: String
    private let queue: DispatchQueue
    private let router: PooledRelayRouter
    private let session: URLSession
    private let requestBuilder: (Int) -> (URLRequest, LocalMediaProxy.HeaderStrategy, Bool)?
    private let onSuccessStrategy: (LocalMediaProxy.HeaderStrategy) -> Void
    private let onAuthFailure: ((Int) -> Void)?
    private let segmentTransformer: ((Data, @escaping (Data?) -> Void) -> Void)?
    private let onCacheFailed: (CachedSegmentRelay) -> Void
    private let onCacheCompleted: () -> Void
    private let log: (String) -> Void

    private var activeTask: URLSessionDataTask?
    private var currentAttemptIdx: Int = 0
    private var currentNetRetryCount: Int = 0
    private var currentCanFallback: Bool = false
    private var currentStrategy: LocalMediaProxy.HeaderStrategy = .full

    private var pendingResponse: HTTPURLResponse?
    private var sniffBuffer = Data()
    private var headerData: Data?
    private var bodyData = Data()
    private var isComplete = false
    private var isTransforming = false
    private var failed = false
    private var didRetry = false
    private var waiters: [(conn: NWConnection, rangeHeader: String?)] = []
    private let maxDeliverableBytes = 48 * 1024 * 1024
    private let maxCacheableBytes = 24 * 1024 * 1024

    var hasFailed: Bool {
        lock.lock()
        let f = failed
        lock.unlock()
        return f
    }

    var isFinished: Bool {
        lock.lock()
        let done = isComplete
        lock.unlock()
        return done
    }

    var hasActiveWaiters: Bool {
        lock.lock()
        let active = !waiters.isEmpty
        lock.unlock()
        return active
    }

    var approximateByteCount: Int {
        lock.lock()
        let n = bodyData.count + (headerData?.count ?? 0)
        lock.unlock()
        return n
    }

    init(
        url: URL,
        kind: String,
        queue: DispatchQueue,
        router: PooledRelayRouter,
        session: URLSession,
        requestBuilder: @escaping (Int) -> (URLRequest, LocalMediaProxy.HeaderStrategy, Bool)?,
        onSuccessStrategy: @escaping (LocalMediaProxy.HeaderStrategy) -> Void,
        onAuthFailure: ((Int) -> Void)? = nil,
        segmentTransformer: ((Data, @escaping (Data?) -> Void) -> Void)? = nil,
        onCacheFailed: @escaping (CachedSegmentRelay) -> Void,
        onCacheCompleted: @escaping () -> Void,
        log: @escaping (String) -> Void
    ) {
        self.url = url
        self.kind = kind
        self.queue = queue
        self.router = router
        self.session = session
        self.requestBuilder = requestBuilder
        self.onSuccessStrategy = onSuccessStrategy
        self.onAuthFailure = onAuthFailure
        self.segmentTransformer = segmentTransformer
        self.onCacheFailed = onCacheFailed
        self.onCacheCompleted = onCacheCompleted
        self.log = log
    }

    func start(attemptIdx: Int, netRetryCount: Int) {
        if hasFailed { return }
        guard let (req, strategy, canFallback) = requestBuilder(attemptIdx) else {
            failAllWaiters()
            return
        }
        lock.lock()
        guard !failed else {
            lock.unlock()
            return
        }
        let oldTaskId = activeTask?.taskIdentifier
        currentAttemptIdx = attemptIdx
        currentNetRetryCount = netRetryCount
        currentStrategy = strategy
        currentCanFallback = canFallback
        pendingResponse = nil
        sniffBuffer.removeAll(keepingCapacity: false)
        headerData = nil
        bodyData.removeAll(keepingCapacity: false)
        didRetry = false
        let task = session.dataTask(with: req)
        activeTask = task
        lock.unlock()

        if let oldTaskId { router.unregister(oldTaskId) }
        router.register(self, for: task.taskIdentifier)
        task.resume()
    }

    @discardableResult
    func attach(connection conn: NWConnection, rangeHeader: String? = nil) -> Bool {
        lock.lock()
        if isComplete, let hdr = headerData, let http = pendingResponse {
            let responseBytes = buildResponsePayload(http: http, defaultHeaders: hdr, fullBody: bodyData, rangeHeader: rangeHeader)
            finishConnection(conn, with: responseBytes)
            lock.unlock()
            return true
        }
        if failed {
            lock.unlock()
            return false
        }
        // Wait for the atomic segment download (and optional decrypt/SPS repair) to finish before sending to TV
        waiters.append((conn: conn, rangeHeader: rangeHeader))
        lock.unlock()
        return true
    }

    func cancelPrefetchIfUnattached() {
        lock.lock()
        let shouldCancel = waiters.isEmpty && !isComplete && !isTransforming
        let task = shouldCancel ? activeTask : nil
        if shouldCancel {
            failed = true
            activeTask = nil
        }
        lock.unlock()
        if let task {
            router.unregister(task.taskIdentifier)
            task.cancel()
        }
    }

    func handleResponse(_ response: URLResponse, task: URLSessionDataTask, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }
        lock.lock()
        guard task === activeTask else {
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        let canFallback = currentCanFallback
        let nextAttempt = currentAttemptIdx + 1
        let strategy = currentStrategy
        let netRetry = currentNetRetryCount
        let attempt = currentAttemptIdx
        if (http.statusCode == 403 || http.statusCode == 401 || http.statusCode == 400) && canFallback {
            didRetry = true
            lock.unlock()
            completionHandler(.cancel)
            log("\(kind) HTTP \(http.statusCode) with \(strategy) -> retrying fallback")
            start(attemptIdx: nextAttempt, netRetryCount: 0)
            return
        }
        if (http.statusCode == 429 || (http.statusCode >= 500 && http.statusCode <= 504)) && netRetry < 2 {
            didRetry = true
            lock.unlock()
            completionHandler(.cancel)
            log("\(kind) transient HTTP \(http.statusCode) -> retrying (\(netRetry + 1)/2)")
            queue.asyncAfter(deadline: .now() + 0.25) {
                self.start(attemptIdx: attempt, netRetryCount: netRetry + 1)
            }
            return
        }
        pendingResponse = http
        lock.unlock()

        if http.statusCode >= 200 && http.statusCode < 300 {
            onSuccessStrategy(strategy)
        } else if http.statusCode >= 400 {
            log("\(kind) upstream HTTP \(http.statusCode)")
            if http.statusCode == 401 || http.statusCode == 403 {
                onAuthFailure?(http.statusCode)
            }
        }
        completionHandler(.allow)
    }

    func handleData(_ data: Data, task: URLSessionDataTask) {
        lock.lock()
        if task !== activeTask || didRetry || failed {
            lock.unlock()
            return
        }
        if bodyData.count + data.count <= maxDeliverableBytes {
            bodyData.append(data)
        }
        lock.unlock()
    }

    func handleCompletion(error: Error?, task: URLSessionTask) {
        lock.lock()
        if task !== activeTask || didRetry {
            lock.unlock()
            return
        }

        // Full atomic retry (up to 3x) on ANY upstream network drop (even mid-body HTTP/2 GOAWAY or timeout!)
        if let err = error {
            let nsErr = err as NSError
            if currentNetRetryCount < 3 && nsErr.code != NSURLErrorCancelled {
                let nextRetry = currentNetRetryCount + 1
                let attempt = currentAttemptIdx
                didRetry = true
                lock.unlock()
                log("\(kind) network error (\(err.localizedDescription)) -> retrying (\(nextRetry)/3)")
                queue.asyncAfter(deadline: .now() + 0.25) {
                    self.start(attemptIdx: attempt, netRetryCount: nextRetry)
                }
                return
            }
            let currentWaiters = waiters
            waiters.removeAll()
            failed = true
            activeTask = nil
            for waiter in currentWaiters {
                send502AndClose(waiter.conn)
            }
            lock.unlock()
            if nsErr.code != NSURLErrorCancelled {
                log("\(kind) failed after retries: \(err.localizedDescription)")
            }
            onCacheFailed(self)
            return
        }

        guard let http = pendingResponse else {
            let currentWaiters = waiters
            waiters.removeAll()
            failed = true
            activeTask = nil
            for waiter in currentWaiters { send502AndClose(waiter.conn) }
            lock.unlock()
            onCacheFailed(self)
            return
        }

        // Detect silent upstream truncation when Content-Length is provided and no Content-Encoding is active
        let hasEncoding = http.value(forHTTPHeaderField: "Content-Encoding") != nil
        if !hasEncoding,
           http.statusCode >= 200 && http.statusCode < 300,
           let clStr = http.value(forHTTPHeaderField: "Content-Length"),
           let expectedLen = Int(clStr),
           expectedLen > 0,
           bodyData.count < expectedLen,
           currentNetRetryCount < 3 {
            let nextRetry = currentNetRetryCount + 1
            let attempt = currentAttemptIdx
            let gotLen = bodyData.count
            didRetry = true
            lock.unlock()
            log("\(kind) truncated (\(gotLen)/\(expectedLen)B) -> retrying (\(nextRetry)/3)")
            queue.asyncAfter(deadline: .now() + 0.25) {
                self.start(attemptIdx: attempt, netRetryCount: nextRetry)
            }
            return
        }

        let isOK = http.statusCode >= 200 && http.statusCode < 300
        if isOK, let transformer = segmentTransformer {
            let rawCopy = bodyData
            isTransforming = true
            activeTask = nil
            lock.unlock()

            transformer(rawCopy) { [weak self] transformed in
                guard let self else { return }
                guard let finalBody = transformed else {
                    self.lock.lock()
                    self.isTransforming = false
                    self.lock.unlock()
                    self.failAllWaiters()
                    return
                }
                self.completeDelivery(http: http, finalBody: finalBody, trimmedBytes: 0)
            }
            return
        }

        let (cleanBody, trimmed) = ProxyHeaderHelper.stripDisguisedTSPrefix(chunk: bodyData, kind: kind, log: log)
        activeTask = nil
        lock.unlock()
        completeDelivery(http: http, finalBody: cleanBody, trimmedBytes: trimmed)
    }

    private func completeDelivery(http: HTTPURLResponse, finalBody: Data, trimmedBytes: Int) {
        let hdr = ProxyHeaderHelper.buildHTTPHeaders(
            http: http,
            kind: kind,
            firstChunk: finalBody.isEmpty ? nil : finalBody,
            trimmedBytes: trimmedBytes,
            exactBodyLength: finalBody.count
        )

        lock.lock()
        isTransforming = false
        if failed {
            let currentWaiters = waiters
            waiters.removeAll()
            lock.unlock()
            for waiter in currentWaiters { send502AndClose(waiter.conn) }
            onCacheFailed(self)
            return
        }

        bodyData = finalBody
        headerData = hdr

        let currentWaiters = waiters
        waiters.removeAll()
        let isOK = http.statusCode >= 200 && http.statusCode < 300
        let canCache = isOK && finalBody.count <= maxCacheableBytes
        isComplete = canCache
        failed = !canCache

        if !currentWaiters.isEmpty {
            for waiter in currentWaiters {
                let responseBytes = buildResponsePayload(http: http, defaultHeaders: hdr, fullBody: finalBody, rangeHeader: waiter.rangeHeader)
                finishConnection(waiter.conn, with: responseBytes)
            }
        }
        if !canCache {
            // Free large (>24MB) segment immediately from RAM once enqueued to the TV
            bodyData.removeAll(keepingCapacity: false)
            headerData = nil
        }
        lock.unlock()

        if canCache { onCacheCompleted() } else { onCacheFailed(self) }
    }

    private func buildResponsePayload(http: HTTPURLResponse, defaultHeaders: Data, fullBody: Data, rangeHeader: String?) -> Data {
        if let rangeHeader,
           http.statusCode >= 200 && http.statusCode < 300,
           rangeHeader.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("bytes=") {
            if let byteRange = Self.parseByteRange(rangeHeader, totalLength: fullBody.count) {
                let slice = fullBody.subdata(in: byteRange.lowerBound..<(byteRange.upperBound + 1))
                let contentType = Self.resolvedContentType(http: http, kind: kind, firstChunk: fullBody.isEmpty ? nil : fullBody)
                let headers = [
                    "HTTP/1.1 206 Partial Content",
                    "Content-Type: \(contentType)",
                    "Access-Control-Allow-Origin: *",
                    "Access-Control-Allow-Headers: *",
                    "Access-Control-Expose-Headers: *",
                    "Accept-Ranges: bytes",
                    "Content-Range: bytes \(byteRange.lowerBound)-\(byteRange.upperBound)/\(fullBody.count)",
                    "Content-Length: \(slice.count)",
                    "Connection: close",
                    "", ""
                ].joined(separator: "\r\n")
                var out = Data(capacity: headers.utf8.count + slice.count)
                out.append(Data(headers.utf8))
                out.append(slice)
                return out
            }
            let headers = [
                "HTTP/1.1 416 Range Not Satisfiable",
                "Access-Control-Allow-Origin: *",
                "Content-Range: bytes */\(fullBody.count)",
                "Content-Length: 0",
                "Connection: close",
                "", ""
            ].joined(separator: "\r\n")
            return Data(headers.utf8)
        }
        var full = Data(capacity: defaultHeaders.count + fullBody.count)
        full.append(defaultHeaders)
        full.append(fullBody)
        return full
    }

    private static func resolvedContentType(http: HTTPURLResponse, kind: String, firstChunk: Data?) -> String {
        let ct = http.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream"
        let ctLower = ct.lowercased()
        let isDisguised = ctLower.hasPrefix("image/") || ctLower.hasPrefix("text/") || ctLower.contains("octet-stream") || ctLower.isEmpty
        if (kind == "seg_ts" || kind == "seg_ts_br") && isDisguised {
            if let chunk = firstChunk, chunk.count >= 2, chunk[0] == 0xFF && (chunk[1] & 0xF6) == 0xF0 {
                return "audio/aac"
            }
            return "video/mp2t"
        }
        return ct
    }

    private static func parseByteRange(_ header: String, totalLength: Int) -> ClosedRange<Int>? {
        guard totalLength > 0 else { return nil }
        let trimmed = header.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.lowercased().hasPrefix("bytes=") else { return nil }
        let spec = String(trimmed.dropFirst(6)).split(separator: ",").first.map(String.init) ?? ""
        let parts = spec.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        let startStr = parts[0].trimmingCharacters(in: .whitespaces)
        let endStr = parts[1].trimmingCharacters(in: .whitespaces)
        if startStr.isEmpty {
            guard let suffix = Int(endStr), suffix > 0 else { return nil }
            let start = max(0, totalLength - suffix)
            return start...(totalLength - 1)
        }
        guard let start = Int(startStr), start >= 0, start < totalLength else { return nil }
        if endStr.isEmpty {
            return start...(totalLength - 1)
        }
        guard let end = Int(endStr), end >= start else { return nil }
        return start...min(end, totalLength - 1)
    }

    private func failAllWaiters() {
        lock.lock()
        let currentWaiters = waiters
        waiters.removeAll()
        failed = true
        activeTask = nil
        lock.unlock()
        for waiter in currentWaiters {
            send502AndClose(waiter.conn)
        }
        onCacheFailed(self)
    }

    private func finishConnection(_ conn: NWConnection, with finalData: Data?) {
        ProxyHeaderHelper.finishConnectionGracefully(conn, finalData: finalData, queue: queue)
    }

    private func send502AndClose(_ conn: NWConnection) {
        log("\(kind) serving HTTP 502 to TV")
        let errResp = "HTTP/1.1 502 Bad Gateway\r\nAccess-Control-Allow-Origin: *\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        finishConnection(conn, with: Data(errResp.utf8))
    }
}

/// Direct pass-through streaming handler (for HEAD, Range/MP4 progressive streams) using the shared pooled URLSession.
private final class StreamingRelayHandler: PooledTaskHandler {
    let connection: NWConnection
    let kind: String
    let canRetryFallback: Bool
    let queue: DispatchQueue
    let onSuccessStrategy: () -> Void
    let onRetryFallback: (Int) -> Void
    let onAuthFailure: ((Int) -> Void)?
    let log: (String) -> Void

    private var sentHeaders = false
    private var didRetry = false
    private var pendingResponse: HTTPURLResponse?
    private var sniffBuffer = Data()

    init(
        connection: NWConnection,
        kind: String,
        canRetryFallback: Bool,
        queue: DispatchQueue,
        onSuccessStrategy: @escaping () -> Void,
        onRetryFallback: @escaping (Int) -> Void,
        onAuthFailure: ((Int) -> Void)? = nil,
        log: @escaping (String) -> Void
    ) {
        self.connection = connection
        self.kind = kind
        self.canRetryFallback = canRetryFallback
        self.queue = queue
        self.onSuccessStrategy = onSuccessStrategy
        self.onRetryFallback = onRetryFallback
        self.onAuthFailure = onAuthFailure
        self.log = log
    }

    func handleResponse(_ response: URLResponse, task: URLSessionDataTask, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            connection.cancel()
            return
        }
        if (http.statusCode == 403 || http.statusCode == 401 || http.statusCode == 400) && canRetryFallback {
            didRetry = true
            completionHandler(.cancel)
            onRetryFallback(http.statusCode)
            return
        }
        if http.statusCode >= 200 && http.statusCode < 300 {
            onSuccessStrategy()
        } else if http.statusCode >= 400 {
            log("\(kind) upstream HTTP \(http.statusCode)")
            if http.statusCode == 401 || http.statusCode == 403 {
                onAuthFailure?(http.statusCode)
            }
        }
        pendingResponse = http
        if task.originalRequest?.httpMethod == "HEAD" {
            sendHeaders(http: http, firstChunk: nil)
        }
        completionHandler(.allow)
    }

    func handleData(_ data: Data, task: URLSessionDataTask) {
        guard !didRetry else { return }
        if !sentHeaders, let http = pendingResponse {
            if kind == "seg_ts" && sniffBuffer.count + data.count < 512 {
                sniffBuffer.append(data)
                return
            }
            var chunk = sniffBuffer
            chunk.append(data)
            sniffBuffer.removeAll(keepingCapacity: false)

            let (cleanChunk, trimmed) = ProxyHeaderHelper.stripDisguisedTSPrefix(chunk: chunk, kind: kind, log: log)
            sendHeaders(http: http, firstChunk: cleanChunk, trimmedBytes: trimmed)
            connection.send(content: cleanChunk, completion: .contentProcessed { _ in })
            return
        }
        connection.send(content: data, completion: .contentProcessed { _ in })
    }

    func handleCompletion(error: Error?, task: URLSessionTask) {
        if didRetry { return }
        if !sentHeaders {
            if let http = pendingResponse, error == nil {
                let buffered = sniffBuffer
                sniffBuffer.removeAll(keepingCapacity: false)
                sendHeaders(http: http, firstChunk: buffered.isEmpty ? nil : buffered)
                ProxyHeaderHelper.finishConnectionGracefully(connection, finalData: buffered.isEmpty ? nil : buffered, queue: queue)
            } else {
                let errResp = "HTTP/1.1 502 Bad Gateway\r\nAccess-Control-Allow-Origin: *\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                ProxyHeaderHelper.finishConnectionGracefully(connection, finalData: Data(errResp.utf8), queue: queue)
            }
        } else {
            ProxyHeaderHelper.finishConnectionGracefully(connection, finalData: nil, queue: queue)
        }
    }

    private func sendHeaders(http: HTTPURLResponse, firstChunk: Data?, trimmedBytes: Int = 0) {
        guard !sentHeaders else { return }
        sentHeaders = true
        let headerData = ProxyHeaderHelper.buildHTTPHeaders(http: http, kind: kind, firstChunk: firstChunk, trimmedBytes: trimmedBytes)
        connection.send(content: headerData, completion: .contentProcessed { _ in })
    }
}
