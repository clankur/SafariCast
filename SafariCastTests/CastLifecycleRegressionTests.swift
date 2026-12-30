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

    func testCastClientFencesStaleMediaStatusAndInterruptedFromSupersededSession() {
        let client = CastClient()
        var sentMessages: [(ns: String, dest: String, type: String)] = []
        client.testSendHandler = { ns, dest, payload in
            sentMessages.append((ns, dest, (payload["type"] as? String) ?? ""))
        }

        var receivedStatuses: [CastMediaStatus] = []
        client.onMediaStatus = { status in
            receivedStatuses.append(status)
        }

        // Video 1 is actively playing on mediaSessionId 10
        client._testConfigureActiveSession(transportId: "tid-1", sessionId: "sess-1", mediaSessionId: 10)

        // Cast Video 2 over Video 1
        client.loadMedia(
            contentURL: "https://cdn.example/ep2.m3u8",
            contentType: "application/x-mpegurl",
            title: "Episode 2",
            subtitles: []
        )
        client._testFlushQueue()
        XCTAssertTrue(sentMessages.contains(where: { $0.dest == "tid-1" && $0.type == "LOAD" }))

        // In-flight poll & IDLE(INTERRUPTED) teardown from Video 1 (sid=10) must be fenced off
        client._testReceiveMessage(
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
        client._testReceiveMessage(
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
        client._testReceiveMessage(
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
        client.testSendHandler = { ns, dest, payload in
            let media = payload["media"] as? [String: Any]
            sentMessages.append((ns, dest, (payload["type"] as? String) ?? "", media?["contentId"] as? String))
        }

        // Stale receiver transport from previous video
        client._testConfigureActiveSession(transportId: "tid-stale", sessionId: "sess-old", mediaSessionId: 7)

        client.loadMedia(
            contentURL: "https://cdn.example/new-video.m3u8",
            contentType: "application/x-mpegurl",
            title: "New Video",
            subtitles: []
        )
        client._testFlushQueue()
        XCTAssertTrue(sentMessages.contains(where: { $0.dest == "tid-stale" && $0.type == "LOAD" }))

        // Receiver responds with CLOSE on nsConnection because the old app session ended
        client._testReceiveMessage(
            namespace: "urn:x-cast:com.google.cast.tp.connection",
            sourceId: "tid-stale",
            payload: ["type": "CLOSE"]
        )
        XCTAssertTrue(
            sentMessages.contains(where: { $0.dest == "receiver-0" && $0.type == "LAUNCH" }),
            "Transport CLOSE during in-flight LOAD must trigger LAUNCH of Default Media Receiver"
        )

        // Chromecast finishes relaunching CC1AD845 on a new transportId
        client._testReceiveMessage(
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
        controller.client.testSendHandler = { _, _, payload in
            if (payload["type"] as? String) == "LOAD",
               let media = payload["media"] as? [String: Any],
               let cid = media["contentId"] as? String {
                loadedContentIDs.append(cid)
            }
        }

        // Simulate Video 1 currently playing on tv-living-room while discovery.videoDevices is empty
        controller.selectedDevice = tv
        controller.isConnected = true
        controller.client._testConfigureActiveSession(transportId: "tid-1", sessionId: "sess-1", mediaSessionId: 1)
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
        controller.client._testFlushQueue()

        XCTAssertEqual(loadedContentIDs.count, 1, "Already-selected TV must cast Video 2 immediately without stranding on Bonjour discovery")
        XCTAssertEqual(loadedContentIDs.last, "https://cdn.example/episode-2.mp4")
        XCTAssertEqual(controller.mediaStatus.currentTime, 0, "Outgoing video's timestamp must not leak into Video 2")

        // Simulate stale background socket failing right after LOAD was sent, then reconnecting
        controller.client.onConnectionStateChange?(false, "Broken pipe")
        try? await Task.sleep(nanoseconds: 50_000_000)

        controller.client._testConfigureActiveSession(transportId: "tid-2", sessionId: "sess-2", mediaSessionId: 1)
        controller.client.onConnectionStateChange?(true, nil)
        try? await Task.sleep(nanoseconds: 50_000_000)
        controller.client._testFlushQueue()

        XCTAssertEqual(loadedContentIDs.count, 2, "Reconnecting after a mid-LOAD socket drop must re-send Video 2 instead of reverting to Video 1")
        XCTAssertEqual(loadedContentIDs.last, "https://cdn.example/episode-2.mp4")
    }
}
