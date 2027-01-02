import Foundation
import SwiftUI

struct SavedPlaybackProgress: Codable, Equatable {
    var position: Double
    var duration: Double
    var updatedAt: Date
}

struct PendingCastConfirmation: Identifiable, Equatable {
    let id = UUID()
    let payload: CastPayload
}

struct TVVolumeHUDState: Equatable {
    let deviceName: String
    let level: Double
    let isMuted: Bool
}

@MainActor
final class CastController: ObservableObject {
    @Published var selectedDevice: CastDevice?
    @Published var isConnected: Bool = false
    @Published var currentPayload: CastPayload? {
        didSet {
            if currentPayload == nil {
                hasActiveTVCastSession = false
                refreshVolumeSyncSessionState(restoreDeviceVolumeOnEnd: true)
            }
        }
    }
    @Published var mediaStatus = CastMediaStatus()
    @Published var volumeHUDState: TVVolumeHUDState?
    @Published var errorMessage: String?
    @Published var statusBanner: String?
    @Published var statusBannerIsSuccess: Bool = false
    @Published var showRestartInBanner: Bool = false
    static let subtitleTrackIdBase = 1001

    @Published var isExtensionSetupComplete: Bool = false
    @Published var allowLocalNetworkStreams: Bool = false
    @Published var blockedLocalNetworkHost: String?
    @Published var pendingDeviceConfirmation: PendingCastConfirmation?
    @Published var activeSubtitleTrackId: Int?
    @Published var activeAudioTrackId: Int?
    @Published var subtitleStylePreset: SubtitleStylePreset = .cinema
    @Published var subtitleFontScale: Double = 0.95
    @Published var history: [CastHistoryItem] = []
    @Published var savedProgress: [String: SavedPlaybackProgress] = [:]
    @Published var debugLogs: [String] = []

    let discovery = CastDiscovery()
    let sharePlay: SharePlayCoordinator
    let skipEngine = SkipPlaybackEngine()
    let client = CastClient()
    let volumeSync: HardwareVolumeSyncController
    private let proxy = LocalMediaProxy()
    private let keepAlive = BackgroundKeepAlive()
    private var activeCastProxySessionId: String?
    private var lastCastProxyAuthFailure: (sessionId: String, statusCode: Int)?
    private var volumeHUDDismissWorkItem: DispatchWorkItem?

    private let lastDeviceKey = "SafariCast.lastDeviceId"
    private let historyKey = "SafariCast.history"
    private let progressKey = "SafariCast.savedProgress"
    private let extensionSetupKey = "SafariCast.extensionSetupComplete"
    private let subtitleStyleKey = "SafariCast.subtitleStyle"
    private let subtitleScaleKey = "SafariCast.subtitleScale"
    private let allowLocalNetworkKey = "SafariCast.allowLocalNetworkStreams"
    private enum PendingLocalAction {
        case cast(CastPayload, Double?, Bool, CastDevice?)
        case watchLocal(CastPayload, Double?)
        case sharePlay(CastPayload, Double?)
    }
    private var pendingBlockedLocalAction: PendingLocalAction?
    private var pendingAutoCastAfterConnect = false
    private var pendingStartTime: Double = 0
    private var pendingAutoResumed: Bool = false
    private var hasUnconfirmedLoad: Bool = false
    private var inFlightLoadStartTime: Double = 0
    private var inFlightLoadIsAutoResume: Bool = false
    private var pendingRequestedDeviceId: String?
    private var pendingRequestedDeviceName: String?
    private var useLocalProxy: Bool = true
    private var hasRetriedWithProxy = false
    private var failedQualityURLs: Set<String> = []
    private var seekHoldTarget: Double?
    private var seekHoldUntil: Date = .distantPast
    private var audioTrackHoldTarget: Int?
    private var audioTrackHoldUntil: Date = .distantPast
    private var pendingSeekAfterReconnect: Double?
    private var pendingStopAfterReconnect: Bool = false
    private var lastKnownPlaybackTime: Double = 0
    private var lastProgressPersistAt: Date = .distantPast
    private var autoRecoveryCount: Int = 0
    private var lastPlayHealthyAt: Date = .distantPast
    private var reconnectTask: Task<Void, Never>?
    private var reconnectAttemptCount: Int = 0
    private var explicitUserStop: Bool = false
    private var hasActiveTVCastSession: Bool = false

    init(volumeSync: HardwareVolumeSyncController? = nil) {
        self.volumeSync = volumeSync ?? HardwareVolumeSyncController()
        self.sharePlay = SharePlayCoordinator(proxy: proxy)
        loadHistory()
        loadSavedProgress()
        if let rawStyle = UserDefaults.standard.string(forKey: subtitleStyleKey),
           let parsed = SubtitleStylePreset(rawValue: rawStyle) {
            subtitleStylePreset = parsed
        }
        let savedScale = UserDefaults.standard.double(forKey: subtitleScaleKey)
        if savedScale >= 0.6 && savedScale <= 1.2 {
            subtitleFontScale = savedScale
        } else if savedScale > 1.2 {
            subtitleFontScale = 1.15
            UserDefaults.standard.set(1.15, forKey: subtitleScaleKey)
        }
        isExtensionSetupComplete = UserDefaults.standard.bool(forKey: extensionSetupKey) || !history.isEmpty
        if isExtensionSetupComplete {
            UserDefaults.standard.set(true, forKey: extensionSetupKey)
        }
        allowLocalNetworkStreams = UserDefaults.standard.bool(forKey: allowLocalNetworkKey)
        proxy.allowLocalNetworkStreams = allowLocalNetworkStreams
        wireCallbacks()
        discovery.start()
    }

    func setAllowLocalNetworkStreams(_ enabled: Bool) {
        allowLocalNetworkStreams = enabled
        proxy.allowLocalNetworkStreams = enabled
        UserDefaults.standard.set(enabled, forKey: allowLocalNetworkKey)
        if enabled {
            blockedLocalNetworkHost = nil
        }
    }

    func enableLocalNetworkAndRetry() {
        setAllowLocalNetworkStreams(true)
        guard let action = pendingBlockedLocalAction else { return }
        pendingBlockedLocalAction = nil
        switch action {
        case .cast(let payload, let startTime, let honorDevice, let targetDevice):
            startCasting(payload: payload, startTime: startTime, honorPayloadDevice: honorDevice, targetDevice: targetDevice)
        case .watchLocal(let payload, let startTime):
            watchLocally(payload: payload, startTime: startTime)
        case .sharePlay(let payload, let startTime):
            startSharePlay(payload: payload, startTime: startTime)
        }
    }

    func dismissLocalNetworkPrompt() {
        blockedLocalNetworkHost = nil
        pendingBlockedLocalAction = nil
    }

    private func privateLANHostIfBlocked(in payload: CastPayload) -> String? {
        guard !allowLocalNetworkStreams else { return nil }
        let candidates: [String?] = [payload.url, payload.referer, payload.audioPlaylistURL]
            + (payload.subtitles?.map { $0.url } ?? [])
            + (payload.audioTracks?.map { $0.url } ?? [])
        for raw in candidates {
            if LocalMediaProxy.isPrivateLANURL(raw), let host = raw.flatMap({ URL(string: $0)?.host }) {
                return host
            }
        }
        return nil
    }

    func markExtensionSetupComplete() {
        isExtensionSetupComplete = true
        UserDefaults.standard.set(true, forKey: extensionSetupKey)
    }

    func dismissStatusBanner() {
        statusBanner = nil
        statusBannerIsSuccess = false
        showRestartInBanner = false
    }

    func restartFromBeginning() {
        dismissStatusBanner()
        if let payload = currentPayload {
            clearSavedProgress(for: payload)
        }
        seek(to: 0)
    }

    private func appendLog(_ line: String) {
        let ts = DateFormatter.localizedString(from: Date(), dateStyle: .none, timeStyle: .medium)
        debugLogs.insert("\(ts) \(line)", at: 0)
        if debugLogs.count > 25 { debugLogs = Array(debugLogs.prefix(25)) }
    }

    private func wireCallbacks() {
        proxy.onLog = { [weak self] msg in
            Task { @MainActor in self?.appendLog(msg) }
        }

        proxy.onUpstreamAuthFailure = { [weak self] sid, statusCode in
            Task { @MainActor in
                guard let self else { return }
                self.sharePlay.handleProxyAuthFailure(sessionId: sid, statusCode: statusCode)
                if self.activeCastProxySessionId == sid, self.lastCastProxyAuthFailure?.sessionId != sid {
                    self.lastCastProxyAuthFailure = (sid, statusCode)
                    self.appendLog("[Cast] Upstream HTTP \(statusCode) — stream is IP-locked or expired (check Safari iCloud Private Relay / Show IP Address)")
                }
            }
        }

        proxy.onHeuristicSkipSegments = { [weak self] sid, heuristics in
            Task { @MainActor in
                guard let self else { return }
                if self.sharePlay.isLocalModeActive || self.activeCastProxySessionId == sid {
                    self.skipEngine.applySubtitleHeuristics(heuristics)
                }
            }
        }

        proxy.onListenerEndpointChanged = { [weak self] in
            Task { @MainActor in
                guard let self,
                      self.pendingRequestedDeviceId == nil,
                      !self.explicitUserStop,
                      !self.sharePlay.isLocalModeActive,
                      self.useLocalProxy,
                      self.isConnected,
                      let payload = self.currentPayload,
                      self.mediaStatus.playerState == .playing || self.mediaStatus.playerState == .buffering else { return }
                let resumeAt = max(self.mediaStatus.currentTime, self.lastKnownPlaybackTime)
                self.appendLog("[Cast] Proxy endpoint changed — reloading stream at \(Int(resumeAt))s")
                self.castCurrentPayload(payload, startTime: resumeAt)
            }
        }

        skipEngine.onLog = { [weak self] msg in
            Task { @MainActor in self?.appendLog(msg) }
        }

        skipEngine.onSeekRequested = { [weak self] target in
            Task { @MainActor in
                guard let self else { return }
                if self.sharePlay.isLocalModeActive {
                    self.sharePlay.seek(to: target)
                } else {
                    guard self.isConnected, self.mediaStatus.mediaSessionId != 0 else { return }
                    self.seek(to: target)
                }
            }
        }

        skipEngine.onRequestFreshStatus = { [weak self] in
            Task { @MainActor in
                guard let self, !self.sharePlay.isLocalModeActive, self.isConnected else { return }
                self.client.refreshMediaStatus()
            }
        }

        sharePlay.onPlaybackTick = { [weak self] cur, dur, isPlaying, allowAutoSkip in
            Task { @MainActor in
                self?.skipEngine.updatePlayback(
                    currentTime: cur,
                    duration: dur,
                    isPlaying: isPlaying,
                    allowAutoSkipInSession: allowAutoSkip
                )
            }
        }

        sharePlay.onRemotePayloadReceived = { [weak self] payload, isHost in
            Task { @MainActor in
                self?.currentPayload = payload
                self?.skipEngine.prepareForPayload(payload, allowAutoSkipInSession: isHost)
            }
        }

        sharePlay.onLog = { [weak self] msg in
            Task { @MainActor in self?.appendLog(msg) }
        }

        sharePlay.onWillStartLocalPlayback = { [weak self] in
            guard let self else { return }
            self.endActiveTVCastForLocalPlayback()
        }

        sharePlay.onSaveProgress = { [weak self] payload, pos, dur in
            Task { @MainActor in
                self?.recordProgress(for: payload, position: pos, duration: dur, forcePersist: true)
            }
        }

        client.onLog = { [weak self] msg in
            Task { @MainActor in self?.appendLog(msg) }
        }

        keepAlive.onLog = { [weak self] msg in
            Task { @MainActor in self?.appendLog(msg) }
        }

        volumeSync.onLog = { [weak self] msg in
            self?.appendLog(msg)
        }
        volumeSync.isKeepAlivePlaying = { [weak self] in
            self?.keepAlive.isPlaying ?? false
        }
        volumeSync.onSendSetVolume = { [weak self] level, muted in
            self?.client.setVolume(level, muted: muted) ?? 0
        }
        volumeSync.onSendSetMuted = { [weak self] muted in
            self?.client.setMuted(muted) ?? 0
        }
        volumeSync.onRequestReceiverStatus = { [weak self] in
            self?.client.refreshReceiverStatus() ?? 0
        }
        volumeSync.onVolumeStateUpdated = { [weak self] level, isMuted, stepInterval, controlType, isKnown, showHUD in
            guard let self else { return }
            self.mediaStatus.volumeLevel = level
            self.mediaStatus.isMuted = isMuted
            self.mediaStatus.volumeStepInterval = stepInterval
            self.mediaStatus.volumeControlType = controlType
            self.mediaStatus.hasReceivedVolume = isKnown
            if showHUD {
                self.showVolumeHUD(level: level, isMuted: isMuted)
            }
        }

        client.onReceiverVolume = { [weak self] volStatus in
            Task { @MainActor in
                guard let self, self.pendingRequestedDeviceId == nil else { return }
                self.volumeSync.handleReceiverVolume(volStatus)
            }
        }

        client.onConnectionStateChange = { [weak self] connected, error in
            Task { @MainActor in
                guard let self else { return }
                self.isConnected = connected
                self.refreshVolumeSyncSessionState()
                self.appendLog("[Cast] \(connected ? "Connected" : "Disconnected")\(error.map { " (\($0))" } ?? "")")
                if connected {
                    self.reconnectTask?.cancel()
                    self.reconnectTask = nil
                    self.reconnectAttemptCount = 0
                } else {
                    // Pause extrapolated skip clock immediately when Cast socket drops
                    if !self.sharePlay.isLocalModeActive {
                        let dur = self.mediaStatus.duration > 0 ? self.mediaStatus.duration : (self.currentPayload?.duration ?? 0)
                        self.skipEngine.updatePlayback(
                            currentTime: max(self.mediaStatus.currentTime, self.lastKnownPlaybackTime),
                            duration: dur,
                            isPlaying: false,
                            allowAutoSkipInSession: true
                        )
                    }
                    // If the socket dropped while a new video LOAD was in flight (e.g. stale
                    // backgrounded TCP socket), re-arm pendingAutoCastAfterConnect so the
                    // replacement video is actually loaded once reconnect completes!
                    let droppedDuringLoad = !self.explicitUserStop &&
                        !self.sharePlay.isLocalModeActive &&
                        self.currentPayload != nil &&
                        (self.hasUnconfirmedLoad || self.mediaStatus.playerState == .loading)
                    if droppedDuringLoad {
                        self.pendingAutoCastAfterConnect = true
                        self.pendingStartTime = self.inFlightLoadStartTime
                        self.pendingAutoResumed = self.inFlightLoadIsAutoResume
                    }
                    // Auto-reconnect promptly if the socket dropped mid-playback (not after an explicit Stop)
                    if !self.explicitUserStop,
                       !self.sharePlay.isLocalModeActive,
                       self.selectedDevice != nil,
                       self.currentPayload != nil,
                       droppedDuringLoad || self.mediaStatus.playerState == .playing || self.mediaStatus.playerState == .paused || self.mediaStatus.playerState == .buffering {
                        self.scheduleAutoReconnect(immediate: droppedDuringLoad)
                    }
                }
                if let error {
                    // Ignore routine transient POSIX socket errors when auto-reconnecting
                    let isTransient = error.contains("error 53") || error.contains("Software caused connection abort") ||
                        error.contains("error 57") || error.contains("Socket is not connected") ||
                        error.contains("error 54") || error.contains("Connection reset") ||
                        error.contains("error 32") || error.contains("Broken pipe") ||
                        error.contains("error 60") || error.contains("timed out") ||
                        error.contains("Cast heartbeat timeout") ||
                        error.contains("Peer closed connection")
                    if !isTransient || self.reconnectAttemptCount >= 4 {
                        self.errorMessage = "Cast connection error: \(error)"
                    }
                }
                if connected && self.pendingStopAfterReconnect {
                    self.pendingStopAfterReconnect = false
                    self.client.stop()
                } else if connected && self.pendingAutoCastAfterConnect && self.pendingRequestedDeviceId == nil && self.pendingDeviceConfirmation == nil, let payload = self.currentPayload {
                    self.pendingAutoCastAfterConnect = false
                    let startAt = self.pendingStartTime
                    let wasResumed = self.pendingAutoResumed
                    self.pendingStartTime = 0
                    self.pendingAutoResumed = false
                    self.castCurrentPayload(payload, startTime: startAt, isAutoResume: wasResumed)
                } else if connected {
                    if self.pendingRequestedDeviceId == nil, self.pendingDeviceConfirmation == nil, let queuedSeek = self.pendingSeekAfterReconnect {
                        self.pendingSeekAfterReconnect = nil
                        self.client.seek(to: queuedSeek)
                    }
                    if self.pendingRequestedDeviceId == nil {
                        let devName = self.selectedDevice?.name ?? "TV"
                        self.statusBanner = "Connected to \(devName)"
                        self.statusBannerIsSuccess = true
                    }
                } else if self.statusBannerIsSuccess {
                    self.statusBanner = nil
                    self.statusBannerIsSuccess = false
                }
            }
        }

        client.onMediaStatus = { [weak self] status in
            Task { @MainActor in
                guard let self, self.pendingRequestedDeviceId == nil else { return }
                var merged = status
                // Prevent in-flight pre-seek MEDIA_STATUS polls from snapping the scrubber back
                if let holdTarget = self.seekHoldTarget {
                    if abs(status.currentTime - holdTarget) <= 6.0 || Date() >= self.seekHoldUntil {
                        self.seekHoldTarget = nil
                    } else {
                        merged.currentTime = holdTarget
                    }
                }
                let prevState = self.mediaStatus.playerState
                let prevTime = self.mediaStatus.currentTime
                // Always keep HardwareVolumeSyncController as the single source of truth for TV volume
                // so in-flight MEDIA_STATUS polls never clobber optimistic or converged volume numbers.
                merged.volumeLevel = self.volumeSync.effectiveVolumeLevel
                merged.isMuted = self.volumeSync.effectiveIsMuted
                merged.volumeStepInterval = self.volumeSync.stepInterval
                merged.volumeControlType = self.volumeSync.controlType
                merged.hasReceivedVolume = self.volumeSync.hasReceivedTVVolume
                self.mediaStatus = merged
                let audioIds = Set(merged.audioTracks.map { $0.id })
                let reportedAudio = merged.activeTrackIds.first(where: { audioIds.contains($0) }) ?? merged.audioTracks.first?.id
                if let holdAudio = self.audioTrackHoldTarget {
                    if reportedAudio == holdAudio || Date() >= self.audioTrackHoldUntil {
                        self.audioTrackHoldTarget = nil
                        self.activeAudioTrackId = reportedAudio
                    } else {
                        self.activeAudioTrackId = holdAudio
                    }
                } else {
                    self.activeAudioTrackId = reportedAudio
                }
                // Only match SafariCast subtitle track IDs (>= subtitleTrackIdBase) so Chromecast's video track ID (e.g. 1) is never mistaken for a subtitle track!
                let validSubIds = Set((0..<(self.currentPayload?.subtitles?.count ?? 0)).map { Self.subtitleTrackIdBase + $0 })
                self.activeSubtitleTrackId = merged.activeTrackIds.first(where: { validSubIds.contains($0) || $0 >= Self.subtitleTrackIdBase })

                if status.playerState == .playing || status.playerState == .paused || status.playerState == .buffering {
                    if status.mediaSessionId != 0 {
                        self.hasUnconfirmedLoad = false
                    }
                    let dur = status.duration > 0 ? status.duration : (self.currentPayload?.duration ?? 0)
                    if merged.currentTime > 1 {
                        self.lastKnownPlaybackTime = merged.currentTime
                        if let payload = self.currentPayload {
                            self.recordProgress(for: payload, position: merged.currentTime, duration: dur, forcePersist: false)
                        }
                    }
                    if status.playerState == .playing {
                        if self.lastPlayHealthyAt == .distantPast {
                            self.lastPlayHealthyAt = Date()
                        } else if Date().timeIntervalSince(self.lastPlayHealthyAt) > 30 {
                            self.autoRecoveryCount = 0
                        }
                    }
                    self.keepAlive.ensureRunning()
                    let rawTitle = self.currentPayload?.displayTitle ?? "SafariCast"
                    let title = self.skipEngine.enrichedTitle(fallback: rawTitle)
                    let devName = self.selectedDevice?.name ?? "Chromecast"
                    self.keepAlive.updateNowPlaying(
                        title: title,
                        subtitle: devName,
                        duration: dur,
                        currentTime: merged.currentTime,
                        isPlaying: status.playerState == .playing
                    )
                    if !self.sharePlay.isLocalModeActive {
                        self.skipEngine.updatePlayback(
                            currentTime: merged.currentTime,
                            duration: dur,
                            isPlaying: status.playerState == .playing,
                            allowAutoSkipInSession: true
                        )
                    }
                } else if status.playerState == .idle && prevState != .idle && prevState != .unknown {
                    let resumeAt = max(prevTime, self.lastKnownPlaybackTime)
                    if !self.sharePlay.isLocalModeActive {
                        let dur = status.duration > 0 ? status.duration : (self.currentPayload?.duration ?? 0)
                        self.skipEngine.updatePlayback(
                            currentTime: resumeAt,
                            duration: dur,
                            isPlaying: false,
                            allowAutoSkipInSession: true
                        )
                    }
                    let dur = status.duration > 0 ? status.duration : (self.currentPayload?.duration ?? 0)
                    let nearEnd = dur > 60 && resumeAt >= dur - 25
                    self.appendLog("[Cast] Playback became IDLE (reason=\(status.idleReason ?? "none"), at=\(Int(resumeAt))s)")
                    let isRecoverableReason = (status.idleReason == "ERROR" || status.idleReason == "INTERRUPTED" || status.idleReason == nil)
                    if isRecoverableReason,
                       !self.hasUnconfirmedLoad,
                       (prevState == .playing || prevState == .buffering),
                       !nearEnd,
                       !self.explicitUserStop,
                       resumeAt > 10,
                       self.autoRecoveryCount < 2,
                       let payload = self.currentPayload,
                       self.isConnected {
                        self.autoRecoveryCount += 1
                        self.lastPlayHealthyAt = .distantPast
                        // On 2nd consecutive error at the same spot, nudge +6s past a potentially corrupt upstream segment
                        let targetTime = self.autoRecoveryCount == 1 ? resumeAt : (resumeAt + 6.0)
                        self.appendLog("[Cast] Auto-resuming from \(Int(targetTime))s (attempt \(self.autoRecoveryCount)/2)")
                        self.castCurrentPayload(payload, startTime: targetTime)
                    } else if status.idleReason == "FINISHED" {
                        if let payload = self.currentPayload {
                            self.clearSavedProgress(for: payload)
                        }
                        self.lastKnownPlaybackTime = 0
                        self.hasActiveTVCastSession = false
                        self.keepAlive.stop()
                        self.refreshVolumeSyncSessionState(restoreDeviceVolumeOnEnd: true)
                        self.dismissVolumeHUD()
                    } else if status.idleReason == "ERROR",
                              let auth = self.lastCastProxyAuthFailure,
                              auth.sessionId == self.activeCastProxySessionId {
                        self.hasUnconfirmedLoad = false
                        self.errorMessage = "Stream blocked with HTTP \(auth.statusCode) (IP-locked or expired). If iCloud Private Relay is on in Safari, tap AA → Show IP Address, reload, and re-cast."
                    }
                }
            }
        }

        client.onLoadError = { [weak self] reason in
            Task { @MainActor in
                guard let self, self.pendingRequestedDeviceId == nil else { return }
                self.appendLog("[Cast] ERROR: \(reason)")
                let hasAuthFailure = (self.lastCastProxyAuthFailure?.sessionId == self.activeCastProxySessionId && self.lastCastProxyAuthFailure != nil)
                // If direct casting failed, automatically retry once via Local Proxy!
                if !self.useLocalProxy && !self.hasRetriedWithProxy, let payload = self.currentPayload {
                    self.hasRetriedWithProxy = true
                    self.useLocalProxy = true
                    self.statusBannerIsSuccess = false
                    self.statusBanner = "Direct playback failed (\(reason)) — retrying via Local Proxy..."
                    self.castCurrentPayload(payload)
                } else if !hasAuthFailure,
                          !self.sharePlay.isLocalModeActive,
                          reason.hasPrefix("LOAD_FAILED"),
                          self.hasUnconfirmedLoad,
                          let payload = self.currentPayload,
                          let nextTrack = Self.nextFallbackQualityTrack(for: payload, failedURLs: self.failedQualityURLs) {
                    let curBase = payload.url.components(separatedBy: "#").first ?? payload.url
                    self.failedQualityURLs.insert(curBase)
                    let updated = payload.withSelectedQuality(nextTrack)
                    if let blockedHost = self.privateLANHostIfBlocked(in: updated) {
                        self.hasUnconfirmedLoad = false
                        self.blockedLocalNetworkHost = blockedHost
                        self.errorMessage = "Blocked local network stream (\(blockedHost)). Enable Allow Local Network Streams in Settings if intended."
                        return
                    }
                    let failedLabel = payload.resolution ?? "Higher quality"
                    let resumeAt = max(self.inFlightLoadStartTime, max(self.mediaStatus.currentTime, self.lastKnownPlaybackTime))
                    self.currentPayload = updated
                    self.useLocalProxy = updated.shouldUseProxyByDefault
                    self.hasRetriedWithProxy = false
                    self.errorMessage = nil
                    self.appendLog("[Cast] \(failedLabel) failed to load — auto-stepping down to \(nextTrack.label) at \(Int(resumeAt))s")
                    self.castCurrentPayload(updated, startTime: resumeAt, isAutoResume: self.inFlightLoadIsAutoResume)
                    self.statusBanner = "\(failedLabel) unsupported on TV — switched to \(nextTrack.label)"
                    self.statusBannerIsSuccess = false
                    self.showRestartInBanner = false
                } else {
                    self.hasUnconfirmedLoad = false
                    if let auth = self.lastCastProxyAuthFailure, auth.sessionId == self.activeCastProxySessionId {
                        self.errorMessage = "Stream blocked with HTTP \(auth.statusCode) (IP-locked or expired). If iCloud Private Relay is on in Safari, tap AA → Show IP Address, reload, and re-cast."
                    } else {
                        self.errorMessage = "TV failed to play stream (\(reason)). Try retrying or picking another stream in Safari."
                    }
                }
            }
        }

        keepAlive.onPlay = { [weak self] in Task { @MainActor in self?.play() } }
        keepAlive.onPause = { [weak self] in Task { @MainActor in self?.pause() } }
        keepAlive.onTogglePlayPause = { [weak self] in Task { @MainActor in self?.togglePlayPause() } }
        keepAlive.onSkipForward = { [weak self] sec in Task { @MainActor in self?.seekRelative(sec) } }
        keepAlive.onSkipBackward = { [weak self] sec in Task { @MainActor in self?.seekRelative(-sec) } }
        keepAlive.onSeek = { [weak self] pos in Task { @MainActor in self?.seek(to: pos) } }
    }

    func handleIncomingURL(_ url: URL) {
        guard url.scheme?.lowercased() == "safaricast" else { return }
        guard let comps = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return }

        var payload: CastPayload?
        if let z = comps.queryItems?.first(where: { $0.name == "z" })?.value {
            payload = CastPayload.decodeDeflateBase64URL(z)
        } else if let p = comps.queryItems?.first(where: { $0.name == "p" })?.value {
            payload = CastPayload.decodeBase64URL(p)
        } else if let rawURL = comps.queryItems?.first(where: { $0.name == "url" })?.value {
            payload = CastPayload(
                url: rawURL,
                title: comps.queryItems?.first(where: { $0.name == "title" })?.value,
                artworkURL: comps.queryItems?.first(where: { $0.name == "artworkURL" })?.value,
                contentType: nil,
                referer: nil,
                userAgent: nil,
                cookies: nil,
                subtitles: nil,
                audioTracks: nil,
                duration: nil,
                resolution: nil,
                deviceId: comps.queryItems?.first(where: { $0.name == "deviceId" })?.value,
                deviceName: comps.queryItems?.first(where: { $0.name == "deviceName" })?.value,
                inlineManifest: nil,
                inlineAudioManifest: nil,
                audioBaseURL: nil,
                audioPlaylistURL: nil
            )
        }

        guard let payload else {
            appendLog("[App] Failed to decode incoming safaricast:// URL (\(url.absoluteString.count) chars)")
            errorMessage = "Could not decode cast link from Safari."
            return
        }

        markExtensionSetupComplete()
        let audioSummary = (payload.audioTracks ?? []).map { "\($0.label)(\($0.language ?? "und"))" }.joined(separator: ",")
        appendLog("[App] Deep link received (inlineV=\(payload.inlineManifest?.count ?? 0)B, inlineA=\(payload.inlineAudioManifest?.count ?? 0)B, audio=[\(audioSummary)], subs=\(payload.subtitles?.count ?? 0), ref=\(payload.referer != nil && !payload.referer!.isEmpty))")

        // If a SharePlay session is already active, handle refresh or live episode switch!
        if sharePlay.isSharePlayActive {
            clearPendingRequestedDevice()
            pendingDeviceConfirmation = nil
            currentPayload = payload
            saveToHistory(payload)
            if sharePlay.needsSafariRefresh {
                sharePlay.handleIncomingRefreshPayload(payload)
            } else {
                sharePlay.startSharePlay(payload: payload)
            }
            return
        }

        // If the user picked "SharePlay" in Safari, open straight into the SharePlay player!
        if payload.wantsLocalPlayback {
            clearPendingRequestedDevice()
            pendingDeviceConfirmation = nil
            startSharePlay(payload: payload)
            return
        }

        // If the browser link already carries an explicitly confirmed TV, cast to it directly.
        if let reqId = payload.deviceId, !reqId.isEmpty {
            pendingDeviceConfirmation = nil
            startCasting(payload: payload, honorPayloadDevice: true)
            return
        }

        // No target device was specified in the link: prompt the user to choose & confirm
        // a device inside SafariCast rather than silently casting to a previously used TV.
        requestDeviceConfirmation(for: payload)
    }

    private func clearPendingRequestedDevice() {
        pendingRequestedDeviceId = nil
        pendingRequestedDeviceName = nil
    }

    var lastSelectedDeviceId: String? {
        UserDefaults.standard.string(forKey: lastDeviceKey)
    }

    func confirmPendingDeviceCast(device: CastDevice) {
        guard let pending = pendingDeviceConfirmation else { return }
        pendingDeviceConfirmation = nil
        let targeted = pending.payload.withTargetDevice(id: device.id, name: device.name)
        startCasting(payload: targeted, honorPayloadDevice: true, targetDevice: device)
    }

    func confirmPendingDeviceSharePlay() {
        guard let pending = pendingDeviceConfirmation else { return }
        pendingDeviceConfirmation = nil
        clearPendingRequestedDevice()
        startSharePlay(payload: pending.payload)
    }

    func requestDeviceConfirmation(for payload: CastPayload) {
        clearPendingRequestedDevice()
        pendingAutoCastAfterConnect = false
        pendingDeviceConfirmation = PendingCastConfirmation(payload: payload)
        discovery.start()
    }

    func cancelPendingDeviceConfirmation() {
        pendingDeviceConfirmation = nil
        refreshVolumeSyncSessionState()
    }

    private func endActiveTVCastForLocalPlayback() {
        hasUnconfirmedLoad = false
        failedQualityURLs.removeAll()
        hasActiveTVCastSession = false
        keepAlive.stop()
        refreshVolumeSyncSessionState(restoreDeviceVolumeOnEnd: true)
        dismissVolumeHUD()
        if isConnected && mediaStatus.playerState == .playing {
            pause()
        }
    }

    func watchLocally(payload: CastPayload, startTime: Double? = nil) {
        if let blockedHost = privateLANHostIfBlocked(in: payload) {
            blockedLocalNetworkHost = blockedHost
            pendingBlockedLocalAction = .watchLocal(payload, startTime)
            return
        }
        clearPendingRequestedDevice()
        blockedLocalNetworkHost = nil
        pendingBlockedLocalAction = nil
        currentPayload = payload
        saveToHistory(payload)
        skipEngine.prepareForPayload(payload, allowAutoSkipInSession: true)
        let resumeStart = startTime ?? savedProgress(for: payload)?.position ?? 0
        sharePlay.watchLocally(payload: payload, startTime: resumeStart)
    }

    func startSharePlay(payload: CastPayload, startTime: Double? = nil) {
        if let blockedHost = privateLANHostIfBlocked(in: payload) {
            blockedLocalNetworkHost = blockedHost
            pendingBlockedLocalAction = .sharePlay(payload, startTime)
            return
        }
        clearPendingRequestedDevice()
        blockedLocalNetworkHost = nil
        pendingBlockedLocalAction = nil
        currentPayload = payload
        saveToHistory(payload)
        skipEngine.prepareForPayload(payload, allowAutoSkipInSession: true)
        let resumeStart = startTime ?? savedProgress(for: payload)?.position ?? 0
        sharePlay.startSharePlay(payload: payload, startTime: resumeStart)
    }

    func selectDevice(_ device: CastDevice, stopPreviousApp: Bool = false, preservePendingCast: Bool = false) {
        clearPendingRequestedDevice()
        let switchingDevice = (selectedDevice?.id != device.id)
        let savedTime = max(mediaStatus.currentTime, lastKnownPlaybackTime)
        UserDefaults.standard.set(device.id, forKey: lastDeviceKey)
        selectedDevice = device
        isConnected = false
        reconnectTask?.cancel()
        reconnectTask = nil
        let prevVol = mediaStatus.volumeLevel
        let prevMuted = mediaStatus.isMuted
        mediaStatus = CastMediaStatus(
            volumeLevel: prevVol,
            isMuted: prevMuted,
            volumeStepInterval: switchingDevice ? (device.isGoogleTV ? 0.01 : 0.05) : mediaStatus.volumeStepInterval,
            volumeControlType: switchingDevice ? .unknown : mediaStatus.volumeControlType,
            hasReceivedVolume: switchingDevice ? false : mediaStatus.hasReceivedVolume
        )
        errorMessage = nil
        statusBannerIsSuccess = false
        statusBanner = "Connecting to \(device.name)..."
        if switchingDevice && currentPayload != nil {
            pendingAutoCastAfterConnect = true
            if !preservePendingCast {
                pendingStartTime = savedTime
                pendingAutoResumed = false
            }
            pendingStopAfterReconnect = false
            hasRetriedWithProxy = false
            failedQualityURLs.removeAll()
        }
        refreshVolumeSyncSessionState(resetTVVolume: switchingDevice)
        client.connect(to: device, stopPreviousApp: switchingDevice && stopPreviousApp)
    }

    /// Switches playback cleanly to a specific Chromecast (stopping the previous TV if switching TVs).
    func switchToDevice(_ device: CastDevice, payload: CastPayload, startTime: Double? = nil) {
        clearPendingRequestedDevice()
        let wasLocal = sharePlay.isLocalModeActive
        if wasLocal {
            sharePlay.exitLocalMode()
        }
        let targetStart = max(0, startTime ?? max(mediaStatus.currentTime, lastKnownPlaybackTime))
        currentPayload = payload
        useLocalProxy = payload.shouldUseProxyByDefault
        hasRetriedWithProxy = false
        failedQualityURLs.removeAll()
        pendingStopAfterReconnect = false
        explicitUserStop = false
        hasActiveTVCastSession = true
        lastKnownPlaybackTime = targetStart
        errorMessage = nil
        saveToHistory(payload)
        skipEngine.prepareForPayload(payload, allowAutoSkipInSession: true)

        if selectedDevice?.id == device.id && isConnected && client.hasActiveConnection {
            pendingAutoCastAfterConnect = false
            pendingStartTime = 0
            pendingAutoResumed = false
            refreshVolumeSyncSessionState(resetTVVolume: false)
            castCurrentPayload(payload, startTime: targetStart, isAutoResume: false)
        } else {
            let switchingTV = (selectedDevice?.id != device.id)
            UserDefaults.standard.set(device.id, forKey: lastDeviceKey)
            selectedDevice = device
            isConnected = false
            reconnectTask?.cancel()
            reconnectTask = nil
            mediaStatus = CastMediaStatus()
            statusBannerIsSuccess = false
            statusBanner = "Connecting to \(device.name)..."
            pendingAutoCastAfterConnect = true
            pendingStartTime = targetStart
            pendingAutoResumed = false
            refreshVolumeSyncSessionState(resetTVVolume: switchingTV)
            keepAlive.start(
                title: skipEngine.enrichedTitle(fallback: payload.displayTitle),
                subtitle: device.name,
                duration: payload.duration ?? 0,
                currentTime: targetStart,
                isPlaying: true,
                artworkURL: skipEngine.enrichedArtworkURL(fallback: payload.artworkURL)
            )
            client.connect(to: device, stopPreviousApp: switchingTV && !wasLocal)
        }
    }

    func retryCurrentCast() {
        guard let payload = currentPayload else { return }
        hasRetriedWithProxy = false
        let waitingForRequestedTV = (pendingRequestedDeviceId != nil)
        startCasting(
            payload: payload,
            startTime: waitingForRequestedTV ? pendingStartTime : mediaStatus.currentTime,
            honorPayloadDevice: waitingForRequestedTV
        )
    }

    func autoSelectPreferredDeviceIfNeeded() {
        guard pendingDeviceConfirmation == nil else { return }
        let videoDevices = discovery.videoDevices
        guard !videoDevices.isEmpty else { return }

        // If Safari requested a specific TV, wait strictly for that TV — NEVER fall through
        // to videoDevices.first and hijack a different TV if another device answers Bonjour first!
        if let reqId = pendingRequestedDeviceId {
            if let requested = videoDevices.first(where: { $0.id == reqId })
                ?? videoDevices.first(where: {
                    guard let name = pendingRequestedDeviceName else { return false }
                    return $0.name.caseInsensitiveCompare(name) == .orderedSame
                }) {
                pendingRequestedDeviceId = nil
                pendingRequestedDeviceName = nil
                if selectedDevice?.id != requested.id || !isConnected || !client.hasActiveConnection {
                    selectDevice(
                        requested,
                        stopPreviousApp: selectedDevice != nil && selectedDevice?.id != requested.id,
                        preservePendingCast: pendingAutoCastAfterConnect
                    )
                } else if pendingAutoCastAfterConnect, let payload = currentPayload {
                    pendingAutoCastAfterConnect = false
                    let startAt = pendingStartTime
                    let wasResumed = pendingAutoResumed
                    pendingStartTime = 0
                    pendingAutoResumed = false
                    castCurrentPayload(payload, startTime: startAt, isAutoResume: wasResumed)
                }
            }
            return
        }

        guard selectedDevice == nil else { return }
        let lastId = UserDefaults.standard.string(forKey: lastDeviceKey)
        let match = videoDevices.first(where: { $0.id == lastId }) ?? videoDevices.first
        if let match {
            selectDevice(match)
        }
    }

    func startCasting(payload: CastPayload, startTime: Double? = nil, honorPayloadDevice: Bool = false, targetDevice: CastDevice? = nil) {
        if let blockedHost = privateLANHostIfBlocked(in: payload) {
            blockedLocalNetworkHost = blockedHost
            pendingBlockedLocalAction = .cast(payload, startTime, honorPayloadDevice, targetDevice)
            return
        }
        blockedLocalNetworkHost = nil
        pendingBlockedLocalAction = nil
        if sharePlay.isLocalModeActive {
            sharePlay.exitLocalMode()
        }
        // Persist the outgoing video's progress before switching to another item
        if let prev = currentPayload,
           Self.progressKey(for: prev) != Self.progressKey(for: payload),
           lastKnownPlaybackTime >= 10 {
            let prevDur = mediaStatus.duration > 0 ? mediaStatus.duration : (prev.duration ?? 0)
            recordProgress(for: prev, position: lastKnownPlaybackTime, duration: prevDur, forcePersist: true)
        }

        let effectiveStart: Double
        let autoResumed: Bool
        if let explicit = startTime {
            effectiveStart = max(0, explicit)
            autoResumed = false
        } else if let saved = savedProgress(for: payload), saved.position >= 10 {
            effectiveStart = saved.position
            autoResumed = true
        } else {
            effectiveStart = 0
            autoResumed = false
        }

        currentPayload = payload
        useLocalProxy = payload.shouldUseProxyByDefault
        hasRetriedWithProxy = false
        failedQualityURLs.removeAll()
        pendingStopAfterReconnect = false
        pendingRequestedDeviceId = nil
        pendingRequestedDeviceName = nil
        seekHoldTarget = nil
        audioTrackHoldTarget = nil
        explicitUserStop = false
        hasActiveTVCastSession = true
        lastKnownPlaybackTime = effectiveStart
        pendingStartTime = effectiveStart
        pendingAutoResumed = autoResumed
        inFlightLoadStartTime = effectiveStart
        inFlightLoadIsAutoResume = autoResumed
        autoRecoveryCount = 0
        failedQualityURLs.removeAll()
        lastPlayHealthyAt = .distantPast
        errorMessage = nil
        // Clear outgoing video's playback metadata while preserving TV volume/mute so
        // stale timestamps or track lists never leak into the new video or selectDevice().
        mediaStatus = CastMediaStatus(
            mediaSessionId: 0,
            playerState: .loading,
            currentTime: effectiveStart,
            duration: payload.duration ?? 0,
            volumeLevel: mediaStatus.volumeLevel,
            isMuted: mediaStatus.isMuted,
            volumeStepInterval: mediaStatus.volumeStepInterval,
            volumeControlType: mediaStatus.volumeControlType,
            hasReceivedVolume: mediaStatus.hasReceivedVolume
        )
        activeSubtitleTrackId = nil
        activeAudioTrackId = nil
        saveToHistory(payload)
        skipEngine.prepareForPayload(payload, allowAutoSkipInSession: true)

        // Only honor payload.deviceId on a fresh Safari deep link — never let a stale saved deviceId
        // hijack the user back to an old TV when switching TVs or playing from Recent!
        if let explicitDevice = targetDevice {
            UserDefaults.standard.set(explicitDevice.id, forKey: lastDeviceKey)
            if selectedDevice?.id != explicitDevice.id {
                pendingAutoCastAfterConnect = true
                selectDevice(explicitDevice, stopPreviousApp: selectedDevice != nil, preservePendingCast: true)
                return
            }
        } else if honorPayloadDevice, let reqId = payload.deviceId, !reqId.isEmpty {
            UserDefaults.standard.set(reqId, forKey: lastDeviceKey)
            let selectedMatches = selectedDevice.map { dev in
                dev.id == reqId || (payload.deviceName.map { dev.name.caseInsensitiveCompare($0) == .orderedSame } ?? false)
            } ?? false
            if !selectedMatches {
                let videoDevices = discovery.videoDevices
                if let match = videoDevices.first(where: { $0.id == reqId })
                    ?? videoDevices.first(where: {
                        guard let name = payload.deviceName else { return false }
                        return $0.name.caseInsensitiveCompare(name) == .orderedSame
                    }) {
                    pendingAutoCastAfterConnect = true
                    selectDevice(match, stopPreviousApp: true, preservePendingCast: true)
                    return
                } else {
                    pendingRequestedDeviceId = reqId
                    pendingRequestedDeviceName = payload.deviceName
                    pendingAutoCastAfterConnect = true
                    let label = payload.deviceName ?? "selected TV"
                    statusBanner = "Finding \(label) on Wi-Fi..."
                    statusBannerIsSuccess = false
                    showRestartInBanner = false
                    discovery.start()
                    return
                }
            }
        }

        if selectedDevice == nil {
            autoSelectPreferredDeviceIfNeeded()
        }

        guard let device = selectedDevice else {
            statusBanner = "Video ready — pick a Chromecast / Google TV above to start casting."
            statusBannerIsSuccess = false
            showRestartInBanner = false
            pendingAutoCastAfterConnect = true
            return
        }

        if !isConnected || !client.hasActiveConnection {
            isConnected = false
            reconnectTask?.cancel()
            reconnectTask = nil
            pendingAutoCastAfterConnect = true
            statusBanner = "Connecting to \(device.name)..."
            statusBannerIsSuccess = false
            showRestartInBanner = false
            // Activate background keep-alive eagerly while still in foreground so locking or
            // switching apps during TCP/TLS connect cannot block AVAudioSession activation.
            keepAlive.start(
                title: skipEngine.enrichedTitle(fallback: payload.displayTitle),
                subtitle: device.name,
                duration: payload.duration ?? 0,
                currentTime: effectiveStart,
                isPlaying: true,
                artworkURL: skipEngine.enrichedArtworkURL(fallback: payload.artworkURL)
            )
            refreshVolumeSyncSessionState(resetTVVolume: false)
            client.connect(to: device)
        } else {
            pendingStartTime = 0
            pendingAutoResumed = false
            refreshVolumeSyncSessionState(resetTVVolume: false)
            castCurrentPayload(payload, startTime: effectiveStart, isAutoResume: autoResumed)
        }
    }

    private func castCurrentPayload(_ payload: CastPayload, startTime: Double = 0, isAutoResume: Bool = false) {
        let finalURL: String
        var resolvedSubs: [(id: Int, url: String, label: String, language: String)] = []
        let isAudioOnlyReceiver = (selectedDevice?.supportsVideo == false)

        if useLocalProxy {
            guard proxy.startIfNeeded() else {
                errorMessage = "Could not start local Wi-Fi proxy. Make sure Wi-Fi is connected."
                return
            }
            let cleanBaseURL = payload.url.components(separatedBy: "#").first ?? payload.url
            let proxyAudioTracks: [(label: String, language: String, url: String, inlineManifest: String?)] = (payload.audioTracks ?? []).map {
                (label: $0.label, language: $0.language ?? "und", url: $0.url, inlineManifest: $0.inlineManifest)
            }
            let sid = proxy.registerSession(
                referer: payload.referer,
                userAgent: payload.userAgent,
                cookies: payload.cookies,
                inlineManifest: payload.inlineManifest,
                inlineBaseURL: cleanBaseURL,
                inlineAudioManifest: payload.inlineAudioManifest,
                inlineAudioBaseURL: payload.audioBaseURL,
                audioPlaylistURL: payload.audioPlaylistURL,
                audioTracks: proxyAudioTracks
            )
            activeCastProxySessionId = sid
            lastCastProxyAuthFailure = nil
            let hasInlineAudio = (payload.inlineAudioManifest?.isEmpty == false) ||
                proxyAudioTracks.contains(where: { $0.inlineManifest?.isEmpty == false })

            if isAudioOnlyReceiver && hasInlineAudio,
               let audioOnlyURL = proxy.inlineAudioPlaylistURL(sessionId: sid) {
                finalURL = audioOnlyURL
                appendLog("[Cast] Audio-only receiver (\(selectedDevice?.model ?? "Speaker")) — serving audio-only HLS")
            } else if isAudioOnlyReceiver, let extAudio = payload.audioPlaylistURL, !extAudio.isEmpty,
                      let proxiedAudio = proxy.proxiedURL(for: extAudio, sessionId: sid, forceExtension: "m3u8") {
                finalURL = proxiedAudio
                appendLog("[Cast] Audio-only receiver (\(selectedDevice?.model ?? "Speaker")) — serving external audio HLS")
            } else if let inline = payload.inlineManifest, !inline.isEmpty,
               let inlineURL = proxy.inlinePlaylistURL(sessionId: sid) {
                finalURL = inlineURL
            } else {
                let forceExt: String? = payload.isHLS ? "m3u8" : nil
                guard let proxied = proxy.proxiedURL(for: payload.url, sessionId: sid, forceExtension: forceExt) else {
                    errorMessage = "Failed to build local proxy URL."
                    return
                }
                finalURL = proxied
            }

            if !isAudioOnlyReceiver, let subs = payload.subtitles {
                let rankedSubs = SubtitleTrack.rankedForEnglishDefault(subs)
                for (i, sub) in rankedSubs.enumerated() {
                    if let pSub = proxy.proxiedURL(for: sub.url, sessionId: sid, forceExtension: "vtt") {
                        resolvedSubs.append((id: Self.subtitleTrackIdBase + i, url: pSub, label: sub.label, language: sub.language ?? "und"))
                    }
                }
            }
        } else {
            activeCastProxySessionId = nil
            lastCastProxyAuthFailure = nil
            finalURL = payload.url
            if !isAudioOnlyReceiver, let subs = payload.subtitles, !subs.isEmpty {
                let rankedSubs = SubtitleTrack.rankedForEnglishDefault(subs)
                // Always proxy subtitles for CORS + .srt/.ass -> .vtt conversion when LAN proxy is available
                if proxy.startIfNeeded() {
                    let sid = proxy.registerSession(
                        referer: payload.referer,
                        userAgent: payload.userAgent,
                        cookies: payload.cookies,
                        inlineBaseURL: payload.url
                    )
                    activeCastProxySessionId = sid
                    lastCastProxyAuthFailure = nil
                    for (i, sub) in rankedSubs.enumerated() {
                        let subURL = proxy.proxiedURL(for: sub.url, sessionId: sid, kind: "vtt") ?? sub.url
                        resolvedSubs.append((id: Self.subtitleTrackIdBase + i, url: subURL, label: sub.label, language: sub.language ?? "und"))
                    }
                } else {
                    for (i, sub) in rankedSubs.enumerated() {
                        resolvedSubs.append((id: Self.subtitleTrackIdBase + i, url: sub.url, label: sub.label, language: sub.language ?? "und"))
                    }
                }
            }
        }

        appendLog("[Cast] Loading \(payload.isHLS ? "HLS" : "MP4") (\(useLocalProxy ? "Proxy" : "Direct"), \(resolvedSubs.count) sub(s))")

        if isAutoResume && startTime >= 10 {
            statusBanner = "Resumed from \(Self.formatTimestamp(startTime))"
            statusBannerIsSuccess = true
            showRestartInBanner = true
        } else {
            statusBanner = nil
            statusBannerIsSuccess = false
            showRestartInBanner = false
        }
        mediaStatus.playerState = .loading
        hasActiveTVCastSession = true
        hasUnconfirmedLoad = true
        inFlightLoadStartTime = startTime
        inFlightLoadIsAutoResume = isAutoResume
        let castTitle = skipEngine.enrichedTitle(fallback: payload.displayTitle)
        let castArtwork = skipEngine.enrichedArtworkURL(fallback: payload.artworkURL)
        let isFMP4HLS = payload.isHLS && (payload.inlineManifest?.contains("#EXT-X-MAP:") == true)
        client.loadMedia(
            contentURL: finalURL,
            contentType: payload.inferredContentType,
            title: castTitle,
            artworkURL: castArtwork,
            subtitles: resolvedSubs,
            subtitleStyle: subtitleStylePreset.castTextTrackStyle(fontScale: subtitleFontScale),
            startTime: startTime,
            hlsSegmentFormat: isFMP4HLS ? "fmp4" : nil,
            hlsVideoSegmentFormat: isFMP4HLS ? "fmp4" : nil
        )

        keepAlive.start(
            title: castTitle,
            subtitle: selectedDevice?.name ?? "Chromecast",
            duration: payload.duration ?? 0,
            currentTime: startTime,
            isPlaying: true,
            artworkURL: castArtwork
        )
        refreshVolumeSyncSessionState(resetTVVolume: false)
    }

    private func syncNowPlaying(timeOverride: Double? = nil, isPlayingOverride: Bool? = nil) {
        guard let payload = currentPayload else { return }
        let dur = mediaStatus.duration > 0 ? mediaStatus.duration : (payload.duration ?? 0)
        let cur = timeOverride ?? mediaStatus.currentTime
        let playing = isPlayingOverride ?? (mediaStatus.playerState == .playing)
        keepAlive.updateNowPlaying(
            title: payload.displayTitle,
            subtitle: selectedDevice?.name ?? "Chromecast",
            duration: dur,
            currentTime: cur,
            isPlaying: playing
        )
    }

    func play() {
        if pendingRequestedDeviceId != nil {
            discovery.start()
            return
        }
        // If Chromecast is idle or lost its mediaSessionId, reload from last known position instead of dropping PLAY!
        if (mediaStatus.playerState == .idle || mediaStatus.mediaSessionId == 0), let payload = currentPayload {
            let resumeAt = max(mediaStatus.currentTime, lastKnownPlaybackTime)
            startCasting(payload: payload, startTime: resumeAt)
            return
        }
        mediaStatus.playerState = .playing
        keepAlive.ensureRunning(reason: "play")
        syncNowPlaying(isPlayingOverride: true)
        client.play()
    }

    func pause() {
        guard pendingRequestedDeviceId == nil else { return }
        mediaStatus.playerState = .paused
        syncNowPlaying(isPlayingOverride: false)
        if let payload = currentPayload, mediaStatus.currentTime >= 10 {
            let dur = mediaStatus.duration > 0 ? mediaStatus.duration : (payload.duration ?? 0)
            recordProgress(for: payload, position: mediaStatus.currentTime, duration: dur, forcePersist: true)
        }
        client.pause()
    }

    func togglePlayPause() {
        if mediaStatus.playerState == .playing {
            pause()
        } else {
            play()
        }
    }

    func seek(to seconds: Double) {
        guard pendingRequestedDeviceId == nil else { return }
        let maxDur = mediaStatus.duration > 0 ? mediaStatus.duration : (currentPayload?.duration ?? 0)
        let clamped = maxDur > 0 ? min(maxDur, max(0, seconds)) : max(0, seconds)
        if mediaStatus.playerState == .idle && mediaStatus.mediaSessionId == 0, let payload = currentPayload {
            startCasting(payload: payload, startTime: clamped)
            return
        }
        seekHoldTarget = clamped
        seekHoldUntil = Date().addingTimeInterval(3.0)
        mediaStatus.currentTime = clamped
        lastKnownPlaybackTime = clamped
        if let payload = currentPayload {
            recordProgress(for: payload, position: clamped, duration: maxDur, forcePersist: true)
        }
        syncNowPlaying(timeOverride: clamped)
        if !isConnected, selectedDevice != nil {
            pendingSeekAfterReconnect = clamped
            reconnectIfNeeded()
        } else {
            client.seek(to: clamped)
        }
    }

    func seekRelative(_ delta: Double) {
        let base = seekHoldTarget ?? mediaStatus.currentTime
        seek(to: base + delta)
    }

    private var isActiveTVCastSession: Bool {
        hasActiveTVCastSession
            && !sharePlay.isLocalModeActive
            && currentPayload != nil
            && !explicitUserStop
            && selectedDevice != nil
            && pendingRequestedDeviceId == nil
            && pendingDeviceConfirmation == nil
    }

    private func refreshVolumeSyncSessionState(resetTVVolume: Bool = false, restoreDeviceVolumeOnEnd: Bool = true) {
        volumeSync.updateSessionState(
            isCastingActive: isActiveTVCastSession,
            isConnected: isConnected,
            volumeProfile: selectedDevice?.volumeProfile ?? .chromecast,
            deviceSupportsVideo: selectedDevice?.supportsVideo ?? true,
            deviceIsSmartDisplay: selectedDevice?.isSmartDisplay ?? false,
            resetTVVolume: resetTVVolume,
            restoreDeviceVolumeOnEnd: restoreDeviceVolumeOnEnd
        )
        mediaStatus.hasReceivedVolume = volumeSync.hasReceivedTVVolume
        mediaStatus.volumeStepInterval = volumeSync.stepInterval
        mediaStatus.volumeControlType = volumeSync.controlType
    }

    private func showVolumeHUD(level: Double, isMuted: Bool) {
        volumeHUDState = TVVolumeHUDState(
            deviceName: selectedDevice?.name ?? "TV",
            level: level,
            isMuted: isMuted
        )
        volumeHUDDismissWorkItem?.cancel()
        let work = DispatchWorkItem { [weak self] in
            self?.volumeHUDState = nil
        }
        volumeHUDDismissWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: work)
    }

    private func dismissVolumeHUD() {
        volumeHUDDismissWorkItem?.cancel()
        volumeHUDDismissWorkItem = nil
        volumeHUDState = nil
    }

    func setVolume(_ level: Double) {
        volumeSync.setVolumeFromUI(level)
    }

    func stepVolume(_ delta: Double) {
        volumeSync.stepVolumeFromUI(delta: delta)
    }

    func stepVolumeUp() {
        volumeSync.stepVolumeDirectionFromUI(1)
    }

    func stepVolumeDown() {
        volumeSync.stepVolumeDirectionFromUI(-1)
    }

    func toggleMute() {
        volumeSync.toggleMuteFromUI()
    }

    private func preservedNonAudioSubTrackIds() -> [Int] {
        let audioIds = Set(mediaStatus.audioTracks.map { $0.id })
        return mediaStatus.activeTrackIds.filter { !audioIds.contains($0) && $0 < Self.subtitleTrackIdBase }
    }

    func selectSubtitle(trackId: Int?) {
        activeSubtitleTrackId = trackId
        var ids = preservedNonAudioSubTrackIds()
        if let audioId = activeAudioTrackId { ids.append(audioId) }
        if let subId = trackId { ids.append(subId) }
        let style = trackId != nil ? subtitleStylePreset.castTextTrackStyle(fontScale: subtitleFontScale) : nil
        client.setActiveTracks(ids, style: style)
    }

    func selectAudioTrack(trackId: Int) {
        activeAudioTrackId = trackId
        audioTrackHoldTarget = trackId
        audioTrackHoldUntil = Date().addingTimeInterval(2.5)
        var ids = preservedNonAudioSubTrackIds()
        ids.append(trackId)
        if let subId = activeSubtitleTrackId, subId >= Self.subtitleTrackIdBase {
            ids.append(subId)
        }
        let style = (activeSubtitleTrackId ?? 0) >= Self.subtitleTrackIdBase
            ? subtitleStylePreset.castTextTrackStyle(fontScale: subtitleFontScale)
            : nil
        client.setActiveTracks(ids, style: style)
    }

    nonisolated static func nextFallbackQualityTrack(for payload: CastPayload, failedURLs: Set<String>) -> VideoQualityTrack? {
        guard let tracks = payload.qualityTracks, tracks.count > 1 else { return nil }
        let curBase = payload.url.components(separatedBy: "#").first ?? payload.url
        let startIndex: Int
        if let activeIdx = tracks.firstIndex(where: { ($0.url.components(separatedBy: "#").first ?? $0.url) == curBase }) {
            startIndex = activeIdx + 1
        } else {
            startIndex = 0
        }
        guard startIndex < tracks.count else { return nil }
        for candidate in tracks[startIndex...] {
            let candBase = candidate.url.components(separatedBy: "#").first ?? candidate.url
            if candBase != curBase && !failedURLs.contains(candBase) {
                return candidate
            }
        }
        return nil
    }

    func selectQualityTrack(_ track: VideoQualityTrack) {
        guard let payload = currentPayload else { return }
        let curBase = payload.url.components(separatedBy: "#").first ?? payload.url
        let newBase = track.url.components(separatedBy: "#").first ?? track.url
        guard curBase != newBase else { return }

        let updated = payload.withSelectedQuality(track)
        if let blockedHost = privateLANHostIfBlocked(in: updated) {
            blockedLocalNetworkHost = blockedHost
            errorMessage = "Blocked local network stream (\(blockedHost)). Enable Allow Local Network Streams in Settings if intended."
            return
        }

        let resumeAt = max(0, max(mediaStatus.currentTime, lastKnownPlaybackTime))
        currentPayload = updated
        failedQualityURLs.removeAll()
        useLocalProxy = updated.shouldUseProxyByDefault
        hasRetriedWithProxy = false
        errorMessage = nil
        appendLog("[Cast] Switching quality -> \(track.label) at \(Int(resumeAt))s (inline=\(updated.inlineManifest?.count ?? 0)B)")

        if isConnected && client.hasActiveConnection {
            castCurrentPayload(updated, startTime: resumeAt, isAutoResume: false)
        } else if let device = selectedDevice {
            pendingStartTime = resumeAt
            pendingAutoResumed = false
            pendingAutoCastAfterConnect = true
            statusBanner = "Switching to \(track.label)..."
            statusBannerIsSuccess = false
            showRestartInBanner = false
            client.connect(to: device)
        }
    }

    func setSubtitleStyle(_ preset: SubtitleStylePreset, fontScale: Double? = nil) {
        subtitleStylePreset = preset
        UserDefaults.standard.set(preset.rawValue, forKey: subtitleStyleKey)
        if let fontScale {
            subtitleFontScale = fontScale
            UserDefaults.standard.set(fontScale, forKey: subtitleScaleKey)
        }
        client.updateSubtitleStyle(subtitleStylePreset.castTextTrackStyle(fontScale: subtitleFontScale))
    }

    func stopCasting() {
        if let payload = currentPayload {
            let pos = max(mediaStatus.currentTime, lastKnownPlaybackTime)
            let dur = mediaStatus.duration > 0 ? mediaStatus.duration : (payload.duration ?? 0)
            recordProgress(for: payload, position: pos, duration: dur, forcePersist: true)
        }
        clearPendingRequestedDevice()
        pendingAutoCastAfterConnect = false
        pendingSeekAfterReconnect = nil
        hasUnconfirmedLoad = false
        explicitUserStop = true
        hasActiveTVCastSession = false
        reconnectTask?.cancel()
        reconnectTask = nil
        activeCastProxySessionId = nil
        lastCastProxyAuthFailure = nil
        failedQualityURLs.removeAll()
        skipEngine.resetSession()
        autoRecoveryCount = 2 // Prevent idle-error auto-recovery from restarting after an explicit stop
        keepAlive.stop()
        refreshVolumeSyncSessionState(resetTVVolume: false, restoreDeviceVolumeOnEnd: true)
        dismissVolumeHUD()
        mediaStatus.playerState = .idle
        statusBannerIsSuccess = false
        showRestartInBanner = false
        statusBanner = "Playback stopped."
        if !isConnected, selectedDevice != nil {
            pendingStopAfterReconnect = true
            reconnectIfNeeded()
        } else {
            pendingStopAfterReconnect = false
            client.stop()
        }
    }

    func handleAppDidBecomeActive() {
        if !sharePlay.isLocalModeActive && currentPayload != nil && !explicitUserStop {
            keepAlive.ensureRunning(reason: "foreground")
            if useLocalProxy {
                proxy.ensureListening()
            }
        }
        reconnectIfNeeded()
        volumeSync.handleAppDidBecomeActive()
    }

    func handleAppWillResignActive() {
        flushProgressNow()
        if !sharePlay.isLocalModeActive && currentPayload != nil && !explicitUserStop && !keepAlive.isPlaying {
            keepAlive.ensureRunning(reason: "willResignActive")
        }
    }

    func handleAppDidEnterBackground() {
        flushProgressNow()
        if !sharePlay.isLocalModeActive && currentPayload != nil && !explicitUserStop {
            appendLog("[App] Backgrounded (\(keepAlive.debugSummary))")
        }
    }

    private func scheduleAutoReconnect(immediate: Bool = false) {
        guard reconnectTask == nil, reconnectAttemptCount < 5,
              pendingRequestedDeviceId == nil, pendingDeviceConfirmation == nil else { return }
        let delays: [UInt64] = [1_500_000_000, 3_000_000_000, 6_000_000_000, 10_000_000_000, 15_000_000_000]
        let delay: UInt64 = (immediate && reconnectAttemptCount == 0)
            ? 150_000_000
            : delays[min(reconnectAttemptCount, delays.count - 1)]
        reconnectAttemptCount += 1
        let attempt = reconnectAttemptCount
        reconnectTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: delay)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self else { return }
                self.reconnectTask = nil
                guard !self.isConnected, !self.client.hasActiveConnection, !self.explicitUserStop,
                      self.pendingRequestedDeviceId == nil, self.pendingDeviceConfirmation == nil,
                      let device = self.selectedDevice else { return }
                self.appendLog("[Cast] Auto-reconnecting to \(device.name) (attempt \(attempt)/5)...")
                self.client.connect(to: device)
            }
        }
    }

    func reconnectIfNeeded() {
        guard pendingRequestedDeviceId == nil, pendingDeviceConfirmation == nil else { return }
        if let device = selectedDevice, !isConnected, !client.hasActiveConnection {
            client.connect(to: device)
        }
    }

    func flushProgressNow() {
        guard let payload = currentPayload else { return }
        let pos = max(mediaStatus.currentTime, lastKnownPlaybackTime)
        let dur = mediaStatus.duration > 0 ? mediaStatus.duration : (payload.duration ?? 0)
        if pos >= 10 {
            recordProgress(for: payload, position: pos, duration: dur, forcePersist: true)
        }
    }

    func refreshDevices() {
        discovery.start()
    }

    // MARK: - Saved Playback Progress (Resume)

    static func progressKey(for payload: CastPayload) -> String {
        if let ref = payload.referer?.trimmingCharacters(in: .whitespacesAndNewlines), !ref.isEmpty {
            return ref.components(separatedBy: "#").first ?? ref
        }
        let noFrag = payload.url.components(separatedBy: "#").first ?? payload.url
        if var comps = URLComponents(string: noFrag), let items = comps.queryItems, !items.isEmpty {
            let ephemeral: Set<String> = ["token", "sig", "signature", "expires", "exp", "auth", "key", "hdnts"]
            let kept = items.filter { !ephemeral.contains($0.name.lowercased()) }
            comps.queryItems = kept.isEmpty ? nil : kept
            if let cleaned = comps.url?.absoluteString {
                return cleaned
            }
        }
        return noFrag
    }

    func savedProgress(for payload: CastPayload) -> SavedPlaybackProgress? {
        let key = Self.progressKey(for: payload)
        guard let item = savedProgress[key], item.position >= 10 else { return nil }
        if item.duration > 60 && item.position >= item.duration - 25 {
            return nil
        }
        return item
    }

    private func recordProgress(for payload: CastPayload, position: Double, duration: Double, forcePersist: Bool) {
        let key = Self.progressKey(for: payload)
        if duration > 60 && position >= duration - 25 {
            clearSavedProgress(for: payload)
            return
        }
        if position < 10 {
            if forcePersist {
                clearSavedProgress(for: payload)
            }
            return
        }
        savedProgress[key] = SavedPlaybackProgress(position: position, duration: duration, updatedAt: Date())
        if forcePersist || Date().timeIntervalSince(lastProgressPersistAt) >= 5.0 {
            persistSavedProgress()
        }
    }

    func clearSavedProgress(for payload: CastPayload) {
        let key = Self.progressKey(for: payload)
        if savedProgress.removeValue(forKey: key) != nil {
            persistSavedProgress()
        }
    }

    private func loadSavedProgress() {
        guard let data = UserDefaults.standard.data(forKey: progressKey),
              let decoded = try? JSONDecoder().decode([String: SavedPlaybackProgress].self, from: data) else { return }
        savedProgress = decoded
    }

    private func persistSavedProgress() {
        lastProgressPersistAt = Date()
        if savedProgress.count > 100 {
            let trimmed = savedProgress.sorted { $0.value.updatedAt > $1.value.updatedAt }.prefix(100)
            savedProgress = Dictionary(uniqueKeysWithValues: trimmed.map { ($0.key, $0.value) })
        }
        if let data = try? JSONEncoder().encode(savedProgress) {
            UserDefaults.standard.set(data, forKey: progressKey)
        }
    }

    private static func formatTimestamp(_ seconds: Double) -> String {
        let total = max(0, Int(seconds))
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }

    // MARK: - History

    private static func historyDedupKey(for payload: CastPayload) -> String {
        progressKey(for: payload)
    }

    private func loadHistory() {
        guard let data = UserDefaults.standard.data(forKey: historyKey),
              let items = try? JSONDecoder().decode([CastHistoryItem].self, from: data) else { return }
        var seen = Set<String>()
        history = items.filter { item in
            let key = Self.historyDedupKey(for: item.payload)
            return seen.insert(key).inserted
        }
    }

    private func saveToHistory(_ payload: CastPayload) {
        let lightPayload = payload.strippedInlineManifestsForPersistence()
        let key = Self.historyDedupKey(for: lightPayload)
        history.removeAll { Self.historyDedupKey(for: $0.payload) == key }
        history.insert(CastHistoryItem(payload: lightPayload, timestamp: Date()), at: 0)
        if history.count > 12 { history = Array(history.prefix(12)) }
        persistHistory()
    }

    func removeHistoryItem(_ item: CastHistoryItem) {
        let key = Self.historyDedupKey(for: item.payload)
        history.removeAll { Self.historyDedupKey(for: $0.payload) == key }
        clearSavedProgress(for: item.payload)
        persistHistory()
    }

    func clearAllHistory() {
        for item in history {
            clearSavedProgress(for: item.payload)
        }
        history.removeAll()
        persistHistory()
    }

    private func persistHistory() {
        if let data = try? JSONEncoder().encode(history) {
            UserDefaults.standard.set(data, forKey: historyKey)
        }
    }
}
