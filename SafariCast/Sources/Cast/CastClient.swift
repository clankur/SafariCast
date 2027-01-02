import Foundation
import Network
import Security

/// Pure-Swift Google CastV2 TLS client supporting both the Default Media Receiver (`CC1AD845`)
/// and the built-in Cast Streaming Audio Mirroring receiver (`85CDB22F`).
final class CastClient {
    static let defaultMediaReceiverAppId = "CC1AD845"
    static let castStreamingAudioAppId   = "85CDB22F"
    static let tcpKeepaliveIdleSeconds: Int = 10
    static let heartbeatIntervalSeconds: TimeInterval = 5.0
    static let statusPollIntervalSeconds: TimeInterval = 2.0
    static let maxMissedHeartbeats: Int = 4

    private let nsConnection = "urn:x-cast:com.google.cast.tp.connection"
    private let nsHeartbeat  = "urn:x-cast:com.google.cast.tp.heartbeat"
    private let nsReceiver   = "urn:x-cast:com.google.cast.receiver"
    private let nsMedia      = "urn:x-cast:com.google.cast.media"
    private let nsWebRTC     = "urn:x-cast:com.google.cast.webrtc"

    private let senderId = "sender-\(Int.random(in: 1000...99999))"
    private let queue = DispatchQueue(label: "com.ankur.safaricast.castclient")

    private var connection: NWConnection?
    private var connectionGeneration: UInt64 = 0
    private var receiveBuffer = Data()
    private var heartbeatTimer: DispatchSourceTimer?
    private var statusPollTimer: DispatchSourceTimer?
    private let requestIdLock = NSLock()
    private var nextRequestId: Int = 1

    private var targetAppId: String = CastClient.defaultMediaReceiverAppId
    private var connectedAppId: String?
    private var appTransportId: String?
    private var appSessionId: String?
    private var currentMediaSessionId: Int = 0
    private var supersededMediaSessionId: Int = 0
    private var pendingLoadRequestId: Int = 0
    private var pendingLoadContentURL: String?
    private var pendingLoad: (() -> Void)?
    private var pendingLoadRetry: (() -> Void)?
    private var pendingSeekTime: Double?
    private var pendingStop: Bool = false
    private var missedHeartbeats: Int = 0
    private var loadInFlightUntil: Date = .distantPast
    private var connectTimeoutWorkItem: DispatchWorkItem?
    private var loadConfirmWorkItem: DispatchWorkItem?

    var onConnectionStateChange: ((Bool, String?) -> Void)?
    var onMediaStatus: ((CastMediaStatus) -> Void)?
    /// Fires on every `RECEIVER_STATUS` containing a `volume` payload, even while media
    /// playback status is fenced or `mediaSessionId == 0`, so TV & device volume stay synced.
    var onReceiverVolume: ((CastVolumeStatus) -> Void)?
    var onLoadError: ((String) -> Void)?
    var onAppTransportReady: ((String, String) -> Void)?
    var onWebRTCMessage: (([String: Any]) -> Void)?
    /// Internal test seam for intercepting outbound CastV2 JSON frames without a live TLS socket.
    var testSendInterceptor: ((_ namespace: String, _ destination: String, _ payload: [String: Any]) -> Void)?
    var onLog: ((String) -> Void)?

    private var latestStatus = CastMediaStatus()
    private var lastLocalIPv4: String?
    private var lastRemoteIPv4: String?

    /// Returns the local Wi-Fi IPv4 address observed on the active Cast TLS connection (if connected).
    var localIPv4Address: String? {
        queue.sync { lastLocalIPv4 }
    }

    /// Returns the remote speaker IPv4 address observed on the active Cast TLS connection (if connected).
    var remoteIPv4Address: String? {
        queue.sync { lastRemoteIPv4 }
    }

    /// True while a Cast TLS connection is either connecting or ready (or intercepted in unit tests).
    var hasActiveConnection: Bool {
        queue.sync { connection != nil || testSendInterceptor != nil }
    }

    func connect(to device: CastDevice, stopPreviousApp: Bool = false) {
        queue.async { [weak self] in
            guard let self else { return }
            // Never send CLOSE to the active media receiver on a reconnect (only send STOP if explicitly switching apps/TVs)
            self.teardownLocked(sendClose: false, stopActiveApp: stopPreviousApp)

            self.connectionGeneration &+= 1
            let gen = self.connectionGeneration

            let tlsOptions = NWProtocolTLS.Options()
            sec_protocol_options_set_verify_block(
                tlsOptions.securityProtocolOptions,
                { _, _, completion in
                    // Chromecast uses a self-signed device certificate on LAN port 8009.
                    completion(true)
                },
                self.queue
            )

            let tcpOptions = NWProtocolTCP.Options()
            tcpOptions.enableKeepalive = true
            tcpOptions.keepaliveIdle = Self.tcpKeepaliveIdleSeconds

            let params = NWParameters(tls: tlsOptions, tcp: tcpOptions)
            let conn = NWConnection(to: device.endpoint, using: params)
            self.connection = conn

            let timeoutWork = DispatchWorkItem { [weak self] in
                guard let self, self.connectionGeneration == gen, self.connection === conn else { return }
                self.handleSocketDropLocked(conn: conn, gen: gen, reason: "Cast connect timed out")
            }
            self.connectTimeoutWorkItem = timeoutWork
            self.queue.asyncAfter(deadline: .now() + 10.0, execute: timeoutWork)

            conn.stateUpdateHandler = { [weak self] state in
                guard let self, self.connectionGeneration == gen else { return }
                switch state {
                case .ready:
                    self.connectTimeoutWorkItem?.cancel()
                    self.connectTimeoutWorkItem = nil
                    self.lastLocalIPv4 = Self.extractIPv4(from: conn.currentPath?.localEndpoint)
                    self.lastRemoteIPv4 = Self.extractIPv4(from: conn.currentPath?.remoteEndpoint)
                        ?? Self.extractIPv4(from: device.endpoint)
                    self.sendJSON(namespace: self.nsConnection, destination: "receiver-0", payload: ["type": "CONNECT"])
                    self.startHeartbeat(gen: gen)
                    self.requestReceiverStatus()
                    self.receiveLoop(conn: conn, gen: gen)
                    DispatchQueue.main.async {
                        self.onConnectionStateChange?(true, nil)
                    }
                case .failed(let error):
                    self.handleSocketDropLocked(conn: conn, gen: gen, reason: error.localizedDescription)
                case .waiting(let error):
                    self.log("Cast connection waiting: \(error.localizedDescription)")
                case .cancelled:
                    self.handleSocketDropLocked(conn: conn, gen: gen, reason: nil)
                default:
                    break
                }
            }

            conn.start(queue: self.queue)
        }
    }

    private func handleSocketDropLocked(conn: NWConnection, gen: UInt64, reason: String?) {
        guard connectionGeneration == gen, connection === conn else { return }
        connectTimeoutWorkItem?.cancel()
        connectTimeoutWorkItem = nil
        cleanupTimers()
        conn.stateUpdateHandler = nil
        conn.cancel()
        connection = nil
        lastLocalIPv4 = nil
        lastRemoteIPv4 = nil
        connectedAppId = nil
        appTransportId = nil
        appSessionId = nil
        currentMediaSessionId = 0
        supersededMediaSessionId = 0
        pendingLoadRequestId = 0
        pendingLoadContentURL = nil
        pendingLoad = nil
        pendingLoadRetry = nil
        loadInFlightUntil = .distantPast
        receiveBuffer.removeAll()
        DispatchQueue.main.async {
            self.onConnectionStateChange?(false, reason)
        }
    }

    func disconnect(stopActiveApp: Bool = false) {
        // Capture self strongly for this one-shot teardown so replacing a CastClient reference
        // immediately after disconnect(stopActiveApp: true) still flushes STOP / CLOSE on `queue`.
        queue.async {
            self.teardownLocked(sendClose: true, stopActiveApp: stopActiveApp)
        }
    }

    private func teardownLocked(sendClose: Bool, stopActiveApp: Bool = false) {
        connectionGeneration &+= 1
        let oldConn = connection
        let oldSid = appSessionId
        let oldTid = appTransportId
        cleanupTimers()
        connection = nil
        lastLocalIPv4 = nil
        lastRemoteIPv4 = nil
        targetAppId = Self.defaultMediaReceiverAppId
        connectedAppId = nil
        appTransportId = nil
        appSessionId = nil
        currentMediaSessionId = 0
        supersededMediaSessionId = 0
        pendingLoadRequestId = 0
        pendingLoadContentURL = nil
        pendingLoad = nil
        pendingLoadRetry = nil
        loadInFlightUntil = .distantPast
        pendingSeekTime = nil
        pendingStop = false
        receiveBuffer.removeAll()
        latestStatus = CastMediaStatus()

        guard let conn = oldConn else { return }
        conn.stateUpdateHandler = nil

        if stopActiveApp, let sid = oldSid {
            let stopPayload: [String: Any] = [
                "type": "STOP",
                "sessionId": sid,
                "requestId": takeRequestId()
            ]
            if let jsonData = try? JSONSerialization.data(withJSONObject: stopPayload),
               let jsonStr = String(data: jsonData, encoding: .utf8) {
                let msg = CastMessage(
                    sourceId: senderId,
                    destinationId: "receiver-0",
                    namespace: nsReceiver,
                    payloadType: 0,
                    payloadUtf8: jsonStr
                )
                conn.send(content: msg.framed(), completion: .contentProcessed { _ in
                    conn.cancel()
                })
                return
            }
        } else if sendClose {
            if let tid = oldTid {
                sendJSON(on: conn, namespace: nsConnection, destination: tid, payload: ["type": "CLOSE"])
            }
            sendJSON(on: conn, namespace: nsConnection, destination: "receiver-0", payload: ["type": "CLOSE"])
        }
        conn.cancel()
    }

    /// Launches Google's built-in Cast Streaming Audio Mirroring receiver (`85CDB22F`)
    /// and notifies `onAppTransportReady` once its transport channel is connected.
    func launchCastStreamingAudio() {
        queue.async { [weak self] in
            guard let self else { return }
            self.pendingStop = false
            self.pendingLoad = nil
            self.pendingLoadRetry = nil
            self.loadConfirmWorkItem?.cancel()
            self.loadConfirmWorkItem = nil
            self.supersededMediaSessionId = 0
            self.pendingLoadRequestId = 0
            self.pendingLoadContentURL = nil
            self.loadInFlightUntil = .distantPast
            self.targetAppId = Self.castStreamingAudioAppId
            self.statusPollTimer?.cancel()
            self.statusPollTimer = nil

            if self.connectedAppId == Self.castStreamingAudioAppId,
               let tid = self.appTransportId,
               let sid = self.appSessionId {
                DispatchQueue.main.async {
                    self.onAppTransportReady?(Self.castStreamingAudioAppId, tid)
                }
                _ = sid
                return
            }

            if self.connectedAppId != Self.castStreamingAudioAppId {
                self.connectedAppId = nil
                self.appTransportId = nil
                self.appSessionId = nil
                self.currentMediaSessionId = 0
            }

            self.sendJSON(
                namespace: self.nsReceiver,
                destination: "receiver-0",
                payload: [
                    "type": "LAUNCH",
                    "appId": Self.castStreamingAudioAppId,
                    "requestId": self.takeRequestId()
                ]
            )
        }
    }

    /// Sends a JSON message on `urn:x-cast:com.google.cast.webrtc` to the active Cast Streaming transport.
    func sendWebRTCJSON(_ payload: [String: Any]) {
        queue.async { [weak self] in
            guard let self, let tid = self.appTransportId else {
                self?.log("sendWebRTCJSON dropped: no active transportId")
                return
            }
            self.sendJSON(namespace: self.nsWebRTC, destination: tid, payload: payload)
        }
    }

    func loadMedia(
        contentURL: String,
        contentType: String,
        title: String,
        subtitle: String? = nil,
        artworkURL: String? = nil,
        subtitles: [(id: Int, url: String, label: String, language: String)],
        subtitleStyle: [String: Any]? = nil,
        startTime: Double = 0,
        streamType: String = "BUFFERED",
        hlsSegmentFormat: String? = nil,
        hlsVideoSegmentFormat: String? = nil
    ) {
        queue.async { [weak self] in
            guard let self else { return }
            self.targetAppId = Self.defaultMediaReceiverAppId
            self.pendingStop = false
            self.loadConfirmWorkItem?.cancel()
            self.loadConfirmWorkItem = nil
            let gen = self.connectionGeneration

            func makePerformLoad(allowRelaunchOnClose: Bool) -> (() -> Void) {
                return { [weak self] in
                    guard let self, self.connectionGeneration == gen, let tid = self.appTransportId else { return }
                    // Remember the previous mediaSessionId so stale polls / IDLE(INTERRUPTED) from the
                    // outgoing video are fenced off until the new video's MEDIA_STATUS arrives.
                    if self.currentMediaSessionId != 0 {
                        self.supersededMediaSessionId = self.currentMediaSessionId
                    }
                    self.currentMediaSessionId = 0
                    self.pendingSeekTime = nil
                    self.latestStatus.audioTracks = []
                    self.latestStatus.activeTrackIds = []
                    let isLive = (streamType.uppercased() == "LIVE")
                    var metadata: [String: Any]
                    if isLive {
                        metadata = [
                            "metadataType": 3, // MusicTrackMediaMetadata — clean audio display on TVs & Nest Hubs
                            "title": title,
                            "artist": subtitle ?? "Live over Wi-Fi • SafariCast"
                        ]
                    } else {
                        metadata = [
                            "metadataType": 0,
                            "title": title
                        ]
                        if let subtitle, !subtitle.isEmpty {
                            metadata["subtitle"] = subtitle
                        }
                    }
                    if let art = artworkURL, !art.isEmpty {
                        metadata["images"] = [["url": art]]
                    }
                    var media: [String: Any] = [
                        "contentId": contentURL,
                        "contentType": contentType,
                        "streamType": streamType,
                        "metadata": metadata
                    ]
                    if let hlsSegmentFormat, !hlsSegmentFormat.isEmpty {
                        media["hlsSegmentFormat"] = hlsSegmentFormat
                    }
                    if let hlsVideoSegmentFormat, !hlsVideoSegmentFormat.isEmpty {
                        media["hlsVideoSegmentFormat"] = hlsVideoSegmentFormat
                    }
                    var activeIds: [Int] = []
                    media["textTrackStyle"] = subtitleStyle ?? SubtitleStylePreset.cinema.castTextTrackStyle()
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
                        activeIds = [subtitles[0].id]
                    }

                    let reqId = self.takeRequestId()
                    var payload: [String: Any] = [
                        "type": "LOAD",
                        "requestId": reqId,
                        "media": media,
                        "autoplay": true
                    ]
                    if !isLive {
                        payload["currentTime"] = startTime
                    }
                    if !activeIds.isEmpty {
                        payload["activeTrackIds"] = activeIds
                    }
                    self.pendingLoadRequestId = reqId
                    self.pendingLoadContentURL = contentURL
                    self.loadInFlightUntil = Date().addingTimeInterval(6.0)
                    self.pendingLoadRetry = allowRelaunchOnClose ? makePerformLoad(allowRelaunchOnClose: false) : nil
                    self.sendJSON(namespace: self.nsMedia, destination: tid, payload: payload)
                    self.startStatusPolling(gen: gen)

                    // If CC1AD845 silently exited without sending CLOSE, verify receiver status after 3.5s
                    // so RECEIVER_STATUS can trigger an automatic relaunch with pendingLoadRetry.
                    self.loadConfirmWorkItem?.cancel()
                    let confirmWork = DispatchWorkItem { [weak self] in
                        guard let self,
                              self.connectionGeneration == gen,
                              self.pendingLoadRequestId == reqId,
                              self.pendingLoadRetry != nil else { return }
                        self.requestReceiverStatus()
                    }
                    self.loadConfirmWorkItem = confirmWork
                    self.queue.asyncAfter(deadline: .now() + 3.5, execute: confirmWork)
                }
            }

            if self.connectedAppId == Self.defaultMediaReceiverAppId, self.appTransportId != nil {
                makePerformLoad(allowRelaunchOnClose: true)()
            } else {
                if self.connectedAppId != Self.defaultMediaReceiverAppId {
                    self.connectedAppId = nil
                    self.appTransportId = nil
                    self.appSessionId = nil
                    self.currentMediaSessionId = 0
                }
                self.pendingLoad = makePerformLoad(allowRelaunchOnClose: false)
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

    func play() { sendMediaCommand(type: "PLAY") }
    func pause() { sendMediaCommand(type: "PAUSE") }

    func stop() {
        queue.async { [weak self] in
            guard let self else { return }
            self.loadConfirmWorkItem?.cancel()
            self.loadConfirmWorkItem = nil
            self.pendingLoad = nil
            self.pendingLoadRetry = nil
            self.supersededMediaSessionId = 0
            self.pendingLoadRequestId = 0
            self.pendingLoadContentURL = nil
            self.loadInFlightUntil = .distantPast
            self.pendingSeekTime = nil
            var sent = false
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
                sent = true
            }
            if let sid = self.appSessionId {
                self.pendingStop = false
                self.sendJSON(
                    namespace: self.nsReceiver,
                    destination: "receiver-0",
                    payload: [
                        "type": "STOP",
                        "sessionId": sid,
                        "requestId": self.takeRequestId()
                    ]
                )
                self.connectedAppId = nil
                self.appTransportId = nil
                self.appSessionId = nil
                self.currentMediaSessionId = 0
                DispatchQueue.main.async { self.onLog?("[Cast] Stop sent") }
            } else {
                // Socket just reconnected or RECEIVER_STATUS hasn't arrived yet — queue STOP until we have sessionId
                self.pendingStop = true
                if self.connection != nil {
                    self.requestReceiverStatus()
                }
                DispatchQueue.main.async {
                    self.onLog?(sent ? "[Cast] Media STOP sent (waiting on receiver session)" : "[Cast] Stop queued (waiting for receiver session)")
                }
            }
        }
    }

    @discardableResult
    func refreshReceiverStatus() -> Int {
        let reqId = takeRequestId()
        queue.async { [weak self] in
            guard let self else { return }
            self.sendJSON(
                namespace: self.nsReceiver,
                destination: "receiver-0",
                payload: ["type": "GET_STATUS", "requestId": reqId]
            )
        }
        return reqId
    }

    func refreshMediaStatus() {
        queue.async { [weak self] in
            self?.requestMediaStatus()
        }
    }

    func seek(to seconds: Double) {
        let target = max(0, seconds)
        queue.async { [weak self] in
            guard let self else { return }
            guard let tid = self.appTransportId else {
                self.pendingSeekTime = target
                self.requestReceiverStatus()
                DispatchQueue.main.async { self.onLog?("[Cast] Seek queued (waiting for receiver session)") }
                return
            }
            guard self.currentMediaSessionId != 0 else {
                self.pendingSeekTime = target
                self.requestMediaStatus()
                DispatchQueue.main.async { self.onLog?("[Cast] Seek queued (waiting for mediaSessionId)") }
                return
            }
            self.sendSeekLocked(to: target, transportId: tid, mediaSessionId: self.currentMediaSessionId)
        }
    }

    private func sendSeekLocked(to target: Double, transportId tid: String, mediaSessionId sid: Int) {
        let gen = self.connectionGeneration
        let rounded = (target * 10).rounded() / 10
        self.sendJSON(
            namespace: self.nsMedia,
            destination: tid,
            payload: [
                "type": "SEEK",
                "mediaSessionId": sid,
                "currentTime": rounded,
                "resumeState": "UNCHANGED",
                "requestId": self.takeRequestId()
            ]
        )
        DispatchQueue.main.async { self.onLog?("[Cast] Seek -> \(Int(rounded))s (sid=\(sid))") }
        self.queue.asyncAfter(deadline: .now() + 0.6) { [weak self] in
            guard let self, self.connectionGeneration == gen else { return }
            self.requestMediaStatus()
        }
    }

    @discardableResult
    func setVolume(_ level: Double, muted: Bool? = nil) -> Int {
        let reqId = takeRequestId()
        queue.async { [weak self] in
            guard let self else { return }
            let clamped = CastVolumeStatus.cleanFloat32Noise(level)
            var volumePayload: [String: Any] = ["level": clamped]
            if let muted {
                volumePayload["muted"] = muted
            }
            self.sendJSON(
                namespace: self.nsReceiver,
                destination: "receiver-0",
                payload: [
                    "type": "SET_VOLUME",
                    "volume": volumePayload,
                    "requestId": reqId
                ]
            )
        }
        return reqId
    }

    @discardableResult
    func setMuted(_ muted: Bool) -> Int {
        let reqId = takeRequestId()
        queue.async { [weak self] in
            guard let self else { return }
            self.sendJSON(
                namespace: self.nsReceiver,
                destination: "receiver-0",
                payload: [
                    "type": "SET_VOLUME",
                    "volume": ["muted": muted],
                    "requestId": reqId
                ]
            )
        }
        return reqId
    }

    func setActiveTracks(_ trackIds: [Int], style: [String: Any]? = nil) {
        queue.async { [weak self] in
            guard let self, let tid = self.appTransportId, self.currentMediaSessionId != 0 else { return }
            let gen = self.connectionGeneration
            var payload: [String: Any] = [
                "type": "EDIT_TRACKS_INFO",
                "mediaSessionId": self.currentMediaSessionId,
                "activeTrackIds": trackIds,
                "requestId": self.takeRequestId()
            ]
            if let style {
                payload["textTrackStyle"] = style
            }
            self.sendJSON(
                namespace: self.nsMedia,
                destination: tid,
                payload: payload
            )
            self.queue.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self, self.connectionGeneration == gen else { return }
                self.requestMediaStatus()
            }
        }
    }

    func setActiveSubtitles(_ trackIds: [Int], style: [String: Any]? = nil) {
        setActiveTracks(trackIds, style: style)
    }

    func updateSubtitleStyle(_ style: [String: Any]) {
        queue.async { [weak self] in
            guard let self, let tid = self.appTransportId, self.currentMediaSessionId != 0 else { return }
            var payload: [String: Any] = [
                "type": "EDIT_TRACKS_INFO",
                "mediaSessionId": self.currentMediaSessionId,
                "textTrackStyle": style,
                "requestId": self.takeRequestId()
            ]
            if !self.latestStatus.activeTrackIds.isEmpty {
                payload["activeTrackIds"] = self.latestStatus.activeTrackIds
            }
            self.sendJSON(
                namespace: self.nsMedia,
                destination: tid,
                payload: payload
            )
        }
    }

    // MARK: - Internal

    private func takeRequestId() -> Int {
        requestIdLock.lock()
        defer { requestIdLock.unlock() }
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
        if let interceptor = testSendInterceptor {
            interceptor(namespace, destination, payload)
            return
        }
        guard let conn = connection else { return }
        sendJSON(on: conn, namespace: namespace, destination: destination, payload: payload)
    }

    /// Internal test seam for injecting an inbound CastV2 JSON message on the client's serial queue.
    func injectIncomingMessageForTesting(
        namespace: String,
        sourceId: String = "receiver-0",
        payload: [String: Any]
    ) {
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let jsonStr = String(data: data, encoding: .utf8) else { return }
        queue.sync {
            let msg = CastMessage(
                sourceId: sourceId,
                destinationId: senderId,
                namespace: namespace,
                payloadType: 0,
                payloadUtf8: jsonStr
            )
            handleMessage(msg, gen: connectionGeneration)
        }
    }

    /// Flushes any queued operations on the CastClient serial queue (for unit tests).
    func flushQueueForTesting() {
        queue.sync {}
    }

    private func sendJSON(on conn: NWConnection, namespace: String, destination: String, payload: [String: Any]) {
        guard let jsonData = try? JSONSerialization.data(withJSONObject: payload),
              let jsonStr = String(data: jsonData, encoding: .utf8) else { return }
        let msg = CastMessage(
            sourceId: senderId,
            destinationId: destination,
            namespace: namespace,
            payloadType: 0,
            payloadUtf8: jsonStr
        )
        let gen = self.connectionGeneration
        conn.send(content: msg.framed(), completion: .contentProcessed { [weak self] error in
            guard let self, let error else { return }
            self.handleSocketDropLocked(conn: conn, gen: gen, reason: error.localizedDescription)
        })
    }

    private func startHeartbeat(gen: UInt64) {
        heartbeatTimer?.cancel()
        missedHeartbeats = 0
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + Self.heartbeatIntervalSeconds, repeating: Self.heartbeatIntervalSeconds)
        timer.setEventHandler { [weak self] in
            guard let self, self.connectionGeneration == gen else { return }
            self.missedHeartbeats += 1
            if self.missedHeartbeats > Self.maxMissedHeartbeats, let conn = self.connection {
                self.handleSocketDropLocked(conn: conn, gen: gen, reason: "Cast heartbeat timeout")
                return
            }
            self.sendJSON(namespace: self.nsHeartbeat, destination: "receiver-0", payload: ["type": "PING"])
        }
        heartbeatTimer = timer
        timer.resume()
    }

    private func startStatusPolling(gen: UInt64) {
        statusPollTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1.5, repeating: Self.statusPollIntervalSeconds)
        timer.setEventHandler { [weak self] in
            guard let self, self.connectionGeneration == gen else { return }
            self.requestMediaStatus()
            // Also poll receiver-0 GET_STATUS so Google TVs that omit unsolicited RECEIVER_STATUS
            // broadcasts (e.g. TV remote / CEC volume changes) still converge within 2 seconds.
            self.requestReceiverStatus()
        }
        statusPollTimer = timer
        timer.resume()
    }

    private func cleanupTimers() {
        connectTimeoutWorkItem?.cancel()
        connectTimeoutWorkItem = nil
        loadConfirmWorkItem?.cancel()
        loadConfirmWorkItem = nil
        heartbeatTimer?.cancel()
        heartbeatTimer = nil
        statusPollTimer?.cancel()
        statusPollTimer = nil
    }

    private func receiveLoop(conn: NWConnection, gen: UInt64) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self, self.connectionGeneration == gen else { return }
            if let data, !data.isEmpty {
                self.receiveBuffer.append(data)
                self.drainFrames(gen: gen)
            }
            if isComplete || error != nil {
                self.handleSocketDropLocked(conn: conn, gen: gen, reason: error?.localizedDescription ?? "Peer closed connection")
                return
            }
            self.receiveLoop(conn: conn, gen: gen)
        }
    }

    private func drainFrames(gen: UInt64) {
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
                handleMessage(message, gen: gen)
            }
        }
    }

    private func handleMessage(_ msg: CastMessage, gen: UInt64) {
        guard connectionGeneration == gen,
              let utf8 = msg.payloadUtf8,
              let data = utf8.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = json["type"] as? String else { return }

        missedHeartbeats = 0

        switch msg.namespace {
        case nsConnection:
            if type == "CLOSE" {
                if msg.sourceId == "receiver-0" {
                    if let conn = self.connection {
                        handleSocketDropLocked(conn: conn, gen: gen, reason: "Peer closed connection")
                    }
                } else if let tid = appTransportId, msg.sourceId == tid {
                    loadConfirmWorkItem?.cancel()
                    loadConfirmWorkItem = nil
                    statusPollTimer?.cancel()
                    statusPollTimer = nil
                    connectedAppId = nil
                    appTransportId = nil
                    appSessionId = nil
                    currentMediaSessionId = 0
                    supersededMediaSessionId = 0
                    if let retryLoad = pendingLoadRetry {
                        pendingLoadRetry = nil
                        pendingLoad = retryLoad
                        log("Receiver transport closed during LOAD — relaunching Default Media Receiver")
                        sendJSON(
                            namespace: nsReceiver,
                            destination: "receiver-0",
                            payload: [
                                "type": "LAUNCH",
                                "appId": Self.defaultMediaReceiverAppId,
                                "requestId": takeRequestId()
                            ]
                        )
                    } else {
                        requestReceiverStatus()
                    }
                }
            }

        case nsHeartbeat:
            if type == "PING" {
                sendJSON(namespace: nsHeartbeat, destination: msg.sourceId, payload: ["type": "PONG"])
            }

        case nsReceiver:
            if type == "RECEIVER_STATUS", let status = json["status"] as? [String: Any] {
                let msgRequestId = (json["requestId"] as? NSNumber)?.intValue ?? 0
                var volumeSnapshot: CastVolumeStatus?
                if let volume = status["volume"] as? [String: Any] {
                    let rawStep = (volume["stepInterval"] as? NSNumber)?.doubleValue
                    if let rawStep {
                        latestStatus.volumeStepInterval = CastVolumeStatus.normalizedStepInterval(rawStep)
                    }
                    if let level = (volume["level"] as? NSNumber)?.doubleValue {
                        latestStatus.volumeLevel = CastVolumeStatus.cleanFloat32Noise(level)
                    }
                    if let muted = volume["muted"] as? Bool {
                        latestStatus.isMuted = muted
                    }
                    if let controlTypeRaw = volume["controlType"] as? String {
                        latestStatus.volumeControlType = CastVolumeControlType(rawValue: controlTypeRaw.lowercased()) ?? .unknown
                    }
                    latestStatus.hasReceivedVolume = true
                    volumeSnapshot = CastVolumeStatus(
                        level: latestStatus.volumeLevel,
                        isMuted: latestStatus.isMuted,
                        stepInterval: latestStatus.volumeStepInterval,
                        controlType: latestStatus.volumeControlType,
                        isKnown: true,
                        requestId: msgRequestId,
                        hasReportedStepInterval: rawStep != nil
                    )
                }
                if let apps = status["applications"] as? [[String: Any]],
                   let app = apps.first(where: { ($0["appId"] as? String) == self.targetAppId }),
                   let tid = app["transportId"] as? String {
                    let isNew = (appTransportId != tid || connectedAppId != self.targetAppId)
                    let activeAppId = self.targetAppId
                    connectedAppId = activeAppId
                    appTransportId = tid
                    appSessionId = app["sessionId"] as? String
                    if isNew {
                        sendJSON(namespace: nsConnection, destination: tid, payload: ["type": "CONNECT"])
                        if activeAppId == Self.defaultMediaReceiverAppId {
                            startStatusPolling(gen: gen)
                        }
                    }
                    if self.pendingStop, let sid = self.appSessionId {
                        self.pendingStop = false
                        self.sendJSON(
                            namespace: self.nsReceiver,
                            destination: "receiver-0",
                            payload: [
                                "type": "STOP",
                                "sessionId": sid,
                                "requestId": self.takeRequestId()
                            ]
                        )
                        self.connectedAppId = nil
                        self.appTransportId = nil
                        self.appSessionId = nil
                        self.currentMediaSessionId = 0
                        DispatchQueue.main.async { self.onLog?("[Cast] Queued stop executed") }
                    } else if activeAppId == Self.castStreamingAudioAppId {
                        if isNew {
                            DispatchQueue.main.async {
                                self.onAppTransportReady?(activeAppId, tid)
                            }
                        }
                    } else if let load = pendingLoad {
                        pendingLoad = nil
                        load()
                    } else if isNew {
                        requestMediaStatus()
                    }
                } else {
                    if self.pendingStop {
                        self.pendingStop = false
                        if let apps = status["applications"] as? [[String: Any]],
                           let anySid = apps.first?["sessionId"] as? String {
                            self.sendJSON(
                                namespace: self.nsReceiver,
                                destination: "receiver-0",
                                payload: [
                                    "type": "STOP",
                                    "sessionId": anySid,
                                    "requestId": self.takeRequestId()
                                ]
                            )
                            DispatchQueue.main.async { self.onLog?("[Cast] Queued stop executed (active app)") }
                        } else {
                            DispatchQueue.main.async { self.onLog?("[Cast] Receiver already idle") }
                        }
                    }
                    connectedAppId = nil
                    appTransportId = nil
                    appSessionId = nil
                    currentMediaSessionId = 0
                    supersededMediaSessionId = 0
                    if let retryLoad = pendingLoadRetry, pendingLoad == nil {
                        loadConfirmWorkItem?.cancel()
                        loadConfirmWorkItem = nil
                        pendingLoadRetry = nil
                        pendingLoad = retryLoad
                        log("Default Media Receiver exited during LOAD — relaunching")
                        sendJSON(
                            namespace: nsReceiver,
                            destination: "receiver-0",
                            payload: [
                                "type": "LAUNCH",
                                "appId": Self.defaultMediaReceiverAppId,
                                "requestId": takeRequestId()
                            ]
                        )
                    } else {
                        latestStatus.mediaSessionId = 0
                        latestStatus.playerState = .idle
                    }
                }
                if let volumeSnapshot {
                    DispatchQueue.main.async {
                        self.onReceiverVolume?(volumeSnapshot)
                    }
                }
                // Only emit status from RECEIVER_STATUS when the receiver app is genuinely no longer
                // running, Cast Streaming Audio (85CDB22F) is active (for hardware volume sync), or
                // no dedicated onReceiverVolume consumer is attached. Avoid re-emitting stale
                // MEDIA_STATUS timestamps every 2s during active CC1AD845 playback.
                let shouldEmitMediaStatusFromReceiver =
                    (appTransportId == nil && pendingLoad == nil)
                    || targetAppId == Self.castStreamingAudioAppId
                    || (currentMediaSessionId != 0 && onReceiverVolume == nil)
                if shouldEmitMediaStatusFromReceiver {
                    let snapshot = latestStatus
                    DispatchQueue.main.async {
                        self.onMediaStatus?(snapshot)
                    }
                }
            }

        case nsMedia:
            if type == "MEDIA_STATUS", let statuses = json["status"] as? [[String: Any]] {
                let msgRequestId = (json["requestId"] as? NSNumber)?.intValue ?? 0
                if let first = statuses.first {
                    let incomingSid = (first["mediaSessionId"] as? NSNumber)?.intValue ?? 0
                    // Fence off stale polls and IDLE(INTERRUPTED/CANCELLED) teardown notices from the
                    // previous video while a replacement LOAD is still in flight (including after a fresh
                    // reconnect where currentMediaSessionId started at 0).
                    if Date() < loadInFlightUntil, msgRequestId != pendingLoadRequestId {
                        if supersededMediaSessionId != 0 && incomingSid == supersededMediaSessionId {
                            return
                        }
                        let incomingState = (first["playerState"] as? String)?.uppercased()
                        let incomingIdleReason = (first["idleReason"] as? String)?.uppercased()
                        if incomingState == "IDLE" && (incomingIdleReason == "INTERRUPTED" || incomingIdleReason == "CANCELLED" || incomingIdleReason == nil) {
                            return
                        }
                        if let expectedURL = pendingLoadContentURL,
                           let incomingMedia = first["media"] as? [String: Any],
                           let incomingURL = incomingMedia["contentId"] as? String,
                           incomingURL != expectedURL {
                            if incomingSid != 0 {
                                supersededMediaSessionId = incomingSid
                            }
                            return
                        }
                    }
                    loadConfirmWorkItem?.cancel()
                    loadConfirmWorkItem = nil
                    loadInFlightUntil = .distantPast
                    supersededMediaSessionId = 0
                    pendingLoadRequestId = 0
                    pendingLoadContentURL = nil
                    pendingLoadRetry = nil
                    if let sid = (first["mediaSessionId"] as? NSNumber)?.intValue {
                        currentMediaSessionId = sid
                        latestStatus.mediaSessionId = sid
                        if let queuedSeek = pendingSeekTime, let tid = appTransportId {
                            pendingSeekTime = nil
                            sendSeekLocked(to: queuedSeek, transportId: tid, mediaSessionId: sid)
                        }
                    }
                    if let stateStr = first["playerState"] as? String {
                        latestStatus.playerState = CastPlayerState(rawValue: stateStr) ?? .unknown
                    }
                    if let cur = (first["currentTime"] as? NSNumber)?.doubleValue {
                        latestStatus.currentTime = cur
                    }
                    if let media = first["media"] as? [String: Any] {
                        if let dur = (media["duration"] as? NSNumber)?.doubleValue {
                            latestStatus.duration = dur
                        }
                        if let rawTracks = media["tracks"] as? [[String: Any]] {
                            let parsedAudio: [CastAudioTrack] = rawTracks.compactMap { t in
                                guard let tType = (t["type"] as? String)?.uppercased(), tType == "AUDIO",
                                      let tid = (t["trackId"] as? NSNumber)?.intValue else { return nil }
                                let name = (t["name"] as? String) ?? ""
                                let lang = t["language"] as? String
                                return CastAudioTrack(id: tid, name: name, language: lang)
                            }
                            latestStatus.audioTracks = parsedAudio
                        }
                    }
                    if let tracks = first["activeTrackIds"] as? [NSNumber] {
                        latestStatus.activeTrackIds = tracks.map { $0.intValue }
                    } else if let tracks = first["activeTrackIds"] as? [Int] {
                        latestStatus.activeTrackIds = tracks
                    }
                    latestStatus.idleReason = first["idleReason"] as? String
                } else {
                    // Suppress transient empty status while LOAD is still in flight
                    if Date() < loadInFlightUntil {
                        return
                    }
                    currentMediaSessionId = 0
                    latestStatus.mediaSessionId = 0
                    latestStatus.playerState = .idle
                    latestStatus.idleReason = nil
                }
                let snapshot = latestStatus
                DispatchQueue.main.async {
                    self.onMediaStatus?(snapshot)
                }
            } else if type == "LOAD_FAILED" || type == "INVALID_REQUEST" || type == "ERROR" {
                let reason = (json["reason"] as? String) ?? type
                let code = (json["detailedErrorCode"] as? NSNumber)?.intValue
                let rawSnippet = String(utf8.prefix(200))
                let fullReason = code != nil ? "\(type): \(reason) (code \(code!)) — \(rawSnippet)" : "\(type): \(reason) — \(rawSnippet)"
                if type == "LOAD_FAILED" {
                    self.loadConfirmWorkItem?.cancel()
                    self.loadConfirmWorkItem = nil
                    self.loadInFlightUntil = .distantPast
                    self.supersededMediaSessionId = 0
                    self.pendingLoadRequestId = 0
                    self.pendingLoadContentURL = nil
                    self.pendingLoadRetry = nil
                }
                if type == "INVALID_REQUEST" && reason == "INVALID_MEDIA_SESSION_ID" {
                    self.currentMediaSessionId = 0
                    self.requestMediaStatus()
                    DispatchQueue.main.async { self.onLog?("[Cast] \(fullReason)") }
                    return
                }
                DispatchQueue.main.async {
                    if type == "ERROR" {
                        self.onLog?("[Cast] \(fullReason)")
                    } else {
                        self.onLoadError?(fullReason)
                    }
                }
            }

        case nsWebRTC:
            DispatchQueue.main.async {
                self.onWebRTCMessage?(json)
            }

        default:
            break
        }
    }

    private func log(_ msg: String) {
        DispatchQueue.main.async { [weak self] in
            self?.onLog?("[Cast] \(msg)")
        }
    }

    private static func extractIPv4(from endpoint: NWEndpoint?) -> String? {
        guard case .hostPort(let host, _) = endpoint else { return nil }
        switch host {
        case .ipv4(let addr):
            let s = addr.debugDescription
            // Strip optional interface suffix like "192.168.4.24%en0"
            return s.split(separator: "%").first.map(String.init)
        case .name(let name, _):
            let clean = name.split(separator: "%").first.map(String.init) ?? name
            var sinAddr = in_addr()
            if inet_pton(AF_INET, clean, &sinAddr) == 1 {
                return clean
            }
            return nil
        default:
            return nil
        }
    }
}
