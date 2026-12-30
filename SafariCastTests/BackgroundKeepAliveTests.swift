import AVFoundation
import XCTest
@testable import SafariCast

private final class MockAudioKeepAliveBackend: AudioKeepAliveBackend {
    var isPlaying: Bool = false
    var isApplicationActive: Bool = true
    var debugSessionSummary: String = "app=active, cat=Playback, mode=Default, opts=0, other=false, silenced=false, route=Speaker, bg=true"

    var failExclusiveCount: Int = 0
    var failDefaultExclusiveCount: Int = 0
    var failMixCount: Int = 0
    var failPlayStart: Bool = false
    var succeedAsyncActivation: Bool = false

    private(set) var exclusiveCalls: Int = 0
    private(set) var defaultExclusiveCalls: Int = 0
    private(set) var mixFallbackCalls: Int = 0
    private(set) var restoreCategoryCalls: Int = 0
    private(set) var asyncActivationCalls: Int = 0
    private(set) var deactivateCalls: Int = 0
    private(set) var startPlaybackCalls: Int = 0
    private(set) var stopPlaybackCalls: Int = 0
    private(set) var beginRemoteControlCalls: Int = 0
    private(set) var lastWAVByteCount: Int = 0

    func activateExclusiveSession() throws {
        exclusiveCalls += 1
        if failExclusiveCount > 0 {
            failExclusiveCount -= 1
            throw NSError(domain: NSOSStatusErrorDomain, code: 560557684, userInfo: [
                NSLocalizedDescriptionKey: "Session activation failed"
            ])
        }
    }

    func activateDefaultExclusiveSession() throws {
        defaultExclusiveCalls += 1
        if failDefaultExclusiveCount > 0 {
            failDefaultExclusiveCount -= 1
            throw NSError(domain: NSOSStatusErrorDomain, code: 561015905, userInfo: [
                NSLocalizedDescriptionKey: "Session activation failed"
            ])
        }
    }

    func activateMixFallbackSession() throws {
        mixFallbackCalls += 1
        if failMixCount > 0 {
            failMixCount -= 1
            throw NSError(domain: NSOSStatusErrorDomain, code: 561015905, userInfo: [
                NSLocalizedDescriptionKey: "Session activation failed"
            ])
        }
    }

    func restoreDefaultCategoryWithoutActivating() {
        restoreCategoryCalls += 1
    }

    func deactivateSession() {
        deactivateCalls += 1
    }

    func startSilentPlayback(wavData: Data) throws -> Bool {
        startPlaybackCalls += 1
        lastWAVByteCount = wavData.count
        if failPlayStart {
            isPlaying = false
            return false
        }
        isPlaying = true
        return true
    }

    func stopSilentPlayback() {
        stopPlaybackCalls += 1
        isPlaying = false
    }

    func resetPlayer() {
        isPlaying = false
    }

    func beginRemoteControlEvents() {
        beginRemoteControlCalls += 1
    }

    func endRemoteControlEvents() {}

    func activateAsyncIfSupported(completion: @escaping (Bool, Error?) -> Void) -> Bool {
        guard succeedAsyncActivation else { return false }
        asyncActivationCalls += 1
        completion(true, nil)
        return true
    }
}

final class BackgroundKeepAliveTests: XCTestCase {

    func testSilentWAVHeaderAndPayloadSize() {
        let wav = BackgroundKeepAlive.makeSilentWAV(seconds: 2)
        // 8000 Hz * 2s * 1ch * 2 bytes = 32000 bytes + 44 byte RIFF/WAVE header
        XCTAssertEqual(wav.count, 44 + 32000)
        XCTAssertEqual(String(data: wav.prefix(4), encoding: .ascii), "RIFF")
        XCTAssertEqual(String(data: wav.subdata(in: 8..<12), encoding: .ascii), "WAVE")
        XCTAssertEqual(String(data: wav.subdata(in: 36..<40), encoding: .ascii), "data")
    }

    func testStartActivatesExclusiveSessionAndStartsPlayback() {
        let backend = MockAudioKeepAliveBackend()
        let keepAlive = BackgroundKeepAlive(backend: backend)

        keepAlive.start(
            title: "Episode 2",
            subtitle: "Family Room TV",
            duration: 1455,
            currentTime: 85,
            isPlaying: true
        )

        XCTAssertTrue(keepAlive.isActiveIntent)
        XCTAssertTrue(keepAlive.isPlaying)
        XCTAssertFalse(keepAlive.isUsingMixFallback)
        XCTAssertFalse(keepAlive.hasPendingRetry)
        XCTAssertEqual(backend.exclusiveCalls, 1)
        XCTAssertEqual(backend.defaultExclusiveCalls, 0)
        XCTAssertEqual(backend.mixFallbackCalls, 0)
        XCTAssertEqual(backend.startPlaybackCalls, 1)
        XCTAssertEqual(backend.beginRemoteControlCalls, 1)
        XCTAssertEqual(backend.lastWAVByteCount, 44 + 32000)
    }

    func testMoviePlaybackFailureFallsBackToDefaultExclusiveWithoutMix() {
        let backend = MockAudioKeepAliveBackend()
        backend.failExclusiveCount = 1
        backend.failDefaultExclusiveCount = 0
        let keepAlive = BackgroundKeepAlive(backend: backend)

        keepAlive.start(
            title: "Episode 2",
            subtitle: "Family Room TV",
            duration: 1455,
            currentTime: 0,
            isPlaying: true
        )

        XCTAssertTrue(keepAlive.isPlaying)
        XCTAssertFalse(keepAlive.isUsingMixFallback, "Should stay exclusive via .default mode instead of dropping Lock Screen controls")
        XCTAssertEqual(backend.exclusiveCalls, 1)
        XCTAssertEqual(backend.defaultExclusiveCalls, 1)
        XCTAssertEqual(backend.mixFallbackCalls, 0)
    }

    func testExclusiveFailureFallsBackToMixWithOthersAndUpgradesOnForeground() {
        let backend = MockAudioKeepAliveBackend()
        backend.failExclusiveCount = 1 // Blocked once during Safari handoff
        backend.failDefaultExclusiveCount = 1
        let keepAlive = BackgroundKeepAlive(backend: backend)

        keepAlive.start(
            title: "Episode 2",
            subtitle: "Family Room TV",
            duration: 1455,
            currentTime: 0,
            isPlaying: true
        )

        XCTAssertTrue(keepAlive.isPlaying, "Must keep silent playback running via .mixWithOthers when exclusive session is blocked")
        XCTAssertTrue(keepAlive.isUsingMixFallback)
        XCTAssertTrue(keepAlive.hasPendingUpgrade, "Should schedule foreground exclusive upgrade")
        XCTAssertEqual(backend.exclusiveCalls, 1)
        XCTAssertEqual(backend.defaultExclusiveCalls, 1)
        XCTAssertEqual(backend.mixFallbackCalls, 1)

        // Foreground return upgrades back to exclusive Lock Screen ownership
        keepAlive.ensureRunning(reason: "foreground")
        XCTAssertFalse(keepAlive.isUsingMixFallback)
        XCTAssertFalse(keepAlive.hasPendingUpgrade)
        XCTAssertEqual(backend.exclusiveCalls, 2)
    }

    func testRepeatedEnsureRunningWhenSessionFailsRespectsBackoffRestoresCategoryAndThrottlesLogs() {
        let backend = MockAudioKeepAliveBackend()
        backend.failExclusiveCount = 100
        backend.failDefaultExclusiveCount = 100
        backend.failMixCount = 100
        backend.failPlayStart = true
        let keepAlive = BackgroundKeepAlive(backend: backend)

        var logs: [String] = []
        keepAlive.onLog = { logs.append($0) }

        keepAlive.start(
            title: "Episode 2",
            subtitle: "Family Room TV",
            duration: 1455,
            currentTime: 0,
            isPlaying: true
        )

        // Routine MEDIA_STATUS polls must respect the pending retry timer and NOT hammer AVAudioSession or spam logs
        for _ in 0..<25 {
            keepAlive.ensureRunning(reason: "ensureRunning")
        }

        XCTAssertFalse(keepAlive.isPlaying)
        XCTAssertTrue(keepAlive.hasPendingRetry, "Exactly one debounced retry should be scheduled")
        XCTAssertEqual(backend.exclusiveCalls, 1, "Routine ensureRunning polls must respect pending backoff timer")
        XCTAssertEqual(backend.restoreCategoryCalls, 1, "Must restore default category so opts=1 (.mixWithOthers) isn't left dangling")
        XCTAssertEqual(backend.beginRemoteControlCalls, 0, "Should not claim remote controls before silent playback is running")
        let failureLogs = logs.filter { $0.contains("Audio session failed") }
        XCTAssertEqual(failureLogs.count, 1, "Failure logs must never flood on repeated polls")

        // High-priority foreground trigger bypasses backoff and logs transparently
        keepAlive.ensureRunning(reason: "foreground")
        XCTAssertEqual(backend.exclusiveCalls, 2, "Foreground transition must immediately retry activation")
        XCTAssertEqual(logs.filter { $0.contains("Audio session failed") }.count, 2, "Foreground failures must never be silently swallowed")

        keepAlive.stop()
        XCTAssertFalse(keepAlive.isActiveIntent)
        XCTAssertFalse(keepAlive.hasPendingRetry)
        XCTAssertEqual(backend.deactivateCalls, 1)
    }

    func testInactiveStartRecoversAutomaticallyWhenAppBecomesActive() {
        let backend = MockAudioKeepAliveBackend()
        backend.isApplicationActive = false
        backend.failExclusiveCount = 1
        backend.failDefaultExclusiveCount = 1
        backend.failMixCount = 1
        let keepAlive = BackgroundKeepAlive(backend: backend)

        // Simulates .onOpenURL firing before scenePhase / UIApplication becomes .active
        keepAlive.start(
            title: "Episode 2",
            subtitle: "Family Room TV",
            duration: 1455,
            currentTime: 0,
            isPlaying: true
        )

        XCTAssertFalse(keepAlive.isPlaying)
        XCTAssertTrue(keepAlive.hasPendingRetry)
        XCTAssertEqual(backend.restoreCategoryCalls, 1)

        // App finishes promoting to foreground; routine ensureRunning OR didBecomeActive immediately recovers
        backend.isApplicationActive = true
        keepAlive.ensureRunning(reason: "ensureRunning")

        XCTAssertTrue(keepAlive.isPlaying, "Becoming foreground-active must cancel background backoff and activate immediately")
        XCTAssertFalse(keepAlive.hasPendingRetry)
        XCTAssertEqual(backend.beginRemoteControlCalls, 1)
    }

    func testCategoryChangeRouteNotificationDoesNotTriggerRecursiveRetryLoop() {
        let backend = MockAudioKeepAliveBackend()
        backend.failExclusiveCount = 10
        backend.failDefaultExclusiveCount = 10
        backend.failMixCount = 10
        backend.failPlayStart = true
        let keepAlive = BackgroundKeepAlive(backend: backend)

        keepAlive.start(
            title: "Episode 2",
            subtitle: "Family Room TV",
            duration: 1455,
            currentTime: 0,
            isPlaying: true
        )
        XCTAssertEqual(backend.exclusiveCalls, 1)

        NotificationCenter.default.post(
            name: AVAudioSession.routeChangeNotification,
            object: nil,
            userInfo: [AVAudioSessionRouteChangeReasonKey: AVAudioSession.RouteChangeReason.categoryChange.rawValue]
        )

        let exp = expectation(description: "Drain main queue")
        DispatchQueue.main.async { exp.fulfill() }
        wait(for: [exp], timeout: 1.0)

        XCTAssertEqual(backend.exclusiveCalls, 1, "Category-change route notifications from our own setCategory calls must be ignored")
    }

    func testDirectPlayerRescueSucceedsWhenSyncActivationThrowsInForeground() {
        let backend = MockAudioKeepAliveBackend()
        backend.isApplicationActive = true
        backend.failExclusiveCount = 1
        backend.failDefaultExclusiveCount = 1
        backend.failMixCount = 1
        backend.failPlayStart = false
        let keepAlive = BackgroundKeepAlive(backend: backend)

        keepAlive.start(
            title: "Episode 2",
            subtitle: "Family Room TV",
            duration: 1455,
            currentTime: 0,
            isPlaying: true
        )

        XCTAssertTrue(keepAlive.isPlaying, "Direct AVAudioPlayer start should rescue foreground playback when explicit setActive throws")
        XCTAssertFalse(keepAlive.hasPendingRetry)
        XCTAssertEqual(backend.beginRemoteControlCalls, 1)
    }

    func testAppInfoPlistDeclaresBackgroundAudioAndCastBonjour() {
        let appBundle = Bundle(for: BackgroundKeepAlive.self)
        let bgModes = appBundle.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String] ?? []
        XCTAssertTrue(bgModes.contains("audio"), "SafariCast must declare UIBackgroundModes = [audio] to stay alive when locked or backgrounded")

        let bonjour = appBundle.object(forInfoDictionaryKey: "NSBonjourServices") as? [String] ?? []
        XCTAssertTrue(bonjour.contains("_googlecast._tcp"), "SafariCast must declare _googlecast._tcp in NSBonjourServices")

        let mdeProtocols = appBundle.object(forInfoDictionaryKey: "MDESupportedProtocols") as? [String: String]
        XCTAssertEqual(
            mdeProtocols?["media-device-protocol.com.ankur.safaricast.cast"],
            CastClient.defaultMediaReceiverAppId,
            "Host app Info.plist must declare MDESupportedProtocols matching SafariCastMediaDevice without carrying the extension entitlement"
        )
    }

    func testRealSystemAudioKeepAliveActivatesInForeground() {
        let backend = SystemAudioKeepAliveBackend()
        let keepAlive = BackgroundKeepAlive(backend: backend)
        var logs: [String] = []
        keepAlive.onLog = { logs.append($0) }

        keepAlive.start(
            title: "Live Device Audio Test",
            subtitle: "SafariCast",
            duration: 120,
            currentTime: 0,
            isPlaying: true
        )
        defer { keepAlive.stop() }

        XCTAssertTrue(
            keepAlive.isPlaying,
            "Real AVAudioSession keep-alive must activate in foreground! summary=\(keepAlive.debugSummary) logs=\(logs)"
        )
    }
}
