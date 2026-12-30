import Foundation
import SwiftUI

/// Tracks active media metadata, extrapolates playback time smoothly between CastClient polls,
/// exposes the currently active skippable segment (Opening / Ending / Recap), and manages
/// loop-safe Auto-Skip with a 5-second Undo toast.
@MainActor
final class SkipPlaybackEngine: ObservableObject {
    @Published private(set) var lookupState: SkipLookupState = .idle
    @Published private(set) var resolvedMetadata: ResolvedMediaMetadata?
    @Published private(set) var activeSegment: SkipSegment?
    @Published private(set) var lastAutoSkipUndo: UndoSkipState?
    @Published var preferences: AutoSkipPreferences {
        didSet { persistPreferences() }
    }

    var onSeekRequested: ((Double) -> Void)?
    var onRequestFreshStatus: (() -> Void)?
    var onLog: ((String) -> Void)?

    private let prefsKey = "SafariCast.skipPreferences.v1"
    private var currentStreamKey: String = ""
    private var currentPayload: CastPayload?
    private var lookupTask: Task<Void, Never>?
    private var tickTimer: Timer?
    private var undoDismissTask: Task<Void, Never>?

    private var rawExternalSegments: [SkipSegment] = []
    private var subtitleHeuristics: [SkipSegment] = []
    private var autoSkippedSegmentIds: Set<String> = []
    private var preAnchorRequestedIds: Set<String> = []

    // Playback clock extrapolation (solves Chromecast 3s foreground / 25s background poll latency)
    private var anchorTime: Double = 0
    private var anchorDate: Date = Date()
    private var isPlaying: Bool = false
    private var actualDuration: Double = 0
    private var isAutoSkipAllowedBySession: Bool = true

    init() {
        if let data = UserDefaults.standard.data(forKey: "SafariCast.skipPreferences.v1"),
           let saved = try? JSONDecoder().decode(AutoSkipPreferences.self, from: data) {
            self.preferences = saved
        } else {
            self.preferences = AutoSkipPreferences()
        }
    }

    deinit {
        lookupTask?.cancel()
        undoDismissTask?.cancel()
        tickTimer?.invalidate()
    }

    var segments: [SkipSegment] {
        resolvedMetadata?.segments ?? []
    }

    /// Returns cleaned canonical title if enrichment is enabled and confidence is high.
    func enrichedTitle(fallback: String) -> String {
        guard preferences.enrichTitleAndArtwork,
              let meta = resolvedMetadata,
              meta.matchConfidence >= 0.78,
              !meta.canonicalTitle.isEmpty else {
            return fallback
        }
        if let ep = meta.episodeBadge {
            return "\(meta.canonicalTitle) — \(ep)"
        }
        return meta.canonicalTitle
    }

    /// Returns canonical artwork URL if enrichment is enabled (or if the original payload had no artwork).
    func enrichedArtworkURL(fallback: String?) -> String? {
        guard let meta = resolvedMetadata,
              let art = meta.artworkURL, !art.isEmpty else {
            return fallback
        }
        if fallback == nil || fallback?.isEmpty == true {
            return art
        }
        return preferences.enrichTitleAndArtwork ? art : fallback
    }

    // MARK: - Lifecycle

    func prepareForPayload(_ payload: CastPayload, allowAutoSkipInSession: Bool = true) {
        let key = CastController.progressKey(for: payload)
        isAutoSkipAllowedBySession = allowAutoSkipInSession

        if key == currentStreamKey && currentPayload?.url == payload.url {
            return
        }

        resetSession()
        currentStreamKey = key
        currentPayload = payload
        actualDuration = payload.duration ?? 0

        guard preferences.lookupEnabled else {
            lookupState = .idle
            return
        }

        startLookup(for: payload)
    }

    func resetSession() {
        lookupTask?.cancel()
        lookupTask = nil
        undoDismissTask?.cancel()
        undoDismissTask = nil
        stopTickTimer()
        currentStreamKey = ""
        currentPayload = nil
        lookupState = .idle
        resolvedMetadata = nil
        activeSegment = nil
        lastAutoSkipUndo = nil
        rawExternalSegments = []
        subtitleHeuristics = []
        autoSkippedSegmentIds.removeAll()
        preAnchorRequestedIds.removeAll()
        anchorTime = 0
        actualDuration = 0
        isPlaying = false
    }

    func updatePlayback(currentTime: Double, duration: Double, isPlaying: Bool, allowAutoSkipInSession: Bool? = nil) {
        if let allowAutoSkipInSession {
            self.isAutoSkipAllowedBySession = allowAutoSkipInSession
        }
        let durationChanged = duration > 60 && abs(duration - actualDuration) > 2.0
        if duration > 0 {
            actualDuration = duration
        }
        anchorTime = max(0, currentTime)
        anchorDate = Date()
        self.isPlaying = isPlaying

        if durationChanged {
            recalibrateSegments()
        }

        evaluateAt(time: anchorTime)

        if isPlaying && !segments.isEmpty {
            startTickTimerIfNeeded()
        } else {
            stopTickTimer()
        }
    }

    /// Merges ASS/SSA subtitle OP/ED heuristics detected locally by `LocalMediaProxy`.
    func applySubtitleHeuristics(_ heuristics: [SkipSegment]) {
        guard !heuristics.isEmpty, currentPayload != nil else { return }
        subtitleHeuristics = heuristics
        onLog?("[Skip] Received \(heuristics.count) ASS subtitle heuristic segment(s)")

        if resolvedMetadata != nil {
            recalibrateSegments()
        } else if let payload = currentPayload {
            let hint = MediaTitleParser.parse(payload: payload, actualDuration: actualDuration > 0 ? actualDuration : nil)
            let merged = MetadataLookupService.mergeAndCalibrate(
                segments: rawExternalSegments,
                actualDuration: actualDuration > 0 ? actualDuration : payload.duration,
                subtitleHeuristics: subtitleHeuristics
            )
            guard !merged.isEmpty else { return }
            let meta = ResolvedMediaMetadata(
                canonicalTitle: hint.cleanTitle.isEmpty ? payload.displayTitle : hint.cleanTitle,
                season: hint.season,
                episode: hint.episode,
                year: hint.year,
                mediaKind: hint.mediaKind,
                artworkURL: payload.artworkURL,
                externalIds: hint.externalIds,
                segments: merged,
                matchConfidence: 0.65,
                providerName: "Subtitles"
            )
            resolvedMetadata = meta
            lookupState = .resolved(meta)
            evaluateAt(time: estimatedCurrentTime())
            if isPlaying { startTickTimerIfNeeded() }
        }
    }

    // MARK: - User Actions

    func skipSegment(_ segment: SkipSegment, isAuto: Bool = false) {
        let prevTime = estimatedCurrentTime()
        let target = exactSkipTarget(for: segment)
        autoSkippedSegmentIds.insert(segment.id)
        activeSegment = nil

        onLog?("[Skip] \(isAuto ? "Auto-skipped" : "Skipped") \(segment.kind.displayLabel) (\(SkipSegment.formatTimestamp(segment.startTime)) -> \(SkipSegment.formatTimestamp(target)))")
        onSeekRequested?(target)

        // Update local extrapolated anchor immediately so UI doesn't flicker back
        anchorTime = target
        anchorDate = Date()

        if isAuto {
            showUndoBanner(segment: segment, previousTime: prevTime)
        } else {
            dismissUndoBanner()
        }
    }

    func skipActiveSegment() {
        guard let seg = activeSegment else { return }
        skipSegment(seg, isAuto: false)
    }

    func undoLastAutoSkip() {
        guard let undo = lastAutoSkipUndo else { return }
        dismissUndoBanner()
        // Keep undo.segment.id in autoSkippedSegmentIds so rewinding back doesn't re-trigger auto-skip!
        let target = max(0, undo.previousTime)
        anchorTime = target
        anchorDate = Date()
        onSeekRequested?(target)
        onLog?("[Skip] Undid auto-skip -> returned to \(SkipSegment.formatTimestamp(target))")
    }

    func dismissUndoBanner() {
        undoDismissTask?.cancel()
        undoDismissTask = nil
        lastAutoSkipUndo = nil
    }

    func applyManualMatch(_ candidate: MetadataCandidate, season: Int?, episode: Int?) {
        guard let payload = currentPayload else { return }
        lookupTask?.cancel()
        lookupState = .searching
        let dur = actualDuration > 0 ? actualDuration : payload.duration
        let existingTier0 = rawExternalSegments.filter { $0.source == .embeddedPlayer || $0.source == .webVTTChapters }

        lookupTask = Task { [weak self] in
            let meta = await MetadataLookupService.shared.resolveCandidate(
                candidate,
                season: season,
                episode: episode,
                actualDuration: dur,
                existingSegments: existingTier0
            )
            guard !Task.isCancelled, let self else { return }
            self.rawExternalSegments = meta.segments
            self.resolvedMetadata = meta
            self.autoSkippedSegmentIds.removeAll()
            self.recalibrateSegments()
            self.lookupState = .resolved(self.resolvedMetadata ?? meta)
            self.evaluateAt(time: self.estimatedCurrentTime())
            if self.isPlaying && !self.segments.isEmpty {
                self.startTickTimerIfNeeded()
            }
        }
    }

    func retryLookup() {
        guard let payload = currentPayload, preferences.lookupEnabled else { return }
        startLookup(for: payload)
    }

    // MARK: - Internal Resolution & Clock Tick

    private func startLookup(for payload: CastPayload) {
        lookupTask?.cancel()
        lookupState = .searching
        let dur = actualDuration > 0 ? actualDuration : payload.duration
        let isLAN = LocalMediaProxy.isPrivateLANURL(payload.url) || LocalMediaProxy.isPrivateLANURL(payload.referer)
        let allowExternal = !isLAN || preferences.allowExternalLookupForLAN

        lookupTask = Task { [weak self] in
            let result = await MetadataLookupService.shared.resolve(
                payload: payload,
                actualDuration: dur,
                allowExternalLookup: allowExternal,
                log: { [weak self] msg in
                    Task { @MainActor in self?.onLog?(msg) }
                }
            )
            guard !Task.isCancelled, let self else { return }

            if let meta = result.metadata {
                self.rawExternalSegments = meta.segments
                self.resolvedMetadata = meta
                self.recalibrateSegments()
                if let updated = self.resolvedMetadata {
                    self.lookupState = .resolved(updated)
                }
            } else if !self.subtitleHeuristics.isEmpty {
                self.applySubtitleHeuristics(self.subtitleHeuristics)
            } else {
                self.resolvedMetadata = nil
                self.lookupState = .noMatch(result.hint)
            }

            self.evaluateAt(time: self.estimatedCurrentTime())
            if self.isPlaying && !self.segments.isEmpty {
                self.startTickTimerIfNeeded()
            }
        }
    }

    private func recalibrateSegments() {
        guard var meta = resolvedMetadata else { return }
        let merged = MetadataLookupService.mergeAndCalibrate(
            segments: rawExternalSegments,
            actualDuration: actualDuration > 0 ? actualDuration : currentPayload?.duration,
            subtitleHeuristics: subtitleHeuristics
        )
        meta.segments = merged
        resolvedMetadata = meta
        if case .resolved = lookupState {
            lookupState = .resolved(meta)
        }
    }

    func estimatedCurrentTime() -> Double {
        guard isPlaying else { return anchorTime }
        let elapsed = max(0, Date().timeIntervalSince(anchorDate))
        let est = anchorTime + elapsed
        return actualDuration > 0 ? min(actualDuration, est) : est
    }

    private func exactSkipTarget(for segment: SkipSegment) -> Double {
        if actualDuration > 0 {
            return min(max(0, actualDuration - 0.5), segment.endTime)
        }
        return max(0, segment.endTime)
    }

    private func evaluateAt(time: Double) {
        let currentSegments = segments
        guard !currentSegments.isEmpty else {
            if activeSegment != nil { activeSegment = nil }
            return
        }

        // Request a fresh TV status ~2s before an auto-skippable boundary to confirm TV didn't buffer
        if isPlaying && isAutoSkipAllowedBySession {
            for seg in currentSegments where preferences.shouldAutoSkip(seg) && !autoSkippedSegmentIds.contains(seg.id) {
                let dist = seg.startTime - time
                if dist > 0.5 && dist <= 2.5 && !preAnchorRequestedIds.contains(seg.id) {
                    preAnchorRequestedIds.insert(seg.id)
                    onRequestFreshStatus?()
                }
            }
        }

        let match = currentSegments.first(where: { $0.isActive(at: time) })
        if activeSegment?.id != match?.id {
            withAnimation(.easeInOut(duration: 0.2)) {
                activeSegment = match
            }
        }

        if let match,
           isPlaying,
           isAutoSkipAllowedBySession,
           preferences.shouldAutoSkip(match),
           !autoSkippedSegmentIds.contains(match.id) {
            skipSegment(match, isAuto: true)
        }
    }

    private func startTickTimerIfNeeded() {
        guard tickTimer == nil else { return }
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.evaluateAt(time: self.estimatedCurrentTime())
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        tickTimer = timer
    }

    private func stopTickTimer() {
        tickTimer?.invalidate()
        tickTimer = nil
    }

    private func showUndoBanner(segment: SkipSegment, previousTime: Double) {
        undoDismissTask?.cancel()
        withAnimation(.easeInOut(duration: 0.2)) {
            lastAutoSkipUndo = UndoSkipState(segment: segment, previousTime: previousTime, createdAt: Date())
        }
        undoDismissTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 5_500_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation(.easeInOut(duration: 0.2)) {
                    self?.lastAutoSkipUndo = nil
                }
            }
        }
    }

    private func persistPreferences() {
        if let data = try? JSONEncoder().encode(preferences) {
            UserDefaults.standard.set(data, forKey: prefsKey)
        }
    }
}
