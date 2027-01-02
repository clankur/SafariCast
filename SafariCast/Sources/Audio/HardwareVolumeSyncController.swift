import AVFoundation
import MediaPlayer
import UIKit

/// Testable abstraction over iOS hardware volume observation (`AVAudioSession.outputVolume`)
/// and programmatic system volume updates (`MPVolumeView`'s internal `UISlider`).
@MainActor
protocol SystemVolumeBackend: AnyObject {
    var currentVolume: Float { get }
    var isApplicationActive: Bool { get }
    var isOtherAudioPlaying: Bool { get }
    var onVolumeDidChange: ((Float) -> Void)? { get set }
    var onAudioRouteDidChange: ((AVAudioSession.RouteChangeReason) -> Void)? { get set }

    func startObserving()
    func stopObserving(restoreVolume: Float?)
    func setSystemVolume(_ volume: Float)
    func ensureAttachedForForeground()
}

/// Real iOS hardware volume backend using `AVAudioSession.outputVolume` KVO
/// and an off-screen `MPVolumeView` attached to the active window only while casting.
@MainActor
final class IOSHardwareVolumeBackend: SystemVolumeBackend {
    var onVolumeDidChange: ((Float) -> Void)?
    var onAudioRouteDidChange: ((AVAudioSession.RouteChangeReason) -> Void)?

    private var volumeObservation: NSKeyValueObservation?
    private var routeChangeObserver: NSObjectProtocol?
    private var volumeView: MPVolumeView?
    private var volumeViewAttachedAt: Date?
    private var isObserving: Bool = false
    private var sliderWriteGeneration: UInt64 = 0
    private var detachGeneration: UInt64 = 0

    private static let postAttachSettleDelay: TimeInterval = 0.05

    var currentVolume: Float {
        AVAudioSession.sharedInstance().outputVolume
    }

    var isApplicationActive: Bool {
        UIApplication.shared.applicationState == .active
    }

    var isOtherAudioPlaying: Bool {
        AVAudioSession.sharedInstance().isOtherAudioPlaying
    }

    deinit {
        volumeObservation?.invalidate()
        if let obs = routeChangeObserver {
            NotificationCenter.default.removeObserver(obs)
        }
    }

    func startObserving() {
        detachGeneration &+= 1
        ensureVolumeViewAttached()
        guard !isObserving else { return }
        isObserving = true

        volumeObservation = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.new]) { [weak self] _, change in
            guard let newValue = change.newValue else { return }
            Task { @MainActor [weak self] in
                guard let self, self.isObserving else { return }
                self.onVolumeDidChange?(newValue)
            }
        }

        routeChangeObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ?? 0
            let reason = AVAudioSession.RouteChangeReason(rawValue: raw) ?? .unknown
            Task { @MainActor [weak self] in
                guard let self, self.isObserving else { return }
                self.onAudioRouteDidChange?(reason)
            }
        }
    }

    func stopObserving(restoreVolume: Float?) {
        isObserving = false
        volumeObservation?.invalidate()
        volumeObservation = nil
        if let obs = routeChangeObserver {
            NotificationCenter.default.removeObserver(obs)
            routeChangeObserver = nil
        }

        sliderWriteGeneration &+= 1
        detachGeneration &+= 1
        let gen = detachGeneration

        if let restore = restoreVolume, isApplicationActive {
            // Keep the off-screen MPVolumeView attached briefly so restoring the user's
            // pre-cast device volume commits silently without flashing the native HUD.
            ensureVolumeViewAttached()
            applySliderValue(restore)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
                Task { @MainActor [weak self] in
                    guard let self, self.detachGeneration == gen, !self.isObserving else { return }
                    self.detachVolumeView()
                }
            }
        } else {
            detachVolumeView()
        }
    }

    func setSystemVolume(_ volume: Float) {
        let clamped = max(0.0, min(1.0, volume.isFinite ? volume : 0.0))
        ensureVolumeViewAttached()
        applySliderValue(clamped)
    }

    func ensureAttachedForForeground() {
        guard isObserving else { return }
        ensureVolumeViewAttached()
    }

    private func ensureVolumeViewAttached() {
        let view: MPVolumeView
        if let existing = volumeView {
            view = existing
        } else {
            // Placed off-screen with alpha >= 0.05 so iOS commits slider writes reliably
            // and suppresses the imprecise native HUD during foreground TV casting.
            let created = MPVolumeView(frame: CGRect(x: -1000, y: -1000, width: 100, height: 40))
            created.alpha = 0.1
            created.isHidden = false
            created.isUserInteractionEnabled = false
            created.isAccessibilityElement = false
            created.accessibilityElementsHidden = true
            created.clipsToBounds = true
            volumeView = created
            view = created
        }

        guard view.window == nil else { return }
        guard let window = activeHostWindow() else { return }
        window.addSubview(view)
        view.layoutIfNeeded()
        volumeViewAttachedAt = Date()
    }

    private func detachVolumeView() {
        volumeView?.removeFromSuperview()
        volumeView = nil
        volumeViewAttachedAt = nil
    }

    private func applySliderValue(_ volume: Float) {
        let clamped = max(0.0, min(1.0, volume))
        sliderWriteGeneration &+= 1
        let writeGen = sliderWriteGeneration

        let elapsedSinceAttach = volumeViewAttachedAt.map { Date().timeIntervalSince($0) } ?? Self.postAttachSettleDelay
        let remainingDelay = Self.postAttachSettleDelay - elapsedSinceAttach

        if remainingDelay > 0.002 {
            // Freshly attached MPVolumeView sliders occasionally ignore synchronous writes
            // before UIKit completes its first layout pass on iOS 17+.
            DispatchQueue.main.asyncAfter(deadline: .now() + remainingDelay) { [weak self] in
                Task { @MainActor [weak self] in
                    self?.commitSliderValue(clamped, generation: writeGen)
                }
            }
        } else {
            commitSliderValue(clamped, generation: writeGen)
        }
    }

    private func commitSliderValue(_ clamped: Float, generation: UInt64) {
        guard sliderWriteGeneration == generation else { return }
        guard let view = volumeView, let slider = Self.findSlider(in: view) else { return }
        slider.setValue(clamped, animated: false)
        slider.sendActions(for: .touchUpInside)
    }

    private func activeHostWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        if let foreground = scenes.first(where: { $0.activationState == .foregroundActive }) {
            if let key = foreground.windows.first(where: { $0.isKeyWindow && !$0.isHidden }) {
                return key
            }
            if let first = foreground.windows.first(where: { !$0.isHidden }) {
                return first
            }
        }
        return scenes.flatMap(\.windows).first(where: { !$0.isHidden })
    }

    private static func findSlider(in root: UIView) -> UISlider? {
        for sub in root.subviews {
            if let slider = sub as? UISlider {
                return slider
            }
            if let nested = findSlider(in: sub) {
                return nested
            }
        }
        return nil
    }
}

/// Bidirectional volume controller between an iOS device's physical volume buttons /
/// in-app remote controls and Google Cast / Google TV receivers.
///
/// Uses receiver-specific volume rules:
/// - **Google TV / Android TV**: discrete +1% / -1% (or 1 native TV step if coarser than 1%)
///   relative stepping on both in-app +/- buttons and physical iPhone volume buttons, with a
///   neutral iOS midpoint anchor (`0.50`) so continuous 1% presses never hit 0%/100% rails or
///   force 5% / 6.25% jumps.
/// - **Chromecast / speakers**: bidirectional 1:1 volume sync with ~5% UI button steps aligned
///   to the receiver's `stepInterval`, converging both UI and iOS volume to the receiver's settled value.
///
/// Handles CastV2 quirks across both profiles:
/// - Coalesces rapid button bursts (leading + trailing dispatch) so TVs don't drop commands
/// - Fences off stale / out-of-order `RECEIVER_STATUS` echoes during in-flight adjustments
/// - Runs post-settle `GET_STATUS` verification with automatic single retry if a command is dropped
/// - Consumes queued programmatic KVO echoes and guards audio route changes (e.g., connecting AirPods)
/// - Preserves & restores the user's pre-cast iOS device volume when casting ends (including deferred restore after background finish)
@MainActor
final class HardwareVolumeSyncController {
    static let googleTVNeutralAnchor: Double = 0.50
    private static let googleTVReanchorLowEdge: Float = 0.15
    private static let googleTVReanchorHighEdge: Float = 0.85
    private static let googleTVAnchorTolerance: Double = 0.04

    struct TimingConfiguration {
        var coalesceInterval: TimeInterval = 0.10
        var settleVerifyDelay: TimeInterval = 0.45
        var retryVerifyDelay: TimeInterval = 0.50
        var commandHoldDuration: TimeInterval = 1.60
        var hardwareInteractionCooldown: TimeInterval = 0.70
        var programmaticEchoWindow: TimeInterval = 0.45
        var routeChangeSuppressionWindow: TimeInterval = 0.80
        var maxVerificationRetries: Int = 1

        static let production = TimingConfiguration()
    }

    private struct PendingProgrammaticWrite {
        let target: Float
        let expiresAt: Date
    }

    private let backend: SystemVolumeBackend
    private let timing: TimingConfiguration
    private let clock: () -> Date

    // Cast transport hooks (wired by CastController)
    var onSendSetVolume: ((_ level: Double, _ muted: Bool?) -> Int)?
    var onSendSetMuted: ((_ muted: Bool) -> Int)?
    var onRequestReceiverStatus: (() -> Int)?
    var isKeepAlivePlaying: (() -> Bool)?
    /// Called whenever UI volume state changes. `showHUD` is true for physical hardware button changes.
    var onVolumeStateUpdated: ((_ level: Double, _ isMuted: Bool, _ stepInterval: Double, _ controlType: CastVolumeControlType, _ isKnown: Bool, _ showHUD: Bool) -> Void)?
    var onLog: ((String) -> Void)?

    // Session & capability state
    private(set) var isCastingActive: Bool = false
    private(set) var isConnectedToTV: Bool = false
    private(set) var configuredVolumeProfile: CastVolumeProfile = .chromecast
    private var inferredGoogleTVFromStatus: Bool = false
    private var hasReportedStepIntervalOnSession: Bool = false
    private var deviceSupportsVideo: Bool = true
    private var deviceIsSmartDisplay: Bool = false
    private(set) var confirmedTVLevel: Double = 0.7
    private(set) var confirmedTVMuted: Bool = false
    private(set) var stepInterval: Double = 0.05
    private(set) var controlType: CastVolumeControlType = .unknown
    private(set) var hasReceivedTVVolume: Bool = false

    // Pending outbound command & Google TV convergence state
    private var pendingTargetLevel: Double?
    private var pendingTargetMuted: Bool?
    private var lastSentRequestId: Int = 0
    private var verificationRequestId: Int = 0
    private var verificationRetryCount: Int = 0
    private var commandHoldUntil: Date = .distantPast
    private var lastSendAt: Date = .distantPast
    private var hasQueuedCoalescedSend: Bool = false

    // Device volume tracking & echo/route guards
    private(set) var savedPreCastDeviceVolume: Float?
    /// Deferred pre-cast volume restore when casting finishes while app is backgrounded.
    private(set) var pendingRestoreDeviceVolume: Float?
    /// Tracks an in-flight restore write across rapid stop -> quick restart transitions.
    private var inFlightRestoreVolume: (volume: Float, expiresAt: Date)?
    private var hasModifiedDeviceVolume: Bool = false
    private var lastObservedDeviceVolume: Float = 0.5
    private var pendingProgrammaticWrites: [PendingProgrammaticWrite] = []
    private var lastSyncedTVLevelToDevice: Double?
    private var hardwareInteractionCooldownUntil: Date = .distantPast
    private var routeChangeSuppressUntil: Date = .distantPast

    // Scheduled work items
    private var coalescedSendWorkItem: DispatchWorkItem?
    private var verifyWorkItem: DispatchWorkItem?
    private var deviceConvergeWorkItem: DispatchWorkItem?

    /// The volume level currently displayed in UI (optimistic target while settling, else confirmed TV level).
    var effectiveVolumeLevel: Double {
        pendingTargetLevel ?? confirmedTVLevel
    }

    var effectiveIsMuted: Bool {
        pendingTargetMuted ?? confirmedTVMuted
    }

    var effectiveVolumeProfile: CastVolumeProfile {
        (configuredVolumeProfile == .googleTV || inferredGoogleTVFromStatus) ? .googleTV : .chromecast
    }

    var uiStepIncrement: Double {
        CastVolumeStatus.uiButtonStep(for: stepInterval, profile: effectiveVolumeProfile)
    }

    init(
        backend: SystemVolumeBackend? = nil,
        timing: TimingConfiguration = .production,
        clock: @escaping () -> Date = { Date() }
    ) {
        let resolvedBackend = backend ?? IOSHardwareVolumeBackend()
        self.backend = resolvedBackend
        self.timing = timing
        self.clock = clock
        self.lastObservedDeviceVolume = resolvedBackend.currentVolume

        resolvedBackend.onVolumeDidChange = { [weak self] newVolume in
            self?.handleDeviceVolumeChanged(newVolume)
        }
        resolvedBackend.onAudioRouteDidChange = { [weak self] reason in
            self?.handleAudioRouteChanged(reason)
        }
    }

    deinit {
        coalescedSendWorkItem?.cancel()
        verifyWorkItem?.cancel()
        deviceConvergeWorkItem?.cancel()
    }

    // MARK: - Session Lifecycle

    func updateSessionState(
        isCastingActive: Bool,
        isConnected: Bool,
        volumeProfile: CastVolumeProfile? = nil,
        deviceSupportsVideo: Bool? = nil,
        deviceIsSmartDisplay: Bool? = nil,
        resetTVVolume: Bool = false,
        restoreDeviceVolumeOnEnd: Bool = true
    ) {
        let wasActive = self.isCastingActive
        let wasConnected = self.isConnectedToTV
        let now = clock()
        self.isCastingActive = isCastingActive
        self.isConnectedToTV = isConnected

        if let deviceSupportsVideo {
            self.deviceSupportsVideo = deviceSupportsVideo
            if !deviceSupportsVideo {
                inferredGoogleTVFromStatus = false
            }
        }
        if let deviceIsSmartDisplay {
            self.deviceIsSmartDisplay = deviceIsSmartDisplay
            if deviceIsSmartDisplay {
                inferredGoogleTVFromStatus = false
            }
        }
        if let volumeProfile, volumeProfile != configuredVolumeProfile {
            configuredVolumeProfile = volumeProfile
            inferredGoogleTVFromStatus = false
        }

        if resetTVVolume {
            cancelPendingWorkItems()
            clearPendingCommandState()
            inferredGoogleTVFromStatus = false
            hasReportedStepIntervalOnSession = false
            hasReceivedTVVolume = false
            controlType = .unknown
            stepInterval = (effectiveVolumeProfile == .googleTV) ? 0.01 : 0.05
            lastSyncedTVLevelToDevice = nil
            hardwareInteractionCooldownUntil = .distantPast
            routeChangeSuppressUntil = .distantPast
        }

        if isCastingActive {
            if !wasActive {
                lastObservedDeviceVolume = backend.currentVolume
                // Preserve user's original pre-cast device volume across rapid stop->restart
                // or deferred background-finish restore.
                if let pendingRestore = pendingRestoreDeviceVolume {
                    savedPreCastDeviceVolume = pendingRestore
                    pendingRestoreDeviceVolume = nil
                } else if let inFlight = inFlightRestoreVolume, now < inFlight.expiresAt {
                    savedPreCastDeviceVolume = inFlight.volume
                    inFlightRestoreVolume = nil
                } else if savedPreCastDeviceVolume == nil {
                    savedPreCastDeviceVolume = lastObservedDeviceVolume
                }
                // Wait for a fresh RECEIVER_STATUS instead of yanking the phone to a stale pre-stop TV volume.
                hasReceivedTVVolume = false
                hasReportedStepIntervalOnSession = false
                inferredGoogleTVFromStatus = false
                stepInterval = (effectiveVolumeProfile == .googleTV) ? 0.01 : 0.05
                lastSyncedTVLevelToDevice = nil
                backend.startObserving()
                if isConnected {
                    _ = onRequestReceiverStatus?()
                }
            } else if resetTVVolume {
                // Re-arm observation if switching from a fixed-volume TV to a new TV.
                backend.startObserving()
            } else if !wasConnected && isConnected {
                // Reconnected after a transient socket drop: clear any stale in-flight hold so
                // the TV's fresh post-reconnect RECEIVER_STATUS is accepted and converged immediately.
                clearPendingCommandState()
                lastSyncedTVLevelToDevice = nil
                _ = onRequestReceiverStatus?()
            }
        } else if wasActive {
            cancelPendingWorkItems()
            clearPendingCommandState()

            let restoreTarget: Float? = (restoreDeviceVolumeOnEnd && hasModifiedDeviceVolume) ? savedPreCastDeviceVolume : nil
            savedPreCastDeviceVolume = nil
            hasModifiedDeviceVolume = false
            lastSyncedTVLevelToDevice = nil
            hardwareInteractionCooldownUntil = .distantPast
            routeChangeSuppressUntil = .distantPast

            if let restoreTarget {
                if backend.isApplicationActive {
                    // Record restore write in the echo queue so a rapid stop -> restart doesn't
                    // mistake the delayed restore KVO for a hardware button press.
                    recordProgrammaticWrite(restoreTarget, now: now)
                    inFlightRestoreVolume = (restoreTarget, now.addingTimeInterval(timing.programmaticEchoWindow))
                    pendingRestoreDeviceVolume = nil
                    backend.stopObserving(restoreVolume: restoreTarget)
                } else {
                    // iOS ignores MPVolumeView slider writes while backgrounded; defer restore until foreground.
                    pendingRestoreDeviceVolume = restoreTarget
                    inFlightRestoreVolume = nil
                    backend.stopObserving(restoreVolume: nil)
                }
            } else {
                pendingRestoreDeviceVolume = nil
                inFlightRestoreVolume = nil
                backend.stopObserving(restoreVolume: nil)
            }
        }
    }

    func handleAppDidBecomeActive() {
        // Complete any deferred pre-cast volume restore from a cast that finished while screen-locked.
        if !isCastingActive {
            if let restore = pendingRestoreDeviceVolume {
                let now = clock()
                pendingRestoreDeviceVolume = nil
                recordProgrammaticWrite(restore, now: now)
                inFlightRestoreVolume = (restore, now.addingTimeInterval(timing.programmaticEchoWindow))
                backend.stopObserving(restoreVolume: restore)
            }
            return
        }

        if !hasReceivedTVVolume || controlType.isAdjustable {
            backend.ensureAttachedForForeground()
        }
        guard isConnectedToTV else { return }
        _ = onRequestReceiverStatus?()
        if hasReceivedTVVolume && controlType.isAdjustable {
            if effectiveVolumeProfile == .googleTV {
                let currentDevice = Double(backend.currentVolume)
                if abs(currentDevice - Self.googleTVNeutralAnchor) > Self.googleTVAnchorTolerance {
                    scheduleOrApplyDeviceVolumeSync(targetLevel: Self.googleTVNeutralAnchor, immediate: true, force: true)
                }
            } else if pendingTargetLevel == nil {
                let currentDevice = Double(backend.currentVolume)
                if abs(currentDevice - confirmedTVLevel) > 0.005 {
                    scheduleOrApplyDeviceVolumeSync(targetLevel: confirmedTVLevel, immediate: true, force: true)
                }
            }
        }
    }

    // MARK: - Inbound TV Volume (`RECEIVER_STATUS`)

    func handleReceiverVolume(_ status: CastVolumeStatus) {
        let now = clock()
        let cleanedLevel = CastVolumeStatus.cleanFloat32Noise(status.level)
        let reportedStep = status.hasReportedStepInterval ? CastVolumeStatus.normalizedStepInterval(status.stepInterval) : nil
        let wasUnknown = !hasReceivedTVVolume

        if configuredVolumeProfile == .chromecast,
           deviceSupportsVideo,
           !deviceIsSmartDisplay,
           status.controlType == .master,
           let reportedStep,
           reportedStep <= 0.015 {
            inferredGoogleTVFromStatus = true
        }

        let activeProfile = effectiveVolumeProfile
        let normalizedStep: Double
        if let reportedStep {
            hasReportedStepIntervalOnSession = true
            normalizedStep = reportedStep
        } else if hasReportedStepIntervalOnSession {
            // Preserve previously reported stepInterval across partial RECEIVER_STATUS frames that omit it.
            normalizedStep = stepInterval
        } else if activeProfile == .googleTV {
            normalizedStep = 0.01
        } else {
            normalizedStep = 0.05
        }

        stepInterval = normalizedStep
        controlType = status.controlType
        hasReceivedTVVolume = true

        // Fixed-volume receivers (e.g. HDMI fixed/CEC-only Chromecast) do not support Cast SET_VOLUME.
        // Never hijack iOS volume buttons or pin the iPhone to 100% for a fixed receiver.
        if !controlType.isAdjustable {
            cancelPendingWorkItems()
            clearPendingCommandState()
            confirmedTVLevel = cleanedLevel
            confirmedTVMuted = status.isMuted

            if isCastingActive {
                let restore = hasModifiedDeviceVolume ? savedPreCastDeviceVolume : nil
                hasModifiedDeviceVolume = false
                if let restore, !backend.isApplicationActive {
                    pendingRestoreDeviceVolume = restore
                    backend.stopObserving(restoreVolume: nil)
                } else {
                    if let restore {
                        recordProgrammaticWrite(restore, now: now)
                    }
                    backend.stopObserving(restoreVolume: restore)
                }
            }
            onVolumeStateUpdated?(cleanedLevel, status.isMuted, stepInterval, controlType, true, false)
            return
        }

        if isCastingActive {
            backend.startObserving()
        }

        let hasPendingCommand = (pendingTargetLevel != nil || pendingTargetMuted != nil)
        if hasPendingCommand {
            let targetLevel = pendingTargetLevel ?? confirmedTVLevel
            let targetMuted = pendingTargetMuted ?? confirmedTVMuted
            // Keep tolerance strictly below half a step so a dropped 1% Google TV command is never mistaken for a match.
            let tolerance = max(0.0025, stepInterval * 0.45)
            let levelMatches = (pendingTargetLevel == nil) || abs(cleanedLevel - targetLevel) <= tolerance
            let muteMatches = (pendingTargetMuted == nil) || (status.isMuted == targetMuted)

            // 1. Post-settle verification reply (`GET_STATUS` fired after our command settled)
            if verificationRequestId != 0 && status.requestId == verificationRequestId {
                verificationRequestId = 0

                if levelMatches && muteMatches {
                    confirmedTVLevel = cleanedLevel
                    confirmedTVMuted = status.isMuted
                    clearPendingCommandState()
                    onVolumeStateUpdated?(cleanedLevel, status.isMuted, stepInterval, controlType, true, false)
                    if isCastingActive {
                        scheduleOrApplyDeviceVolumeSync(
                            targetLevel: desiredDeviceSyncLevel(for: cleanedLevel),
                            immediate: false,
                            force: true
                        )
                    }
                    return
                }

                // Google TV dropped or only partially applied SET_VOLUME — retry once cleanly!
                if verificationRetryCount < timing.maxVerificationRetries && isConnectedToTV {
                    verificationRetryCount += 1
                    confirmedTVLevel = cleanedLevel
                    confirmedTVMuted = status.isMuted
                    commandHoldUntil = now.addingTimeInterval(timing.commandHoldDuration)
                    onLog?("[VolumeSync] TV reported \(Self.percent(cleanedLevel))%\(status.isMuted ? " (muted)" : "") vs target \(Self.percent(targetLevel))% — retrying once")
                    dispatchPendingCommandToTV(isRetry: true)
                    return
                }

                // Even after retry, TV authoritatively insists on this value (clamped, coarser internal
                // steps, or user adjusted TV remote). Converge UI (and Chromecast device sync) to TV ground truth!
                confirmedTVLevel = cleanedLevel
                confirmedTVMuted = status.isMuted
                clearPendingCommandState()
                onLog?("[VolumeSync] Converged device & UI to TV volume \(Self.percent(cleanedLevel))%\(status.isMuted ? " (muted)" : "")")
                onVolumeStateUpdated?(cleanedLevel, status.isMuted, stepInterval, controlType, true, false)
                if isCastingActive {
                    scheduleOrApplyDeviceVolumeSync(
                        targetLevel: desiredDeviceSyncLevel(for: cleanedLevel),
                        immediate: false,
                        force: true
                    )
                }
                return
            }

            // 2. Direct reply to our latest SET_VOLUME request
            if lastSentRequestId != 0 && status.requestId == lastSentRequestId {
                if levelMatches && muteMatches {
                    // Adopt TV's exact quantized value immediately (e.g. 0.26 for 0.2625),
                    // while keeping the scheduled post-settle verification active to catch
                    // BRAVIA/CEC HAL bounce-backs.
                    confirmedTVLevel = cleanedLevel
                    confirmedTVMuted = status.isMuted
                    if pendingTargetLevel != nil {
                        pendingTargetLevel = cleanedLevel
                    }
                    onVolumeStateUpdated?(cleanedLevel, status.isMuted, stepInterval, controlType, true, false)
                    if isCastingActive {
                        scheduleOrApplyDeviceVolumeSync(
                            targetLevel: desiredDeviceSyncLevel(for: cleanedLevel),
                            immediate: false,
                            force: true
                        )
                    }
                }
                // If Google TV echoed a stale pre-change value on the direct reply, hold our target
                // and let the scheduled post-settle GET_STATUS verify & retry if needed.
                return
            }

            // 3. Stale broadcast (requestId == 0) or reply to an older request during active hold
            if now < commandHoldUntil {
                return
            }

            // Hold expired (e.g. verification response never arrived) — adopt authoritative TV state
            clearPendingCommandState()
        }

        // Steady state: initial connect, reconnect, or external TV remote / CEC volume change
        let levelChanged = wasUnknown || abs(cleanedLevel - confirmedTVLevel) > 0.002
        let muteChanged = wasUnknown || (status.isMuted != confirmedTVMuted)
        confirmedTVLevel = cleanedLevel
        confirmedTVMuted = status.isMuted

        if levelChanged || muteChanged {
            onVolumeStateUpdated?(cleanedLevel, status.isMuted, stepInterval, controlType, true, false)
        }

        if isCastingActive {
            let currentDevice = Double(backend.currentVolume)
            if activeProfile == .googleTV {
                let needsAnchor = wasUnknown || abs(currentDevice - Self.googleTVNeutralAnchor) > Self.googleTVAnchorTolerance
                if needsAnchor {
                    scheduleOrApplyDeviceVolumeSync(
                        targetLevel: Self.googleTVNeutralAnchor,
                        immediate: wasUnknown,
                        force: wasUnknown
                    )
                }
            } else {
                let tvChangedSinceLastSync = lastSyncedTVLevelToDevice.map { abs(cleanedLevel - $0) > 0.002 } ?? true
                let deviceDriftedMaterially = abs(currentDevice - cleanedLevel) > 0.035
                if wasUnknown || tvChangedSinceLastSync || deviceDriftedMaterially {
                    scheduleOrApplyDeviceVolumeSync(
                        targetLevel: cleanedLevel,
                        immediate: wasUnknown || tvChangedSinceLastSync,
                        force: wasUnknown || tvChangedSinceLastSync
                    )
                }
            }
        }
    }

    // MARK: - Outbound Hardware Volume Button / Control Center Slider

    func handleDeviceVolumeChanged(_ newVolume: Float) {
        let clamped = max(0.0, min(1.0, newVolume.isFinite ? newVolume : 0.0))
        let now = clock()
        pruneExpiredProgrammaticWrites(now: now)

        guard isCastingActive, isConnectedToTV, hasReceivedTVVolume, controlType.isAdjustable else {
            lastObservedDeviceVolume = clamped
            return
        }

        // Ignore route-switch jumps (e.g. AirPods connecting/disconnecting) so we never blast the TV
        if now < routeChangeSuppressUntil {
            lastObservedDeviceVolume = clamped
            scheduleOrApplyDeviceVolumeSync(
                targetLevel: desiredDeviceSyncLevel(for: effectiveVolumeLevel),
                immediate: false,
                force: true
            )
            return
        }

        // When backgrounded, only bridge hardware volume if SafariCast still owns audio focus
        if !backend.isApplicationActive {
            let keepAliveActive = isKeepAlivePlaying?() ?? true
            if backend.isOtherAudioPlaying || !keepAliveActive {
                lastObservedDeviceVolume = clamped
                return
            }
        }

        // Echo cancellation: match & CONSUME queued programmatic MPVolumeView writes
        // (tolerance 0.035 covers 16-step Bluetooth AVRCP rounding up to 0.03125),
        // so both rapid programmatic writes AND immediate subsequent real button presses work cleanly.
        if let matchIndex = pendingProgrammaticWrites.firstIndex(where: { abs(clamped - $0.target) <= 0.035 }) {
            pendingProgrammaticWrites.removeSubrange(0...matchIndex)
            lastObservedDeviceVolume = clamped
            return
        }

        // Determine baseline: if a foreground programmatic write was still pending when the user
        // pressed a button and iOS coalesced the KVO delivery, anchor to the pending write target
        // rather than the stale pre-write volume so button direction never inverts.
        // Only clear pendingProgrammaticWrites if we actually anchored to the coalesced write;
        // otherwise keep the write queued so its delayed echo is still consumed when it arrives.
        var prevDevice = lastObservedDeviceVolume
        if backend.isApplicationActive, let pendingWrite = pendingProgrammaticWrites.last {
            if abs(clamped - pendingWrite.target) < abs(clamped - prevDevice) {
                prevDevice = pendingWrite.target
                pendingProgrammaticWrites.removeAll()
            }
        }

        lastObservedDeviceVolume = clamped
        let rawDelta = Double(clamped) - Double(prevDevice)
        guard abs(rawDelta) >= 0.002 else { return }

        hasModifiedDeviceVolume = true
        let baseTV = effectiveVolumeLevel

        // Google TV profile: dedicated relative 1%-per-press (or 1 native TV step) remote behavior
        // instead of 1:1 iOS volume sync / 5% jumps.
        if effectiveVolumeProfile == .googleTV {
            let step = uiStepIncrement
            let direction: Double = rawDelta > 0 ? 1.0 : -1.0
            let desiredRaw = min(1.0, max(0.0, baseTV + direction * step))
            var quantized = CastVolumeStatus.quantize(desiredRaw, stepInterval: stepInterval)
            if rawDelta > 0 && baseTV < 1.0 - 0.0005 && quantized <= baseTV + 0.0005 {
                quantized = CastVolumeStatus.quantize(min(1.0, baseTV + step), stepInterval: stepInterval)
            } else if rawDelta < 0 && baseTV > 0.0005 && quantized >= baseTV - 0.0005 {
                quantized = CastVolumeStatus.quantize(max(0.0, baseTV - step), stepInterval: stepInterval)
            }

            let shouldUnmute = (rawDelta > 0 && effectiveIsMuted)
            hardwareInteractionCooldownUntil = now.addingTimeInterval(timing.hardwareInteractionCooldown)
            deviceConvergeWorkItem?.cancel()
            deviceConvergeWorkItem = nil

            applyLocalCommand(
                targetLevel: quantized,
                targetMuted: shouldUnmute ? false : nil,
                syncDeviceImmediately: false,
                showHUD: true
            )

            // Re-anchor immediately if approaching iOS 0.0/1.0 rails in foreground so continuous
            // 1% presses never stall; otherwise re-anchor silently after the interaction burst settles.
            if backend.isApplicationActive && (clamped <= Self.googleTVReanchorLowEdge || clamped >= Self.googleTVReanchorHighEdge) {
                applyDeviceVolumeWriteNow(targetLevel: Self.googleTVNeutralAnchor, force: true)
            } else {
                scheduleOrApplyDeviceVolumeSync(targetLevel: Self.googleTVNeutralAnchor, immediate: false, force: false)
            }
            return
        }

        // Chromecast profile: decide absolute vs relative mapping BEFORE clamping 0.0/1.0 so a
        // background-diverged single hardware press hitting 0.0 or 1.0 applies a relative step
        // instead of slamming the TV to 0% or blasting it to 100%!
        let wasSyncedBeforePress = abs(Double(prevDevice) - baseTV) <= max(stepInterval, 0.045)
        let isHardwareStepDelta = abs(rawDelta) <= 0.14
        let useAbsoluteMapping = wasSyncedBeforePress || !isHardwareStepDelta

        let target: Double
        if useAbsoluteMapping && clamped <= 0.005 {
            target = 0.0
        } else if useAbsoluteMapping && clamped >= 0.995 {
            target = 1.0
        } else {
            let desiredRaw: Double = useAbsoluteMapping
                ? Double(clamped)
                : min(1.0, max(0.0, baseTV + rawDelta))

            var quantized = CastVolumeStatus.quantize(desiredRaw, stepInterval: stepInterval)
            if rawDelta > 0 && quantized <= baseTV + 0.0005 {
                quantized = CastVolumeStatus.quantize(min(1.0, baseTV + stepInterval), stepInterval: stepInterval)
            } else if rawDelta < 0 && quantized >= baseTV - 0.0005 {
                quantized = CastVolumeStatus.quantize(max(0.0, baseTV - stepInterval), stepInterval: stepInterval)
            }
            target = quantized
        }

        let shouldUnmute = (rawDelta > 0 && effectiveIsMuted)
        hardwareInteractionCooldownUntil = now.addingTimeInterval(timing.hardwareInteractionCooldown)
        deviceConvergeWorkItem?.cancel()
        deviceConvergeWorkItem = nil

        applyLocalCommand(
            targetLevel: target,
            targetMuted: shouldUnmute ? false : nil,
            syncDeviceImmediately: false,
            showHUD: true
        )
    }

    private func handleAudioRouteChanged(_ reason: AVAudioSession.RouteChangeReason) {
        // Ignore our own AVAudioSession category switches
        guard reason != .categoryChange else { return }
        guard isCastingActive, hasReceivedTVVolume, controlType.isAdjustable else { return }

        let now = clock()
        routeChangeSuppressUntil = now.addingTimeInterval(timing.routeChangeSuppressionWindow)
        lastObservedDeviceVolume = backend.currentVolume
        scheduleOrApplyDeviceVolumeSync(
            targetLevel: desiredDeviceSyncLevel(for: effectiveVolumeLevel),
            immediate: false,
            force: true
        )
    }

    // MARK: - Outbound In-App Volume Controls

    func setVolumeFromUI(_ level: Double) {
        guard isConnectedToTV, hasReceivedTVVolume, controlType.isAdjustable else { return }
        let quantized = CastVolumeStatus.quantize(level, stepInterval: stepInterval)
        applyLocalCommand(
            targetLevel: quantized,
            targetMuted: nil,
            syncDeviceImmediately: isCastingActive && effectiveVolumeProfile == .chromecast,
            showHUD: false
        )
    }

    func stepVolumeFromUI(delta: Double) {
        guard isConnectedToTV, hasReceivedTVVolume, controlType.isAdjustable else { return }
        guard abs(delta) > 0.0001 else { return }
        let base = effectiveVolumeLevel
        var target = CastVolumeStatus.quantize(min(1.0, max(0.0, base + delta)), stepInterval: stepInterval)
        if delta > 0 && base < 1.0 - 0.0005 && target <= base + 0.0005 {
            target = CastVolumeStatus.quantize(min(1.0, base + stepInterval), stepInterval: stepInterval)
        } else if delta < 0 && base > 0.0005 && target >= base - 0.0005 {
            target = CastVolumeStatus.quantize(max(0.0, base - stepInterval), stepInterval: stepInterval)
        }
        let shouldUnmute = (delta > 0 && effectiveIsMuted)
        applyLocalCommand(
            targetLevel: target,
            targetMuted: shouldUnmute ? false : nil,
            syncDeviceImmediately: isCastingActive && effectiveVolumeProfile == .chromecast,
            showHUD: false
        )
    }

    func stepVolumeDirectionFromUI(_ direction: Int) {
        guard direction != 0 else { return }
        let sign = direction > 0 ? 1.0 : -1.0
        stepVolumeFromUI(delta: sign * uiStepIncrement)
    }

    func toggleMuteFromUI() {
        guard isConnectedToTV, hasReceivedTVVolume, controlType.isAdjustable else { return }
        let nextMuted = !effectiveIsMuted
        applyLocalCommand(
            targetLevel: nil,
            targetMuted: nextMuted,
            syncDeviceImmediately: false,
            showHUD: false
        )
    }

    // MARK: - Coalesced Dispatch, Verification & Device Convergence

    private func applyLocalCommand(
        targetLevel: Double?,
        targetMuted: Bool?,
        syncDeviceImmediately: Bool,
        showHUD: Bool
    ) {
        let now = clock()
        if let targetLevel {
            pendingTargetLevel = targetLevel
        }
        if let targetMuted {
            pendingTargetMuted = targetMuted
        }
        verificationRetryCount = 0
        verificationRequestId = 0
        commandHoldUntil = now.addingTimeInterval(timing.commandHoldDuration)

        let displayLevel = pendingTargetLevel ?? confirmedTVLevel
        let displayMuted = pendingTargetMuted ?? confirmedTVMuted
        onVolumeStateUpdated?(displayLevel, displayMuted, stepInterval, controlType, hasReceivedTVVolume, showHUD)

        if syncDeviceImmediately, let targetLevel {
            scheduleOrApplyDeviceVolumeSync(targetLevel: targetLevel, immediate: true, force: true)
        }

        // Leading + trailing coalescing: send the first press at 0ms latency,
        // and coalesce rapid follow-up presses within `coalesceInterval` so Google TV isn't flooded.
        let elapsedSinceLastSend = now.timeIntervalSince(lastSendAt)
        if elapsedSinceLastSend >= timing.coalesceInterval && !hasQueuedCoalescedSend {
            dispatchPendingCommandToTV(isRetry: false)
        } else {
            coalescedSendWorkItem?.cancel()
            hasQueuedCoalescedSend = true
            let delay = max(0.01, timing.coalesceInterval - max(0, elapsedSinceLastSend))
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.coalescedSendWorkItem = nil
                self.hasQueuedCoalescedSend = false
                self.dispatchPendingCommandToTV(isRetry: false)
            }
            coalescedSendWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
        }
    }

    private func dispatchPendingCommandToTV(isRetry: Bool) {
        guard pendingTargetLevel != nil || pendingTargetMuted != nil else { return }
        lastSendAt = clock()

        if let level = pendingTargetLevel {
            lastSentRequestId = onSendSetVolume?(level, pendingTargetMuted) ?? 0
        } else if let muted = pendingTargetMuted {
            lastSentRequestId = onSendSetMuted?(muted) ?? 0
        }

        // Schedule post-settle GET_STATUS verification to catch Google TV drops, rounding, or bounce-backs.
        verifyWorkItem?.cancel()
        let verifyDelay = isRetry ? timing.retryVerifyDelay : timing.settleVerifyDelay
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.verifyWorkItem = nil
            guard self.pendingTargetLevel != nil || self.pendingTargetMuted != nil else { return }
            guard self.isConnectedToTV else { return }
            self.verificationRequestId = self.onRequestReceiverStatus?() ?? 0
        }
        verifyWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + verifyDelay, execute: work)
    }

    private func desiredDeviceSyncLevel(for tvLevel: Double) -> Double {
        effectiveVolumeProfile == .googleTV ? Self.googleTVNeutralAnchor : tvLevel
    }

    private func applyDeviceVolumeWriteNow(targetLevel: Double, force: Bool) {
        // iOS ignores MPVolumeView slider writes while backgrounded; never queue phantom
        // programmatic echo entries that could swallow real Lock Screen hardware button presses.
        guard isCastingActive, controlType.isAdjustable, backend.isApplicationActive else { return }
        let clampedFloat = Float(min(1.0, max(0.0, targetLevel)))
        let currentNow = clock()
        let currentDevice = backend.currentVolume
        let threshold: Float = (effectiveVolumeProfile == .googleTV)
            ? Float(Self.googleTVAnchorTolerance)
            : (force ? 0.002 : 0.005)
        lastSyncedTVLevelToDevice = targetLevel
        guard abs(currentDevice - clampedFloat) > threshold else {
            lastObservedDeviceVolume = currentDevice
            return
        }
        if savedPreCastDeviceVolume == nil {
            savedPreCastDeviceVolume = currentDevice
        }
        hasModifiedDeviceVolume = true
        recordProgrammaticWrite(clampedFloat, now: currentNow)
        backend.setSystemVolume(clampedFloat)
        // Reflect actual backend volume (stays unchanged if iOS ignored the write in background)
        lastObservedDeviceVolume = backend.currentVolume
    }

    private func scheduleOrApplyDeviceVolumeSync(targetLevel: Double, immediate: Bool, force: Bool = false) {
        guard isCastingActive, controlType.isAdjustable, backend.isApplicationActive else { return }
        let now = clock()

        let applyNow: () -> Void = { [weak self] in
            guard let self, self.isCastingActive, self.controlType.isAdjustable else { return }
            let currentNow = self.clock()
            // Never yank the slider mid-burst while user is still pressing hardware buttons
            if currentNow < self.hardwareInteractionCooldownUntil {
                let remaining = max(0.05, self.hardwareInteractionCooldownUntil.timeIntervalSince(currentNow) + 0.05)
                self.scheduleDeferredDeviceSync(level: targetLevel, delay: remaining, force: force)
                return
            }
            self.applyDeviceVolumeWriteNow(targetLevel: targetLevel, force: force)
        }

        deviceConvergeWorkItem?.cancel()
        deviceConvergeWorkItem = nil

        if immediate && now >= hardwareInteractionCooldownUntil {
            applyNow()
        } else {
            let remaining = max(0.05, hardwareInteractionCooldownUntil.timeIntervalSince(now) + 0.05)
            scheduleDeferredDeviceSync(level: targetLevel, delay: remaining, force: force)
        }
    }

    private func scheduleDeferredDeviceSync(level: Double, delay: TimeInterval, force: Bool) {
        deviceConvergeWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.deviceConvergeWorkItem = nil
            // Use the latest authoritative/pending volume (or neutral midpoint for Google TV)
            let latestTarget = self.desiredDeviceSyncLevel(for: self.pendingTargetLevel ?? self.confirmedTVLevel)
            self.scheduleOrApplyDeviceVolumeSync(targetLevel: latestTarget, immediate: true, force: force)
        }
        deviceConvergeWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    private func recordProgrammaticWrite(_ target: Float, now: Date) {
        pruneExpiredProgrammaticWrites(now: now)
        let expiry = now.addingTimeInterval(timing.programmaticEchoWindow)
        // Collapse consecutive writes to the same target (e.g. rapid rail re-anchors to 0.50)
        // because IOSHardwareVolumeBackend supersedes earlier writes and delivers only one KVO echo.
        if let last = pendingProgrammaticWrites.last, abs(last.target - target) <= 0.005 {
            pendingProgrammaticWrites[pendingProgrammaticWrites.count - 1] = PendingProgrammaticWrite(
                target: target,
                expiresAt: expiry
            )
        } else {
            pendingProgrammaticWrites.append(
                PendingProgrammaticWrite(
                    target: target,
                    expiresAt: expiry
                )
            )
        }
        if pendingProgrammaticWrites.count > 8 {
            pendingProgrammaticWrites.removeFirst(pendingProgrammaticWrites.count - 8)
        }
    }

    private func pruneExpiredProgrammaticWrites(now: Date) {
        pendingProgrammaticWrites.removeAll { $0.expiresAt <= now }
    }

    private func clearPendingCommandState() {
        coalescedSendWorkItem?.cancel()
        coalescedSendWorkItem = nil
        hasQueuedCoalescedSend = false
        verifyWorkItem?.cancel()
        verifyWorkItem = nil
        pendingTargetLevel = nil
        pendingTargetMuted = nil
        lastSentRequestId = 0
        verificationRequestId = 0
        verificationRetryCount = 0
        commandHoldUntil = .distantPast
    }

    private func cancelPendingWorkItems() {
        coalescedSendWorkItem?.cancel()
        coalescedSendWorkItem = nil
        hasQueuedCoalescedSend = false
        verifyWorkItem?.cancel()
        verifyWorkItem = nil
        deviceConvergeWorkItem?.cancel()
        deviceConvergeWorkItem = nil
    }

    private static func percent(_ level: Double) -> Int {
        Int((min(1.0, max(0.0, level)) * 100).rounded())
    }
}
