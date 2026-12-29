import Foundation
import SwiftUI

struct SavedPlaybackProgress: Codable, Equatable {
    var position: Double
    var duration: Double
    var updatedAt: Date
}

@MainActor
final class CastController: ObservableObject {
    @Published var selectedDevice: CastDevice?
    @Published var isConnected: Bool = false
    @Published var currentPayload: CastPayload?
    @Published var mediaStatus = CastMediaStatus()
    @Published var errorMessage: String?
    @Published var statusBanner: String?
    @Published var statusBannerIsSuccess: Bool = false
    @Published var showRestartInBanner: Bool = false
    static let subtitleTrackIdBase = 1001

    @Published var isExtensionSetupComplete: Bool = false
    @Published var allowLocalNetworkStreams: Bool = false
    @Published var blockedLocalNetworkHost: String?
    @Published var activeSubtitleTrackId: Int?
    @Published var activeAudioTrackId: Int?
    @Published var subtitleStylePreset: SubtitleStylePreset = .cinema
    @Published var subtitleFontScale: Double = 0.95
    @Published var history: [CastHistoryItem] = []
    @Published var savedProgress: [String: SavedPlaybackProgress] = [:]
    @Published var debugLogs: [String] = []

    let discovery = CastDiscovery()
    let sharePlay: SharePlayCoordinator
    private let client = CastClient()
    private let proxy = LocalMediaProxy()
    private let keepAlive = BackgroundKeepAlive()

    private let lastDeviceKey = "SafariCast.lastDeviceId"
    private let historyKey = "SafariCast.history"
    private let progressKey = "SafariCast.savedProgress"
    private let extensionSetupKey = "SafariCast.extensionSetupComplete"
    private let subtitleStyleKey = "SafariCast.subtitleStyle"
    private let subtitleScaleKey = "SafariCast.subtitleScale"
    private let allowLocalNetworkKey = "SafariCast.allowLocalNetworkStreams"
    private enum PendingLocalAction {
        case cast(CastPayload, Double?, Bool)
        case watchLocal(CastPayload, Double?)
        case sharePlay(CastPayload, Double?)
    }
    private var pendingBlockedLocalAction: PendingLocalAction?
    private var pendingAutoCastAfterConnect = false
    private var pendingStartTime: Double = 0
    private var pendingAutoResumed: Bool = false
    private var pendingRequestedDeviceId: String?
    private var pendingRequestedDeviceName: String?
    private var useLocalProxy: Bool = true
    private var hasRetriedWithProxy = false
    private var seekHoldTarget: Double?
    private var seekHoldUntil: Date = .distantPast
    private var pendingSeekAfterReconnect: Double?
    private var pendingStopAfterReconnect: Bool = false
    private var lastKnownPlaybackTime: Double = 0
    private var lastProgressPersistAt: Date = .distantPast
    private var autoRecoveryCount: Int = 0
    private var lastPlayHealthyAt: Date = .distantPast

    init() {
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
        case .cast(let payload, let startTime, let honorDevice):
            startCasting(payload: payload, startTime: startTime, honorPayloadDevice: honorDevice)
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
                self?.sharePlay.handleProxyAuthFailure(sessionId: sid, statusCode: statusCode)
            }
        }

        sharePlay.onLog = { [weak self] msg in
            Task { @MainActor in self?.appendLog(msg) }
        }

        sharePlay.onWillStartLocalPlayback = { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.keepAlive.stop()
                if self.isConnected && self.mediaStatus.playerState == .playing {
                    self.pause()
                }
            }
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

        client.onConnectionStateChange = { [weak self] connected, error in
            Task { @MainActor in
                guard let self else { return }
                self.isConnected = connected
                self.appendLog("[Cast] \(connected ? "Connected" : "Disconnected")\(error.map { " (\($0))" } ?? "")")
                if let error {
                    // Ignore routine POSIX ECONNABORTED (error 53) when iOS suspends an idle socket in background
                    if !error.contains("error 53") && !error.contains("Software caused connection abort") {
                        self.errorMessage = "Cast connection error: \(error)"
                    }
                }
                if connected && self.pendingStopAfterReconnect {
                    self.pendingStopAfterReconnect = false
                    self.client.stop()
                } else if connected && self.pendingAutoCastAfterConnect, let payload = self.currentPayload {
                    self.pendingAutoCastAfterConnect = false
                    let startAt = self.pendingStartTime
                    let wasResumed = self.pendingAutoResumed
                    self.pendingStartTime = 0
                    self.pendingAutoResumed = false
                    self.castCurrentPayload(payload, startTime: startAt, isAutoResume: wasResumed)
                } else if connected {
                    if let queuedSeek = self.pendingSeekAfterReconnect {
                        self.pendingSeekAfterReconnect = nil
                        self.client.seek(to: queuedSeek)
                    }
                    let devName = self.selectedDevice?.name ?? "TV"
                    self.statusBanner = "Connected to \(devName)"
                    self.statusBannerIsSuccess = true
                } else if self.statusBannerIsSuccess {
                    self.statusBanner = nil
                    self.statusBannerIsSuccess = false
                }
            }
        }

        client.onMediaStatus = { [weak self] status in
            Task { @MainActor in
                guard let self else { return }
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
                self.mediaStatus = merged
                let audioIds = Set(merged.audioTracks.map { $0.id })
                self.activeAudioTrackId = merged.activeTrackIds.first(where: { audioIds.contains($0) }) ?? merged.audioTracks.first?.id
                self.activeSubtitleTrackId = merged.activeTrackIds.first(where: { !audioIds.contains($0) })

                if status.playerState == .playing || status.playerState == .paused || status.playerState == .buffering {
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
                    let title = self.currentPayload?.displayTitle ?? "SafariCast"
                    let devName = self.selectedDevice?.name ?? "Chromecast"
                    self.keepAlive.updateNowPlaying(
                        title: title,
                        subtitle: devName,
                        duration: dur,
                        currentTime: merged.currentTime,
                        isPlaying: status.playerState == .playing
                    )
                } else if status.playerState == .idle && prevState != .idle && prevState != .unknown {
                    let resumeAt = max(prevTime, self.lastKnownPlaybackTime)
                    self.appendLog("[Cast] Playback became IDLE (reason=\(status.idleReason ?? "none"), at=\(Int(resumeAt))s)")
                    if status.idleReason == "ERROR",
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
                        self.keepAlive.stop()
                        if !self.sharePlay.isLocalModeActive {
                            self.proxy.stop()
                        } else {
                            self.proxy.clearCache()
                        }
                    }
                }
            }
        }

        client.onLoadError = { [weak self] reason in
            Task { @MainActor in
                guard let self else { return }
                self.appendLog("[Cast] ERROR: \(reason)")
                // If direct casting failed, automatically retry once via Local Proxy!
                if !self.useLocalProxy && !self.hasRetriedWithProxy, let payload = self.currentPayload {
                    self.hasRetriedWithProxy = true
                    self.useLocalProxy = true
                    self.statusBannerIsSuccess = false
                    self.statusBanner = "Direct playback failed (\(reason)) — retrying via Local Proxy..."
                    self.castCurrentPayload(payload)
                } else {
                    self.errorMessage = "TV failed to play stream (\(reason)). Try retrying or picking another stream in Safari."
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
        appendLog("[App] Deep link received (inlineV=\(payload.inlineManifest?.count ?? 0)B, inlineA=\(payload.inlineAudioManifest?.count ?? 0)B, subs=\(payload.subtitles?.count ?? 0), ref=\(payload.referer != nil && !payload.referer!.isEmpty))")

        // If a SharePlay session is already active, handle refresh or live episode switch!
        if sharePlay.isSharePlayActive {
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
            startSharePlay(payload: payload)
            return
        }

        startCasting(payload: payload, honorPayloadDevice: true)
    }

    func watchLocally(payload: CastPayload, startTime: Double? = nil) {
        if let blockedHost = privateLANHostIfBlocked(in: payload) {
            blockedLocalNetworkHost = blockedHost
            pendingBlockedLocalAction = .watchLocal(payload, startTime)
            return
        }
        blockedLocalNetworkHost = nil
        pendingBlockedLocalAction = nil
        currentPayload = payload
        saveToHistory(payload)
        let resumeStart = startTime ?? savedProgress(for: payload)?.position ?? 0
        sharePlay.watchLocally(payload: payload, startTime: resumeStart)
    }

    func startSharePlay(payload: CastPayload, startTime: Double? = nil) {
        if let blockedHost = privateLANHostIfBlocked(in: payload) {
            blockedLocalNetworkHost = blockedHost
            pendingBlockedLocalAction = .sharePlay(payload, startTime)
            return
        }
        blockedLocalNetworkHost = nil
        pendingBlockedLocalAction = nil
        currentPayload = payload
        saveToHistory(payload)
        let resumeStart = startTime ?? savedProgress(for: payload)?.position ?? 0
        sharePlay.startSharePlay(payload: payload, startTime: resumeStart)
    }

    func selectDevice(_ device: CastDevice, stopPreviousApp: Bool = false) {
        let switchingDevice = (selectedDevice?.id != device.id)
        let savedTime = max(mediaStatus.currentTime, lastKnownPlaybackTime)
        UserDefaults.standard.set(device.id, forKey: lastDeviceKey)
        selectedDevice = device
        isConnected = false
        mediaStatus = CastMediaStatus()
        errorMessage = nil
        statusBannerIsSuccess = false
        statusBanner = "Connecting to \(device.name)..."
        if switchingDevice && currentPayload != nil {
            pendingAutoCastAfterConnect = true
            pendingStartTime = savedTime
            pendingAutoResumed = false
            pendingStopAfterReconnect = false
            hasRetriedWithProxy = false
        }
        client.connect(to: device, stopPreviousApp: switchingDevice && stopPreviousApp)
    }

    /// Switches playback cleanly to a specific Chromecast (stopping the previous TV if switching TVs).
    func switchToDevice(_ device: CastDevice, payload: CastPayload, startTime: Double? = nil) {
        let wasLocal = sharePlay.isLocalModeActive
        if wasLocal {
            sharePlay.exitLocalMode()
        }
        let targetStart = max(0, startTime ?? max(mediaStatus.currentTime, lastKnownPlaybackTime))
        currentPayload = payload
        useLocalProxy = payload.shouldUseProxyByDefault
        hasRetriedWithProxy = false
        pendingStopAfterReconnect = false
        lastKnownPlaybackTime = targetStart
        errorMessage = nil
        saveToHistory(payload)

        if selectedDevice?.id == device.id && isConnected {
            pendingAutoCastAfterConnect = false
            pendingStartTime = 0
            pendingAutoResumed = false
            castCurrentPayload(payload, startTime: targetStart, isAutoResume: false)
        } else {
            let switchingTV = (selectedDevice?.id != device.id)
            UserDefaults.standard.set(device.id, forKey: lastDeviceKey)
            selectedDevice = device
            isConnected = false
            mediaStatus = CastMediaStatus()
            statusBannerIsSuccess = false
            statusBanner = "Connecting to \(device.name)..."
            pendingAutoCastAfterConnect = true
            pendingStartTime = targetStart
            pendingAutoResumed = false
            client.connect(to: device, stopPreviousApp: switchingTV && !wasLocal)
        }
    }

    func retryCurrentCast() {
        guard let payload = currentPayload else { return }
        hasRetriedWithProxy = false
        startCasting(payload: payload, startTime: mediaStatus.currentTime)
    }

    func autoSelectPreferredDeviceIfNeeded() {
        let videoDevices = discovery.videoDevices
        guard !videoDevices.isEmpty else { return }

        // If Safari requested a specific TV, switch to it as soon as Bonjour discovers it.
        if let reqId = pendingRequestedDeviceId,
           let requested = videoDevices.first(where: { $0.id == reqId })
            ?? videoDevices.first(where: {
                guard let name = pendingRequestedDeviceName else { return false }
                return $0.name.caseInsensitiveCompare(name) == .orderedSame
            }) {
            pendingRequestedDeviceId = nil
            pendingRequestedDeviceName = nil
            if selectedDevice?.id != requested.id || !isConnected {
                selectDevice(requested)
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

    func startCasting(payload: CastPayload, startTime: Double? = nil, honorPayloadDevice: Bool = false) {
        if let blockedHost = privateLANHostIfBlocked(in: payload) {
            blockedLocalNetworkHost = blockedHost
            pendingBlockedLocalAction = .cast(payload, startTime, honorPayloadDevice)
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
        pendingStopAfterReconnect = false
        lastKnownPlaybackTime = effectiveStart
        pendingStartTime = effectiveStart
        pendingAutoResumed = autoResumed
        autoRecoveryCount = 0
        lastPlayHealthyAt = .distantPast
        errorMessage = nil
        saveToHistory(payload)

        // Only honor payload.deviceId on a fresh Safari deep link — never let a stale saved deviceId
        // hijack the user back to an old TV when switching TVs or playing from Recent!
        if honorPayloadDevice, let reqId = payload.deviceId, !reqId.isEmpty {
            UserDefaults.standard.set(reqId, forKey: lastDeviceKey)
            let videoDevices = discovery.videoDevices
            if let match = videoDevices.first(where: { $0.id == reqId })
                ?? videoDevices.first(where: {
                    guard let name = payload.deviceName else { return false }
                    return $0.name.caseInsensitiveCompare(name) == .orderedSame
                }) {
                pendingRequestedDeviceId = nil
                pendingRequestedDeviceName = nil
                if selectedDevice?.id != match.id {
                    pendingAutoCastAfterConnect = true
                    selectDevice(match, stopPreviousApp: true)
                    return
                }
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

        if !isConnected {
            pendingAutoCastAfterConnect = true
            statusBanner = "Connecting to \(device.name)..."
            statusBannerIsSuccess = false
            showRestartInBanner = false
            client.connect(to: device)
        } else {
            pendingStartTime = 0
            pendingAutoResumed = false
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
                for (i, sub) in subs.enumerated() {
                    if let pSub = proxy.proxiedURL(for: sub.url, sessionId: sid, forceExtension: "vtt") {
                        resolvedSubs.append((id: Self.subtitleTrackIdBase + i, url: pSub, label: sub.label, language: sub.language ?? "en"))
                    }
                }
            }
        } else {
            finalURL = payload.url
            if !isAudioOnlyReceiver, let subs = payload.subtitles, !subs.isEmpty {
                // Always proxy subtitles for CORS + .srt/.ass -> .vtt conversion when LAN proxy is available
                if proxy.startIfNeeded() {
                    let sid = proxy.registerSession(
                        referer: payload.referer,
                        userAgent: payload.userAgent,
                        cookies: payload.cookies,
                        inlineBaseURL: payload.url
                    )
                    for (i, sub) in subs.enumerated() {
                        let subURL = proxy.proxiedURL(for: sub.url, sessionId: sid, kind: "vtt") ?? sub.url
                        resolvedSubs.append((id: Self.subtitleTrackIdBase + i, url: subURL, label: sub.label, language: sub.language ?? "en"))
                    }
                } else {
                    for (i, sub) in subs.enumerated() {
                        resolvedSubs.append((id: Self.subtitleTrackIdBase + i, url: sub.url, label: sub.label, language: sub.language ?? "en"))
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
        client.loadMedia(
            contentURL: finalURL,
            contentType: payload.inferredContentType,
            title: payload.displayTitle,
            artworkURL: payload.artworkURL,
            subtitles: resolvedSubs,
            subtitleStyle: subtitleStylePreset.castTextTrackStyle(fontScale: subtitleFontScale),
            startTime: startTime
        )

        keepAlive.start(
            title: payload.displayTitle,
            subtitle: selectedDevice?.name ?? "Chromecast",
            duration: payload.duration ?? 0,
            currentTime: startTime,
            isPlaying: true,
            artworkURL: payload.artworkURL
        )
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
            isPlaying: playing,
            force: true
        )
    }

    func play() {
        mediaStatus.playerState = .playing
        syncNowPlaying(isPlayingOverride: true)
        client.play()
    }

    func pause() {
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
        let maxDur = mediaStatus.duration > 0 ? mediaStatus.duration : (currentPayload?.duration ?? 0)
        let clamped = maxDur > 0 ? min(maxDur, max(0, seconds)) : max(0, seconds)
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

    func setVolume(_ level: Double) {
        let clamped = min(1.0, max(0.0, level))
        mediaStatus.volumeLevel = clamped
        client.setVolume(clamped)
    }

    func stepVolume(_ delta: Double) {
        let next = ((min(1.0, max(0.0, mediaStatus.volumeLevel + delta))) * 100).rounded() / 100
        if delta > 0 && mediaStatus.isMuted {
            mediaStatus.isMuted = false
            client.setMuted(false)
        }
        setVolume(next)
    }

    func toggleMute() {
        let next = !mediaStatus.isMuted
        mediaStatus.isMuted = next
        client.setMuted(next)
    }

    func selectSubtitle(trackId: Int?) {
        activeSubtitleTrackId = trackId
        var ids: [Int] = []
        if let audioId = activeAudioTrackId { ids.append(audioId) }
        if let subId = trackId { ids.append(subId) }
        let style = trackId != nil ? subtitleStylePreset.castTextTrackStyle(fontScale: subtitleFontScale) : nil
        client.setActiveTracks(ids, style: style)
    }

    func selectAudioTrack(trackId: Int) {
        activeAudioTrackId = trackId
        var ids: [Int] = [trackId]
        if let subId = activeSubtitleTrackId { ids.append(subId) }
        let style = activeSubtitleTrackId != nil ? subtitleStylePreset.castTextTrackStyle(fontScale: subtitleFontScale) : nil
        client.setActiveTracks(ids, style: style)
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
        pendingAutoCastAfterConnect = false
        pendingSeekAfterReconnect = nil
        autoRecoveryCount = 2 // Prevent idle-error auto-recovery from restarting after an explicit stop
        keepAlive.stop()
        if !sharePlay.isLocalModeActive {
            proxy.stop()
        }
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
        client.setBackgroundMode(false)
        reconnectIfNeeded()
        discovery.startIfNeeded()
    }

    func handleAppDidEnterBackground() {
        flushProgressNow()
        client.setBackgroundMode(true)
        // Stop mDNS Bonjour browsing in background unless actively waiting to discover a requested TV
        if pendingRequestedDeviceId == nil {
            discovery.stop()
        }
    }

    func reconnectIfNeeded() {
        if let device = selectedDevice, !isConnected {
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
        let shouldPersist = forcePersist || Date().timeIntervalSince(lastProgressPersistAt) >= 30.0
        if shouldPersist {
            savedProgress[key] = SavedPlaybackProgress(position: position, duration: duration, updatedAt: Date())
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
        let key = Self.historyDedupKey(for: payload)
        history.removeAll { Self.historyDedupKey(for: $0.payload) == key }
        history.insert(CastHistoryItem(payload: payload, timestamp: Date()), at: 0)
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
