import Foundation
import Network
import Security

/// Pure-Swift Google CastV2 TLS client targeting the Default Media Receiver (`CC1AD845`).
final class CastClient {
    static let defaultMediaReceiverAppId = "CC1AD845"

    private let nsConnection = "urn:x-cast:com.google.cast.tp.connection"
    private let nsHeartbeat  = "urn:x-cast:com.google.cast.tp.heartbeat"
    private let nsReceiver   = "urn:x-cast:com.google.cast.receiver"
    private let nsMedia      = "urn:x-cast:com.google.cast.media"

    private let senderId = "sender-\(Int.random(in: 1000...99999))"
    private let queue = DispatchQueue(label: "com.ankur.safaricast.castclient")

    private var connection: NWConnection?
    private var receiveBuffer = Data()
    private var heartbeatTimer: DispatchSourceTimer?
    private var statusPollTimer: DispatchSourceTimer?
    private var nextRequestId: Int = 1

    private var appTransportId: String?
    private var appSessionId: String?
    private var currentMediaSessionId: Int = 0
    private var pendingLoad: (() -> Void)?

    var onConnectionStateChange: ((Bool, String?) -> Void)?
    var onMediaStatus: ((CastMediaStatus) -> Void)?
    var onLoadError: ((String) -> Void)?

    private var latestStatus = CastMediaStatus()

    func connect(to device: CastDevice) {
        disconnect()

        let tlsOptions = NWProtocolTLS.Options()
        sec_protocol_options_set_verify_block(
            tlsOptions.securityProtocolOptions,
            { _, _, completion in
                // Chromecast uses a self-signed device certificate on LAN port 8009.
                completion(true)
            },
            queue
        )

        let tcpOptions = NWProtocolTCP.Options()
        tcpOptions.enableKeepalive = true
        tcpOptions.keepaliveIdle = 10

        let params = NWParameters(tls: tlsOptions, tcp: tcpOptions)
        let conn = NWConnection(to: device.endpoint, using: params)
        self.connection = conn

        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.sendJSON(namespace: self.nsConnection, destination: "receiver-0", payload: ["type": "CONNECT"])
                self.startHeartbeat()
                self.requestReceiverStatus()
                self.receiveLoop()
                DispatchQueue.main.async {
                    self.onConnectionStateChange?(true, nil)
                }
            case .failed(let error):
                self.cleanupTimers()
                DispatchQueue.main.async {
                    self.onConnectionStateChange?(false, error.localizedDescription)
                }
            case .cancelled:
                self.cleanupTimers()
                DispatchQueue.main.async {
                    self.onConnectionStateChange?(false, nil)
                }
            default:
                break
            }
        }

        conn.start(queue: queue)
    }

    func disconnect() {
        queue.async { [weak self] in
            guard let self else { return }
            if let tid = self.appTransportId {
                self.sendJSON(namespace: self.nsConnection, destination: tid, payload: ["type": "CLOSE"])
            }
            self.sendJSON(namespace: self.nsConnection, destination: "receiver-0", payload: ["type": "CLOSE"])
            self.cleanupTimers()
            self.connection?.cancel()
            self.connection = nil
            self.appTransportId = nil
            self.appSessionId = nil
            self.currentMediaSessionId = 0
            self.pendingLoad = nil
            self.receiveBuffer.removeAll()
        }
    }

    func loadMedia(
        contentURL: String,
        contentType: String,
        title: String,
        subtitles: [(id: Int, url: String, label: String, language: String)],
        startTime: Double = 0
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            let performLoad = { [weak self] in
                guard let self, let tid = self.appTransportId else { return }
                var media: [String: Any] = [
                    "contentId": contentURL,
                    "contentType": contentType,
                    "streamType": "BUFFERED",
                    "metadata": [
                        "metadataType": 0,
                        "title": title
                    ]
                ]
                var activeIds: [Int] = []
                if !subtitles.isEmpty {
                    let tracks: [[String: Any]] = subtitles.map { sub in
                        [
                            "trackId": sub.id,
                            "type": "TEXT",
                            "subtype": "SUBTITLES",
                            "trackContentId": sub.url,
                            "trackContentType": "text/vtt",
                            "name": sub.label,
                            "language": sub.language
                        ]
                    }
                    media["tracks"] = tracks
                    media["textTrackStyle"] = [
                        "backgroundColor": "#00000099",
                        "foregroundColor": "#FFFFFFFF",
                        "edgeType": "OUTLINE",
                        "edgeColor": "#000000FF",
                        "fontScale": 1.0
                    ]
                    activeIds = [subtitles[0].id]
                }

                var payload: [String: Any] = [
                    "type": "LOAD",
                    "requestId": self.takeRequestId(),
                    "media": media,
                    "autoplay": true,
                    "currentTime": startTime
                ]
                if !activeIds.isEmpty {
                    payload["activeTrackIds"] = activeIds
                }
                self.sendJSON(namespace: self.nsMedia, destination: tid, payload: payload)
                self.startStatusPolling()
            }

            if self.appTransportId != nil {
                performLoad()
            } else {
                self.pendingLoad = performLoad
                self.sendJSON(
                    namespace: self.nsReceiver,
                    destination: "receiver-0",
                    payload: [
                        "type": "LAUNCH",
                        "appId": Self.defaultMediaReceiverAppId,
                        "requestId": self.takeRequestId()
                    ]
                )
            }
        }
    }

    func play() {
        sendMediaCommand(type: "PLAY")
    }

    func pause() {
        sendMediaCommand(type: "PAUSE")
    }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            if let tid = self.appTransportId, self.currentMediaSessionId != 0 {
                self.sendJSON(
                    namespace: self.nsMedia,
                    destination: tid,
                    payload: [
                        "type": "STOP",
                        "mediaSessionId": self.currentMediaSessionId,
                        "requestId": self.takeRequestId()
                    ]
                )
            }
            if let sid = self.appSessionId {
                self.sendJSON(
                    namespace: self.nsReceiver,
                    destination: "receiver-0",
                    payload: [
                        "type": "STOP",
                        "sessionId": sid,
                        "requestId": self.takeRequestId()
                    ]
                )
            }
        }
    }

    func seek(to seconds: Double) {
        queue.async { [weak self] in
            guard let self, let tid = self.appTransportId, self.currentMediaSessionId != 0 else { return }
            self.sendJSON(
                namespace: self.nsMedia,
                destination: tid,
                payload: [
                    "type": "SEEK",
                    "mediaSessionId": self.currentMediaSessionId,
                    "currentTime": max(0, seconds),
                    "requestId": self.takeRequestId()
                ]
            )
        }
    }

    func setVolume(_ level: Double) {
        queue.async { [weak self] in
            guard let self else { return }
            let clamped = min(1.0, max(0.0, level))
            self.sendJSON(
                namespace: self.nsReceiver,
                destination: "receiver-0",
                payload: [
                    "type": "SET_VOLUME",
                    "volume": ["level": clamped],
                    "requestId": self.takeRequestId()
                ]
            )
        }
    }

    func setMuted(_ muted: Bool) {
        queue.async { [weak self] in
            guard let self else { return }
            self.sendJSON(
                namespace: self.nsReceiver,
                destination: "receiver-0",
                payload: [
                    "type": "SET_VOLUME",
                    "volume": ["muted": muted],
                    "requestId": self.takeRequestId()
                ]
            )
        }
    }

    func setActiveSubtitles(_ trackIds: [Int]) {
        queue.async { [weak self] in
            guard let self, let tid = self.appTransportId, self.currentMediaSessionId != 0 else { return }
            self.sendJSON(
                namespace: self.nsMedia,
                destination: tid,
                payload: [
                    "type": "EDIT_TRACKS_INFO",
                    "mediaSessionId": self.currentMediaSessionId,
                    "activeTrackIds": trackIds,
                    "requestId": self.takeRequestId()
                ]
            )
        }
    }

    // MARK: - Internal

    private func takeRequestId() -> Int {
        let id = nextRequestId
        nextRequestId += 1
        return id
    }

    private func sendMediaCommand(type: String) {
        queue.async { [weak self] in
            guard let self, let tid = self.appTransportId, self.currentMediaSessionId != 0 else { return }
            self.sendJSON(
                namespace: self.nsMedia,
                destination: tid,
                payload: [
                    "type": type,
                    "mediaSessionId": self.currentMediaSessionId,
                    "requestId": self.takeRequestId()
                ]
            )
        }
    }

    private func requestReceiverStatus() {
        sendJSON(
            namespace: nsReceiver,
            destination: "receiver-0",
            payload: ["type": "GET_STATUS", "requestId": takeRequestId()]
        )
    }

    private func requestMediaStatus() {
        guard let tid = appTransportId else { return }
        sendJSON(
            namespace: nsMedia,
            destination: tid,
            payload: ["type": "GET_STATUS", "requestId": takeRequestId()]
        )
    }

    private func sendJSON(namespace: String, destination: String, payload: [String: Any]) {
        guard let conn = connection,
              let jsonData = try? JSONSerialization.data(withJSONObject: payload),
              let jsonStr = String(data: jsonData, encoding: .utf8) else { return }
        let msg = CastMessage(
            sourceId: senderId,
            destinationId: destination,
            namespace: namespace,
            payloadType: 0,
            payloadUtf8: jsonStr
        )
        conn.send(content: msg.framed(), completion: .contentProcessed { _ in })
    }

    private func startHeartbeat() {
        heartbeatTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.sendJSON(namespace: self.nsHeartbeat, destination: "receiver-0", payload: ["type": "PING"])
        }
        heartbeatTimer = timer
        timer.resume()
    }

    private func startStatusPolling() {
        statusPollTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1.5, repeating: 2.0)
        timer.setEventHandler { [weak self] in
            self?.requestMediaStatus()
        }
        statusPollTimer = timer
        timer.resume()
    }

    private func cleanupTimers() {
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
        statusPollTimer?.cancel()
        statusPollTimer = nil
    }

    private func receiveLoop() {
        connection?.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            if let data, !data.isEmpty {
                self.receiveBuffer.append(data)
                self.drainFrames()
            }
            if isComplete || error != nil {
                return
            }
            self.receiveLoop()
        }
    }

    private func drainFrames() {
        while receiveBuffer.count >= 4 {
            let len = receiveBuffer.prefix(4).withUnsafeBytes { ptr -> Int in
                Int(UInt32(bigEndian: ptr.load(as: UInt32.self)))
            }
            guard len > 0 && len < 10_000_000 else {
                receiveBuffer.removeAll()
                return
            }
            guard receiveBuffer.count >= 4 + len else { return }
            let body = receiveBuffer.subdata(in: 4..<(4 + len))
            receiveBuffer.removeSubrange(0..<(4 + len))
            if let message = CastMessage.decode(body) {
                handleMessage(message)
            }
        }
    }

    private func handleMessage(_ msg: CastMessage) {
        guard let utf8 = msg.payloadUtf8,
              let data = utf8.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else { return }

        switch msg.namespace {
        case nsHeartbeat:
            if type == "PING" {
                sendJSON(namespace: nsHeartbeat, destination: msg.sourceId, payload: ["type": "PONG"])
            }

        case nsReceiver:
            if type == "RECEIVER_STATUS", let status = json["status"] as? [String: Any] {
                if let volume = status["volume"] as? [String: Any] {
                    if let level = volume["level"] as? Double { latestStatus.volumeLevel = level }
                    if let muted = volume["muted"] as? Bool { latestStatus.isMuted = muted }
                }
                if let apps = status["applications"] as? [[String: Any]],
                   let app = apps.first(where: { ($0["appId"] as? String) == Self.defaultMediaReceiverAppId }),
                   let tid = app["transportId"] as? String {
                    let isNew = (appTransportId != tid)
                    appTransportId = tid
                    appSessionId = app["sessionId"] as? String
                    if isNew {
                        sendJSON(namespace: nsConnection, destination: tid, payload: ["type": "CONNECT"])
                        startStatusPolling()
                    }
                    if let load = pendingLoad {
                        pendingLoad = nil
                        load()
                    } else if isNew {
                        requestMediaStatus()
                    }
                } else {
                    appTransportId = nil
                    appSessionId = nil
                }
                let snapshot = latestStatus
                DispatchQueue.main.async {
                    self.onMediaStatus?(snapshot)
                }
            }

        case nsMedia:
            if type == "MEDIA_STATUS", let statuses = json["status"] as? [[String: Any]] {
                if let first = statuses.first {
                    if let sid = first["mediaSessionId"] as? Int {
                        currentMediaSessionId = sid
                        latestStatus.mediaSessionId = sid
                    }
                    if let stateStr = first["playerState"] as? String {
                        latestStatus.playerState = CastPlayerState(rawValue: stateStr) ?? .unknown
                    }
                    if let cur = first["currentTime"] as? Double {
                        latestStatus.currentTime = cur
                    }
                    if let media = first["media"] as? [String: Any],
                       let dur = media["duration"] as? Double {
                        latestStatus.duration = dur
                    }
                    if let tracks = first["activeTrackIds"] as? [Int] {
                        latestStatus.activeTrackIds = tracks
                    }
                    latestStatus.idleReason = first["idleReason"] as? String
                } else {
                    latestStatus.playerState = .idle
                }
                let snapshot = latestStatus
                DispatchQueue.main.async {
                    self.onMediaStatus?(snapshot)
                }
            } else if type == "LOAD_FAILED" || type == "INVALID_REQUEST" {
                let reason = (json["reason"] as? String) ?? type
                DispatchQueue.main.async {
                    self.onLoadError?(reason)
                }
            }

        default:
            break
        }
    }
}
