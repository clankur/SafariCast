import Foundation
import Network
import Darwin

/// Lightweight local HTTP/1.1 reverse proxy on the device's Wi-Fi LAN IP.
/// - Rewrites HLS (.m3u8) master & media playlists (even when child playlists or segments use disguised extensions like .jpg/.html or no extension)
/// - Rewrites #EXT-X-KEY, #EXT-X-MAP, and #EXT-X-MEDIA URIs
/// - Auto-retries upstream 403/401 with fallback Referer/Origin header strategies and remembers the winning strategy per session
/// - Forces proper video/mp2t or video/iso.segment MIME types on disguised/encrypted HLS segments
/// - Converts .srt -> .vtt on the fly and injects permissive CORS headers
final class LocalMediaProxy {
    enum HeaderStrategy: Int, CaseIterable {
        case full = 0            // Referer + Origin + Cookie + UA
        case noOrigin = 1        // Referer + Cookie + UA
        case refererOnly = 2     // Referer + UA
        case bareUA = 3          // UA only
    }

    struct SessionConfig {
        let referer: String?
        let origin: String?
        let userAgent: String?
        let cookies: String?
        let inlineManifest: String?
        let inlineBaseURL: URL?
        let inlineAudioManifest: String?
        let inlineAudioBaseURL: URL?
        let audioPlaylistURL: String?
        var winningStrategy: HeaderStrategy = .full
    }

    private let queue = DispatchQueue(label: "com.ankur.safaricast.proxy", attributes: .concurrent)
    private let stateLock = NSLock()
    private var listener: NWListener?
    private var sessions: [String: SessionConfig] = [:]

    private(set) var port: UInt16 = 0
    private(set) var lanIP: String?

    var onLog: ((String) -> Void)?

    var baseURLString: String? {
        guard let ip = lanIP, port > 0 else { return nil }
        return "http://\(ip):\(port)"
    }

    private func log(_ msg: String) {
        DispatchQueue.main.async { [weak self] in
            self?.onLog?("[Proxy] \(msg)")
        }
    }

    func startIfNeeded() -> Bool {
        stateLock.lock()
        if listener != nil, port > 0, let ip = Self.currentWiFiIPv4() {
            lanIP = ip
            stateLock.unlock()
            return true
        }
        stateLock.unlock()

        stop()
        guard let ip = Self.currentWiFiIPv4() else {
            log("No Wi-Fi IPv4 address available")
            return false
        }

        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let listener = try NWListener(using: params, on: .any)
            let sem = DispatchSemaphore(value: 0)
            var startedPort: UInt16 = 0

            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    startedPort = listener.port?.rawValue ?? 0
                    sem.signal()
                case .failed, .cancelled:
                    self?.stateLock.lock()
                    if self?.listener === listener {
                        self?.listener = nil
                        self?.port = 0
                    }
                    self?.stateLock.unlock()
                    sem.signal()
                default:
                    break
                }
            }

            listener.newConnectionHandler = { [weak self] conn in
                self?.handleConnection(conn)
            }

            listener.start(queue: queue)
            _ = sem.wait(timeout: .now() + 2.0)

            guard startedPort > 0 else {
                listener.cancel()
                return false
            }

            stateLock.lock()
            self.listener = listener
            self.port = startedPort
            self.lanIP = ip
            stateLock.unlock()
            log("Listening on \(ip):\(startedPort)")
            return true
        } catch {
            log("Listener error: \(error.localizedDescription)")
            return false
        }
    }

    func stop() {
        stateLock.lock()
        listener?.cancel()
        listener = nil
        port = 0
        stateLock.unlock()
    }

    func registerSession(
        referer: String?,
        userAgent: String?,
        cookies: String?,
        inlineManifest: String? = nil,
        inlineBaseURL: String? = nil,
        inlineAudioManifest: String? = nil,
        inlineAudioBaseURL: String? = nil,
        audioPlaylistURL: String? = nil
    ) -> String {
        let sid = UUID().uuidString.prefix(8).lowercased()
        var origin: String?
        if let ref = referer, let u = URL(string: ref), let scheme = u.scheme, let host = u.host {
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
            referer: referer,
            origin: origin,
            userAgent: userAgent,
            cookies: cookies,
            inlineManifest: inlineManifest,
            inlineBaseURL: baseURL,
            inlineAudioManifest: inlineAudioManifest,
            inlineAudioBaseURL: audioBase,
            audioPlaylistURL: audioPlaylistURL
        )
        stateLock.unlock()
        return sid
    }

    func inlinePlaylistURL(sessionId: String) -> String? {
        guard let base = baseURLString else { return nil }
        return "\(base)/inline.m3u8?s=\(sessionId)"
    }

    /// `kind`: "m3u8" | "seg_ts" | "seg_fmp4" | "key" | "map" | "vtt" | "media"
    func proxiedURL(for upstreamURL: String, sessionId: String, kind: String = "media") -> String? {
        guard let base = baseURLString else { return nil }
        let encoded = Self.base64URLEncode(Data(upstreamURL.utf8))
        let path: String
        switch kind {
        case "m3u8": path = "/playlist.m3u8"
        case "seg_ts": path = "/segment.ts"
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
        return "\(base)\(path)?s=\(sessionId)&k=\(kind)&u=\(encoded)"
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

        // Serve client-side decrypted inline M3U8 playlists captured from Safari
        let lowerPath = comps.path.lowercased()
        if lowerPath == "/inline.m3u8" || lowerPath == "/inline_video.m3u8" || lowerPath == "/inline_audio.m3u8" {
            stateLock.lock()
            let session = sessions[sid]
            stateLock.unlock()
            guard let session else {
                sendSimple(conn: conn, status: "404 Not Found", body: "Session not found")
                return
            }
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
                guard let aud = session.inlineAudioManifest, !aud.isEmpty else {
                    sendSimple(conn: conn, status: "404 Not Found", body: "Inline audio playlist not found")
                    return
                }
                let base = session.inlineAudioBaseURL ?? session.inlineBaseURL ?? URL(string: "https://localhost/")!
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
                let hasSeparateAudio = (session.inlineAudioManifest?.isEmpty == false) || (session.audioPlaylistURL?.isEmpty == false)
                if hasSeparateAudio, !manifest.contains("#EXT-X-STREAM-INF"), let proxyBase = baseURLString {
                    let audioURI: String
                    if session.inlineAudioManifest?.isEmpty == false {
                        audioURI = "\(proxyBase)/inline_audio.m3u8?s=\(sid)"
                    } else if let extAudio = session.audioPlaylistURL,
                              let proxiedAudio = proxiedURL(for: extAudio, sessionId: sid, kind: "m3u8") {
                        audioURI = proxiedAudio
                    } else {
                        audioURI = ""
                    }
                    let videoURI = "\(proxyBase)/inline_video.m3u8?s=\(sid)"
                    if !audioURI.isEmpty {
                        rewritten = [
                            "#EXTM3U",
                            "#EXT-X-VERSION:6",
                            "#EXT-X-INDEPENDENT-SEGMENTS",
                            "#EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID=\"sc-audio\",NAME=\"Audio\",LANGUAGE=\"und\",DEFAULT=YES,AUTOSELECT=YES,URI=\"\(audioURI)\"",
                            "#EXT-X-STREAM-INF:BANDWIDTH=4500000,AUDIO=\"sc-audio\"",
                            videoURI
                        ].joined(separator: "\n")
                        label = "synthesized A+V master m3u8 (\(rewritten.count)B)"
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
        let pathLower = comps.path.lowercased()
        let urlLower = uString.lowercased()
        let isExplicitBinary = (kind == "seg_ts" || kind == "seg_fmp4" || kind == "key" || kind == "map")
        let isPlaylist = !isExplicitBinary && ((kind == "m3u8") || pathLower.hasSuffix(".m3u8") || urlLower.contains(".m3u8"))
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
                proxyPlaylistWithFallback(url: upstreamURL, sessionId: sid, attemptIdx: 0, conn: conn)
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

    private func currentStrategy(for sid: String) -> HeaderStrategy {
        stateLock.lock()
        let s = sessions[sid]?.winningStrategy ?? .full
        stateLock.unlock()
        return s
    }

    private func setWinningStrategy(_ strategy: HeaderStrategy, for sid: String) {
        stateLock.lock()
        sessions[sid]?.winningStrategy = strategy
        stateLock.unlock()
    }

    private func makeRequest(url: URL, method: String, sessionId: String, strategy: HeaderStrategy, range: String?) -> URLRequest {
        stateLock.lock()
        let session = sessions[sessionId]
        stateLock.unlock()

        var request = URLRequest(url: url)
        request.httpMethod = method
        request.timeoutInterval = 25
        if let range {
            request.setValue(range, forHTTPHeaderField: "Range")
        }
        let ua = (session?.userAgent?.isEmpty == false)
            ? session!.userAgent!
            : "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
        request.setValue(ua, forHTTPHeaderField: "User-Agent")

        switch strategy {
        case .full:
            if let ref = session?.referer, !ref.isEmpty { request.setValue(ref, forHTTPHeaderField: "Referer") }
            if let orig = session?.origin, !orig.isEmpty { request.setValue(orig, forHTTPHeaderField: "Origin") }
            if let ck = session?.cookies, !ck.isEmpty { request.setValue(ck, forHTTPHeaderField: "Cookie") }
        case .noOrigin:
            if let ref = session?.referer, !ref.isEmpty { request.setValue(ref, forHTTPHeaderField: "Referer") }
            if let ck = session?.cookies, !ck.isEmpty { request.setValue(ck, forHTTPHeaderField: "Cookie") }
        case .refererOnly:
            if let ref = session?.referer, !ref.isEmpty { request.setValue(ref, forHTTPHeaderField: "Referer") }
        case .bareUA:
            break
        }
        return request
    }

    /// Tries header strategies in order starting from the session's winning strategy so strict CDNs don't 403.
    private func proxyPlaylistWithFallback(url: URL, sessionId: String, attemptIdx: Int, conn: NWConnection) {
        let baseStrategy = currentStrategy(for: sessionId)
        var order: [HeaderStrategy] = [baseStrategy]
        for s in HeaderStrategy.allCases where s != baseStrategy { order.append(s) }

        guard attemptIdx < order.count else {
            sendSimple(conn: conn, status: "502 Bad Gateway", body: "All upstream playlist header strategies failed")
            return
        }

        let strategy = order[attemptIdx]
        let req = makeRequest(url: url, method: "GET", sessionId: sessionId, strategy: strategy, range: nil)

        let task = URLSession.shared.dataTask(with: req) { [weak self] data, response, error in
            guard let self else { return }
            if let http = response as? HTTPURLResponse {
                if (http.statusCode == 403 || http.statusCode == 401 || http.statusCode == 400) && attemptIdx + 1 < order.count {
                    self.log("m3u8 HTTP \(http.statusCode) with \(strategy) -> retrying \(order[attemptIdx + 1])")
                    self.proxyPlaylistWithFallback(url: url, sessionId: sessionId, attemptIdx: attemptIdx + 1, conn: conn)
                    return
                }
                guard http.statusCode >= 200 && http.statusCode < 300,
                      let data,
                      let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
                    self.log("m3u8 upstream failed: HTTP \(http.statusCode) (\(url.host ?? ""))")
                    self.sendSimple(conn: conn, status: "502 Bad Gateway", body: "Upstream returned HTTP \(http.statusCode)")
                    return
                }

                if !text.contains("#EXTM3U") {
                    let preview = text.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80)
                    if attemptIdx + 1 < order.count {
                        self.log("m3u8 non-EXTM3U (\(preview)) -> retrying \(order[attemptIdx + 1])")
                        self.proxyPlaylistWithFallback(url: url, sessionId: sessionId, attemptIdx: attemptIdx + 1, conn: conn)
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

    private func rewriteM3U8(_ content: String, baseURL: URL, sessionId: String) -> String {
        let lines = content.components(separatedBy: .newlines)
        let uriRegex = try? NSRegularExpression(pattern: #"URI="([^"]+)""#, options: [])
        let usesFMP4 = content.contains("#EXT-X-MAP:")
        let isVODMedia = content.contains("#EXTINF:") && content.contains("#EXT-X-ENDLIST") && !content.contains("#EXT-X-PLAYLIST-TYPE:")
        var insertedPlaylistType = false

        var expectVariantPlaylist = false
        var expectMediaSegment = false

        let out: [String] = lines.map { rawLine in
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return rawLine }

            if trimmed == "#EXTM3U" && isVODMedia && !insertedPlaylistType {
                insertedPlaylistType = true
                return "#EXTM3U\n#EXT-X-PLAYLIST-TYPE:VOD"
            }

            if trimmed.hasPrefix("#") {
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

                // Determine URI kind for tags containing URI="..."
                let tagKind: String
                if trimmed.hasPrefix("#EXT-X-KEY:") {
                    tagKind = "key"
                } else if trimmed.hasPrefix("#EXT-X-MAP:") {
                    tagKind = "map"
                } else if trimmed.hasPrefix("#EXT-X-MEDIA:") || trimmed.hasPrefix("#EXT-X-I-FRAME-STREAM-INF:") {
                    tagKind = "m3u8"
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
                    if let resolved = URL(string: rawURI, relativeTo: baseURL)?.absoluteURL.absoluteString,
                       let proxied = self.proxiedURL(for: resolved, sessionId: sessionId, kind: tagKind) {
                        if let swiftRange = Range(uriRange, in: mutable) {
                            mutable.replaceSubrange(swiftRange, with: proxied)
                        }
                    }
                }
                return mutable
            } else {
                // Non-comment URI line: child variant playlist or media segment!
                // Never classify #EXTINF video segments as subtitles even if a CDN disguises segment URLs as .vtt/.jpg/.html
                let lineLower = trimmed.lowercased()
                let lineKind: String
                if expectVariantPlaylist {
                    lineKind = "m3u8"
                    expectVariantPlaylist = false
                } else if expectMediaSegment {
                    lineKind = usesFMP4 ? "seg_fmp4" : "seg_ts"
                    expectMediaSegment = false
                } else if lineLower.contains(".m3u8") {
                    lineKind = "m3u8"
                } else {
                    lineKind = usesFMP4 ? "seg_fmp4" : "seg_ts"
                }

                if let resolved = URL(string: trimmed, relativeTo: baseURL)?.absoluteURL.absoluteString,
                   let proxied = self.proxiedURL(for: resolved, sessionId: sessionId, kind: lineKind) {
                    return proxied
                }
                return rawLine
            }
        }
        return out.joined(separator: "\n")
    }

    private func proxySubtitleWithFallback(url: URL, sessionId: String, attemptIdx: Int, conn: NWConnection) {
        let baseStrategy = currentStrategy(for: sessionId)
        var order: [HeaderStrategy] = [baseStrategy]
        for s in HeaderStrategy.allCases where s != baseStrategy { order.append(s) }

        guard attemptIdx < order.count else {
            sendSimple(conn: conn, status: "502 Bad Gateway", body: "Subtitle fetch failed")
            return
        }

        let strategy = order[attemptIdx]
        let req = makeRequest(url: url, method: "GET", sessionId: sessionId, strategy: strategy, range: nil)
        let task = URLSession.shared.dataTask(with: req) { [weak self] data, response, error in
            guard let self else { return }
            if let http = response as? HTTPURLResponse {
                if (http.statusCode == 403 || http.statusCode == 401 || http.statusCode == 400) && attemptIdx + 1 < order.count {
                    self.proxySubtitleWithFallback(url: url, sessionId: sessionId, attemptIdx: attemptIdx + 1, conn: conn)
                    return
                }
                guard http.statusCode >= 200 && http.statusCode < 300,
                      let data,
                      let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
                    self.log("Subtitle failed: HTTP \(http.statusCode)")
                    self.sendSimple(conn: conn, status: "502 Bad Gateway", body: "Subtitle HTTP \(http.statusCode)")
                    return
                }

                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                let vtt: String
                if trimmed.hasPrefix("WEBVTT") {
                    vtt = text
                } else if trimmed.contains("[Events]") || trimmed.contains("Dialogue:") {
                    vtt = Self.convertASSToVTT(text)
                } else {
                    vtt = Self.convertSRTToVTT(text)
                }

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

    private func streamBinaryWithFallback(
        url: URL,
        method: String,
        sessionId: String,
        kind: String,
        range: String?,
        attemptIdx: Int,
        conn: NWConnection
    ) {
        let baseStrategy = currentStrategy(for: sessionId)
        var order: [HeaderStrategy] = [baseStrategy]
        for s in HeaderStrategy.allCases where s != baseStrategy { order.append(s) }

        guard attemptIdx < order.count else {
            sendSimple(conn: conn, status: "502 Bad Gateway", body: "All upstream segment header strategies failed")
            return
        }

        let strategy = order[attemptIdx]
        let request = makeRequest(url: url, method: method, sessionId: sessionId, strategy: strategy, range: range)
        let canRetry = attemptIdx + 1 < order.count

        let delegate = StreamingRelayDelegate(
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
                    conn: conn
                )
            },
            log: { [weak self] msg in
                self?.log(msg)
            }
        )

        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        let task = session.dataTask(with: request)
        delegate.session = session
        conn.stateUpdateHandler = { state in
            if case .cancelled = state {
                task.cancel()
                session.invalidateAndCancel()
            } else if case .failed = state {
                task.cancel()
                session.invalidateAndCancel()
            }
        }
        task.resume()
    }

    private func sendAndClose(conn: NWConnection, data: Data) {
        // Send with isComplete: true for a graceful TCP FIN instead of an abrupt TCP RST via immediate cancel()
        conn.send(content: data, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
            self?.queue.asyncAfter(deadline: .now() + 0.15) {
                conn.cancel()
            }
        })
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

    static func convertSRTToVTT(_ srt: String) -> String {
        let normalized = srt
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let pattern = #"(\d{2}:\d{2}:\d{2}),(\d{3})"#
        let converted = normalized.replacingOccurrences(of: pattern, with: "$1.$2", options: .regularExpression)
        return "WEBVTT\n\n" + converted
    }

    static func convertASSToVTT(_ ass: String) -> String {
        let normalized = ass
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var cues: [(start: String, end: String, text: String)] = []
        let tagRegex = try? NSRegularExpression(pattern: #"\{[^}]*\}"#, options: [])
        let drawingTagRegex = try? NSRegularExpression(pattern: #"\\p[1-9]"#, options: [])

        for line in normalized.components(separatedBy: "\n") {
            guard line.hasPrefix("Dialogue:") else { continue }
            let rest = line.dropFirst("Dialogue:".count).trimmingCharacters(in: .whitespaces)
            // ASS Dialogue has 9 commas before Text: Layer,Start,End,Style,Name,MarginL,MarginR,MarginV,Effect,Text
            let parts = rest.split(separator: ",", maxSplits: 9, omittingEmptySubsequences: false)
            guard parts.count == 10 else { continue }
            var text = String(parts[9])
            // Skip ASS vector drawing commands (\p1...\p9) which bloat anime subtitles to 15+ MB!
            if let drawingTagRegex,
               drawingTagRegex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil {
                continue
            }
            let start = formatASSTime(String(parts[1]).trimmingCharacters(in: .whitespaces))
            let end = formatASSTime(String(parts[2]).trimmingCharacters(in: .whitespaces))
            if let tagRegex {
                text = tagRegex.stringByReplacingMatches(in: text, range: NSRange(text.startIndex..., in: text), withTemplate: "")
            }
            text = text
                .replacingOccurrences(of: "\\N", with: "\n")
                .replacingOccurrences(of: "\\n", with: "\n")
                .replacingOccurrences(of: "\\h", with: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty && text.count <= 400 {
                cues.append((start, end, text))
            }
        }

        var out = "WEBVTT\n\n"
        for cue in cues {
            out += "\(cue.start) --> \(cue.end)\n\(cue.text)\n\n"
        }
        return out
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

private final class StreamingRelayDelegate: NSObject, URLSessionDataDelegate {
    let connection: NWConnection
    let kind: String
    let canRetryFallback: Bool
    let queue: DispatchQueue
    let onSuccessStrategy: () -> Void
    let onRetryFallback: (Int) -> Void
    let log: (String) -> Void
    var session: URLSession?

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
        log: @escaping (String) -> Void
    ) {
        self.connection = connection
        self.kind = kind
        self.canRetryFallback = canRetryFallback
        self.queue = queue
        self.onSuccessStrategy = onSuccessStrategy
        self.onRetryFallback = onRetryFallback
        self.log = log
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            connection.cancel()
            return
        }
        if (http.statusCode == 403 || http.statusCode == 401 || http.statusCode == 400) && canRetryFallback {
            didRetry = true
            completionHandler(.cancel)
            session.invalidateAndCancel()
            onRetryFallback(http.statusCode)
            return
        }
        if http.statusCode >= 200 && http.statusCode < 300 {
            onSuccessStrategy()
        } else if http.statusCode >= 400 {
            log("\(kind) upstream HTTP \(http.statusCode)")
        }
        pendingResponse = http
        if dataTask.originalRequest?.httpMethod == "HEAD" {
            sendHeaders(http: http, firstChunk: nil)
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !didRetry else { return }
        if !sentHeaders, let http = pendingResponse {
            // Buffer up to 512 bytes for TS segments so disguised header detection works even on small initial TCP packets
            if kind == "seg_ts" && sniffBuffer.count + data.count < 512 {
                sniffBuffer.append(data)
                return
            }
            var chunk = sniffBuffer
            chunk.append(data)
            sniffBuffer.removeAll(keepingCapacity: false)

            var trimPrefix = 0
            if kind == "seg_ts", chunk.count >= 400, chunk[0] != 0x47 {
                let searchLimit = min(64, chunk.count - 377)
                if searchLimit > 0 {
                    for offset in 1..<searchLimit {
                        if chunk[offset] == 0x47 && chunk[offset + 188] == 0x47 && chunk[offset + 376] == 0x47 {
                            trimPrefix = offset
                            log("Stripped \(offset)B disguised header from TS segment")
                            break
                        }
                    }
                }
            }
            if trimPrefix > 0 {
                chunk = chunk.subdata(in: trimPrefix..<chunk.count)
            }
            sendHeaders(http: http, firstChunk: chunk, trimmedBytes: trimPrefix)
            connection.send(content: chunk, completion: .contentProcessed { _ in })
            return
        }
        connection.send(content: data, completion: .contentProcessed { _ in })
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if didRetry {
            session.finishTasksAndInvalidate()
            return
        }
        let finishGracefully = { [weak self] in
            guard let self else { return }
            self.connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
                guard let self else { return }
                self.queue.asyncAfter(deadline: .now() + 0.15) {
                    self.connection.cancel()
                }
            })
        }

        if !sentHeaders {
            if let http = pendingResponse, error == nil {
                let buffered = sniffBuffer
                sniffBuffer.removeAll(keepingCapacity: false)
                sendHeaders(http: http, firstChunk: buffered.isEmpty ? nil : buffered)
                if !buffered.isEmpty {
                    connection.send(content: buffered, completion: .contentProcessed { _ in })
                }
                finishGracefully()
            } else {
                let errResp = "HTTP/1.1 502 Bad Gateway\r\nAccess-Control-Allow-Origin: *\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(errResp.utf8), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
                    guard let self else { return }
                    self.queue.asyncAfter(deadline: .now() + 0.15) {
                        self.connection.cancel()
                    }
                })
            }
        } else {
            finishGracefully()
        }
        session.finishTasksAndInvalidate()
    }

    private func sendHeaders(http: HTTPURLResponse, firstChunk: Data?, trimmedBytes: Int = 0) {
        guard !sentHeaders else { return }
        sentHeaders = true

        let reason: String
        switch http.statusCode {
        case 200: reason = "OK"
        case 206: reason = "Partial Content"
        case 304: reason = "Not Modified"
        case 403: reason = "Forbidden"
        case 404: reason = "Not Found"
        default: reason = HTTPURLResponse.localizedString(forStatusCode: http.statusCode)
        }

        // Always normalize disguised streaming CDN MIME types for HLS segments (even when AES-128 encrypted!)
        var contentType = http.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream"
        let ctLower = contentType.lowercased()
        let isDisguised = ctLower.hasPrefix("image/") || ctLower.hasPrefix("text/") || ctLower.contains("octet-stream") || ctLower.isEmpty

        if kind == "seg_ts" && isDisguised {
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
        if let clStr = http.value(forHTTPHeaderField: "Content-Length"), let cl = Int(clStr) {
            lines.append("Content-Length: \(max(0, cl - trimmedBytes))")
        }
        if let cr = http.value(forHTTPHeaderField: "Content-Range") {
            lines.append("Content-Range: \(cr)")
        }
        lines.append("")
        lines.append("")

        let headerData = Data(lines.joined(separator: "\r\n").utf8)
        connection.send(content: headerData, completion: .contentProcessed { _ in })
    }
}
