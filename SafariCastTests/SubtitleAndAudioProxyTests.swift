import XCTest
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
}
