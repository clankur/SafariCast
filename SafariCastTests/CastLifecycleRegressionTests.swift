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
}
