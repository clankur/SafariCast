import Foundation
import Network
import Darwin

/// Lightweight local HTTP/1.1 reverse proxy on the device's Wi-Fi LAN IP.
/// Rewrites HLS (.m3u8) playlists & keys, converts .srt -> .vtt, injects Referer/Origin/Cookie/User-Agent,
/// adds permissive CORS headers, and streams binary media chunks without buffering full files in RAM.
final class LocalMediaProxy {
    struct SessionHeaders {
        let referer: String?
        let origin: String?
        let userAgent: String?
        let cookies: String?
    }

    private let queue = DispatchQueue(label: "com.ankur.safaricast.proxy", attributes: .concurrent)
    private let stateLock = NSLock()
    private var listener: NWListener?
    private var sessions: [String: SessionHeaders] = [:]

    private(set) var port: UInt16 = 0
    private(set) var lanIP: String?

    var baseURLString: String? {
        guard let ip = lanIP, port > 0 else { return nil }
        return "http://\(ip):\(port)"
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
        guard let ip = Self.currentWiFiIPv4() else { return false }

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
            return true
        } catch {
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

    func registerSession(referer: String?, userAgent: String?, cookies: String?) -> String {
        let sid = UUID().uuidString.prefix(8).lowercased()
        var origin: String?
        if let ref = referer, let u = URL(string: ref), let scheme = u.scheme, let host = u.host {
            if let port = u.port {
                origin = "\(scheme)://\(host):\(port)"
            } else {
                origin = "\(scheme)://\(host)"
            }
        }
        stateLock.lock()
        sessions[sid] = SessionHeaders(referer: referer, origin: origin, userAgent: userAgent, cookies: cookies)
        stateLock.unlock()
        return sid
    }

    func proxiedURL(for upstreamURL: String, sessionId: String, forceExtension: String? = nil) -> String? {
        guard let base = baseURLString else { return nil }
        let encoded = Self.base64URLEncode(Data(upstreamURL.utf8))
        let suffix: String
        if let ext = forceExtension {
            suffix = "/stream.\(ext)"
        } else if upstreamURL.lowercased().contains(".m3u8") {
            suffix = "/playlist.m3u8"
        } else if upstreamURL.lowercased().contains(".vtt") || upstreamURL.lowercased().contains(".srt") {
            suffix = "/subtitles.vtt"
        } else {
            suffix = "/media"
        }
        return "\(base)\(suffix)?s=\(sessionId)&u=\(encoded)"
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
            conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })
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
              let sid = qItems.first(where: { $0.name == "s" })?.value,
              let uEncoded = qItems.first(where: { $0.name == "u" })?.value,
              let uData = Self.base64URLDecode(uEncoded),
              let uString = String(data: uData, encoding: .utf8),
              let upstreamURL = URL(string: uString) else {
            sendSimple(conn: conn, status: "400 Bad Request", body: "Missing proxy parameters")
            return
        }

        stateLock.lock()
        let session = sessions[sid]
        stateLock.unlock()

        var request = URLRequest(url: upstreamURL)
        request.httpMethod = (method == "HEAD") ? "HEAD" : "GET"
        request.timeoutInterval = 30
        if let range = reqHeaders["range"] {
            request.setValue(range, forHTTPHeaderField: "Range")
        }
        if let ua = session?.userAgent, !ua.isEmpty {
            request.setValue(ua, forHTTPHeaderField: "User-Agent")
        } else {
            request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1", forHTTPHeaderField: "User-Agent")
        }
        if let ref = session?.referer, !ref.isEmpty {
            request.setValue(ref, forHTTPHeaderField: "Referer")
        }
        if let orig = session?.origin, !orig.isEmpty {
            request.setValue(orig, forHTTPHeaderField: "Origin")
        }
        if let ck = session?.cookies, !ck.isEmpty {
            request.setValue(ck, forHTTPHeaderField: "Cookie")
        }

        let pathLower = comps.path.lowercased()
        let urlLower = uString.lowercased()
        let isPlaylist = pathLower.hasSuffix(".m3u8") || urlLower.contains(".m3u8")
        let isSubtitle = pathLower.hasSuffix(".vtt") || urlLower.contains(".srt") || urlLower.contains(".vtt")

        if isPlaylist && method != "HEAD" {
            proxyPlaylist(request: request, sessionId: sid, conn: conn)
        } else if isSubtitle && method != "HEAD" {
            proxySubtitle(request: request, isSRT: urlLower.contains(".srt"), conn: conn)
        } else {
            streamBinary(request: request, conn: conn)
        }
    }

    private func proxyPlaylist(request: URLRequest, sessionId: String, conn: NWConnection) {
        let task = URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            guard let self else { return }
            guard error == nil, let data, let http = response as? HTTPURLResponse,
                  let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
                self.sendSimple(conn: conn, status: "502 Bad Gateway", body: "Upstream playlist fetch failed")
                return
            }

            let baseURL = http.url ?? request.url!
            let rewritten = self.rewriteM3U8(text, baseURL: baseURL, sessionId: sessionId)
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
            conn.send(content: payload, completion: .contentProcessed { _ in conn.cancel() })
        }
        task.resume()
    }

    private func rewriteM3U8(_ content: String, baseURL: URL, sessionId: String) -> String {
        let lines = content.components(separatedBy: .newlines)
        let uriRegex = try? NSRegularExpression(pattern: #"URI="([^"]+)""#, options: [])

        let out: [String] = lines.map { rawLine in
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return rawLine }

            if trimmed.hasPrefix("#") {
                // Rewrite URI="..." inside #EXT-X-KEY, #EXT-X-MAP, #EXT-X-MEDIA, #EXT-X-I-FRAME-STREAM-INF
                guard let regex = uriRegex else { return rawLine }
                let nsLine = rawLine as NSString
                let matches = regex.matches(in: rawLine, range: NSRange(location: 0, length: nsLine.length))
                guard !matches.isEmpty else { return rawLine }

                var mutable = rawLine
                for match in matches.reversed() {
                    let uriRange = match.range(at: 1)
                    let rawURI = nsLine.substring(with: uriRange)
                    if let resolved = URL(string: rawURI, relativeTo: baseURL)?.absoluteURL.absoluteString,
                       let proxied = self.proxiedURL(for: resolved, sessionId: sessionId) {
                        if let swiftRange = Range(uriRange, in: mutable) {
                            mutable.replaceSubrange(swiftRange, with: proxied)
                        }
                    }
                }
                return mutable
            } else {
                // Direct segment or child playlist URI line
                if let resolved = URL(string: trimmed, relativeTo: baseURL)?.absoluteURL.absoluteString,
                   let proxied = self.proxiedURL(for: resolved, sessionId: sessionId) {
                    return proxied
                }
                return rawLine
            }
        }
        return out.joined(separator: "\n")
    }

    private func proxySubtitle(request: URLRequest, isSRT: Bool, conn: NWConnection) {
        let task = URLSession.shared.dataTask(with: request) { [weak self] data, _, error in
            guard let self else { return }
            guard error == nil, let data,
                  let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1) else {
                self.sendSimple(conn: conn, status: "502 Bad Gateway", body: "Subtitle fetch failed")
                return
            }

            let vtt: String
            if isSRT || !text.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("WEBVTT") {
                vtt = Self.convertSRTToVTT(text)
            } else {
                vtt = text
            }
            let bodyData = Data(vtt.utf8)
            let headers = [
                "HTTP/1.1 200 OK",
                "Content-Type: text/vtt; charset=utf-8",
                "Content-Length: \(bodyData.count)",
                "Access-Control-Allow-Origin: *",
                "Connection: close",
                "", ""
            ].joined(separator: "\r\n")
            var payload = Data(headers.utf8)
            payload.append(bodyData)
            conn.send(content: payload, completion: .contentProcessed { _ in conn.cancel() })
        }
        task.resume()
    }

    private func streamBinary(request: URLRequest, conn: NWConnection) {
        let delegate = StreamingRelayDelegate(connection: conn)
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
        conn.send(content: data, completion: .contentProcessed { _ in conn.cancel() })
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
    var session: URLSession?
    private var sentHeaders = false
    private var pendingResponse: HTTPURLResponse?

    init(connection: NWConnection) {
        self.connection = connection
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
        pendingResponse = http
        if dataTask.originalRequest?.httpMethod == "HEAD" {
            sendHeaders(http: http, firstChunk: nil)
        }
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        if !sentHeaders, let http = pendingResponse {
            sendHeaders(http: http, firstChunk: data)
        }
        connection.send(content: data, completion: .contentProcessed { _ in })
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if !sentHeaders {
            if let http = pendingResponse, error == nil {
                sendHeaders(http: http, firstChunk: nil)
                connection.send(content: nil, isComplete: true, completion: .contentProcessed { [weak self] _ in
                    self?.connection.cancel()
                })
            } else {
                let errResp = "HTTP/1.1 502 Bad Gateway\r\nAccess-Control-Allow-Origin: *\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(errResp.utf8), completion: .contentProcessed { [weak self] _ in
                    self?.connection.cancel()
                })
            }
        } else {
            connection.send(content: nil, isComplete: true, completion: .contentProcessed { [weak self] _ in
                self?.connection.cancel()
            })
        }
        session.finishTasksAndInvalidate()
    }

    private func sendHeaders(http: HTTPURLResponse, firstChunk: Data?) {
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

        // Fix disguised streaming CDN MIME types (e.g. .ts segments served as image/jpeg or octet-stream)
        var contentType = (http.value(forHTTPHeaderField: "Content-Type") ?? "application/octet-stream")
        let ctLower = contentType.lowercased()
        if let chunk = firstChunk, chunk.count >= 4 {
            let isDisguised = ctLower.hasPrefix("image/") || ctLower.contains("octet-stream") || ctLower.hasPrefix("text/plain")
            if isDisguised {
                let b = [UInt8](chunk.prefix(8))
                if b[0] == 0x47 && (chunk.count < 189 || chunk[188] == 0x47) {
                    contentType = "video/mp2t"
                } else if b.count >= 8 && b[4] == 0x66 && b[5] == 0x74 && b[6] == 0x79 && b[7] == 0x70 {
                    contentType = "video/mp4"
                }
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
        if let cl = http.value(forHTTPHeaderField: "Content-Length") {
            lines.append("Content-Length: \(cl)")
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
