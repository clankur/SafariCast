import AVFoundation
import MediaPlayer
import UIKit

/// Testable abstraction around `AVAudioSession` and `AVAudioPlayer` so `BackgroundKeepAlive`
/// activation, `.mixWithOthers` fallback, foreground upgrade, and retry deduplication can be unit-tested.
protocol AudioKeepAliveBackend: AnyObject {
    var isPlaying: Bool { get }
    var debugSessionSummary: String { get }
    var isApplicationActive: Bool { get }
    var applicationStateLabel: String { get }
    func activateExclusiveSession() throws
    func activateDefaultExclusiveSession() throws
    func activateMixFallbackSession() throws
    func restoreDefaultCategoryWithoutActivating()
    func deactivateSession()
    func startSilentPlayback(wavData: Data) throws -> Bool
    func stopSilentPlayback()
    func resetPlayer()
    func beginRemoteControlEvents()
    func endRemoteControlEvents()
    func activateAsyncIfSupported(completion: @escaping (Bool, Error?) -> Void) -> Bool
}

extension AudioKeepAliveBackend {
    var applicationStateLabel: String {
        isApplicationActive ? "active" : "bg"
    }

    func activateDefaultExclusiveSession() throws {
        try activateExclusiveSession()
    }

    func restoreDefaultCategoryWithoutActivating() {}

    func activateAsyncIfSupported(completion: @escaping (Bool, Error?) -> Void) -> Bool {
        false
    }
}

final class SystemAudioKeepAliveBackend: AudioKeepAliveBackend {
    private var audioPlayer: AVAudioPlayer?

    var isPlaying: Bool { audioPlayer?.isPlaying == true }

    var isApplicationActive: Bool {
        UIApplication.shared.applicationState == .active
    }

    var applicationStateLabel: String {
        switch UIApplication.shared.applicationState {
        case .active: return "active"
        case .inactive: return "inactive"
        case .background: return "bg"
        @unknown default: return "unknown"
        }
    }

    var debugSessionSummary: String {
        let s = AVAudioSession.sharedInstance()
        let cat = s.category.rawValue.replacingOccurrences(of: "AVAudioSessionCategory", with: "")
        let mode = s.mode.rawValue.replacingOccurrences(of: "AVAudioSessionMode", with: "")
        let outputs = s.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: "+")
        let route = outputs.isEmpty ? "none" : outputs
        let bgModes = (Bundle.main.object(forInfoDictionaryKey: "UIBackgroundModes") as? [String]) ?? []
        let bgAudio = bgModes.contains("audio")
        return "app=\(applicationStateLabel), cat=\(cat), mode=\(mode), opts=\(s.categoryOptions.rawValue), other=\(s.isOtherAudioPlaying), silenced=\(s.secondaryAudioShouldBeSilencedHint), route=\(route), bg=\(bgAudio)"
    }

    func activateExclusiveSession() throws {
        let session = AVAudioSession.sharedInstance()
        // Prefer exclusive .playback so iOS Lock Screen & Control Center Now Playing controls appear
        try session.setCategory(.playback, mode: .moviePlayback, options: [])
        try session.setActive(true)
    }

    func activateDefaultExclusiveSession() throws {
        let session = AVAudioSession.sharedInstance()
        // Exclusive .playback with .default mode avoids video-specific routing policies while keeping Lock Screen controls
        try session.setCategory(.playback, mode: .default, options: [])
        try session.setActive(true)
    }

    func activateMixFallbackSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try session.setActive(true)
    }

    func restoreDefaultCategoryWithoutActivating() {
        // Avoid leaving .mixWithOthers (opts=1) dangling on AVAudioSession after a failed mix fallback
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default, options: [])
    }

    func deactivateSession() {
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }

    func startSilentPlayback(wavData: Data) throws -> Bool {
        if audioPlayer == nil {
            let player = try AVAudioPlayer(data: wavData)
            player.numberOfLoops = -1
            // Non-zero gain on all-zero PCM samples stays 100% digitally silent while ensuring iOS treats the session as active
            player.volume = 0.01
            player.prepareToPlay()
            self.audioPlayer = player
        }
        return audioPlayer?.play() ?? false
    }

    func stopSilentPlayback() {
        audioPlayer?.stop()
        audioPlayer = nil
    }

    func resetPlayer() {
        audioPlayer = nil
    }

    func beginRemoteControlEvents() {
        DispatchQueue.main.async {
            UIApplication.shared.beginReceivingRemoteControlEvents()
        }
    }

    func endRemoteControlEvents() {
        DispatchQueue.main.async {
            UIApplication.shared.endReceivingRemoteControlEvents()
        }
    }

    func activateAsyncIfSupported(completion: @escaping (Bool, Error?) -> Void) -> Bool {
        #if canImport(MediaDevice)
        if #available(iOS 27.0, *) {
            let session = AVAudioSession.sharedInstance()
            try? session.setCategory(.playback, mode: .default, options: [])
            session.activate(options: []) { activated, error in
                DispatchQueue.main.async {
                    completion(activated, error)
                }
            }
            return true
        }
        #endif
        return false
    }
}

/// Keeps the app alive in the background while proxying video to Chromecast,
/// and surfaces native Play/Pause/Scrub/±15s controls on the iOS Lock Screen & Control Center.
final class BackgroundKeepAlive {
    private let backend: AudioKeepAliveBackend
    private var shouldBeActive = false
    private var usingMixFallback = false
    private var retryWorkItem: DispatchWorkItem?
    private var upgradeWorkItem: DispatchWorkItem?
    private var retryAttempt = 0
    private var consecutiveFailureCount = 0
    private var lastLoggedFailureSignature: String?
    private var lastFailedWhileActive = false
    private var asyncActivationInFlight = false
    private var interruptionObserver: NSObjectProtocol?
    private var routeChangeObserver: NSObjectProtocol?
    private var mediaResetObserver: NSObjectProtocol?
    private var didBecomeActiveObserver: NSObjectProtocol?
    private var resumptionObserver: NSObjectProtocol?
    private var backgroundTaskId: UIBackgroundTaskIdentifier = .invalid
    private var cachedArtworkURL: String?
    private var cachedArtwork: MPMediaItemArtwork?

    init(backend: AudioKeepAliveBackend = SystemAudioKeepAliveBackend()) {
        self.backend = backend
    }

    var isPlaying: Bool { backend.isPlaying }
    var isActiveIntent: Bool { shouldBeActive }
    var isUsingMixFallback: Bool { usingMixFallback }
    var hasPendingRetry: Bool { retryWorkItem != nil }
    var hasPendingUpgrade: Bool { upgradeWorkItem != nil }

    var debugSummary: String {
        "playing=\(backend.isPlaying), mix=\(usingMixFallback), \(backend.debugSessionSummary)"
    }

    var onPlay: (() -> Void)?
    var onPause: (() -> Void)?
    var onTogglePlayPause: (() -> Void)?
    var onSkipForward: ((Double) -> Void)?
    var onSkipBackward: ((Double) -> Void)?
    var onSeek: ((Double) -> Void)?
    var onLog: ((String) -> Void)?

    private var commandsConfigured = false

    deinit {
        if let obs = interruptionObserver { NotificationCenter.default.removeObserver(obs) }
        if let obs = routeChangeObserver { NotificationCenter.default.removeObserver(obs) }
        if let obs = mediaResetObserver { NotificationCenter.default.removeObserver(obs) }
        if let obs = didBecomeActiveObserver { NotificationCenter.default.removeObserver(obs) }
        if let obs = resumptionObserver { NotificationCenter.default.removeObserver(obs) }
    }

    func start(title: String, subtitle: String, duration: Double, currentTime: Double, isPlaying: Bool, artworkURL: String? = nil) {
        shouldBeActive = true
        configureRemoteCommandsIfNeeded()
        observeInterruptionsIfNeeded()
        activateSilentPlayer(reason: "start")
        loadArtworkIfNeeded(urlString: artworkURL)
        updateNowPlaying(title: title, subtitle: subtitle, duration: duration, currentTime: currentTime, isPlaying: isPlaying)
    }

    private func isHighPriorityTrigger(_ reason: String) -> Bool {
        reason == "start"
            || reason == "foreground"
            || reason == "didBecomeActive"
            || reason == "play"
            || reason == "willResignActive"
            || reason == "interruptionEnded"
            || reason == "resumptionRecommendation"
            || reason == "mediaReset"
            || reason.hasPrefix("routeChange")
    }

    private func activateSilentPlayer(reason: String) {
        guard shouldBeActive else { return }
        if backend.isPlaying {
            // If we fell back to .mixWithOthers earlier and we're now active in foreground, try upgrading for Lock Screen controls
            if usingMixFallback && (reason == "foreground" || reason == "didBecomeActive") {
                tryUpgradeToExclusiveSession()
            }
            resetRetryState()
            endGraceBackgroundTask()
            return
        }

        let highPriority = isHighPriorityTrigger(reason)
        let isForegroundTrigger = (reason == "foreground" || reason == "didBecomeActive")

        // Respect scheduled retry backoff on routine MEDIA_STATUS polls so we don't hammer AVAudioSession
        // every 1-2s, EXCEPT when the app has just transitioned from non-active to active in foreground.
        if !highPriority && retryWorkItem != nil {
            if !lastFailedWhileActive && backend.isApplicationActive {
                retryWorkItem?.cancel()
                retryWorkItem = nil
                retryAttempt = 0
            } else {
                return
            }
        }

        // Entering foreground resets any long background backoff so SpringBoard micro-races recover in 0.25s.
        if isForegroundTrigger {
            retryWorkItem?.cancel()
            retryWorkItem = nil
            retryAttempt = 0
        }

        let activationMode: String
        do {
            try backend.activateExclusiveSession()
            usingMixFallback = false
            activationMode = "exclusive"
        } catch {
            let primaryCode = (error as NSError).code
            do {
                try backend.activateDefaultExclusiveSession()
                usingMixFallback = false
                activationMode = "exclusive-default"
                onLog?("[KeepAlive] .moviePlayback blocked (code \(primaryCode)) -> active with .default exclusive (\(reason))")
            } catch {
                let defaultCode = (error as NSError).code
                do {
                    try backend.activateMixFallbackSession()
                    usingMixFallback = true
                    activationMode = "mix"
                    onLog?("[KeepAlive] Exclusive audio blocked (codes \(primaryCode)/\(defaultCode)) -> active with .mixWithOthers fallback (\(reason))")
                    scheduleForegroundExclusiveUpgrade()
                } catch {
                    let fallbackCode = (error as NSError).code
                    usingMixFallback = false
                    backend.restoreDefaultCategoryWithoutActivating()

                    // When foreground-active, attempt direct AVAudioPlayer start as a last-ditch rescue
                    // in case AVAudioPlayer's internal activation succeeds despite explicit setActive throwing.
                    if backend.isApplicationActive {
                        if let started = try? backend.startSilentPlayback(wavData: Self.makeSilentWAV(seconds: 2)), started, backend.isPlaying {
                            resetRetryState()
                            endGraceBackgroundTask()
                            backend.beginRemoteControlEvents()
                            onLog?("[KeepAlive] Active (direct-player after \(primaryCode)/\(defaultCode)/\(fallbackCode), \(reason), \(backend.debugSessionSummary))")
                            return
                        }
                        tryAsyncActivationRecovery(reason: reason)
                    }

                    consecutiveFailureCount += 1
                    lastFailedWhileActive = backend.isApplicationActive
                    let signature = "\(primaryCode)/\(defaultCode)/\(fallbackCode)/\(backend.applicationStateLabel)"
                    let shouldLog = consecutiveFailureCount == 1
                        || highPriority
                        || signature != lastLoggedFailureSignature
                        || consecutiveFailureCount % 10 == 0
                    if shouldLog {
                        lastLoggedFailureSignature = signature
                        onLog?("[KeepAlive] Audio session failed (\(reason), codes \(primaryCode)/\(defaultCode)/\(fallbackCode), \(backend.debugSessionSummary)): \(error.localizedDescription)")
                    }
                    scheduleRetryActivate()
                    return
                }
            }
        }

        do {
            let wav = Self.makeSilentWAV(seconds: 2)
            let started = try backend.startSilentPlayback(wavData: wav)
            if started {
                resetRetryState()
                endGraceBackgroundTask()
                backend.beginRemoteControlEvents()
                onLog?("[KeepAlive] Active (\(activationMode), \(reason), \(backend.debugSessionSummary))")
            } else {
                consecutiveFailureCount += 1
                lastFailedWhileActive = backend.isApplicationActive
                if consecutiveFailureCount == 1 || highPriority || consecutiveFailureCount % 10 == 0 {
                    onLog?("[KeepAlive] AVAudioPlayer.play() returned false (\(reason), \(backend.debugSessionSummary)) — retrying")
                }
                scheduleRetryActivate()
            }
        } catch {
            consecutiveFailureCount += 1
            lastFailedWhileActive = backend.isApplicationActive
            onLog?("[KeepAlive] AVAudioPlayer init failed: \(error.localizedDescription)")
            scheduleRetryActivate()
        }
    }

    private func tryAsyncActivationRecovery(reason: String) {
        guard !asyncActivationInFlight else { return }
        asyncActivationInFlight = true
        let startedAsync = backend.activateAsyncIfSupported { [weak self] activated, error in
            guard let self else { return }
            self.asyncActivationInFlight = false
            guard self.shouldBeActive, !self.backend.isPlaying else { return }
            if activated {
                do {
                    let started = try self.backend.startSilentPlayback(wavData: Self.makeSilentWAV(seconds: 2))
                    if started {
                        self.usingMixFallback = false
                        self.resetRetryState()
                        self.endGraceBackgroundTask()
                        self.backend.beginRemoteControlEvents()
                        self.onLog?("[KeepAlive] Active (async, \(reason), \(self.backend.debugSessionSummary))")
                    }
                } catch {
                    self.onLog?("[KeepAlive] Async player start failed: \(error.localizedDescription)")
                }
            } else if let error {
                let code = (error as NSError).code
                self.onLog?("[KeepAlive] Async activation failed (code \(code), \(self.backend.debugSessionSummary))")
            }
        }
        if !startedAsync {
            asyncActivationInFlight = false
        }
    }

    private func resetRetryState() {
        retryAttempt = 0
        consecutiveFailureCount = 0
        lastLoggedFailureSignature = nil
        retryWorkItem?.cancel()
        retryWorkItem = nil
    }

    private func tryUpgradeToExclusiveSession() {
        upgradeWorkItem?.cancel()
        upgradeWorkItem = nil
        do {
            try backend.activateExclusiveSession()
            usingMixFallback = false
            onLog?("[KeepAlive] Upgraded to exclusive Lock Screen audio session")
        } catch {
            do {
                try backend.activateDefaultExclusiveSession()
                usingMixFallback = false
                onLog?("[KeepAlive] Upgraded to exclusive (.default) Lock Screen audio session")
            } catch {
                // Stay on working .mixWithOthers session
            }
        }
    }

    private func scheduleForegroundExclusiveUpgrade() {
        upgradeWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.upgradeWorkItem = nil
            guard self.shouldBeActive, self.usingMixFallback else { return }
            guard self.backend.isApplicationActive else { return }
            self.tryUpgradeToExclusiveSession()
        }
        upgradeWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    private func scheduleRetryActivate() {
        guard shouldBeActive, retryWorkItem == nil else { return }
        // Fast foreground micro-retries handle SpringBoard/onOpenURL activation races (561015905);
        // gentler background backoff avoids waking or hammering AVAudioSession while inactive.
        let delays: [TimeInterval] = backend.isApplicationActive
            ? [0.25, 0.75, 1.5, 3.0, 6.0, 12.0]
            : [1.5, 3.0, 6.0, 12.0, 20.0]
        let delay = delays[min(retryAttempt, delays.count - 1)]
        retryAttempt += 1
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.retryWorkItem = nil
            guard self.shouldBeActive, !self.backend.isPlaying else { return }
            self.activateSilentPlayer(reason: "retry")
        }
        retryWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func beginGraceBackgroundTask() {
        guard backgroundTaskId == .invalid else { return }
        backgroundTaskId = UIApplication.shared.beginBackgroundTask(withName: "SafariCastKeepAliveGrace") { [weak self] in
            self?.onLog?("[KeepAlive] Background grace task expired")
            self?.endGraceBackgroundTask()
        }
    }

    private func endGraceBackgroundTask() {
        guard backgroundTaskId != .invalid else { return }
        let id = backgroundTaskId
        backgroundTaskId = .invalid
        UIApplication.shared.endBackgroundTask(id)
    }

    private func loadArtworkIfNeeded(urlString: String?) {
        guard let urlString, !urlString.isEmpty, let url = URL(string: urlString) else {
            cachedArtworkURL = nil
            cachedArtwork = nil
            return
        }
        if cachedArtworkURL == urlString && cachedArtwork != nil { return }
        cachedArtworkURL = urlString
        cachedArtwork = nil
        URLSession.shared.dataTask(with: url) { [weak self] data, _, _ in
            guard let self, let data, let image = UIImage(data: data) else { return }
            let art = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
            DispatchQueue.main.async {
                guard self.cachedArtworkURL == urlString else { return }
                self.cachedArtwork = art
                let center = MPNowPlayingInfoCenter.default()
                if var existing = center.nowPlayingInfo {
                    existing[MPMediaItemPropertyArtwork] = art
                    center.nowPlayingInfo = existing
                }
            }
        }.resume()
    }

    func updateNowPlaying(title: String, subtitle: String, duration: Double, currentTime: Double, isPlaying: Bool) {
        let clampedTime = duration > 0 ? min(duration, max(0, currentTime)) : max(0, currentTime)
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: subtitle,
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.video.rawValue,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: clampedTime,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: 1.0,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
            MPNowPlayingInfoPropertyIsLiveStream: duration <= 0
        ]
        if duration > 0 {
            info[MPMediaItemPropertyPlaybackDuration] = duration
        }
        if let art = cachedArtwork {
            info[MPMediaItemPropertyArtwork] = art
        }
        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = info
        center.playbackState = isPlaying ? .playing : .paused
    }

    func stop() {
        shouldBeActive = false
        usingMixFallback = false
        asyncActivationInFlight = false
        lastFailedWhileActive = false
        resetRetryState()
        upgradeWorkItem?.cancel()
        upgradeWorkItem = nil
        endGraceBackgroundTask()
        backend.stopSilentPlayback()
        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = nil
        center.playbackState = .stopped
        backend.endRemoteControlEvents()
        backend.deactivateSession()
    }

    func ensureRunning(reason: String = "ensureRunning") {
        guard shouldBeActive else { return }
        if !backend.isPlaying || (usingMixFallback && (reason == "foreground" || reason == "didBecomeActive")) {
            activateSilentPlayer(reason: reason)
        }
    }

    private func observeInterruptionsIfNeeded() {
        guard interruptionObserver == nil else { return }

        didBecomeActiveObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.shouldBeActive else { return }
            self.ensureRunning(reason: "didBecomeActive")
        }

        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self, self.shouldBeActive else { return }
            guard let rawType = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: rawType) else { return }
            if type == .began {
                self.onLog?("[KeepAlive] Audio interrupted (\(self.backend.debugSessionSummary))")
                self.beginGraceBackgroundTask()
            } else if type == .ended {
                self.activateSilentPlayer(reason: "interruptionEnded")
            }
        }

        #if canImport(MediaDevice)
        if #available(iOS 27.0, *) {
            resumptionObserver = NotificationCenter.default.addObserver(
                forName: AVAudioSession.resumptionRecommendationNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                guard let self, self.shouldBeActive, !self.backend.isPlaying else { return }
                self.activateSilentPlayer(reason: "resumptionRecommendation")
            }
        }
        #endif

        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self, self.shouldBeActive else { return }
            let reasonVal = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
            // Ignore our own setCategory() calls so failed fallback switches never create a recursive routeChange loop!
            if reasonVal == AVAudioSession.RouteChangeReason.categoryChange.rawValue {
                return
            }
            guard !self.backend.isPlaying else { return }
            // AirPods/Bluetooth disconnect pauses AVAudioPlayer automatically on iOS; resume immediately so proxy stays awake!
            self.activateSilentPlayer(reason: "routeChange(\(reasonVal))")
        }

        mediaResetObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.shouldBeActive else { return }
            self.backend.resetPlayer()
            self.onLog?("[KeepAlive] Media services reset -> restarting")
            self.activateSilentPlayer(reason: "mediaReset")
        }
    }

    private func configureRemoteCommandsIfNeeded() {
        guard !commandsConfigured else { return }
        commandsConfigured = true
        let cc = MPRemoteCommandCenter.shared()

        // Disable next/previous track so iOS displays the ±15s skip buttons on Lock Screen & Control Center
        cc.nextTrackCommand.isEnabled = false
        cc.previousTrackCommand.isEnabled = false
        cc.seekForwardCommand.isEnabled = false
        cc.seekBackwardCommand.isEnabled = false

        cc.playCommand.isEnabled = true
        cc.playCommand.addTarget { [weak self] _ in
            self?.onPlay?()
            return .success
        }

        cc.pauseCommand.isEnabled = true
        cc.pauseCommand.addTarget { [weak self] _ in
            self?.onPause?()
            return .success
        }

        cc.togglePlayPauseCommand.isEnabled = true
        cc.togglePlayPauseCommand.addTarget { [weak self] _ in
            self?.onTogglePlayPause?()
            return .success
        }

        cc.skipForwardCommand.isEnabled = true
        cc.skipForwardCommand.preferredIntervals = [15]
        cc.skipForwardCommand.addTarget { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 15
            self?.onSkipForward?(interval)
            return .success
        }

        cc.skipBackwardCommand.isEnabled = true
        cc.skipBackwardCommand.preferredIntervals = [15]
        cc.skipBackwardCommand.addTarget { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 15
            self?.onSkipBackward?(interval)
            return .success
        }

        cc.changePlaybackPositionCommand.isEnabled = true
        cc.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let pos = (event as? MPChangePlaybackPositionCommandEvent)?.positionTime else {
                return .commandFailed
            }
            self?.onSeek?(pos)
            return .success
        }
    }

    /// Builds a valid 8kHz 16-bit mono silent PCM WAV in memory.
    static func makeSilentWAV(seconds: Int) -> Data {
        let sampleRate: UInt32 = 8000
        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let dataSize = sampleRate * UInt32(seconds) * UInt32(numChannels) * UInt32(bitsPerSample / 8)
        let chunkSize = 36 + dataSize
        let byteRate = sampleRate * UInt32(numChannels) * UInt32(bitsPerSample / 8)
        let blockAlign = numChannels * (bitsPerSample / 8)

        var data = Data()
        data.append(contentsOf: "RIFF".utf8)
        data.append(littleEndian: chunkSize)
        data.append(contentsOf: "WAVE".utf8)
        data.append(contentsOf: "fmt ".utf8)
        data.append(littleEndian: UInt32(16))
        data.append(littleEndian: UInt16(1)) // PCM
        data.append(littleEndian: numChannels)
        data.append(littleEndian: sampleRate)
        data.append(littleEndian: byteRate)
        data.append(littleEndian: blockAlign)
        data.append(littleEndian: bitsPerSample)
        data.append(contentsOf: "data".utf8)
        data.append(littleEndian: dataSize)
        data.append(Data(count: Int(dataSize)))
        return data
    }
}

private extension Data {
    mutating func append<T: FixedWidthInteger>(littleEndian value: T) {
        var v = value.littleEndian
        Swift.withUnsafeBytes(of: &v) { append(contentsOf: $0) }
    }
}
