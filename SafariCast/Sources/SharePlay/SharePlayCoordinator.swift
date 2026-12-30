import AVFoundation
import Combine
import Foundation
@preconcurrency import GroupActivities
import SwiftUI

/// Coordinates in-app `AVPlayer` playback and FaceTime SharePlay Watch Together sessions
/// backed by `LocalMediaProxy` (loopback `127.0.0.1` so it works on both Wi-Fi and 5G).
@MainActor
final class SharePlayCoordinator: ObservableObject {
    @Published var isLocalModeActive: Bool = false
    @Published var isSharePlayActive: Bool = false
    @Published var isGroupEligible: Bool = false
    @Published var participantCount: Int = 0
    @Published var activePayload: CastPayload?
    @Published var playbackError: String?
    @Published var needsSafariRefresh: Bool = false
    @Published var statusMessage: String?
    @Published var isWaitingForHostStream: Bool = false
    @Published var shareSheetActivity: WatchTogetherActivity?

    let player = AVPlayer()

    var onLog: ((String) -> Void)?
    var onWillStartLocalPlayback: (@MainActor () -> Void)?
    var onSaveProgress: ((CastPayload, Double, Double) -> Void)?
    var onPlaybackTick: ((Double, Double, Bool, Bool) -> Void)?
    var onRemotePayloadReceived: ((CastPayload, Bool) -> Void)?

    private let proxy: LocalMediaProxy
    private let groupStateObserver = GroupStateObserver()
    private var cancellables = Set<AnyCancellable>()
    private var itemCancellables = Set<AnyCancellable>()
    private var sessionListenerTask: Task<Void, Never>?
    private var sessionTasks: [Task<Void, Never>] = []
    private var timeObserverToken: Any?
    private var isSessionHost: Bool = true

    private var groupSession: GroupSession<WatchTogetherActivity>?
    private var messenger: GroupSessionMessenger?
    private var journal: GroupSessionJournal?
    private var loadedJournalAttachmentIDs = Set<UUID>()

    private var activeLocalSessionId: String?
    private var activeStreamId: String?
    private var pendingHostStreamId: String?
    private var pendingHostPayload: CastPayload?

    init(proxy: LocalMediaProxy) {
        self.proxy = proxy
        player.allowsExternalPlayback = true
        player.preventsDisplaySleepDuringVideoPlayback = true

        groupStateObserver.$isEligibleForGroupSession
            .receive(on: DispatchQueue.main)
            .sink { [weak self] eligible in
                self?.isGroupEligible = eligible
            }
            .store(in: &cancellables)

        startListeningForSessions()
        installTimeObserver()
    }

    deinit {
        if let token = timeObserverToken {
            player.removeTimeObserver(token)
        }
        sessionListenerTask?.cancel()
        for task in sessionTasks { task.cancel() }
    }

    private func installTimeObserver() {
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserverToken = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self, self.isLocalModeActive else { return }
                let cur = time.seconds
                guard cur.isFinite && cur >= 0 else { return }
                let itemDur = self.player.currentItem?.duration.seconds ?? 0
                let dur = (itemDur.isFinite && itemDur > 0) ? itemDur : (self.activePayload?.duration ?? 0)
                let playing = self.player.timeControlStatus == .playing
                let allowAutoSkip = !self.isSharePlayActive || self.isSessionHost
                self.onPlaybackTick?(cur, dur, playing, allowAutoSkip)
            }
        }
    }

    // MARK: - Public Actions

    func watchLocally(payload: CastPayload, startTime: Double = 0) {
        onWillStartLocalPlayback?()
        configureAudioSessionForPlayback()
        isSessionHost = true
        playbackError = nil
        needsSafariRefresh = false
        statusMessage = nil
        isWaitingForHostStream = false
        activePayload = payload
        isLocalModeActive = true
        loadIntoPlayer(payload: payload, startTime: startTime, autoPlay: true)
    }

    func startSharePlay(payload: CastPayload, startTime: Double = 0) {
        onWillStartLocalPlayback?()
        configureAudioSessionForPlayback()
        isSessionHost = true
        playbackError = nil
        needsSafariRefresh = false
        statusMessage = nil
        isWaitingForHostStream = false
        activePayload = payload
        isLocalModeActive = true

        let streamId = UUID().uuidString
        activeStreamId = streamId
        loadIntoPlayer(payload: payload, startTime: startTime, autoPlay: true)

        // If already in an active SharePlay session, update the stream in-place for all participants!
        if isSharePlayActive, groupSession != nil {
            onLog?("[SharePlay] Switching episode in active session: \(payload.displayTitle)")
            Task { [weak self] in
                await self?.broadcastPayload(streamId: streamId, payload: payload)
            }
            return
        }

        pendingHostStreamId = streamId
        pendingHostPayload = payload

        let activity = WatchTogetherActivity(
            streamId: streamId,
            title: payload.displayTitle,
            artworkURL: payload.artworkURL,
            refererURL: payload.referer,
            fallbackStreamURL: payload.inlineManifest == nil ? payload.url : nil
        )

        Task { [weak self] in
            guard let self else { return }
            let result = await activity.prepareForActivation()
            switch result {
            case .activationPreferred:
                do {
                    _ = try await activity.activate()
                    self.onLog?("[SharePlay] Activated WatchTogetherActivity")
                } catch {
                    self.onLog?("[SharePlay] Activate failed: \(error.localizedDescription)")
                    self.statusMessage = "SharePlay couldn't start (\(error.localizedDescription))."
                }
            case .activationDisabled:
                // Not currently on an active FaceTime call — open Apple's native SharePlay invite sheet!
                self.onLog?("[SharePlay] No active FaceTime call — opening SharePlay invite sheet")
                self.shareSheetActivity = activity
            case .cancelled:
                self.onLog?("[SharePlay] Activation cancelled by user")
            @unknown default:
                break
            }
        }
    }

    /// Replaces only the local `AVPlayerItem` with a freshly sniffed Safari stream while
    /// keeping `player.playbackCoordinator` attached to the active SharePlay session.
    func handleIncomingRefreshPayload(_ payload: CastPayload) {
        guard isSharePlayActive else {
            watchLocally(payload: payload)
            return
        }
        onLog?("[SharePlay] Applying fresh local stream from Safari while staying synced")
        playbackError = nil
        needsSafariRefresh = false
        statusMessage = "Stream refreshed — syncing back with SharePlay…"
        activePayload = payload
        isLocalModeActive = true
        loadIntoPlayer(payload: payload, startTime: 0, autoPlay: true)
    }

    func exitLocalMode() {
        persistCurrentPlaybackProgress()
        player.pause()
        isLocalModeActive = false
    }

    func seek(to seconds: Double) {
        let target = max(0, seconds)
        let cm = CMTime(seconds: target, preferredTimescale: 600)
        player.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero)
    }

    func seekRelative(_ delta: Double) {
        let cur = player.currentTime().seconds
        guard cur.isFinite else { return }
        seek(to: cur + delta)
    }

    func handleProxyAuthFailure(sessionId: String, statusCode: Int) {
        guard sessionId == activeLocalSessionId else { return }
        onLog?("[SharePlay] Local proxy received HTTP \(statusCode) — stream may be IP-locked or expired")
        playbackError = "Stream returned HTTP \(statusCode) (expired or IP-locked)."
        if let ref = activePayload?.referer, !ref.isEmpty {
            needsSafariRefresh = true
        }
    }

    func leaveSharePlay() {
        persistCurrentPlaybackProgress()
        groupSession?.leave()
        teardownGroupSession(reason: "Left SharePlay")
    }

    func endSharePlay() {
        persistCurrentPlaybackProgress()
        groupSession?.end()
        teardownGroupSession(reason: "Ended SharePlay for everyone")
    }

    // MARK: - GroupSession Lifecycle

    private func startListeningForSessions() {
        sessionListenerTask?.cancel()
        sessionListenerTask = Task { [weak self] in
            for await session in WatchTogetherActivity.sessions() {
                guard let self else { return }
                await self.configureGroupSession(session)
            }
        }
    }

    private func configureGroupSession(_ session: GroupSession<WatchTogetherActivity>) async {
        // Clean up any previous session
        if let prev = groupSession, prev.id != session.id {
            prev.leave()
            teardownGroupSession(reason: nil)
        }

        onWillStartLocalPlayback?()
        configureAudioSessionForPlayback()

        groupSession = session
        let msg = GroupSessionMessenger(session: session, deliveryMode: .reliable)
        let jrn = GroupSessionJournal(session: session)
        messenger = msg
        journal = jrn
        loadedJournalAttachmentIDs.removeAll()
        isSharePlayActive = true
        isLocalModeActive = true
        playbackError = nil
        needsSafariRefresh = false
        statusMessage = nil

        player.playbackCoordinator.coordinateWithSession(session)
        onLog?("[SharePlay] Joining session \(session.id.uuidString.prefix(8)) (\(session.activity.title))")

        // Observe participants
        sessionTasks.append(Task { [weak self] in
            for await participants in session.$activeParticipants.values {
                guard let self else { return }
                self.participantCount = participants.count
                self.onLog?("[SharePlay] Active participants: \(participants.count)")
            }
        })

        // Observe session state
        sessionTasks.append(Task { [weak self] in
            for await state in session.$state.values {
                guard let self else { return }
                if case .invalidated(let reason) = state {
                    self.onLog?("[SharePlay] Session invalidated: \(reason)")
                    self.teardownGroupSession(reason: nil)
                    return
                }
            }
        })

        // Observe journal attachments (full compressed CastPayload — works for both initial join & late joiners!)
        sessionTasks.append(Task { [weak self] in
            for await attachments in jrn.attachments {
                guard let self else { return }
                for item in attachments {
                    guard !self.loadedJournalAttachmentIDs.contains(item.id) else { continue }
                    self.loadedJournalAttachmentIDs.insert(item.id)
                    do {
                        let transfer = try await item.load(WatchTogetherPayloadTransfer.self)
                        if transfer.streamId == self.activeStreamId && self.player.currentItem != nil {
                            continue
                        }
                        self.onLog?("[SharePlay] Received stream payload via journal: \(transfer.payload.displayTitle)")
                        self.activeStreamId = transfer.streamId
                        self.activePayload = transfer.payload
                        self.isWaitingForHostStream = false
                        self.playbackError = nil
                        self.needsSafariRefresh = false
                        self.statusMessage = nil
                        self.onRemotePayloadReceived?(transfer.payload, self.isSessionHost)
                        self.loadIntoPlayer(payload: transfer.payload, startTime: 0, autoPlay: true)
                    } catch {
                        self.onLog?("[SharePlay] Failed to decode journal attachment: \(error.localizedDescription)")
                    }
                }
            }
        })

        // Observe control messages (episode switch notifications)
        sessionTasks.append(Task { [weak self] in
            for await (message, _) in msg.messages(of: WatchTogetherControlMessage.self) {
                guard let self else { return }
                switch message {
                case .streamChanged(let streamId, let title):
                    if streamId != self.activeStreamId {
                        self.statusMessage = "Loading \(title)…"
                        self.isWaitingForHostStream = true
                    }
                }
            }
        })

        session.join()

        let activity = session.activity
        if pendingHostStreamId == activity.streamId, let hostPayload = pendingHostPayload {
            isSessionHost = true
            pendingHostStreamId = nil
            pendingHostPayload = nil
            await broadcastPayload(streamId: activity.streamId, payload: hostPayload)
        } else {
            // Joining as a participant: wait for journal payload, or fall back to plain URL if provided
            isSessionHost = false
            isWaitingForHostStream = true
            statusMessage = "Syncing stream with SharePlay…"
            if let fallback = activity.fallbackStreamURL, !fallback.isEmpty {
                let quickPayload = CastPayload(
                    url: fallback,
                    title: activity.title,
                    artworkURL: activity.artworkURL,
                    contentType: nil,
                    referer: activity.refererURL,
                    userAgent: nil,
                    cookies: nil,
                    subtitles: nil,
                    audioTracks: nil,
                    duration: nil,
                    resolution: nil,
                    deviceId: nil,
                    deviceName: nil,
                    inlineManifest: nil,
                    inlineAudioManifest: nil,
                    audioBaseURL: nil,
                    audioPlaylistURL: nil
                )
                activePayload = quickPayload
            }
        }
    }

    private func broadcastPayload(streamId: String, payload: CastPayload) async {
        guard let journal, let messenger else { return }
        do {
            let transfer = WatchTogetherPayloadTransfer(streamId: streamId, payload: payload.strippedForSharePlay())
            _ = try await journal.add(transfer)
            try await messenger.send(WatchTogetherControlMessage.streamChanged(streamId: streamId, title: payload.displayTitle))
            onLog?("[SharePlay] Published payload to GroupSessionJournal (\(payload.displayTitle))")
        } catch {
            onLog?("[SharePlay] Failed publishing payload to journal: \(error.localizedDescription)")
        }
    }

    private func teardownGroupSession(reason: String?) {
        for task in sessionTasks { task.cancel() }
        sessionTasks.removeAll()
        groupSession = nil
        messenger = nil
        journal = nil
        loadedJournalAttachmentIDs.removeAll()
        isSharePlayActive = false
        participantCount = 0
        isWaitingForHostStream = false
        if let reason {
            statusMessage = reason
        }
    }

    // MARK: - AVPlayer & Audio Session

    private func loadIntoPlayer(payload: CastPayload, startTime: Double, autoPlay: Bool) {
        itemCancellables.removeAll()

        guard let local = proxy.localPlaybackURL(for: payload) else {
            playbackError = "Could not start local playback proxy."
            onLog?("[SharePlay] Failed to create local playback URL")
            return
        }

        activeLocalSessionId = local.sessionId
        onLog?("[SharePlay] Loading in AVPlayer: \(local.url.path) (subs=\(payload.subtitles?.count ?? 0))")

        let item = AVPlayerItem(url: local.url)
        item.preferredForwardBufferDuration = 12

        item.publisher(for: \.status)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] status in
                guard let self else { return }
                switch status {
                case .readyToPlay:
                    self.playbackError = nil
                    self.needsSafariRefresh = false
                    self.isWaitingForHostStream = false
                    if self.statusMessage?.contains("Syncing") == true || self.statusMessage?.contains("refreshed") == true {
                        self.statusMessage = nil
                    }
                case .failed:
                    let msg = item.error?.localizedDescription ?? "Stream failed to load"
                    self.onLog?("[SharePlay] AVPlayerItem failed: \(msg)")
                    self.playbackError = msg
                    if let ref = self.activePayload?.referer, !ref.isEmpty {
                        self.needsSafariRefresh = true
                    }
                default:
                    break
                }
            }
            .store(in: &itemCancellables)

        NotificationCenter.default.publisher(for: .AVPlayerItemFailedToPlayToEndTime, object: item)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                guard let self else { return }
                let err = (note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.localizedDescription ?? "Playback interrupted"
                self.onLog?("[SharePlay] Playback error: \(err)")
                self.playbackError = err
                if let ref = self.activePayload?.referer, !ref.isEmpty {
                    self.needsSafariRefresh = true
                }
            }
            .store(in: &itemCancellables)

        player.replaceCurrentItem(with: item)

        // Only seek manually when not joining an already-running SharePlay session as a participant
        if startTime >= 10 && !isSharePlayActive {
            let cm = CMTime(seconds: startTime, preferredTimescale: 600)
            player.seek(to: cm, toleranceBefore: .zero, toleranceAfter: .zero)
        }
        if autoPlay {
            player.play()
        }
    }

    private func configureAudioSessionForPlayback() {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playback, mode: .moviePlayback, options: [])
            try session.setActive(true)
        } catch {
            onLog?("[SharePlay] Audio session config warning: \(error.localizedDescription)")
        }
    }

    private func persistCurrentPlaybackProgress() {
        guard let payload = activePayload else { return }
        let pos = player.currentTime().seconds
        let dur = player.currentItem?.duration.seconds ?? (payload.duration ?? 0)
        if pos.isFinite && pos >= 10 {
            onSaveProgress?(payload, pos, dur.isFinite ? dur : (payload.duration ?? 0))
        }
    }
}
