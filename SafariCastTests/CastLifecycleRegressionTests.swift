import XCTest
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
}
