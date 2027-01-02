import XCTest
import Network
import Compression
@testable import SafariCast

/// Regression guards for caption formatting consistency, Chinese subtitle auto-selection bugs,
/// and HLS audio dub normalization across iPhone and iPad.
final class SubtitleAndAudioProxyTests: XCTestCase {

    func testEnglishSubtitleAlwaysRanksAheadOfChineseAndBilingual() {
        let tracks = [
            SubtitleTrack(url: "https://cdn.example/zh.vtt", label: "Chinese (Simplified)", language: "zh"),
            SubtitleTrack(url: "https://cdn.example/bi.vtt", label: "Chinese & English", language: "en"),
            SubtitleTrack(url: "https://cdn.example/forced.vtt", label: "English (Signs & Songs)", language: "en"),
            SubtitleTrack(url: "https://cdn.example/en.vtt", label: "English", language: "en"),
            SubtitleTrack(url: "https://cdn.example/unk.vtt", label: "Track 1", language: nil)
        ]

        let ranked = SubtitleTrack.rankedForEnglishDefault(tracks)
        XCTAssertEqual(ranked.first?.url, "https://cdn.example/en.vtt", "Full English dialogue must always be index 0")
        XCTAssertEqual(ranked[1].url, "https://cdn.example/forced.vtt", "Secondary English tracks rank behind full English")
        XCTAssertNotEqual(ranked.first?.label, "Chinese & English", "Bilingual Chinese & English must never beat pure English")
    }

    func testChineseVariantsNeverOutrankEnglishEvenWithMissingLangCode() {
        let tracks = [
            SubtitleTrack(url: "https://cdn.example/a.vtt", label: "简体中文", language: nil),
            SubtitleTrack(url: "https://cdn.example/b.vtt", label: "繁體中文", language: "zh-Hant"),
            SubtitleTrack(url: "https://cdn.example/c.vtt", label: "English", language: nil)
        ]

        let ranked = SubtitleTrack.rankedForEnglishDefault(tracks)
        XCTAssertEqual(ranked.first?.url, "https://cdn.example/c.vtt")
    }

    func testConvertASSToVTTStripsOverrideTagsSortsChronologicallyAndKeepsItalics() throws {
        let ass = """
        [Script Info]
        Title: Test
        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:00:05.00,0:00:07.50,Default,,0,0,0,,{\\an8\\pos(320,40)}Second line\\N\\Nwith gap
        Dialogue: 0,0:00:01.00,0:00:03.25,Default,,0,0,0,,{\\i1}First italicized{\\i0} line
        Dialogue: 0,0:00:02.00,0:00:04.00,Sign,,0,0,0,,{\\p1}m 0 0 l 100 0 100 100{\\p0}
        """

        let vtt = LocalMediaProxy.convertASSToVTT(ass)
        XCTAssertTrue(vtt.hasPrefix("WEBVTT"))
        XCTAssertTrue(vtt.contains("<i>First italicized</i> line"))
        XCTAssertFalse(vtt.contains("\\an8"))
        XCTAssertFalse(vtt.contains("\\pos"))
        XCTAssertFalse(vtt.contains("m 0 0 l 100"), "Vector drawing commands (\\p1) must be stripped")
        XCTAssertFalse(vtt.contains("\n\n\n"), "Collapsed \\N\\N must not leave blank line splits inside a cue")

        let firstIdx = try XCTUnwrap(vtt.range(of: "First italicized")?.lowerBound)
        let secondIdx = try XCTUnwrap(vtt.range(of: "Second line")?.lowerBound)
        XCTAssertLessThan(firstIdx, secondIdx, "Out-of-order ASS dialogue cues must be sorted chronologically")
    }

    func testSanitizeVTTNormalizesFormattingStripsStyleBlocksAndDecodesEntities() {
        let messyVTT = """
        \u{FEFF}WEBVTT

        STYLE
        ::cue { color: yellow; font-family: Comic Sans MS; }

        REGION
        id:r1 width:40%

        1
        01:02.500 --> 01:05.000 align:start line:90% position:10%
        <c.yellow><font color="#ff0">Tom &amp; Jerry&#39;s &quot;Show&quot;</font></c>
        """

        let clean = LocalMediaProxy.sanitizeVTT(messyVTT)
        XCTAssertTrue(clean.hasPrefix("WEBVTT"))
        XCTAssertFalse(clean.contains("STYLE"))
        XCTAssertFalse(clean.contains("REGION"))
        XCTAssertFalse(clean.contains("align:start"))
        XCTAssertFalse(clean.contains("<font"))
        XCTAssertFalse(clean.contains("<c."))
        XCTAssertTrue(clean.contains("00:01:02.500 --> 00:01:05.000"))
        XCTAssertTrue(clean.contains("Tom &amp; Jerry's \"Show\""))
    }

    func testRewriteM3U8DisablesUpstreamDefaultSubtitlesAndNormalizesAudioTracks() {
        let proxy = LocalMediaProxy()
        defer { proxy.stop() }
        XCTAssertTrue(proxy.startIfNeeded(allowLoopbackFallback: true))

        let sid = proxy.registerSession(
            referer: "https://flixcloud.cc/e/test",
            userAgent: nil,
            cookies: nil,
            audioTracks: [
                (label: "Japanese", language: "ja", url: "https://fetch8.flixcloud.cc/a/jp.m3u8", inlineManifest: nil),
                (label: "English Dub", language: "en", url: "https://fetch8.flixcloud.cc/a/en.m3u8", inlineManifest: nil)
            ]
        )

        let master = """
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="jpn",LANGUAGE="ja-JP",DEFAULT=YES,AUTOSELECT=YES,URI="https://fetch8.flixcloud.cc/a/jp.m3u8"
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="aud",NAME="eng",LANGUAGE="en-US",DEFAULT=YES,AUTOSELECT=YES,URI="https://fetch8.flixcloud.cc/a/en.m3u8"
        #EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="Chinese",LANGUAGE="zh",DEFAULT=YES,AUTOSELECT=YES,URI="https://fetch8.flixcloud.cc/s/zh.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=3000000,AUDIO="aud",SUBTITLES="subs"
        https://fetch8.flixcloud.cc/v/1080.m3u8
        """

        let rewritten = proxy.rewriteM3U8(master, baseURL: URL(string: "https://fetch8.flixcloud.cc/master.m3u8")!, sessionId: sid)
        let lines = rewritten.components(separatedBy: "\n")

        let subLines = lines.filter { $0.contains("TYPE=SUBTITLES") }
        XCTAssertEqual(subLines.count, 1)
        XCTAssertTrue(subLines[0].contains("DEFAULT=NO"), "Upstream embedded subtitles must never auto-enable on Chromecast")
        XCTAssertTrue(subLines[0].contains("AUTOSELECT=NO"))

        let audioLines = lines.filter { $0.contains("TYPE=AUDIO") }
        XCTAssertEqual(audioLines.count, 2)
        let defaultAudioCount = audioLines.filter { $0.contains("DEFAULT=YES") }.count
        XCTAssertEqual(defaultAudioCount, 1, "Exactly one audio track per GROUP-ID may carry DEFAULT=YES")
        XCTAssertTrue(audioLines.contains { $0.contains("LANGUAGE=\"ja\"") && $0.contains("NAME=\"Japanese\"") })
        XCTAssertTrue(audioLines.contains { $0.contains("LANGUAGE=\"en\"") && $0.contains("NAME=\"English\"") })
    }

    func testCastAudioTrackDisplayLabelNormalizesOpaqueCodes() {
        XCTAssertEqual(CastAudioTrack(id: 1, name: "ja-JP", language: "ja-JP").displayLabel, "Japanese")
        XCTAssertEqual(CastAudioTrack(id: 2, name: "Audio 2", language: "en-US").displayLabel, "English")
        XCTAssertEqual(CastAudioTrack(id: 3, name: "track_1", language: "en-US").displayLabel, "English")
        XCTAssertEqual(CastAudioTrack(id: 4, name: "English (Dub)", language: "en").displayLabel, "English (Dub)")
    }

    func testHeaderStrategyIncludesStrictOriginRefererAndDeduplicatesRedundantStrategies() {
        let proxy = LocalMediaProxy()
        let cdnURL = URL(string: "https://cdn.stream.example/vd/token123/index.m3u8")!

        // Cross-origin CDN with path+query Referer: must include origin-only Referer (strict-origin-when-cross-origin)
        // and omit duplicate noOrigin/refererOnly when cookies aren't sent cross-origin
        let sid = proxy.registerSession(
            referer: "https://player.example/movie/123?overlay=true",
            userAgent: "TestSafariUA",
            cookies: "session=secret"
        )
        let order = proxy.strategyOrderForTesting(sessionId: sid, url: cdnURL)
        XCTAssertTrue(order.contains(.full))
        XCTAssertTrue(order.contains(.originReferer), "Must include strict-origin-when-cross-origin Referer + Origin")
        XCTAssertTrue(order.contains(.originRefererOnly), "Must include origin-only Referer without Origin")
        XCTAssertTrue(order.contains(.bareUA))
        XCTAssertEqual(order.count, 5, "Cross-origin CDN without cookies should deduplicate identical noOrigin/refererOnly")

        let origReq = proxy.makeRequestForTesting(url: cdnURL, sessionId: sid, strategy: .originReferer)
        XCTAssertEqual(origReq.value(forHTTPHeaderField: "Referer"), "https://player.example/")
        XCTAssertEqual(origReq.value(forHTTPHeaderField: "Origin"), "https://player.example")
        XCTAssertNil(origReq.value(forHTTPHeaderField: "Cookie"))

        let origOnlyReq = proxy.makeRequestForTesting(url: cdnURL, sessionId: sid, strategy: .originRefererOnly)
        XCTAssertEqual(origOnlyReq.value(forHTTPHeaderField: "Referer"), "https://player.example/")
        XCTAssertNil(origOnlyReq.value(forHTTPHeaderField: "Origin"))

        // When Referer is already origin-only (https://player.example/), originReferer must be deduplicated cleanly
        let sidOriginOnly = proxy.registerSession(
            referer: "https://player.example/",
            userAgent: "TestSafariUA",
            cookies: nil
        )
        let dedupOrder = proxy.strategyOrderForTesting(sessionId: sidOriginOnly, url: cdnURL)
        XCTAssertEqual(dedupOrder, [.full, .originRefererOnly, .bareUA])
    }

    func testCachedSegmentRelayExhausting403FiresUpstreamAuthFailureAndTriesEachStrategyOnce() throws {
        let serverQueue = DispatchQueue(label: "test.upstream.403")
        let listener = try NWListener(using: .tcp, on: .any)
        let readyExp = expectation(description: "upstream 403 server ready")
        var serverPort: UInt16 = 0
        let reqLock = NSLock()
        var receivedReferers: [String] = []

        listener.stateUpdateHandler = { state in
            if case .ready = state {
                serverPort = listener.port?.rawValue ?? 0
                readyExp.fulfill()
            }
        }
        listener.newConnectionHandler = { conn in
            conn.start(queue: serverQueue)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 8192) { data, _, _, _ in
                if let data, let text = String(data: data, encoding: .utf8) {
                    let refLine = text.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("referer:") } ?? "Referer: <none>"
                    let origLine = text.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("origin:") } ?? "Origin: <none>"
                    reqLock.lock()
                    receivedReferers.append("\(refLine) | \(origLine)")
                    reqLock.unlock()
                }
                let body = "Forbidden"
                let resp = "HTTP/1.1 403 Forbidden\r\nContent-Type: text/plain\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })
            }
        }
        listener.start(queue: serverQueue)
        defer { listener.cancel() }
        wait(for: [readyExp], timeout: 3.0)
        XCTAssertGreaterThan(serverPort, 0)

        let proxy = LocalMediaProxy()
        proxy.allowLocalNetworkStreams = true
        XCTAssertTrue(proxy.startIfNeeded(allowLoopbackFallback: true))
        defer { proxy.stop() }

        guard let upstreamHost = LocalMediaProxy.currentWiFiIPv4() else {
            throw XCTSkip("No private LAN IPv4 interface available for upstream test server")
        }

        let authExp = expectation(description: "onUpstreamAuthFailure fired for segment 403")
        var firedStatus = 0
        var firedSession = ""
        proxy.onUpstreamAuthFailure = { sid, code in
            if firedStatus == 0 {
                firedSession = sid
                firedStatus = code
                authExp.fulfill()
            }
        }

        let sid = proxy.registerSession(
            referer: "https://player.example/movie/123?overlay=true",
            userAgent: "TestSafariUA",
            cookies: nil,
            useLoopback: true
        )
        let segUpstream = "http://\(upstreamHost):\(serverPort)/seg_001.ts"
        guard let proxiedSeg = proxy.proxiedURL(for: segUpstream, sessionId: sid, kind: "seg_ts"),
              let proxiedURL = URL(string: proxiedSeg) else {
            XCTFail("Failed to construct proxied segment URL")
            return
        }

        let fetchExp = expectation(description: "proxy segment request completed")
        URLSession.shared.dataTask(with: proxiedURL) { _, response, _ in
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            XCTAssertEqual(code, 403)
            fetchExp.fulfill()
        }.resume()

        wait(for: [authExp, fetchExp], timeout: 10.0)
        XCTAssertEqual(firedSession, sid)
        XCTAssertEqual(firedStatus, 403)

        reqLock.lock()
        let combos = receivedReferers
        reqLock.unlock()
        // Should try 5 unique header combinations (full, originReferer, originRefererOnly, refererOnly, bareUA) without duplicates
        XCTAssertEqual(combos.count, 5, "Expected all 5 distinct header strategies to be attempted on full+query referer")
        XCTAssertEqual(Set(combos).count, combos.count, "Must not repeat identical header strategies during 403 fallback")
        XCTAssertTrue(combos.contains { $0.contains("Referer: https://player.example/") && $0.contains("Origin: https://player.example") })
        XCTAssertTrue(combos.contains { $0.contains("Referer: https://player.example/") && $0.contains("Origin: <none>") })
    }

    func testLargeDeflatedInlineFMP4VODManifestRoundTripsAndRewritesMapAndSegments() throws {
        // Build a ~240 KB 2.5-hour fMP4 VOD playlist (1,500 segments + #EXT-X-MAP)
        // Spin up a local upstream server for #EXT-X-MAP init.mp4 to verify prefetch keeps kind="map" (Content-Type: video/mp4)
        guard let upstreamHost = LocalMediaProxy.currentWiFiIPv4() else {
            throw XCTSkip("No private LAN IPv4 interface available for upstream map server")
        }
        let mapQueue = DispatchQueue(label: "test.upstream.map")
        let mapListener = try NWListener(using: .tcp, on: .any)
        let mapReadyExp = expectation(description: "upstream map server ready")
        var mapPort: UInt16 = 0
        mapListener.stateUpdateHandler = { state in
            if case .ready = state {
                mapPort = mapListener.port?.rawValue ?? 0
                mapReadyExp.fulfill()
            }
        }
        mapListener.newConnectionHandler = { conn in
            conn.start(queue: mapQueue)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, _ in
                let ftyp = Data([0x00, 0x00, 0x00, 0x10, 0x66, 0x74, 0x79, 0x70, 0x69, 0x73, 0x6F, 0x6D, 0x00, 0x00, 0x02, 0x00])
                let resp = "HTTP/1.1 200 OK\r\nContent-Type: video/mp4\r\nContent-Length: \(ftyp.count)\r\nConnection: close\r\n\r\n"
                var out = Data(resp.utf8)
                out.append(ftyp)
                conn.send(content: out, completion: .contentProcessed { _ in conn.cancel() })
            }
        }
        mapListener.start(queue: mapQueue)
        defer { mapListener.cancel() }
        wait(for: [mapReadyExp], timeout: 3.0)

        let longToken = "ck1SRnVJWTR0RkVUTUFUal96YjdUQTpGQU1BTnVoTlpVM2ZJTWFqeXhZMVRHNFRUbjdZcFJSOG8wY0FNLXM5emMw"
        var lines: [String] = [
            "#EXTM3U",
            "#EXT-X-TARGETDURATION:6",
            "#EXT-X-PLAYLIST-TYPE:VOD",
            "#EXT-X-VERSION:6",
            "#EXT-X-MEDIA-SEQUENCE:1",
            "#EXT-X-MAP:URI=\"http://\(upstreamHost):\(mapPort)/vd/\(longToken)/init-1080p.mp4\""
        ]
        for i in 1...1500 {
            lines.append("#EXTINF:6.000,")
            lines.append("https://segments.example/vd/\(longToken)/seg-\(i)-s1080p-v1-a1.m4s")
        }
        lines.append("#EXT-X-ENDLIST")
        let manifest = lines.joined(separator: "\n")
        XCTAssertGreaterThan(manifest.utf8.count, 220_000)

        let payload = CastPayload(
            url: "https://manifest.example/vd/token1234567890abcdef/index-1080p.m3u8?s=s1.1798855109.4.hFbUl2V9ymdKQ05RFSnRZz",
            title: "Feature Movie",
            artworkURL: nil,
            contentType: "application/x-mpegurl",
            referer: "https://player.example/movie/999",
            userAgent: "TestSafariUA",
            cookies: nil,
            subtitles: nil,
            audioTracks: nil,
            duration: 9000,
            resolution: "1080p",
            deviceId: "tv-1",
            deviceName: "TV",
            inlineManifest: manifest,
            inlineAudioManifest: nil,
            audioBaseURL: nil,
            audioPlaylistURL: nil,
            pageMeta: nil
        )
        let jsonData = try JSONEncoder().encode(payload)

        // Compress with raw deflate (matching browser CompressionStream("deflate-raw"))
        let dstCap = jsonData.count + 4096
        var compressed = Data(count: dstCap)
        let compSize = jsonData.withUnsafeBytes { srcPtr -> Int in
            guard let srcBase = srcPtr.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compressed.withUnsafeMutableBytes { dstPtr -> Int in
                guard let dstBase = dstPtr.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_encode_buffer(dstBase, dstCap, srcBase, jsonData.count, nil, COMPRESSION_ZLIB)
            }
        }
        XCTAssertGreaterThan(compSize, 0)
        XCTAssertLessThan(compSize, 10_000, "240KB repetitive VOD m3u8 must compress to <10KB")
        compressed.count = compSize

        let b64url = compressed.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")

        let decoded = CastPayload.decodeDeflateBase64URL(b64url)
        XCTAssertNotNil(decoded)
        XCTAssertEqual(decoded?.inlineManifest, manifest)

        // Verify LocalMediaProxy serves /inline.m3u8 and rewrites #EXT-X-MAP + .m4s segments without hitting manifest.example
        let proxy = LocalMediaProxy()
        proxy.allowLocalNetworkStreams = true
        XCTAssertTrue(proxy.startIfNeeded(allowLoopbackFallback: true))
        defer { proxy.stop() }

        let sid = proxy.registerSession(
            referer: payload.referer,
            userAgent: payload.userAgent,
            cookies: nil,
            inlineManifest: decoded?.inlineManifest,
            inlineBaseURL: payload.url,
            useLoopback: true
        )
        guard let inlineURLString = proxy.inlinePlaylistURL(sessionId: sid),
              let inlineURL = URL(string: inlineURLString) else {
            XCTFail("Expected inline playlist URL")
            return
        }

        let exp = expectation(description: "inline fMP4 playlist served")
        var servedBody = ""
        URLSession.shared.dataTask(with: inlineURL) { data, response, error in
            XCTAssertNil(error)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            servedBody = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            exp.fulfill()
        }.resume()
        wait(for: [exp], timeout: 5.0)

        XCTAssertTrue(servedBody.contains("#EXT-X-MAP:URI=\"http://127.0.0.1:"))
        XCTAssertTrue(servedBody.contains("&k=map&"))
        XCTAssertTrue(servedBody.contains("&k=seg_fmp4&"))
        XCTAssertTrue(servedBody.contains("#EXT-X-ENDLIST"))
        XCTAssertFalse(servedBody.contains("https://segments.example/"), "All segment and map URIs must be proxied")

        // Fetch the rewritten #EXT-X-MAP init segment and confirm Content-Type is video/mp4 (not application/octet-stream!)
        let mapLine = servedBody.components(separatedBy: .newlines).first { $0.hasPrefix("#EXT-X-MAP:URI=\"") } ?? ""
        let mapURI = mapLine.replacingOccurrences(of: "#EXT-X-MAP:URI=\"", with: "").trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        guard let proxiedMapURL = URL(string: mapURI) else {
            XCTFail("Expected valid proxied #EXT-X-MAP URL, got: \(mapLine)")
            return
        }
        let mapFetchExp = expectation(description: "proxied #EXT-X-MAP served with video/mp4")
        URLSession.shared.dataTask(with: proxiedMapURL) { data, response, error in
            XCTAssertNil(error)
            let http = response as? HTTPURLResponse
            XCTAssertEqual(http?.statusCode, 200)
            XCTAssertEqual(http?.value(forHTTPHeaderField: "Content-Type"), "video/mp4")
            XCTAssertEqual(data?.count, 16)
            mapFetchExp.fulfill()
        }.resume()
        wait(for: [mapFetchExp], timeout: 5.0)
    }

    func testVideoQualityTrackSwitchingPreservesInlineManifestsLosslessly() throws {
        let m4k = "#EXTM3U\n#EXT-X-VERSION:6\n#EXTINF:6.0,\nhttps://seg.example/4k-1.m4s\n#EXT-X-ENDLIST"
        let m1080 = "#EXTM3U\n#EXT-X-VERSION:6\n#EXTINF:6.0,\nhttps://seg.example/1080-1.m4s\n#EXT-X-ENDLIST"
        let m720 = "#EXTM3U\n#EXT-X-VERSION:6\n#EXTINF:6.0,\nhttps://seg.example/720-1.m4s\n#EXT-X-ENDLIST"

        let tracks = [
            VideoQualityTrack(url: "https://cdn.example/2160p.m3u8?s=a", label: "4K", width: 3840, height: 1608, bandwidth: 14_000_000, inlineManifest: nil),
            VideoQualityTrack(url: "https://cdn.example/1080p.m3u8?s=b", label: "1080p", width: 1920, height: 804, bandwidth: 5_400_000, inlineManifest: m1080),
            VideoQualityTrack(url: "https://cdn.example/720p.m3u8?s=c", label: "720p", width: 1280, height: 536, bandwidth: 2_700_000, inlineManifest: m720),
        ]
        let initial = CastPayload(
            url: "https://cdn.example/2160p.m3u8?s=a",
            title: "Feature Film",
            artworkURL: nil,
            contentType: "application/x-mpegurl",
            referer: "https://player.example/watch",
            userAgent: "TestUA",
            cookies: nil,
            subtitles: [SubtitleTrack(url: "https://cdn.example/en.vtt", label: "English", language: "en")],
            audioTracks: nil,
            qualityTracks: tracks,
            duration: 9000,
            resolution: "4K",
            deviceId: "tv-1",
            deviceName: "TV",
            inlineManifest: m4k,
            inlineAudioManifest: nil,
            audioBaseURL: nil,
            audioPlaylistURL: nil
        )

        // Step down 4K -> 1080p
        let down = initial.withSelectedQuality(tracks[1])
        XCTAssertEqual(down.url, "https://cdn.example/1080p.m3u8?s=b")
        XCTAssertEqual(down.resolution, "1080p")
        XCTAssertEqual(down.inlineManifest, m1080)
        XCTAssertEqual(down.subtitles?.count, 1)
        XCTAssertEqual(down.qualityTracks?[0].inlineManifest, m4k, "Outgoing 4K inlineManifest must be preserved inside qualityTracks")
        XCTAssertNil(down.qualityTracks?[1].inlineManifest, "Active 1080p track must not duplicate inlineManifest")

        // Step back up 1080p -> 4K using the updated qualityTracks entry
        let backUp = down.withSelectedQuality(down.qualityTracks![0])
        XCTAssertEqual(backUp.url, "https://cdn.example/2160p.m3u8?s=a")
        XCTAssertEqual(backUp.resolution, "4K")
        XCTAssertEqual(backUp.inlineManifest, m4k, "Switching back to 4K must restore its inlineManifest losslessly")
        XCTAssertEqual(backUp.qualityTracks?[1].inlineManifest, m1080)

        // Switching from HLS to MP4 tier must recompute contentType to video/mp4
        let mp4Track = VideoQualityTrack(url: "https://cdn.example/480p.mp4", label: "480p", width: 854, height: 480, bandwidth: nil, inlineManifest: nil)
        let switchedToMP4 = backUp.withSelectedQuality(mp4Track)
        XCTAssertEqual(switchedToMP4.contentType, "video/mp4")
        XCTAssertFalse(switchedToMP4.isHLS)

        // Persistence & SharePlay stripping must drop bulky qualityTracks inlineManifests (UserDefaults 4MB cap)
        let persisted = initial.strippedInlineManifestsForPersistence()
        XCTAssertNil(persisted.inlineManifest)
        XCTAssertTrue(persisted.qualityTracks?.allSatisfy { $0.inlineManifest == nil } == true)
        let sharePlay = initial.strippedForSharePlay()
        XCTAssertNil(sharePlay.cookies)
        XCTAssertTrue(sharePlay.qualityTracks?.allSatisfy { $0.inlineManifest == nil } == true)

        // Automatic quality step-down chain on LOAD_FAILED (e.g. 4K H.264 Level 5.1 unsupported on TV -> 1080p -> 720p -> nil)
        var failed = Set<String>()
        let step1 = CastController.nextFallbackQualityTrack(for: initial, failedURLs: failed)
        XCTAssertEqual(step1?.label, "1080p")
        failed.insert(initial.url)
        let after1 = initial.withSelectedQuality(step1!)
        let step2 = CastController.nextFallbackQualityTrack(for: after1, failedURLs: failed)
        XCTAssertEqual(step2?.label, "720p")
        failed.insert(after1.url)
        let after2 = after1.withSelectedQuality(step2!)
        XCTAssertNil(CastController.nextFallbackQualityTrack(for: after2, failedURLs: failed), "Must stop cleanly after exhausting lower tiers")
    }

    func testNonInlineChildHLSQualitySwitchSynthesizesMasterToPreserveSeparateAudioTracks() throws {
        guard let upstreamHost = LocalMediaProxy.currentWiFiIPv4() else {
            throw XCTSkip("No private LAN IPv4 interface available")
        }
        let srvQueue = DispatchQueue(label: "test.upstream.childhls")
        let listener = try NWListener(using: .tcp, on: .any)
        let readyExp = expectation(description: "child HLS upstream ready")
        var port: UInt16 = 0
        listener.stateUpdateHandler = { state in
            if case .ready = state {
                port = listener.port?.rawValue ?? 0
                readyExp.fulfill()
            }
        }
        listener.newConnectionHandler = { conn in
            conn.start(queue: srvQueue)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, _ in
                let media = "#EXTM3U\n#EXT-X-VERSION:6\n#EXT-X-TARGETDURATION:6\n#EXTINF:6.0,\nseg1.ts\n#EXT-X-ENDLIST\n"
                let resp = "HTTP/1.1 200 OK\r\nContent-Type: application/vnd.apple.mpegurl\r\nContent-Length: \(media.utf8.count)\r\nConnection: close\r\n\r\n\(media)"
                conn.send(content: Data(resp.utf8), completion: .contentProcessed { _ in conn.cancel() })
            }
        }
        listener.start(queue: srvQueue)
        defer { listener.cancel() }
        wait(for: [readyExp], timeout: 3.0)

        let proxy = LocalMediaProxy()
        proxy.allowLocalNetworkStreams = true
        XCTAssertTrue(proxy.startIfNeeded(allowLoopbackFallback: true))
        defer { proxy.stop() }

        let sid = proxy.registerSession(
            referer: "https://player.example/watch",
            userAgent: "TestUA",
            cookies: nil,
            audioTracks: [
                (label: "Japanese", language: "ja", url: "http://\(upstreamHost):\(port)/audio-ja.m3u8", inlineManifest: nil),
                (label: "English", language: "en", url: "http://\(upstreamHost):\(port)/audio-en.m3u8", inlineManifest: nil)
            ],
            useLoopback: true
        )
        guard let proxiedVideo = proxy.proxiedURL(for: "http://\(upstreamHost):\(port)/720p.m3u8", sessionId: sid, kind: "m3u8"),
              let videoURL = URL(string: proxiedVideo) else {
            XCTFail("Expected proxied child HLS URL")
            return
        }

        // 1. Fetching the child video playlist should synthesize a master containing both #EXT-X-MEDIA:TYPE=AUDIO tracks + inner m3u8_raw video URI
        let exp1 = expectation(description: "synthesized master served")
        var synthMaster = ""
        URLSession.shared.dataTask(with: videoURL) { data, response, error in
            XCTAssertNil(error)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            synthMaster = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            exp1.fulfill()
        }.resume()
        wait(for: [exp1], timeout: 5.0)

        XCTAssertTrue(synthMaster.contains("#EXT-X-MEDIA:TYPE=AUDIO"), "Must preserve separate audio tracks when casting a non-inline child HLS variant")
        XCTAssertTrue(synthMaster.contains("NAME=\"Japanese\""))
        XCTAssertTrue(synthMaster.contains("NAME=\"English\""))
        XCTAssertTrue(synthMaster.contains("&k=m3u8_raw&"), "Inner video URI must use k=m3u8_raw to avoid recursion")

        // 2. Fetching the inner k=m3u8_raw video URI must serve the actual media playlist (#EXTINF), not recurse!
        let innerVideoLine = synthMaster.components(separatedBy: .newlines).first { $0.contains("&k=m3u8_raw&") && !$0.hasPrefix("#") } ?? ""
        guard let innerURL = URL(string: innerVideoLine) else {
            XCTFail("Expected inner m3u8_raw URI, got:\n\(synthMaster)")
            return
        }
        let exp2 = expectation(description: "inner raw media playlist served")
        var rawMedia = ""
        URLSession.shared.dataTask(with: innerURL) { data, response, error in
            XCTAssertNil(error)
            XCTAssertEqual((response as? HTTPURLResponse)?.statusCode, 200)
            rawMedia = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            exp2.fulfill()
        }.resume()
        wait(for: [exp2], timeout: 5.0)

        XCTAssertTrue(rawMedia.contains("#EXTINF:6.0,"), "Inner k=m3u8_raw request must serve the rewritten media playlist")
        XCTAssertFalse(rawMedia.contains("#EXT-X-STREAM-INF"), "Inner k=m3u8_raw request must NOT recurse into another master")

        // 3. Rewriting a master playlist directly must emit k=m3u8_raw on child video/audio/subtitle playlists (no nested masters!)
        let masterInput = """
        #EXTM3U
        #EXT-X-MEDIA:TYPE=AUDIO,GROUP-ID="a",NAME="Japanese",LANGUAGE="ja",DEFAULT=YES,AUTOSELECT=YES,URI="audio_ja.m3u8"
        #EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="s",NAME="English",LANGUAGE="en",DEFAULT=NO,AUTOSELECT=NO,URI="subs_en.m3u8"
        #EXT-X-STREAM-INF:BANDWIDTH=4500000,AUDIO="a",SUBTITLES="s"
        video_1080.m3u8
        """
        let rewrittenMaster = proxy.rewriteM3U8(masterInput, baseURL: URL(string: "http://\(upstreamHost):\(port)/master.m3u8")!, sessionId: sid)
        XCTAssertFalse(rewrittenMaster.contains("&k=m3u8&"), "Child playlist URIs inside a rewritten master must use k=m3u8_raw to prevent nested masters")
        XCTAssertTrue(rewrittenMaster.contains("/playlist.m3u8?") && rewrittenMaster.contains("&k=m3u8_raw&"))
    }

    func testLarge6MBFMP4SegmentStreamsCleanlyThroughCachedSegmentRelay() throws {
        guard let upstreamHost = LocalMediaProxy.currentWiFiIPv4() else {
            throw XCTSkip("No private LAN IPv4 interface available")
        }
        let payloadSize = 6 * 1024 * 1024 // 6 MB high-bitrate fMP4 segment
        var bigBody = Data(count: payloadSize)
        bigBody.withUnsafeMutableBytes { ptr in
            if let base = ptr.bindMemory(to: UInt8.self).baseAddress {
                for i in 0..<payloadSize { base[i] = UInt8(i & 0xFF) }
            }
        }

        let srvQueue = DispatchQueue(label: "test.upstream.bigfmp4")
        let listener = try NWListener(using: .tcp, on: .any)
        let readyExp = expectation(description: "big fmp4 upstream ready")
        var port: UInt16 = 0
        listener.stateUpdateHandler = { state in
            if case .ready = state {
                port = listener.port?.rawValue ?? 0
                readyExp.fulfill()
            }
        }
        listener.newConnectionHandler = { conn in
            conn.start(queue: srvQueue)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 4096) { _, _, _, _ in
                let hdr = "HTTP/1.1 200 OK\r\nContent-Type: video/mp4\r\nContent-Length: \(payloadSize)\r\nConnection: close\r\n\r\n"
                var resp = Data(hdr.utf8)
                resp.append(bigBody)
                conn.send(content: resp, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                    conn.receive(minimumIncompleteLength: 1, maximumLength: 64) { _, _, isComplete, error in
                        if isComplete || error != nil { conn.cancel() }
                    }
                    srvQueue.asyncAfter(deadline: .now() + 5.0) { conn.cancel() }
                })
            }
        }
        listener.start(queue: srvQueue)
        defer { listener.cancel() }
        wait(for: [readyExp], timeout: 3.0)

        let proxy = LocalMediaProxy()
        proxy.allowLocalNetworkStreams = true
        XCTAssertTrue(proxy.startIfNeeded(allowLoopbackFallback: true))
        defer { proxy.stop() }

        let sid = proxy.registerSession(referer: "https://player.example/watch", userAgent: "TestUA", cookies: nil, useLoopback: true)
        guard let proxied = proxy.proxiedURL(for: "http://\(upstreamHost):\(port)/seg-4.m4s", sessionId: sid, kind: "seg_fmp4"),
              let segURL = URL(string: proxied) else {
            XCTFail("Expected proxied seg_fmp4 URL")
            return
        }

        let exp = expectation(description: "6MB seg_fmp4 received intact")
        URLSession.shared.dataTask(with: segURL) { data, response, error in
            XCTAssertNil(error)
            let http = response as? HTTPURLResponse
            XCTAssertEqual(http?.statusCode, 200)
            XCTAssertEqual(http?.value(forHTTPHeaderField: "Content-Type"), "video/mp4")
            XCTAssertEqual(data?.count, payloadSize)
            XCTAssertEqual(data?.prefix(16), bigBody.prefix(16))
            XCTAssertEqual(data?.suffix(16), bigBody.suffix(16))
            exp.fulfill()
        }.resume()
        wait(for: [exp], timeout: 10.0)
    }
}
