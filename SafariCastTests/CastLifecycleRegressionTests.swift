import XCTest
import Network
@testable import SafariCast

/// Regression guards ensuring PR #2 background throttling / aggressive socket teardowns
/// do not sneak back in and break screen-lock or app-switch casting.
final class CastLifecycleRegressionTests: XCTestCase {

    func testCastClientKeepAliveAndHeartbeatConstantsMatchProvenBaseline() {
        // v1.3.0 baseline: 10s TCP keepalive idle (Darwin defaults for interval/count),
        // 5s CastV2 PING heartbeat, 2s media status poll.
        XCTAssertEqual(CastClient.tcpKeepaliveIdleSeconds, 10)
        XCTAssertEqual(CastClient.heartbeatIntervalSeconds, 5.0)
        XCTAssertEqual(CastClient.statusPollIntervalSeconds, 2.0)
        XCTAssertEqual(CastClient.maxMissedHeartbeats, 4)
    }

    func testCastDiscoveryIncludesPeerToPeer() {
        XCTAssertTrue(CastDiscovery.defaultIncludePeerToPeer)
    }

    func testLocalMediaProxyKeepsFiveSegmentLookaheadAndBindsLoopback() {
        let proxy = LocalMediaProxy()
        defer { proxy.stop() }

        XCTAssertEqual(proxy.prefetchAheadCount, 5, "PR #2 regression: lookahead prefetch must remain 5 segments")
        XCTAssertTrue(proxy.startIfNeeded(allowLoopbackFallback: true))
        XCTAssertGreaterThan(proxy.port, 0)
        XCTAssertNotNil(proxy.baseURLString)
    }

    func testLocalMediaProxyHostClassificationBlocksUnsafeLoopbackAndMetadataHosts() {
        XCTAssertEqual(LocalMediaProxy.classifyHost("169.254.169.254"), .loopbackOrMeta)
        XCTAssertEqual(LocalMediaProxy.classifyHost("127.0.0.1"), .loopbackOrMeta)
        XCTAssertEqual(LocalMediaProxy.classifyHost("localhost"), .loopbackOrMeta)
        XCTAssertEqual(LocalMediaProxy.classifyHost("192.168.4.52"), .privateLAN)
        XCTAssertEqual(LocalMediaProxy.classifyHost("fetch8.flixcloud.cc"), .publicInternet)

        XCTAssertFalse(LocalMediaProxy.isAllowedUpstreamURL(URL(string: "http://169.254.169.254/latest/meta-data")!, allowPrivateLAN: true))
        XCTAssertFalse(LocalMediaProxy.isAllowedUpstreamURL(URL(string: "http://192.168.4.52:8096/stream.m3u8")!, allowPrivateLAN: false))
        XCTAssertTrue(LocalMediaProxy.isAllowedUpstreamURL(URL(string: "http://192.168.4.52:8096/stream.m3u8")!, allowPrivateLAN: true))
        XCTAssertTrue(LocalMediaProxy.isAllowedUpstreamURL(URL(string: "https://fetch8.flixcloud.cc/video.m3u8")!, allowPrivateLAN: false))
    }

    func testSubtitleStylePresetsUseValidCastCSSValues() {
        for preset in SubtitleStylePreset.allCases {
            let style = preset.castTextTrackStyle(fontScale: 1.0)
            XCTAssertEqual(style["fontFamily"] as? String, "sans-serif", "Cast Default Receiver expects CSS 'sans-serif', not 'SANS_SERIF'")
            XCTAssertEqual(style["fontGenericFamily"] as? String, "SANS_SERIF")
        }
        let classicBox = SubtitleStylePreset.classicBox.castTextTrackStyle()
        XCTAssertEqual(classicBox["windowType"] as? String, "ROUNDED_CORNERS")
        XCTAssertNotEqual(classicBox["windowColor"] as? String, "#00000000", "Soft Box preset must paint a visible translucent windowColor")
    }

    // MARK: - Video Overwrite & Receiver Recovery Regressions (PR #8)

    private func establishActiveDefaultMediaSession(
        on client: CastClient,
        transportId: String,
        sessionId: String,
        mediaSessionId: Int
    ) {
        client.injectIncomingMessageForTesting(
            namespace: "urn:x-cast:com.google.cast.receiver",
            payload: [
                "type": "RECEIVER_STATUS",
                "status": [
                    "applications": [[
                        "appId": CastClient.defaultMediaReceiverAppId,
                        "transportId": transportId,
                        "sessionId": sessionId
                    ]]
                ]
            ]
        )
        client.injectIncomingMessageForTesting(
            namespace: "urn:x-cast:com.google.cast.media",
            sourceId: transportId,
            payload: [
                "type": "MEDIA_STATUS",
                "requestId": 0,
                "status": [[
                    "mediaSessionId": mediaSessionId,
                    "playerState": "PLAYING",
                    "currentTime": 420.0,
                    "media": ["duration": 1440.0]
                ]]
            ]
        )
    }

    func testCastClientFencesStaleMediaStatusAndInterruptedFromSupersededSession() {
        let client = CastClient()
        var sentMessages: [(ns: String, dest: String, type: String)] = []
        client.testSendInterceptor = { ns, dest, payload in
            sentMessages.append((ns, dest, (payload["type"] as? String) ?? ""))
        }

        // Video 1 is actively playing on mediaSessionId 10
        establishActiveDefaultMediaSession(on: client, transportId: "tid-1", sessionId: "sess-1", mediaSessionId: 10)
        let drainSetup = expectation(description: "Drain main queue after setup")
        DispatchQueue.main.async { drainSetup.fulfill() }
        wait(for: [drainSetup], timeout: 2.0)
        sentMessages.removeAll()

        var receivedStatuses: [CastMediaStatus] = []
        client.onMediaStatus = { status in
            receivedStatuses.append(status)
        }

        // Cast Video 2 over Video 1
        client.loadMedia(
            contentURL: "https://cdn.example/ep2.m3u8",
            contentType: "application/x-mpegurl",
            title: "Episode 2",
            subtitles: []
        )
        client.flushQueueForTesting()
        XCTAssertTrue(sentMessages.contains(where: { $0.dest == "tid-1" && $0.type == "LOAD" }))

        // In-flight poll & IDLE(INTERRUPTED) teardown from Video 1 (sid=10) must be fenced off
        client.injectIncomingMessageForTesting(
            namespace: "urn:x-cast:com.google.cast.media",
            sourceId: "tid-1",
            payload: [
                "type": "MEDIA_STATUS",
                "requestId": 0,
                "status": [[
                    "mediaSessionId": 10,
                    "playerState": "PLAYING",
                    "currentTime": 450.0
                ]]
            ]
        )
        client.injectIncomingMessageForTesting(
            namespace: "urn:x-cast:com.google.cast.media",
            sourceId: "tid-1",
            payload: [
                "type": "MEDIA_STATUS",
                "requestId": 0,
                "status": [[
                    "mediaSessionId": 10,
                    "playerState": "IDLE",
                    "idleReason": "INTERRUPTED",
                    "currentTime": 450.0
                ]]
            ]
        )

        let drain1 = expectation(description: "Drain main queue after stale statuses")
        DispatchQueue.main.async { drain1.fulfill() }
        wait(for: [drain1], timeout: 2.0)
        XCTAssertTrue(receivedStatuses.isEmpty, "Stale PLAYING/INTERRUPTED statuses from superseded mediaSessionId must be ignored")

        // New Video 2 status (mediaSessionId 11) must be delivered cleanly
        client.injectIncomingMessageForTesting(
            namespace: "urn:x-cast:com.google.cast.media",
            sourceId: "tid-1",
            payload: [
                "type": "MEDIA_STATUS",
                "requestId": 0,
                "status": [[
                    "mediaSessionId": 11,
                    "playerState": "BUFFERING",
                    "currentTime": 0.0
                ]]
            ]
        )

        let drain2 = expectation(description: "Drain main queue after new status")
        DispatchQueue.main.async { drain2.fulfill() }
        wait(for: [drain2], timeout: 2.0)
        XCTAssertEqual(receivedStatuses.count, 1)
        XCTAssertEqual(receivedStatuses.first?.mediaSessionId, 11)
        XCTAssertEqual(receivedStatuses.first?.playerState, .buffering)
    }

    func testCastClientRelaunchesReceiverWhenTransportClosesDuringLoad() {
        let client = CastClient()
        var sentMessages: [(ns: String, dest: String, type: String, contentId: String?)] = []
        client.testSendInterceptor = { ns, dest, payload in
            let media = payload["media"] as? [String: Any]
            sentMessages.append((ns, dest, (payload["type"] as? String) ?? "", media?["contentId"] as? String))
        }

        // Stale receiver transport from previous video
        establishActiveDefaultMediaSession(on: client, transportId: "tid-stale", sessionId: "sess-old", mediaSessionId: 7)
        sentMessages.removeAll()

        client.loadMedia(
            contentURL: "https://cdn.example/new-video.m3u8",
            contentType: "application/x-mpegurl",
            title: "New Video",
            subtitles: []
        )
        client.flushQueueForTesting()
        XCTAssertTrue(sentMessages.contains(where: { $0.dest == "tid-stale" && $0.type == "LOAD" }))

        // Receiver responds with CLOSE on nsConnection because the old app session ended
        client.injectIncomingMessageForTesting(
            namespace: "urn:x-cast:com.google.cast.tp.connection",
            sourceId: "tid-stale",
            payload: ["type": "CLOSE"]
        )
        XCTAssertTrue(
            sentMessages.contains(where: { $0.dest == "receiver-0" && $0.type == "LAUNCH" }),
            "Transport CLOSE during in-flight LOAD must trigger LAUNCH of Default Media Receiver"
        )

        // Chromecast finishes relaunching CC1AD845 on a new transportId
        client.injectIncomingMessageForTesting(
            namespace: "urn:x-cast:com.google.cast.receiver",
            sourceId: "receiver-0",
            payload: [
                "type": "RECEIVER_STATUS",
                "status": [
                    "applications": [[
                        "appId": CastClient.defaultMediaReceiverAppId,
                        "sessionId": "sess-fresh",
                        "transportId": "tid-fresh"
                    ]]
                ]
            ]
        )
        XCTAssertTrue(
            sentMessages.contains(where: {
                $0.dest == "tid-fresh" && $0.type == "LOAD" && $0.contentId == "https://cdn.example/new-video.m3u8"
            }),
            "Pending LOAD must automatically replay onto the relaunched receiver transport"
        )

        // Relaunched CC1AD845 may reuse the same mediaSessionId (e.g. 7) — it must NOT be fenced off!
        let drainBeforeRelaunch = expectation(description: "Drain prior main-queue statuses before relaunch check")
        DispatchQueue.main.async { drainBeforeRelaunch.fulfill() }
        wait(for: [drainBeforeRelaunch], timeout: 2.0)

        var relaunchedStatuses: [CastMediaStatus] = []
        client.onMediaStatus = { relaunchedStatuses.append($0) }
        client.injectIncomingMessageForTesting(
            namespace: "urn:x-cast:com.google.cast.media",
            sourceId: "tid-fresh",
            payload: [
                "type": "MEDIA_STATUS",
                "requestId": 0,
                "status": [[
                    "mediaSessionId": 7,
                    "playerState": "PLAYING",
                    "currentTime": 0.5,
                    "media": ["contentId": "https://cdn.example/new-video.m3u8", "duration": 600.0]
                ]]
            ]
        )
        let drain = expectation(description: "Drain main queue after relaunched status")
        DispatchQueue.main.async { drain.fulfill() }
        wait(for: [drain], timeout: 2.0)
        XCTAssertEqual(relaunchedStatuses.count, 1, "New video on relaunched CC1AD845 reusing mediaSessionId must not be fenced")
        XCTAssertEqual(relaunchedStatuses.first?.playerState, .playing)
    }

    func testCastClientFencesStaleVideoAfterFreshReconnectWhereCurrentMediaSessionWasZero() {
        let client = CastClient()
        var sentMessages: [(ns: String, dest: String, type: String)] = []
        client.testSendInterceptor = { ns, dest, payload in
            sentMessages.append((ns, dest, (payload["type"] as? String) ?? ""))
        }

        var receivedStatuses: [CastMediaStatus] = []
        client.onMediaStatus = { receivedStatuses.append($0) }

        // Fresh reconnect: CastClient has currentMediaSessionId == 0 and queues LOAD for Video 2
        client.loadMedia(
            contentURL: "https://cdn.example/video-2.m3u8",
            contentType: "application/x-mpegurl",
            title: "Video 2",
            subtitles: []
        )
        client.flushQueueForTesting()

        // RECEIVER_STATUS attaches to existing CC1AD845 transport (still playing Video 1) and fires pendingLoad
        client.injectIncomingMessageForTesting(
            namespace: "urn:x-cast:com.google.cast.receiver",
            payload: [
                "type": "RECEIVER_STATUS",
                "status": [
                    "applications": [[
                        "appId": CastClient.defaultMediaReceiverAppId,
                        "transportId": "tid-existing",
                        "sessionId": "sess-existing"
                    ]]
                ]
            ]
        )
        XCTAssertTrue(sentMessages.contains(where: { $0.dest == "tid-existing" && $0.type == "LOAD" }))

        // Stale Video 1 PLAYING status (different contentId), follow-up poll without media, and IDLE(INTERRUPTED) must all be fenced!
        client.injectIncomingMessageForTesting(
            namespace: "urn:x-cast:com.google.cast.media",
            sourceId: "tid-existing",
            payload: [
                "type": "MEDIA_STATUS",
                "requestId": 0,
                "status": [[
                    "mediaSessionId": 1,
                    "playerState": "PLAYING",
                    "currentTime": 420.0,
                    "media": ["contentId": "https://cdn.example/video-1.m3u8", "duration": 1440.0]
                ]]
            ]
        )
        client.injectIncomingMessageForTesting(
            namespace: "urn:x-cast:com.google.cast.media",
            sourceId: "tid-existing",
            payload: [
                "type": "MEDIA_STATUS",
                "requestId": 0,
                "status": [[
                    "mediaSessionId": 1,
                    "playerState": "PLAYING",
                    "currentTime": 421.0
                ]]
            ]
        )
        client.injectIncomingMessageForTesting(
            namespace: "urn:x-cast:com.google.cast.media",
            sourceId: "tid-existing",
            payload: [
                "type": "MEDIA_STATUS",
                "requestId": 0,
                "status": [[
                    "mediaSessionId": 1,
                    "playerState": "IDLE",
                    "idleReason": "INTERRUPTED",
                    "currentTime": 421.0
                ]]
            ]
        )

        let drain1 = expectation(description: "Drain main queue after fenced Video 1 statuses")
        DispatchQueue.main.async { drain1.fulfill() }
        wait(for: [drain1], timeout: 2.0)
        XCTAssertTrue(receivedStatuses.isEmpty, "Stale Video 1 PLAYING/INTERRUPTED after fresh reconnect must be fenced")

        // Real Video 2 status arrives and must be delivered
        client.injectIncomingMessageForTesting(
            namespace: "urn:x-cast:com.google.cast.media",
            sourceId: "tid-existing",
            payload: [
                "type": "MEDIA_STATUS",
                "requestId": 0,
                "status": [[
                    "mediaSessionId": 2,
                    "playerState": "PLAYING",
                    "currentTime": 0.2,
                    "media": ["contentId": "https://cdn.example/video-2.m3u8", "duration": 1800.0]
                ]]
            ]
        )
        let drain2 = expectation(description: "Drain main queue after Video 2 status")
        DispatchQueue.main.async { drain2.fulfill() }
        wait(for: [drain2], timeout: 2.0)
        XCTAssertEqual(receivedStatuses.count, 1)
        XCTAssertEqual(receivedStatuses.first?.mediaSessionId, 2)
        XCTAssertEqual(receivedStatuses.first?.playerState, .playing)
    }

    @MainActor
    func testCastControllerOverwritesActiveVideoEvenWhenDiscoveryEmptyOrSocketDropsMidLoad() async {
        let controller = CastController()
        let tv = CastDevice(
            id: "tv-living-room",
            name: "Living Room TV",
            model: "Google TV",
            endpoint: .hostPort(host: "192.168.1.50", port: 8009),
            supportsVideo: true
        )

        var loadedContentIDs: [String] = []
        controller.client.testSendInterceptor = { _, _, payload in
            if (payload["type"] as? String) == "LOAD",
               let media = payload["media"] as? [String: Any],
               let cid = media["contentId"] as? String {
                loadedContentIDs.append(cid)
            }
        }

        // Simulate Video 1 currently playing on tv-living-room while discovery.videoDevices is empty
        controller.selectedDevice = tv
        controller.isConnected = true
        establishActiveDefaultMediaSession(on: controller.client, transportId: "tid-1", sessionId: "sess-1", mediaSessionId: 1)
        try? await Task.sleep(nanoseconds: 50_000_000)
        controller.mediaStatus = CastMediaStatus(
            mediaSessionId: 1,
            playerState: .playing,
            currentTime: 420,
            duration: 1440
        )

        let video2 = CastPayload(
            url: "https://cdn.example/episode-2.mp4",
            title: "Episode 2",
            artworkURL: nil,
            contentType: "video/mp4",
            referer: nil,
            userAgent: nil,
            cookies: nil,
            subtitles: nil,
            audioTracks: nil,
            duration: 1440,
            resolution: "1080p",
            deviceId: "tv-living-room",
            deviceName: "Living Room TV",
            inlineManifest: nil,
            inlineAudioManifest: nil,
            audioBaseURL: nil,
            audioPlaylistURL: nil
        )

        controller.startCasting(payload: video2, startTime: 0, honorPayloadDevice: true)
        controller.client.flushQueueForTesting()

        XCTAssertEqual(loadedContentIDs.count, 1, "Already-selected TV must cast Video 2 immediately without stranding on Bonjour discovery")
        XCTAssertEqual(loadedContentIDs.last, "https://cdn.example/episode-2.mp4")
        XCTAssertEqual(controller.mediaStatus.currentTime, 0, "Outgoing video's timestamp must not leak into Video 2")

        // Simulate stale background socket failing right after LOAD was sent, then reconnecting
        controller.client.onConnectionStateChange?(false, "Broken pipe")
        try? await Task.sleep(nanoseconds: 50_000_000)

        establishActiveDefaultMediaSession(on: controller.client, transportId: "tid-2", sessionId: "sess-2", mediaSessionId: 1)
        controller.client.onConnectionStateChange?(true, nil)
        try? await Task.sleep(nanoseconds: 50_000_000)
        controller.client.flushQueueForTesting()

        XCTAssertEqual(loadedContentIDs.count, 2, "Reconnecting after a mid-LOAD socket drop must re-send Video 2 instead of reverting to Video 1")
        XCTAssertEqual(loadedContentIDs.last, "https://cdn.example/episode-2.mp4")

        // If client socket already became nil before onConnectionStateChange(false) reached MainActor,
        // startCasting must detect !client.hasActiveConnection, clear stale isConnected, and arm reconnect.
        controller.client.testSendInterceptor = nil
        controller.isConnected = true
        controller.startCasting(payload: video2, startTime: 0, honorPayloadDevice: true)
        XCTAssertFalse(controller.isConnected, "startCasting must clear stale isConnected while reconnecting")
        XCTAssertEqual(controller.statusBanner, "Connecting to Living Room TV...")
        controller.client.disconnect()
    }

    // MARK: - Browser Device Confirmation Safeguard Regressions

    private func encodeDeepLinkURL(for payload: CastPayload) throws -> URL {
        let data = try JSONEncoder().encode(payload)
        let b64 = data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return try XCTUnwrap(URL(string: "safaricast://cast?p=\(b64)"))
    }

    @MainActor
    func testHandleIncomingURLWithoutDeviceIdPromptsConfirmationInsteadOfAutoCasting() throws {
        let controller = CastController()
        let bedroomTV = CastDevice(
            id: "tv-bedroom",
            name: "Bedroom TV",
            model: "Chromecast",
            endpoint: .hostPort(host: "192.168.1.51", port: 8009),
            supportsVideo: true
        )
        let livingRoomTV = CastDevice(
            id: "tv-living",
            name: "Living Room TV",
            model: "Google TV",
            endpoint: .hostPort(host: "192.168.1.50", port: 8009),
            supportsVideo: true
        )

        var loadedContentIDs: [String] = []
        controller.client.testSendInterceptor = { _, _, payload in
            if (payload["type"] as? String) == "LOAD",
               let media = payload["media"] as? [String: Any],
               let cid = media["contentId"] as? String {
                loadedContentIDs.append(cid)
            }
        }

        // Simulate an already-connected previous TV (Bedroom TV)
        controller.selectedDevice = bedroomTV
        controller.isConnected = true
        establishActiveDefaultMediaSession(on: controller.client, transportId: "tid-bed", sessionId: "sess-bed", mediaSessionId: 1)

        // Incoming deep link WITHOUT a confirmed deviceId must NOT auto-cast to Bedroom TV
        let unconfirmed = CastPayload(
            url: "https://cdn.example/unconfirmed-ep.mp4",
            title: "Unconfirmed Episode",
            artworkURL: nil,
            contentType: "video/mp4",
            referer: nil,
            userAgent: nil,
            cookies: nil,
            subtitles: nil,
            audioTracks: nil,
            duration: 1440,
            resolution: "1080p",
            deviceId: nil,
            deviceName: nil,
            inlineManifest: nil,
            inlineAudioManifest: nil,
            audioBaseURL: nil,
            audioPlaylistURL: nil
        )
        let deepURL = try encodeDeepLinkURL(for: unconfirmed)
        controller.handleIncomingURL(deepURL)
        controller.client.flushQueueForTesting()

        XCTAssertTrue(loadedContentIDs.isEmpty, "Incoming URL without deviceId must NEVER auto-cast to a previously selected TV")
        XCTAssertEqual(controller.pendingDeviceConfirmation?.payload.url, "https://cdn.example/unconfirmed-ep.mp4")

        // Cancelling confirmation leaves TV untouched
        controller.cancelPendingDeviceConfirmation()
        XCTAssertNil(controller.pendingDeviceConfirmation)
        XCTAssertTrue(loadedContentIDs.isEmpty)

        // Receiving again and confirming Living Room TV switches selection to Living Room TV
        controller.handleIncomingURL(deepURL)
        XCTAssertNotNil(controller.pendingDeviceConfirmation)
        controller.confirmPendingDeviceCast(device: livingRoomTV)
        XCTAssertNil(controller.pendingDeviceConfirmation)
        XCTAssertEqual(controller.selectedDevice?.id, livingRoomTV.id, "Confirming Living Room TV must target Living Room TV")
        controller.client.disconnect()
    }

    @MainActor
    func testHandleIncomingURLWithConfirmedDeviceIdCastsDirectlyWithoutSecondPrompt() throws {
        let controller = CastController()
        let livingRoomTV = CastDevice(
            id: "tv-living",
            name: "Living Room TV",
            model: "Google TV",
            endpoint: .hostPort(host: "192.168.1.50", port: 8009),
            supportsVideo: true
        )

        var loadedContentIDs: [String] = []
        controller.client.testSendInterceptor = { _, _, payload in
            if (payload["type"] as? String) == "LOAD",
               let media = payload["media"] as? [String: Any],
               let cid = media["contentId"] as? String {
                loadedContentIDs.append(cid)
            }
        }

        controller.selectedDevice = livingRoomTV
        controller.isConnected = true
        establishActiveDefaultMediaSession(on: controller.client, transportId: "tid-living", sessionId: "sess-living", mediaSessionId: 1)

        let confirmed = CastPayload(
            url: "https://cdn.example/confirmed-ep.mp4",
            title: "Confirmed Episode",
            artworkURL: nil,
            contentType: "video/mp4",
            referer: nil,
            userAgent: nil,
            cookies: nil,
            subtitles: nil,
            audioTracks: nil,
            duration: 1440,
            resolution: "1080p",
            deviceId: "tv-living",
            deviceName: "Living Room TV",
            inlineManifest: nil,
            inlineAudioManifest: nil,
            audioBaseURL: nil,
            audioPlaylistURL: nil
        )
        let deepURL = try encodeDeepLinkURL(for: confirmed)
        controller.handleIncomingURL(deepURL)
        controller.client.flushQueueForTesting()

        XCTAssertNil(controller.pendingDeviceConfirmation, "Device already confirmed in browser must not show a redundant in-app sheet")
        XCTAssertEqual(loadedContentIDs, ["https://cdn.example/confirmed-ep.mp4"])
        controller.client.disconnect()
    }

    @MainActor
    func testColdLaunchConfirmedDeviceDoesNotHijackOtherTVDiscoveredFirst() throws {
        let controller = CastController()
        let bedroomTV = CastDevice(
            id: "tv-bedroom",
            name: "Bedroom TV",
            model: "Chromecast",
            endpoint: .hostPort(host: "192.168.1.51", port: 8009),
            supportsVideo: true
        )
        let livingRoomTV = CastDevice(
            id: "tv-living",
            name: "Living Room TV",
            model: "Google TV",
            endpoint: .hostPort(host: "192.168.1.50", port: 8009),
            supportsVideo: true
        )

        var loadedContentIDs: [String] = []
        controller.client.testSendInterceptor = { _, _, payload in
            if (payload["type"] as? String) == "LOAD",
               let media = payload["media"] as? [String: Any],
               let cid = media["contentId"] as? String {
                loadedContentIDs.append(cid)
            }
        }

        // Cold launch: no device selected yet, Bonjour list empty
        controller.selectedDevice = nil
        controller.discovery.setDevicesForTesting([])

        let confirmed = CastPayload(
            url: "https://cdn.example/living-room-ep.mp4",
            title: "Living Room Episode",
            artworkURL: nil,
            contentType: "video/mp4",
            referer: nil,
            userAgent: nil,
            cookies: nil,
            subtitles: nil,
            audioTracks: nil,
            duration: 1440,
            resolution: "1080p",
            deviceId: "tv-living",
            deviceName: "Living Room TV",
            inlineManifest: nil,
            inlineAudioManifest: nil,
            audioBaseURL: nil,
            audioPlaylistURL: nil
        )
        controller.handleIncomingURL(try encodeDeepLinkURL(for: confirmed))
        XCTAssertNil(controller.selectedDevice)

        // Bedroom TV answers Bonjour FIRST — must NEVER hijack playback away from Living Room TV!
        controller.discovery.setDevicesForTesting([bedroomTV])
        controller.autoSelectPreferredDeviceIfNeeded()
        controller.client.flushQueueForTesting()

        XCTAssertNil(controller.selectedDevice, "Bedroom TV answering Bonjour first must NOT be selected when Living Room TV was requested")
        XCTAssertTrue(loadedContentIDs.isEmpty, "Must NOT load media onto Bedroom TV while waiting for Living Room TV")

        // Once Living Room TV answers Bonjour, it must be selected immediately
        controller.discovery.setDevicesForTesting([bedroomTV, livingRoomTV])
        controller.autoSelectPreferredDeviceIfNeeded()

        XCTAssertEqual(controller.selectedDevice?.id, livingRoomTV.id, "Requested Living Room TV must be selected once discovered")
        controller.client.disconnect()
    }

    @MainActor
    func testWarmLaunchForegroundReconnectDoesNotHijackPreviousTVWhileWaitingForConfirmedTV() async throws {
        let controller = CastController()
        let bedroomTV = CastDevice(
            id: "tv-bedroom",
            name: "Bedroom TV",
            model: "Chromecast",
            endpoint: .hostPort(host: "192.168.1.51", port: 8009),
            supportsVideo: true
        )
        let livingRoomTV = CastDevice(
            id: "tv-living",
            name: "Living Room TV",
            model: "Google TV",
            endpoint: .hostPort(host: "192.168.1.50", port: 8009),
            supportsVideo: true
        )

        var loadedContentIDs: [String] = []
        controller.client.testSendInterceptor = { _, _, payload in
            if (payload["type"] as? String) == "LOAD",
               let media = payload["media"] as? [String: Any],
               let cid = media["contentId"] as? String {
                loadedContentIDs.append(cid)
            }
        }

        // Warm launch: Bedroom TV was selected previously, socket closed while backgrounded, Bonjour hasn't returned Living Room TV yet
        controller.selectedDevice = bedroomTV
        controller.isConnected = false
        controller.discovery.setDevicesForTesting([])
        establishActiveDefaultMediaSession(on: controller.client, transportId: "tid-bed", sessionId: "sess-bed", mediaSessionId: 1)

        let confirmed = CastPayload(
            url: "https://cdn.example/living-room-warm.mp4",
            title: "Living Room Warm",
            artworkURL: nil,
            contentType: "video/mp4",
            referer: nil,
            userAgent: nil,
            cookies: nil,
            subtitles: nil,
            audioTracks: nil,
            duration: 1440,
            resolution: "1080p",
            deviceId: "tv-living",
            deviceName: "Living Room TV",
            inlineManifest: nil,
            inlineAudioManifest: nil,
            audioBaseURL: nil,
            audioPlaylistURL: nil
        )
        controller.handleIncomingURL(try encodeDeepLinkURL(for: confirmed))

        // App comes to foreground and Bedroom TV's old connection finishes connecting before Living Room TV is discovered
        controller.handleAppDidBecomeActive()
        controller.client.onConnectionStateChange?(true, nil)
        try? await Task.sleep(nanoseconds: 50_000_000)
        controller.client.flushQueueForTesting()

        XCTAssertTrue(loadedContentIDs.isEmpty, "Warm-launch foreground reconnect to previous Bedroom TV must NEVER hijack playback for Living Room TV")

        // Once Living Room TV is discovered and connects, the video must load onto Living Room TV
        controller.discovery.setDevicesForTesting([bedroomTV, livingRoomTV])
        controller.autoSelectPreferredDeviceIfNeeded()
        XCTAssertEqual(controller.selectedDevice?.id, livingRoomTV.id)
        establishActiveDefaultMediaSession(on: controller.client, transportId: "tid-living", sessionId: "sess-living", mediaSessionId: 2)
        controller.client.onConnectionStateChange?(true, nil)
        try? await Task.sleep(nanoseconds: 50_000_000)
        controller.client.flushQueueForTesting()

        XCTAssertEqual(loadedContentIDs, ["https://cdn.example/living-room-warm.mp4"])
        controller.client.disconnect()
    }

    @MainActor
    func testManualDeviceSwitchAndStopClearPendingRequestedDevice() throws {
        let controller = CastController()
        let bedroomTV = CastDevice(
            id: "tv-bedroom",
            name: "Bedroom TV",
            model: "Chromecast",
            endpoint: .hostPort(host: "192.168.1.51", port: 8009),
            supportsVideo: true
        )
        let livingRoomTV = CastDevice(
            id: "tv-living",
            name: "Living Room TV",
            model: "Google TV",
            endpoint: .hostPort(host: "192.168.1.50", port: 8009),
            supportsVideo: true
        )
        controller.client.testSendInterceptor = { _, _, _ in }

        let confirmed = CastPayload(
            url: "https://cdn.example/pending-clear.mp4",
            title: "Pending Clear",
            artworkURL: nil,
            contentType: "video/mp4",
            referer: nil,
            userAgent: nil,
            cookies: nil,
            subtitles: nil,
            audioTracks: nil,
            duration: 1440,
            resolution: "1080p",
            deviceId: "tv-living",
            deviceName: "Living Room TV",
            inlineManifest: nil,
            inlineAudioManifest: nil,
            audioBaseURL: nil,
            audioPlaylistURL: nil
        )
        let deepURL = try encodeDeepLinkURL(for: confirmed)

        // 1. Manual TV switch clears pendingRequestedDeviceId so tv-living arriving later does NOT hijack Bedroom TV
        controller.discovery.setDevicesForTesting([])
        controller.handleIncomingURL(deepURL)
        controller.selectDevice(bedroomTV)
        controller.discovery.setDevicesForTesting([bedroomTV, livingRoomTV])
        controller.autoSelectPreferredDeviceIfNeeded()
        XCTAssertEqual(controller.selectedDevice?.id, bedroomTV.id, "Manual selectDevice must clear stale pendingRequestedDeviceId")

        // 2. Explicit Stop clears pendingRequestedDeviceId so tv-living arriving later does NOT hijack back
        controller.discovery.setDevicesForTesting([])
        controller.handleIncomingURL(deepURL)
        controller.stopCasting()
        controller.discovery.setDevicesForTesting([bedroomTV, livingRoomTV])
        controller.autoSelectPreferredDeviceIfNeeded()
        XCTAssertEqual(controller.selectedDevice?.id, bedroomTV.id, "stopCasting must clear stale pendingRequestedDeviceId")
        controller.client.disconnect()
    }

    @MainActor
    func testActiveConnectionPreviousTVMediaStatusAndPlayDoNotHijackOrCorruptWhileWaitingForConfirmedTV() async throws {
        let controller = CastController()
        let bedroomTV = CastDevice(
            id: "tv-bedroom",
            name: "Bedroom TV",
            model: "Chromecast",
            endpoint: .hostPort(host: "192.168.1.51", port: 8009),
            supportsVideo: true
        )
        let livingRoomTV = CastDevice(
            id: "tv-living",
            name: "Living Room TV",
            model: "Google TV",
            endpoint: .hostPort(host: "192.168.1.50", port: 8009),
            supportsVideo: true
        )

        var loadedContentIDs: [String] = []
        controller.client.testSendInterceptor = { _, _, payload in
            if (payload["type"] as? String) == "LOAD",
               let media = payload["media"] as? [String: Any],
               let cid = media["contentId"] as? String {
                loadedContentIDs.append(cid)
            }
        }

        // Bedroom TV is ACTIVELY connected & playing Video 1 while user confirms Living Room TV for Video 2
        controller.selectedDevice = bedroomTV
        controller.isConnected = true
        controller.discovery.setDevicesForTesting([bedroomTV])
        establishActiveDefaultMediaSession(on: controller.client, transportId: "tid-bed", sessionId: "sess-bed", mediaSessionId: 1)
        try? await Task.sleep(nanoseconds: 50_000_000)

        let video2 = CastPayload(
            url: "https://cdn.example/video-2-active-guard.mp4",
            title: "Video 2 Active Guard",
            artworkURL: nil,
            contentType: "video/mp4",
            referer: nil,
            userAgent: nil,
            cookies: nil,
            subtitles: nil,
            audioTracks: nil,
            duration: 1440,
            resolution: "1080p",
            deviceId: "tv-living",
            deviceName: "Living Room TV",
            inlineManifest: nil,
            inlineAudioManifest: nil,
            audioBaseURL: nil,
            audioPlaylistURL: nil
        )
        controller.clearSavedProgress(for: video2)
        controller.handleIncomingURL(try encodeDeepLinkURL(for: video2))

        // While waiting for Living Room TV, Bedroom TV's 2s MEDIA_STATUS poll emits PLAYING(600s) then IDLE(ERROR)
        controller.client.onMediaStatus?(CastMediaStatus(
            mediaSessionId: 1,
            playerState: .playing,
            currentTime: 600,
            duration: 1440
        ))
        controller.client.onMediaStatus?(CastMediaStatus(
            mediaSessionId: 1,
            playerState: .idle,
            currentTime: 600,
            duration: 1440,
            idleReason: "ERROR"
        ))
        // User also taps Play / Retry while still waiting for Living Room TV
        controller.play()
        controller.retryCurrentCast()
        try? await Task.sleep(nanoseconds: 50_000_000)
        controller.client.flushQueueForTesting()

        XCTAssertTrue(loadedContentIDs.isEmpty, "Active Bedroom TV MEDIA_STATUS/ERROR/play/retry must NEVER hijack Video 2 onto Bedroom TV")
        XCTAssertNil(controller.savedProgress(for: video2), "Bedroom TV's Video 1 timestamp must NOT corrupt Video 2's saved progress")

        // Once Living Room TV is discovered and connects, Video 2 loads on Living Room TV from 0s
        controller.discovery.setDevicesForTesting([bedroomTV, livingRoomTV])
        controller.autoSelectPreferredDeviceIfNeeded()
        XCTAssertEqual(controller.selectedDevice?.id, livingRoomTV.id)
        establishActiveDefaultMediaSession(on: controller.client, transportId: "tid-living", sessionId: "sess-living", mediaSessionId: 2)
        controller.client.onConnectionStateChange?(true, nil)
        try? await Task.sleep(nanoseconds: 50_000_000)
        controller.client.flushQueueForTesting()

        XCTAssertEqual(loadedContentIDs, ["https://cdn.example/video-2-active-guard.mp4"])
        controller.client.disconnect()
    }

    @MainActor
    func testPendingConfirmationBlocksAutoSelectSupportsSharePlayAndHandlesPastedLinks() throws {
        let controller = CastController()
        let bedroomTV = CastDevice(
            id: "tv-bedroom",
            name: "Bedroom TV",
            model: "Chromecast",
            endpoint: .hostPort(host: "192.168.1.51", port: 8009),
            supportsVideo: true
        )

        var loadedContentIDs: [String] = []
        controller.client.testSendInterceptor = { _, _, payload in
            if (payload["type"] as? String) == "LOAD",
               let media = payload["media"] as? [String: Any],
               let cid = media["contentId"] as? String {
                loadedContentIDs.append(cid)
            }
        }

        // 1. Incoming link without deviceId while selectedDevice == nil must prevent Bonjour from auto-selecting Bedroom TV
        controller.selectedDevice = nil
        let unconfirmed = CastPayload(
            url: "https://cdn.example/pasted-or-fallback.mp4",
            title: "Pasted Video",
            artworkURL: nil,
            contentType: "video/mp4",
            referer: nil,
            userAgent: nil,
            cookies: nil,
            subtitles: nil,
            audioTracks: nil,
            duration: 900,
            resolution: "1080p",
            deviceId: nil,
            deviceName: nil,
            inlineManifest: nil,
            inlineAudioManifest: nil,
            audioBaseURL: nil,
            audioPlaylistURL: nil
        )
        controller.requestDeviceConfirmation(for: unconfirmed)
        controller.discovery.setDevicesForTesting([bedroomTV])
        controller.autoSelectPreferredDeviceIfNeeded()
        controller.client.flushQueueForTesting()

        XCTAssertNil(controller.selectedDevice, "Bonjour must NOT auto-select a TV while ConfirmCastDeviceSheet is pending")
        XCTAssertTrue(loadedContentIDs.isEmpty)

        // 2. Confirming SharePlay clears pendingDeviceConfirmation and enters local mode without touching any TV
        controller.confirmPendingDeviceSharePlay()
        XCTAssertNil(controller.pendingDeviceConfirmation)
        XCTAssertTrue(controller.sharePlay.isLocalModeActive, "Confirming SharePlay must enter local/SharePlay mode")
        XCTAssertNil(controller.selectedDevice)
        XCTAssertTrue(loadedContentIDs.isEmpty)
        controller.sharePlay.exitLocalMode()

        // 3. Browser-confirmed SharePlay deep link (__local__) skips confirmation sheet and opens local/SharePlay directly
        let localConfirmed = unconfirmed.withTargetDevice(id: CastPayload.localDeviceId, name: "SharePlay (This Device)")
        controller.handleIncomingURL(try encodeDeepLinkURL(for: localConfirmed))
        XCTAssertNil(controller.pendingDeviceConfirmation, "Browser-confirmed SharePlay must not show a second confirmation sheet")
        XCTAssertTrue(controller.sharePlay.isLocalModeActive)
        XCTAssertTrue(loadedContentIDs.isEmpty)
        controller.sharePlay.exitLocalMode()
        controller.client.disconnect()
    }

    // MARK: - Cast Streaming Audio (85CDB22F) & MediaDeviceExtension Regressions (PR #3 / #5 / #6 / #7)

    func testCastStreamingAudioReceiverStatusEmitsVolumeAndMuteSync() {
        let client = CastClient()
        var sentFrames: [(namespace: String, destination: String, payload: [String: Any])] = []
        client.testSendInterceptor = { ns, dst, payload in
            sentFrames.append((ns, dst, payload))
        }

        let readyExp = expectation(description: "onAppTransportReady fires for 85CDB22F")
        let statusExp = expectation(description: "onMediaStatus emits hardware volume/mute sync for 85CDB22F")

        var receivedReady: (String, String)?
        client.onAppTransportReady = { appId, tid in
            receivedReady = (appId, tid)
            readyExp.fulfill()
        }

        var receivedStatus: CastMediaStatus?
        client.onMediaStatus = { status in
            receivedStatus = status
            statusExp.fulfill()
        }

        client.launchCastStreamingAudio()
        client.flushQueueForTesting()

        XCTAssertTrue(
            sentFrames.contains {
                $0.namespace == "urn:x-cast:com.google.cast.receiver" &&
                ($0.payload["type"] as? String) == "LAUNCH" &&
                ($0.payload["appId"] as? String) == CastClient.castStreamingAudioAppId
            },
            "launchCastStreamingAudio must send LAUNCH for 85CDB22F"
        )

        client.injectIncomingMessageForTesting(
            namespace: "urn:x-cast:com.google.cast.receiver",
            payload: [
                "type": "RECEIVER_STATUS",
                "status": [
                    "volume": ["level": 0.42, "muted": true],
                    "applications": [[
                        "appId": CastClient.castStreamingAudioAppId,
                        "transportId": "cast-audio-transport-1",
                        "sessionId": "cast-audio-session-1"
                    ]]
                ]
            ]
        )

        wait(for: [readyExp, statusExp], timeout: 2.0)

        XCTAssertEqual(receivedReady?.0, CastClient.castStreamingAudioAppId)
        XCTAssertEqual(receivedReady?.1, "cast-audio-transport-1")
        XCTAssertEqual(receivedStatus?.volumeLevel ?? -1, 0.42, accuracy: 0.001)
        XCTAssertEqual(receivedStatus?.isMuted, true)

        XCTAssertTrue(
            sentFrames.contains {
                $0.namespace == "urn:x-cast:com.google.cast.tp.connection" &&
                $0.destination == "cast-audio-transport-1" &&
                ($0.payload["type"] as? String) == "CONNECT"
            },
            "CastClient must CONNECT to the 85CDB22F transport before WebRTC signaling"
        )

        // Verify outbound WebRTC OFFER uses the 85CDB22F transport and inbound ANSWER routes to onWebRTCMessage
        let answerExp = expectation(description: "onWebRTCMessage delivers ANSWER")
        var answerPort: Int?
        client.onWebRTCMessage = { json in
            if let answer = json["answer"] as? [String: Any] {
                answerPort = (answer["udpPort"] as? NSNumber)?.intValue
            }
            answerExp.fulfill()
        }

        client.sendWebRTCJSON(["type": "OFFER", "seqNum": 1])
        client.flushQueueForTesting()

        XCTAssertTrue(
            sentFrames.contains {
                $0.namespace == "urn:x-cast:com.google.cast.webrtc" &&
                $0.destination == "cast-audio-transport-1" &&
                ($0.payload["type"] as? String) == "OFFER"
            },
            "sendWebRTCJSON must target the active 85CDB22F transport"
        )

        client.injectIncomingMessageForTesting(
            namespace: "urn:x-cast:com.google.cast.webrtc",
            sourceId: "cast-audio-transport-1",
            payload: ["type": "ANSWER", "result": "ok", "answer": ["udpPort": 10008]]
        )
        wait(for: [answerExp], timeout: 2.0)
        XCTAssertEqual(answerPort, 10008)
    }

    func testLaunchCastStreamingAudioDoesNotReuseDefaultMediaReceiverTransport() {
        let client = CastClient()
        var sentFrames: [(namespace: String, destination: String, payload: [String: Any])] = []
        client.testSendInterceptor = { ns, dst, payload in
            sentFrames.append((ns, dst, payload))
        }

        var unexpectedReadyCount = 0
        client.onAppTransportReady = { _, _ in
            unexpectedReadyCount += 1
        }

        // Simulate an already-connected Default Media Receiver (CC1AD845) session on this CastClient
        client.injectIncomingMessageForTesting(
            namespace: "urn:x-cast:com.google.cast.receiver",
            payload: [
                "type": "RECEIVER_STATUS",
                "status": [
                    "volume": ["level": 0.5, "muted": false],
                    "applications": [[
                        "appId": CastClient.defaultMediaReceiverAppId,
                        "transportId": "stale-cc1ad845-transport",
                        "sessionId": "stale-cc1ad845-session"
                    ]]
                ]
            ]
        )
        sentFrames.removeAll()

        // Switching to Cast Streaming Audio MUST NOT mistake the CC1AD845 transport for 85CDB22F
        client.launchCastStreamingAudio()
        client.flushQueueForTesting()

        let drainExp = expectation(description: "Drain main queue")
        DispatchQueue.main.async { drainExp.fulfill() }
        wait(for: [drainExp], timeout: 1.0)

        XCTAssertEqual(unexpectedReadyCount, 0, "Must not report 85CDB22F ready using a stale CC1AD845 transportId")
        XCTAssertTrue(
            sentFrames.contains {
                $0.namespace == "urn:x-cast:com.google.cast.receiver" &&
                ($0.payload["type"] as? String) == "LAUNCH" &&
                ($0.payload["appId"] as? String) == CastClient.castStreamingAudioAppId
            },
            "Must send LAUNCH 85CDB22F instead of short-circuiting on CC1AD845's transportId"
        )
    }

    func testLoadMediaDoesNotReuseCastStreamingAudioTransport() {
        let client = CastClient()
        var sentFrames: [(namespace: String, destination: String, payload: [String: Any])] = []
        client.testSendInterceptor = { ns, dst, payload in
            sentFrames.append((ns, dst, payload))
        }

        // First launch & connect Cast Streaming Audio (85CDB22F)
        client.launchCastStreamingAudio()
        client.flushQueueForTesting()
        client.injectIncomingMessageForTesting(
            namespace: "urn:x-cast:com.google.cast.receiver",
            payload: [
                "type": "RECEIVER_STATUS",
                "status": [
                    "volume": ["level": 0.5, "muted": false],
                    "applications": [[
                        "appId": CastClient.castStreamingAudioAppId,
                        "transportId": "audio-85cdb22f-transport",
                        "sessionId": "audio-85cdb22f-session"
                    ]]
                ]
            ]
        )
        sentFrames.removeAll()

        // Calling loadMedia() MUST NOT send LOAD to 85CDB22F's transportId; it must LAUNCH CC1AD845 first
        client.loadMedia(
            contentURL: "https://example.com/stream.m3u8",
            contentType: "application/x-mpegURL",
            title: "Test Stream",
            subtitle: nil,
            artworkURL: nil,
            subtitles: [],
            subtitleStyle: nil,
            startTime: 0,
            streamType: "BUFFERED"
        )
        client.flushQueueForTesting()

        XCTAssertFalse(
            sentFrames.contains { $0.destination == "audio-85cdb22f-transport" && ($0.payload["type"] as? String) == "LOAD" },
            "loadMedia must never send LOAD to a stale 85CDB22F Cast Streaming Audio transport"
        )
        XCTAssertTrue(
            sentFrames.contains {
                $0.namespace == "urn:x-cast:com.google.cast.receiver" &&
                ($0.payload["type"] as? String) == "LAUNCH" &&
                ($0.payload["appId"] as? String) == CastClient.defaultMediaReceiverAppId
            },
            "loadMedia must send LAUNCH CC1AD845 when switching away from 85CDB22F"
        )

        // Once CC1AD845 launches, pending LOAD executes on the new CC1AD845 transport
        sentFrames.removeAll()
        client.injectIncomingMessageForTesting(
            namespace: "urn:x-cast:com.google.cast.receiver",
            payload: [
                "type": "RECEIVER_STATUS",
                "status": [
                    "volume": ["level": 0.5, "muted": false],
                    "applications": [[
                        "appId": CastClient.defaultMediaReceiverAppId,
                        "transportId": "video-cc1ad845-transport",
                        "sessionId": "video-cc1ad845-session"
                    ]]
                ]
            ]
        )

        XCTAssertTrue(
            sentFrames.contains {
                $0.namespace == "urn:x-cast:com.google.cast.media" &&
                $0.destination == "video-cc1ad845-transport" &&
                ($0.payload["type"] as? String) == "LOAD"
            },
            "Queued LOAD must execute on the newly launched CC1AD845 transport"
        )
    }

    func testDefaultMediaReceiverReconnectStillSuppressesBogusIdleBeforeMediaStatus() {
        let client = CastClient()
        client.testSendInterceptor = { _, _, _ in }

        var emittedStatuses: [CastMediaStatus] = []
        client.onMediaStatus = { status in
            emittedStatuses.append(status)
        }

        // Reconnect receives RECEIVER_STATUS with CC1AD845 running before first MEDIA_STATUS arrives (mediaSessionId == 0)
        client.injectIncomingMessageForTesting(
            namespace: "urn:x-cast:com.google.cast.receiver",
            payload: [
                "type": "RECEIVER_STATUS",
                "status": [
                    "volume": ["level": 0.7, "muted": false],
                    "applications": [[
                        "appId": CastClient.defaultMediaReceiverAppId,
                        "transportId": "video-transport-1",
                        "sessionId": "video-session-1"
                    ]]
                ]
            ]
        )

        let drainExp = expectation(description: "Drain main queue")
        DispatchQueue.main.async { drainExp.fulfill() }
        wait(for: [drainExp], timeout: 1.0)

        XCTAssertTrue(
            emittedStatuses.isEmpty,
            "CC1AD845 reconnect must wait for MEDIA_STATUS rather than emitting a bogus IDLE transition"
        )
    }

    func testMediaDeviceExtensionEntitlementIsolationAndProtocolMatch() throws {
        // Locate repository root from this test source file path (runs on Simulator & macOS build hosts)
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()

        let hostEntitlementsURL = repoRoot.appendingPathComponent("SafariCast/SafariCast.entitlements")
        let extEntitlementsURL = repoRoot.appendingPathComponent("SafariCastMediaDevice/SafariCastMediaDevice.entitlements")
        let extInfoPlistURL = repoRoot.appendingPathComponent("SafariCastMediaDevice/Info.plist")
        let hostInfoPlistURL = repoRoot.appendingPathComponent("SafariCast/Info.plist")

        guard FileManager.default.fileExists(atPath: hostEntitlementsURL.path) else {
            throw XCTSkip("Repository source tree unavailable on device sandbox")
        }

        func loadPlist(_ url: URL) throws -> [String: Any] {
            let data = try Data(contentsOf: url)
            let obj = try PropertyListSerialization.propertyList(from: data, format: nil)
            return try XCTUnwrap(obj as? [String: Any])
        }

        let hostEntitlements = try loadPlist(hostEntitlementsURL)
        let extEntitlements = try loadPlist(extEntitlementsURL)
        let extInfo = try loadPlist(extInfoPlistURL)
        let hostInfo = try loadPlist(hostInfoPlistURL)

        let expectedProtocol = "media-device-protocol.com.ankur.safaricast.cast"

        // Regression guard for AVAudioSession 561015905:
        // Host app MUST NOT carry com.apple.developer.media-device-extension or iOS 27 audiomxd rejects playback.
        XCTAssertNil(
            hostEntitlements["com.apple.developer.media-device-extension"],
            "Host app SafariCast.entitlements MUST NOT include com.apple.developer.media-device-extension (causes AVAudioSession 561015905)"
        )

        // Extension MUST carry com.apple.developer.media-device-extension with matching protocol ID
        let extProtocols = extEntitlements["com.apple.developer.media-device-extension"] as? [String] ?? []
        XCTAssertEqual(extProtocols, [expectedProtocol])

        // Extension Info.plist must declare matching EXExtensionPointIdentifier, Bonjour service, and UTTypeIdentifier
        let exAttrs = extInfo["EXAppExtensionAttributes"] as? [String: Any]
        XCTAssertEqual(exAttrs?["EXExtensionPointIdentifier"] as? String, "com.apple.media-device-extension")

        let extBonjour = extInfo["NSBonjourServices"] as? [String] ?? []
        XCTAssertTrue(extBonjour.contains("_googlecast._tcp"))

        let exportedTypes = extInfo["UTExportedTypeDeclarations"] as? [[String: Any]] ?? []
        let castType = exportedTypes.first { ($0["UTTypeIdentifier"] as? String) == expectedProtocol }
        XCTAssertNotNil(castType, "SafariCastMediaDevice/Info.plist UTTypeIdentifier must match entitlement protocol ID")
        let conformsTo = castType?["UTTypeConformsTo"] as? [String] ?? []
        XCTAssertTrue(conformsTo.contains("public.media-sharing-protocol"))

        // Host Info.plist declares MDESupportedProtocols for AVSystemRouting discovery
        let hostMDEProtocols = hostInfo["MDESupportedProtocols"] as? [String: String]
        XCTAssertEqual(hostMDEProtocols?[expectedProtocol], CastClient.defaultMediaReceiverAppId)
    }

    func testCastClientFencesTransientNilReasonIdleDuringInFlightLoad() {
        let client = CastClient()
        client.testSendInterceptor = { _, _, _ in }

        establishActiveDefaultMediaSession(on: client, transportId: "tid-1", sessionId: "sess-1", mediaSessionId: 4)
        let drainSetup = expectation(description: "Drain main queue after setup")
        DispatchQueue.main.async { drainSetup.fulfill() }
        wait(for: [drainSetup], timeout: 2.0)

        var statuses: [CastMediaStatus] = []
        client.onMediaStatus = { statuses.append($0) }

        client.loadMedia(
            contentURL: "https://cdn.example/resume.m3u8",
            contentType: "application/x-mpegurl",
            title: "Resume Test",
            subtitles: [],
            startTime: 90
        )
        client.flushQueueForTesting()

        // Chromecast always emits an unsolicited IDLE(idleReason=nil) frame right before BUFFERING on LOAD.
        // It must be fenced so it doesn't prematurely clear loadInFlightUntil or emit bogus IDLE transitions.
        client.injectIncomingMessageForTesting(
            namespace: "urn:x-cast:com.google.cast.media",
            sourceId: "tid-1",
            payload: [
                "type": "MEDIA_STATUS",
                "requestId": 0,
                "status": [[
                    "mediaSessionId": 5,
                    "playerState": "IDLE",
                    "currentTime": 0.0
                ]]
            ]
        )

        let drain1 = expectation(description: "Drain after transient IDLE(nil)")
        DispatchQueue.main.async { drain1.fulfill() }
        wait(for: [drain1], timeout: 2.0)
        XCTAssertTrue(statuses.isEmpty, "Transient IDLE(nil) during in-flight LOAD must be fenced")

        // Real BUFFERING followed by PLAYING must arrive cleanly
        client.injectIncomingMessageForTesting(
            namespace: "urn:x-cast:com.google.cast.media",
            sourceId: "tid-1",
            payload: [
                "type": "MEDIA_STATUS",
                "requestId": 0,
                "status": [[
                    "mediaSessionId": 5,
                    "playerState": "BUFFERING",
                    "currentTime": 90.0
                ]]
            ]
        )
        let drain2 = expectation(description: "Drain after BUFFERING")
        DispatchQueue.main.async { drain2.fulfill() }
        wait(for: [drain2], timeout: 2.0)
        XCTAssertEqual(statuses.count, 1)
        XCTAssertEqual(statuses.first?.playerState, .buffering)
        XCTAssertEqual(statuses.first?.mediaSessionId, 5)
    }

    func testLoadMediaIncludesFMP4SegmentFormatsWhenSpecifiedAndOmitsWhenNil() {
        let client = CastClient()
        var sentPayloads: [[String: Any]] = []
        client.testSendInterceptor = { _, _, payload in
            if (payload["type"] as? String) == "LOAD" {
                sentPayloads.append(payload)
            }
        }
        establishActiveDefaultMediaSession(on: client, transportId: "tid-1", sessionId: "sess-1", mediaSessionId: 1)

        client.loadMedia(
            contentURL: "https://cdn.example/fmp4.m3u8",
            contentType: "application/x-mpegurl",
            title: "4K fMP4 Test",
            subtitles: [],
            startTime: 0,
            hlsSegmentFormat: "fmp4",
            hlsVideoSegmentFormat: "fmp4"
        )
        client.loadMedia(
            contentURL: "https://cdn.example/ts.m3u8",
            contentType: "application/x-mpegurl",
            title: "TS Test",
            subtitles: [],
            startTime: 0
        )
        client.flushQueueForTesting()

        XCTAssertEqual(sentPayloads.count, 2)
        let fmp4Media = sentPayloads[0]["media"] as? [String: Any]
        XCTAssertEqual(fmp4Media?["hlsSegmentFormat"] as? String, "fmp4")
        XCTAssertEqual(fmp4Media?["hlsVideoSegmentFormat"] as? String, "fmp4")

        let tsMedia = sentPayloads[1]["media"] as? [String: Any]
        XCTAssertNil(tsMedia?["hlsSegmentFormat"])
        XCTAssertNil(tsMedia?["hlsVideoSegmentFormat"])
    }
}
