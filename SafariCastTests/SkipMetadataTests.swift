import XCTest
@testable import SafariCast

final class SkipMetadataTests: XCTestCase {

    private func makePayload(
        url: String = "https://fetch8.flixcloud.cc/video.m3u8",
        title: String?,
        referer: String? = nil,
        duration: Double? = 1455,
        pageMeta: PageMetadataHint? = nil
    ) -> CastPayload {
        CastPayload(
            url: url,
            title: title,
            artworkURL: nil,
            contentType: "application/x-mpegURL",
            referer: referer,
            userAgent: nil,
            cookies: nil,
            subtitles: nil,
            audioTracks: nil,
            duration: duration,
            resolution: "1080p",
            deviceId: nil,
            deviceName: nil,
            inlineManifest: nil,
            inlineAudioManifest: nil,
            audioBaseURL: nil,
            audioPlaylistURL: nil,
            pageMeta: pageMeta
        )
    }

    func testMediaTitleParserExtractsSeriesSeasonEpisodeAndStripsProviderSuffix() {
        let payload = makePayload(
            title: "Smoking Behind the Supermarket with You - S1 E2 | Lunar",
            referer: "https://example.org/anime/196187/1/2"
        )
        let hint = MediaTitleParser.parse(payload: payload, actualDuration: 1455)
        XCTAssertEqual(hint.cleanTitle, "Smoking Behind the Supermarket with You")
        XCTAssertEqual(hint.season, 1)
        XCTAssertEqual(hint.episode, 2)
        XCTAssertEqual(hint.mediaKind, .anime)
    }

    func testChapterClassificationGuardsGenericIntroAndPrologue() {
        XCTAssertEqual(MediaTitleParser.classifyChapterTitle("Opening", duration: 90), .opening)
        XCTAssertEqual(MediaTitleParser.classifyChapterTitle("ED", duration: 88), .ending)
        XCTAssertEqual(MediaTitleParser.classifyChapterTitle("Intro", duration: 85), .opening)
        XCTAssertNil(MediaTitleParser.classifyChapterTitle("Intro", duration: 15), "Short generic 'Intro' (<35s) must not be treated as a skippable opening")
        XCTAssertNil(MediaTitleParser.classifyChapterTitle("Prologue", duration: 90), "Prologue scenes must never be skipped")
    }

    func testMergeAndCalibrateDropsCorruptCrowdSubmissionWithMismatchedEpisodeLength() {
        // Real regression from AniSkip for MAL 62076 Ep 2: valid OP (1456s) + corrupt ED (739.15s)
        let validOP = SkipSegment(
            kind: .opening,
            startTime: 84.78,
            endTime: 173.26,
            title: "Opening",
            source: .aniSkip,
            confidence: 0.9,
            providerEpisodeLength: 1456.0
        )
        let corruptED = SkipSegment(
            kind: .ending,
            startTime: 650.0,
            endTime: 739.0,
            title: "Ending",
            source: .aniSkip,
            confidence: 0.9,
            providerEpisodeLength: 739.15
        )

        let merged = MetadataLookupService.mergeAndCalibrate(
            segments: [validOP, corruptED],
            actualDuration: 1456.0,
            subtitleHeuristics: []
        )

        XCTAssertEqual(merged.count, 1)
        XCTAssertEqual(merged.first?.kind, .opening)
        XCTAssertEqual(merged.first?.startTime ?? 0, 84.78, accuracy: 0.01)
        XCTAssertEqual(merged.first?.endTime ?? 0, 173.26, accuracy: 0.01)
    }

    func testASSSkipHeuristicsDetectOpeningAndEndingLyrics() {
        let ass = """
        [Events]
        Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
        Dialogue: 0,0:01:25.00,0:01:45.00,OP-Romaji,,0,0,0,,Opening lyrics 1
        Dialogue: 0,0:01:46.00,0:02:05.00,OP-Romaji,,0,0,0,,Opening lyrics 2
        Dialogue: 0,0:02:06.00,0:02:30.00,OP-Romaji,,0,0,0,,Opening lyrics 3
        Dialogue: 0,0:02:31.00,0:02:53.00,OP-Romaji,,0,0,0,,Opening lyrics 4
        Dialogue: 0,0:22:10.00,0:22:30.00,ED-Lyrics,,0,0,0,,Ending lyrics 1
        Dialogue: 0,0:22:31.00,0:22:50.00,ED-Lyrics,,0,0,0,,Ending lyrics 2
        Dialogue: 0,0:22:51.00,0:23:15.00,ED-Lyrics,,0,0,0,,Ending lyrics 3
        Dialogue: 0,0:23:16.00,0:23:38.00,ED-Lyrics,,0,0,0,,Ending lyrics 4
        """

        let heuristics = LocalMediaProxy.extractASSSkipHeuristics(ass)
        let op = heuristics.first { $0.kind == .opening }
        let ed = heuristics.first { $0.kind == .ending }
        XCTAssertNotNil(op)
        XCTAssertNotNil(ed)
        XCTAssertEqual(op?.startTime ?? 0, 85.0, accuracy: 0.1)
        XCTAssertEqual(op?.endTime ?? 0, 173.0, accuracy: 0.1)
        XCTAssertEqual(ed?.startTime ?? 0, 1330.0, accuracy: 0.1)
    }

    @MainActor
    func testSkipSegmentVisibilityAndOneShotAutoSkipLatchWithUndo() {
        let op = SkipSegment(
            kind: .opening,
            startTime: 85.0,
            endTime: 173.0,
            title: "Opening",
            source: .embeddedPlayer,
            confidence: 0.98,
            providerEpisodeLength: 1455.0
        )

        // End margin rule: active from 85.0 up to 171.0 (endTime - 2.0)
        XCTAssertFalse(op.isActive(at: 84.9))
        XCTAssertTrue(op.isActive(at: 85.0))
        XCTAssertTrue(op.isActive(at: 170.9))
        XCTAssertFalse(op.isActive(at: 171.1))

        let engine = SkipPlaybackEngine()
        engine.preferences.lookupEnabled = true
        engine.preferences.autoSkipOpening = true

        var seekTargets: [Double] = []
        engine.onSeekRequested = { seekTargets.append($0) }

        let meta = PageMetadataHint(
            canonicalURL: nil,
            mediaType: "TVEpisode",
            seriesName: "Test Anime",
            season: 1,
            episode: 2,
            year: nil,
            externalIds: nil,
            embeddedSegments: [EmbeddedSkipSegment(kind: "opening", start: 85.0, end: 173.0, title: "Opening")],
            chapterTrackURL: nil
        )
        engine.prepareForPayload(makePayload(title: "Test Anime S1 E2", pageMeta: meta), allowAutoSkipInSession: true)
        engine.applySubtitleHeuristics([op])

        // Entering the Opening automatically triggers one-shot auto-skip to exact endTime (173.0s)
        engine.updatePlayback(currentTime: 90.0, duration: 1455.0, isPlaying: true, allowAutoSkipInSession: true)
        XCTAssertEqual(seekTargets.count, 1)
        XCTAssertEqual(seekTargets[0], 173.0, accuracy: 0.5)
        XCTAssertNotNil(engine.lastAutoSkipUndo)

        // Rewinding via Undo should seek back to previousTime (~90.0s) and NOT re-trigger auto-skip
        engine.undoLastAutoSkip()
        XCTAssertEqual(seekTargets.count, 2)
        XCTAssertEqual(seekTargets[1], 90.0, accuracy: 1.0)
        XCTAssertNil(engine.lastAutoSkipUndo)

        // Feeding 91.0s again must not re-fire auto-skip because the segment is latched
        engine.updatePlayback(currentTime: 91.0, duration: 1455.0, isPlaying: true, allowAutoSkipInSession: true)
        XCTAssertEqual(seekTargets.count, 2, "Auto-skip latch must prevent infinite skip loop after Undo")
    }
}
