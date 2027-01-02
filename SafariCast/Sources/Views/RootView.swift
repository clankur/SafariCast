import SwiftUI

struct RootView: View {
    @ObservedObject var controller: CastController
    @ObservedObject var discovery: CastDiscovery
    @ObservedObject var sharePlay: SharePlayCoordinator
    @ObservedObject var skipEngine: SkipPlaybackEngine

    @State private var isScrubbing: Bool = false
    @State private var scrubPosition: Double = 0
    @State private var showSubtitleSheet: Bool = false
    @State private var showAudioSheet: Bool = false
    @State private var showQualitySheet: Bool = false
    @State private var showSkipSheet: Bool = false
    @State private var showSetupSheet: Bool = false
    @State private var showSettingsSheet: Bool = false
    @State private var showCastLinkSheet: Bool = false
    @State private var activeConfirmation: PendingCastConfirmation? = nil
    @State private var presentedConfirmationId: UUID? = nil
    @State private var showJumpAlert: Bool = false
    @State private var jumpTimeInput: String = ""
    @State private var doubleTapFeedback: String? = nil
    @State private var isPlayerExpanded: Bool = true
    @State private var isEditingRecents: Bool = false
    @State private var showClearHistoryAlert: Bool = false
    @AppStorage("SafariCast.quickSkipSeconds") private var quickSkipSeconds: Int = 85
    @Environment(\.openURL) private var openURL
    @Environment(\.verticalSizeClass) private var verticalSizeClass

    private var activePayload: CastPayload? {
        sharePlay.isLocalModeActive ? (sharePlay.activePayload ?? controller.currentPayload) : controller.currentPayload
    }

    private var showingStage: Bool {
        activePayload != nil && isPlayerExpanded
    }

    private var hasModalSheetOpen: Bool {
        showCastLinkSheet || showSettingsSheet || showSubtitleSheet || showAudioSheet || showQualitySheet || showSkipSheet || showSetupSheet || sharePlay.shareSheetActivity != nil
    }

    private func presentPendingConfirmationIfReady() {
        guard !hasModalSheetOpen, activeConfirmation == nil,
              let pending = controller.pendingDeviceConfirmation else { return }
        presentedConfirmationId = pending.id
        activeConfirmation = pending
    }

    private func syncPendingConfirmation(_ pending: PendingCastConfirmation?) {
        guard let pending else {
            presentedConfirmationId = nil
            activeConfirmation = nil
            return
        }
        if let current = activeConfirmation, current.id != pending.id {
            activeConfirmation = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                presentPendingConfirmationIfReady()
            }
            return
        }
        if hasModalSheetOpen {
            showCastLinkSheet = false
            showSettingsSheet = false
            showSubtitleSheet = false
            showAudioSheet = false
            showQualitySheet = false
            showSkipSheet = false
            showSetupSheet = false
            sharePlay.shareSheetActivity = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                presentPendingConfirmationIfReady()
            }
        } else {
            presentedConfirmationId = pending.id
            activeConfirmation = pending
        }
    }

    var body: some View {
        let isLandscapeVideo = (verticalSizeClass == .compact && sharePlay.isLocalModeActive && isPlayerExpanded)

        Group {
            if isLandscapeVideo {
                ZStack {
                    Color.black.ignoresSafeArea()
                    EmbeddedAVPlayerView(player: sharePlay.player)
                        .ignoresSafeArea()
                    if sharePlay.isWaitingForHostStream {
                        waitingOverlay
                    }
                    if let activeSeg = skipEngine.activeSegment {
                        VStack {
                            Spacer()
                            HStack {
                                Spacer()
                                floatingSkipPill(for: activeSeg)
                            }
                            .padding(.trailing, 24)
                            .padding(.bottom, 58)
                        }
                    }
                }
                .sheet(item: $sharePlay.shareSheetActivity, onDismiss: presentPendingConfirmationIfReady) { activity in
                    GroupActivitySharingSheet(activity: activity)
                }
            } else {
                NavigationStack {
                VStack(spacing: 0) {
                    // Unified YouTube-style 16:9 top stage when a video is active & expanded
                    if showingStage, let payload = activePayload {
                        unifiedStage(payload)
                            .frame(maxWidth: 780)
                    }

                    List {
                        VStack(alignment: .leading, spacing: 14) {
                            statusAndErrorBanners

                            if showingStage, let payload = activePayload {
                                unifiedMetadataAndControls(payload)
                            } else {
                                if let payload = activePayload {
                                    miniPlayerBanner(payload)
                                }
                                devicePickerCard
                                emptyCastCard
                            }
                        }
                        .frame(maxWidth: 680)
                        .frame(maxWidth: .infinity)
                        .listRowInsets(EdgeInsets(top: 14, leading: 16, bottom: 8, trailing: 16))
                        .listRowSeparator(.hidden)
                        .listRowBackground(Color.clear)

                        if !controller.history.isEmpty {
                            recentHistoryHeader
                                .frame(maxWidth: 680)
                                .frame(maxWidth: .infinity)
                                .listRowInsets(EdgeInsets(top: 8, leading: 20, bottom: 4, trailing: 20))
                                .listRowSeparator(.hidden)
                                .listRowBackground(Color.clear)

                            ForEach(controller.history) { item in
                                recentHistoryRow(item)
                                    .frame(maxWidth: 680)
                                    .frame(maxWidth: .infinity)
                                    .listRowInsets(EdgeInsets(top: 4, leading: 16, bottom: 4, trailing: 16))
                                    .listRowSeparator(.hidden)
                                    .listRowBackground(Color.clear)
                                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                                        Button(role: .destructive) {
                                            withAnimation(.easeInOut(duration: 0.2)) {
                                                controller.removeHistoryItem(item)
                                                if controller.history.isEmpty {
                                                    isEditingRecents = false
                                                }
                                            }
                                        } label: {
                                            Label("Delete", systemImage: "trash")
                                        }
                                    }
                            }
                        }
                    }
                    .listStyle(.plain)
                    .scrollContentBackground(.hidden)
                    .refreshable {
                        controller.refreshDevices()
                    }
                }
                .background(Color(.systemGroupedBackground))
                .navigationTitle("SafariCast")
                .navigationBarTitleDisplayMode(showingStage ? .inline : .large)
                .toolbar {
                    if showingStage {
                        ToolbarItem(placement: .topBarLeading) {
                            Button {
                                if sharePlay.isLocalModeActive && !sharePlay.isSharePlayActive {
                                    sharePlay.exitLocalMode()
                                }
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    isPlayerExpanded = false
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: "chevron.left")
                                        .font(.subheadline.weight(.semibold))
                                    Text("Back")
                                }
                            }
                        }
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            showCastLinkSheet = true
                        } label: {
                            Image(systemName: "plus")
                        }
                        .accessibilityLabel("Cast a Video Link")
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            showSettingsSheet = true
                        } label: {
                            Image(systemName: "gearshape")
                        }
                        .accessibilityLabel("Settings")
                    }
                }
                .sheet(isPresented: $showCastLinkSheet, onDismiss: presentPendingConfirmationIfReady) {
                    CastLinkSheet(controller: controller)
                }
                .sheet(isPresented: $showSettingsSheet, onDismiss: presentPendingConfirmationIfReady) {
                    SettingsSheet(
                        controller: controller,
                        skipEngine: skipEngine,
                        quickSkipSeconds: $quickSkipSeconds,
                        isExtensionEnabled: controller.isExtensionSetupComplete,
                        onOpenSetupGuide: {
                            showSettingsSheet = false
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                                showSetupSheet = true
                            }
                        }
                    )
                }
                .sheet(isPresented: $showSkipSheet, onDismiss: presentPendingConfirmationIfReady) {
                    SkipChaptersSheet(controller: controller, skipEngine: skipEngine)
                }
                .sheet(isPresented: $showSetupSheet, onDismiss: presentPendingConfirmationIfReady) {
                    SafariSetupSheet(
                        isAlreadyEnabled: controller.isExtensionSetupComplete,
                        onMarkComplete: { controller.markExtensionSetupComplete() }
                    )
                }
                .sheet(isPresented: $showSubtitleSheet, onDismiss: presentPendingConfirmationIfReady) {
                    SubtitlePickerSheet(controller: controller)
                }
                .sheet(isPresented: $showAudioSheet, onDismiss: presentPendingConfirmationIfReady) {
                    AudioTrackPickerSheet(controller: controller)
                }
                .sheet(isPresented: $showQualitySheet, onDismiss: presentPendingConfirmationIfReady) {
                    QualityPickerSheet(controller: controller)
                }
                .sheet(item: $sharePlay.shareSheetActivity, onDismiss: presentPendingConfirmationIfReady) { activity in
                    GroupActivitySharingSheet(activity: activity)
                }
                .alert("Jump to Timestamp", isPresented: $showJumpAlert) {
                    TextField("e.g. 12:30 or 1:05:00", text: $jumpTimeInput)
                        .keyboardType(.numbersAndPunctuation)
                    Button("Jump") {
                        if let secs = Self.parseTimestamp(jumpTimeInput) {
                            controller.seek(to: secs)
                        }
                        jumpTimeInput = ""
                    }
                    Button("Cancel", role: .cancel) {
                        jumpTimeInput = ""
                    }
                } message: {
                    Text("Enter MM:SS or HH:MM:SS to jump directly to that time.")
                }
                .alert("Clear All Recent Videos?", isPresented: $showClearHistoryAlert) {
                    Button("Clear All", role: .destructive) {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            controller.clearAllHistory()
                            isEditingRecents = false
                        }
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("This removes all items from your Recent list and their saved resume positions.")
                }
                .onChange(of: controller.currentPayload?.url) { _, newURL in
                    if newURL != nil { isPlayerExpanded = true }
                }
                .onChange(of: sharePlay.isLocalModeActive) { _, active in
                    if active { isPlayerExpanded = true }
                }
                .onChange(of: sharePlay.isSharePlayActive) { _, active in
                    if active { isPlayerExpanded = true }
                }
            }
            }
        }
        .overlay(alignment: .top) {
            if let hud = controller.volumeHUDState, !sharePlay.isLocalModeActive {
                tvVolumeHUD(hud)
                    .padding(.top, 10)
                    .padding(.horizontal, 20)
                    .transition(.move(edge: .top).combined(with: .opacity))
                    .allowsHitTesting(false)
            }
        }
        .animation(.easeOut(duration: 0.18), value: controller.volumeHUDState)
        .onChange(of: discovery.devices) { _, _ in
            controller.autoSelectPreferredDeviceIfNeeded()
        }
        .onChange(of: controller.pendingDeviceConfirmation, initial: true) { _, pending in
            syncPendingConfirmation(pending)
        }
        .sheet(item: $activeConfirmation, onDismiss: {
            let dismissedId = presentedConfirmationId
            presentedConfirmationId = nil
            if let dismissedId, controller.pendingDeviceConfirmation?.id == dismissedId {
                controller.cancelPendingDeviceConfirmation()
            } else if controller.pendingDeviceConfirmation != nil {
                presentPendingConfirmationIfReady()
            }
        }) { pending in
            ConfirmCastDeviceSheet(
                payload: pending.payload,
                controller: controller,
                discovery: discovery
            )
        }
    }

    // MARK: - Unified 16:9 Top Stage (SharePlay AVPlayer OR YouTube-Style Cast Canvas)

    @ViewBuilder
    private func unifiedStage(_ payload: CastPayload) -> some View {
        if sharePlay.isLocalModeActive {
            ZStack {
                Color.black
                EmbeddedAVPlayerView(player: sharePlay.player)
                if sharePlay.isWaitingForHostStream {
                    waitingOverlay
                }
                if let activeSeg = skipEngine.activeSegment {
                    VStack {
                        Spacer()
                        HStack {
                            Spacer()
                            floatingSkipPill(for: activeSeg)
                        }
                        .padding(.trailing, 14)
                        .padding(.bottom, 50)
                    }
                }
            }
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .frame(maxWidth: .infinity)
            .background(Color.black)
        } else {
            castCanvasStage(payload)
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .frame(maxWidth: .infinity)
        }
    }

    /// YouTube-style 16:9 cast canvas: poster backdrop, double-tap left/right ±15s,
    /// tap Play/Pause, stop button, and bottom interactive scrubber.
    private func castCanvasStage(_ payload: CastPayload) -> some View {
        let duration = max(1, controller.mediaStatus.duration > 0 ? controller.mediaStatus.duration : (payload.duration ?? 0))
        let displayTime = isScrubbing ? scrubPosition : controller.mediaStatus.currentTime
        let progress = min(1, max(0, displayTime / duration))

        return ZStack {
            // Double-tap left (-15s) & right (+15s) gesture zones (YouTube-style)
            HStack(spacing: 0) {
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        controller.seekRelative(-15)
                        flashGesture("-15s")
                    }
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture(count: 2) {
                        controller.seekRelative(15)
                        flashGesture("+15s")
                    }
            }

            VStack(spacing: 0) {
                // Top row: Casting status badge + Stop button
                HStack {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(controller.isConnected ? Color.green : Color.orange)
                            .frame(width: 7, height: 7)
                        Text(controller.selectedDevice.map { "Casting • \($0.name)" } ?? "Select Output Below")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(Color.black.opacity(0.55), in: Capsule())

                    Spacer()

                    Button {
                        controller.stopCasting()
                        withAnimation(.easeInOut(duration: 0.2)) {
                            isPlayerExpanded = false
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "stop.fill")
                                .font(.caption2.weight(.bold))
                            Text("Stop")
                                .font(.caption.weight(.bold))
                        }
                        .foregroundStyle(.red)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(Color.black.opacity(0.62), in: Capsule())
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Stop Casting")
                }
                .padding(.horizontal, 12)
                .padding(.top, 12)

                Spacer()

                // Center transport controls (tap buttons OR double-tap sides)
                HStack(spacing: 34) {
                    Button {
                        controller.seekRelative(-15)
                        flashGesture("-15s")
                    } label: {
                        Image(systemName: "gobackward.15")
                            .font(.title2.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .background(Color.black.opacity(0.38), in: Circle())
                    }

                    Button {
                        controller.togglePlayPause()
                    } label: {
                        Image(systemName: controller.mediaStatus.playerState == .playing ? "pause.fill" : "play.fill")
                            .font(.title2.weight(.bold))
                            .foregroundStyle(.white)
                            .frame(width: 58, height: 58)
                            .background(Color.accentColor.opacity(0.95), in: Circle())
                            .shadow(color: .black.opacity(0.35), radius: 8, y: 2)
                    }

                    Button {
                        controller.seekRelative(15)
                        flashGesture("+15s")
                    } label: {
                        Image(systemName: "goforward.15")
                            .font(.title2.weight(.semibold))
                            .foregroundStyle(.white)
                            .frame(width: 44, height: 44)
                            .background(Color.black.opacity(0.38), in: Circle())
                    }
                }
                .buttonStyle(.plain)

                Spacer()

                if let activeSeg = skipEngine.activeSegment {
                    HStack {
                        Spacer()
                        floatingSkipPill(for: activeSeg)
                    }
                    .padding(.horizontal, 14)
                    .padding(.bottom, 6)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                }

                // Bottom interactive scrubber + timestamps
                VStack(spacing: 4) {
                    GeometryReader { geo in
                        let width = max(1, geo.size.width)
                        let thumbX = width * progress
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(Color.white.opacity(0.28))
                                .frame(height: 4)
                            if duration > 1 {
                                ForEach(skipEngine.segments) { seg in
                                    let startFrac = min(1, max(0, seg.startTime / duration))
                                    let endFrac = min(1, max(startFrac, seg.endTime / duration))
                                    let segW = max(3, (endFrac - startFrac) * width)
                                    Capsule()
                                        .fill(seg.kind.markerColor.opacity(0.88))
                                        .frame(width: segW, height: 5)
                                        .offset(x: startFrac * width)
                                }
                            }
                            Capsule()
                                .fill(Color.accentColor)
                                .frame(width: thumbX, height: 4)
                            Circle()
                                .fill(Color.white)
                                .shadow(color: .black.opacity(0.35), radius: 3, y: 1)
                                .frame(width: isScrubbing ? 20 : 14, height: isScrubbing ? 20 : 14)
                                .offset(x: min(max(0, thumbX - (isScrubbing ? 10 : 7)), width - (isScrubbing ? 20 : 14)))
                        }
                        .frame(height: 24)
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { value in
                                    let frac = min(1, max(0, value.location.x / width))
                                    scrubPosition = frac * duration
                                    if !isScrubbing { isScrubbing = true }
                                }
                                .onEnded { value in
                                    let frac = min(1, max(0, value.location.x / width))
                                    let target = frac * duration
                                    scrubPosition = target
                                    isScrubbing = false
                                    controller.seek(to: target)
                                }
                        )
                    }
                    .frame(height: 24)

                    HStack {
                        Button {
                            jumpTimeInput = Self.formatTime(displayTime)
                            showJumpAlert = true
                        } label: {
                            Text(Self.formatTime(displayTime))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Elapsed time \(Self.formatTime(displayTime)). Tap to jump.")

                        Spacer()

                        Text(duration > 1 ? Self.formatTime(duration) : "--:--")
                    }
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.white.opacity(0.85))
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
            }

            if let feedback = doubleTapFeedback {
                Text(feedback)
                    .font(.headline.monospacedDigit().weight(.bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(Color.black.opacity(0.72), in: Capsule())
                    .transition(.opacity)
            }
        }
        .background {
            // Keep scaledToFill artwork strictly inside `.background` so it never expands parent layout width!
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.08, green: 0.14, blue: 0.28), Color.black],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                if let artStr = skipEngine.enrichedArtworkURL(fallback: payload.artworkURL), let artURL = URL(string: artStr) {
                    AsyncImage(url: artURL) { phase in
                        if case .success(let img) = phase {
                            img
                                .resizable()
                                .scaledToFill()
                                .blur(radius: 14)
                                .overlay(Color.black.opacity(0.55))
                        }
                    }
                }
            }
        }
        .clipped()
    }

    private func floatingSkipPill(for segment: SkipSegment) -> some View {
        Button {
            skipEngine.skipActiveSegment()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "forward.end.fill")
                    .font(.caption.weight(.bold))
                Text(segment.kind.skipActionLabel)
                    .font(.caption.weight(.bold))
                Text("→ \(SkipSegment.formatTimestamp(segment.endTime))")
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.white.opacity(0.82))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color.black.opacity(0.78), in: Capsule())
            .overlay(
                Capsule()
                    .stroke(segment.kind.markerColor.opacity(0.85), lineWidth: 1.2)
            )
            .shadow(color: .black.opacity(0.45), radius: 8, y: 2)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(segment.kind.skipActionLabel) to \(SkipSegment.formatTimestamp(segment.endTime))")
    }

    private func tvVolumeHUD(_ hud: TVVolumeHUDState) -> some View {
        let iconName: String = {
            if hud.isMuted || hud.level <= 0.005 { return "speaker.slash.fill" }
            if hud.level < 0.34 { return "speaker.wave.1.fill" }
            if hud.level < 0.67 { return "speaker.wave.2.fill" }
            return "speaker.wave.3.fill"
        }()

        return HStack(spacing: 10) {
            Image(systemName: iconName)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(hud.isMuted ? .orange : Color.accentColor)
                .frame(width: 20)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(hud.deviceName)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Text(hud.isMuted ? "Muted" : "\(Int((hud.level * 100).rounded()))%")
                        .font(.caption.monospacedDigit().weight(.bold))
                        .foregroundStyle(hud.isMuted ? .orange : .primary)
                }

                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.secondary.opacity(0.25))
                        Capsule()
                            .fill(hud.isMuted ? Color.orange.opacity(0.55) : Color.accentColor)
                            .frame(width: geo.size.width * min(1, max(0, hud.level)))
                    }
                }
                .frame(height: 4)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: 280)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().stroke(Color.primary.opacity(0.12), lineWidth: 0.75))
        .shadow(color: .black.opacity(0.18), radius: 10, y: 4)
    }

    private func flashGesture(_ label: String) {
        withAnimation(.easeOut(duration: 0.12)) {
            doubleTapFeedback = label
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.65) {
            withAnimation(.easeIn(duration: 0.2)) {
                if doubleTapFeedback == label {
                    doubleTapFeedback = nil
                }
            }
        }
    }

    // MARK: - Unified Metadata, Action Pills & TV Volume Strip

    private func unifiedMetadataAndControls(_ payload: CastPayload) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            // Title + clean metadata line
            VStack(alignment: .leading, spacing: 4) {
                Text(skipEngine.enrichedTitle(fallback: payload.displayTitle))
                    .font(.title3.weight(.bold))
                    .lineLimit(2)

                HStack(spacing: 6) {
                    if sharePlay.isSharePlayActive {
                        HStack(spacing: 4) {
                            Circle()
                                .fill(Color.green)
                                .frame(width: 6, height: 6)
                            Text("SharePlay • \(max(1, sharePlay.participantCount)) watching")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.green)
                        }
                        Text("•").font(.caption).foregroundStyle(.secondary)
                    }
                    if let res = payload.resolution, !res.isEmpty {
                        Text(res)
                            .font(.caption.monospaced().weight(.semibold))
                            .foregroundStyle(.secondary)
                        Text("•").font(.caption).foregroundStyle(.secondary)
                    }
                    Text(payload.isHLS ? "HLS" : "MP4")
                        .font(.caption.monospaced().weight(.semibold))
                        .foregroundStyle(.secondary)
                    if !payload.hostDomain.isEmpty {
                        Text("•").font(.caption).foregroundStyle(.secondary)
                        Text(payload.hostDomain)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }

            // Wrapping control pill bar: stays single-row on iPad and wraps cleanly on iPhone so CC & Audio never hide off-screen!
            PillFlowLayout(horizontalSpacing: 8, verticalSpacing: 8) {
                outputDestinationMenu(for: payload)
                    .fixedSize()

                if !sharePlay.isLocalModeActive {
                    let qualityTracks = payload.qualityTracks ?? []
                    if qualityTracks.count > 1 {
                        Button {
                            showQualitySheet = true
                        } label: {
                            let curBase = payload.url.components(separatedBy: "#").first ?? payload.url
                            let activeLabel = qualityTracks.first(where: { ($0.url.components(separatedBy: "#").first ?? $0.url) == curBase })?.label
                                ?? payload.resolution
                                ?? "Quality"
                            HStack(spacing: 6) {
                                Image(systemName: "slider.horizontal.3")
                                Text(activeLabel)
                                    .lineLimit(1)
                            }
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 13)
                            .padding(.vertical, 8)
                            .background(Color(.secondarySystemGroupedBackground), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .fixedSize()
                    }

                    let audioTracks = controller.mediaStatus.audioTracks
                    if audioTracks.count > 1 {
                        Button {
                            showAudioSheet = true
                        } label: {
                            let activeName = audioTracks.first(where: { $0.id == controller.activeAudioTrackId })?.displayLabel
                            HStack(spacing: 6) {
                                Image(systemName: "waveform")
                                Text(activeName ?? "Audio")
                                    .lineLimit(1)
                            }
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 13)
                            .padding(.vertical, 8)
                            .background(Color(.secondarySystemGroupedBackground), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .fixedSize()
                    }

                    let subCount = payload.subtitles?.count ?? 0
                    if subCount > 0 {
                        Button {
                            showSubtitleSheet = true
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: controller.activeSubtitleTrackId == nil ? "captions.bubble" : "captions.bubble.fill")
                                Text(controller.activeSubtitleTrackId == nil ? "CC (\(subCount))" : "CC On")
                                    .lineLimit(1)
                            }
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(controller.activeSubtitleTrackId == nil ? Color.primary : Color.accentColor)
                            .padding(.horizontal, 13)
                            .padding(.vertical, 8)
                            .background(Color(.secondarySystemGroupedBackground), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .fixedSize()
                    }
                }

                if skipEngine.preferences.lookupEnabled {
                    skipMetadataPill
                        .fixedSize()
                }

                if quickSkipSeconds > 0 {
                    Button {
                        if sharePlay.isLocalModeActive {
                            sharePlay.seekRelative(Double(quickSkipSeconds))
                        } else {
                            controller.seekRelative(Double(quickSkipSeconds))
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "goforward")
                            Text("+\(quickSkipSeconds)s")
                                .lineLimit(1)
                        }
                        .font(.subheadline.monospacedDigit().weight(.semibold))
                        .padding(.horizontal, 13)
                        .padding(.vertical, 8)
                        .background(Color(.secondarySystemGroupedBackground), in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                }
            }

            // Safe stepped TV Volume strip (shown only when casting to a TV)
            if !sharePlay.isLocalModeActive {
                let isFixedVolume = controller.mediaStatus.volumeControlType == .fixed
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Text("Volume")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            if isFixedVolume {
                                Text("Fixed • Use TV Remote")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                            } else if !controller.mediaStatus.hasReceivedVolume {
                                Text("--%")
                                    .font(.caption.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(.secondary)
                            } else {
                                Text(controller.mediaStatus.isMuted ? "Muted" : "\(Int((controller.mediaStatus.volumeLevel * 100).rounded()))%")
                                    .font(.caption.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(controller.mediaStatus.isMuted ? .orange : .primary)
                            }
                        }
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule()
                                    .fill(Color.secondary.opacity(0.22))
                                Capsule()
                                    .fill(isFixedVolume ? Color.secondary.opacity(0.45) : (controller.mediaStatus.isMuted ? Color.orange.opacity(0.45) : Color.accentColor))
                                    .frame(width: geo.size.width * min(1, max(0, controller.mediaStatus.volumeLevel)))
                            }
                        }
                        .frame(height: 5)
                    }
                    .allowsHitTesting(false)

                    if !isFixedVolume {
                        let controlsReady = controller.isConnected && controller.mediaStatus.hasReceivedVolume
                        HStack(spacing: 8) {
                            Button { controller.toggleMute() } label: {
                                Image(systemName: controller.mediaStatus.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(controller.mediaStatus.isMuted ? .orange : .primary)
                                    .frame(width: 40, height: 36)
                                    .background(
                                        (controller.mediaStatus.isMuted ? Color.orange.opacity(0.18) : Color(.tertiarySystemGroupedBackground)),
                                        in: RoundedRectangle(cornerRadius: 10)
                                    )
                            }
                            .accessibilityLabel(controller.mediaStatus.isMuted ? "Unmute" : "Mute")

                            Button { controller.stepVolumeDown() } label: {
                                Image(systemName: "minus")
                                    .font(.subheadline.weight(.bold))
                                    .frame(width: 40, height: 36)
                                    .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
                            }
                            .accessibilityLabel("Volume Down")

                            Button { controller.stepVolumeUp() } label: {
                                Image(systemName: "plus")
                                    .font(.subheadline.weight(.bold))
                                    .frame(width: 40, height: 36)
                                    .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
                            }
                            .accessibilityLabel("Volume Up")
                        }
                        .buttonStyle(.plain)
                        .disabled(!controlsReady)
                        .opacity(controlsReady ? 1.0 : 0.45)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
            }
        }
    }

    @ViewBuilder
    private var skipMetadataPill: some View {
        let count = skipEngine.segments.count
        Button {
            showSkipSheet = true
        } label: {
            HStack(spacing: 6) {
                if case .searching = skipEngine.lookupState {
                    ProgressView()
                        .controlSize(.mini)
                    Text("Matching…")
                } else if count > 0 {
                    Image(systemName: "forward.end.fill")
                    Text(skipSummaryPillLabel)
                } else {
                    Image(systemName: "sparkle.magnifyingglass")
                    Text("Skip Lookup")
                }
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(count > 0 ? Color.accentColor : Color.primary)
            .padding(.horizontal, 13)
            .padding(.vertical, 8)
            .background(
                count > 0 ? Color.accentColor.opacity(0.14) : Color(.secondarySystemGroupedBackground),
                in: Capsule()
            )
        }
        .buttonStyle(.plain)
    }

    private var skipSummaryPillLabel: String {
        let kinds = skipEngine.segments.map(\.kind)
        var tags: [String] = []
        if kinds.contains(.recap) { tags.append("Recap") }
        if kinds.contains(.opening) { tags.append("OP") }
        if kinds.contains(.ending) { tags.append("ED") }
        if tags.isEmpty {
            return "Skips (\(skipEngine.segments.count))"
        }
        return tags.joined(separator: " · ")
    }

    /// Single unified destination pill: switch seamlessly between Chromecast TVs and SharePlay / This Device!
    private func outputDestinationMenu(for payload: CastPayload) -> some View {
        let isLocal = sharePlay.isLocalModeActive
        let isSP = sharePlay.isSharePlayActive
        let labelText: String = {
            if isSP { return "SharePlay (\(max(1, sharePlay.participantCount)))" }
            if isLocal { return "This Device" }
            return controller.selectedDevice?.name ?? "Select Output"
        }()
        let iconName: String = {
            if isSP { return "shareplay" }
            if isLocal { return "iphone" }
            return (controller.selectedDevice?.supportsVideo == false) ? "hifispeaker.fill" : "tv.and.mediabox"
        }()
        let tint: Color = isSP ? .green : .accentColor

        return Menu {
            Section("Watch on This Device") {
                Button {
                    let cur = isLocal ? sharePlay.player.currentTime().seconds : controller.mediaStatus.currentTime
                    let start = cur.isFinite && cur >= 10 ? cur : nil
                    controller.startSharePlay(payload: payload, startTime: start)
                } label: {
                    Label(isSP ? "Invite / SharePlay Active" : "Watch with SharePlay", systemImage: "shareplay")
                }

                if isSP {
                    Button {
                        sharePlay.leaveSharePlay()
                    } label: {
                        Label("Leave SharePlay", systemImage: "rectangle.portrait.and.arrow.right")
                    }
                    Button(role: .destructive) {
                        sharePlay.endSharePlay()
                    } label: {
                        Label("End SharePlay for Everyone", systemImage: "xmark.circle")
                    }
                }
            }

            Section("Cast to TV") {
                if discovery.videoDevices.isEmpty {
                    Text("No Chromecasts found on Wi-Fi")
                } else {
                    ForEach(discovery.videoDevices) { device in
                        Button {
                            let cur = isLocal ? sharePlay.player.currentTime().seconds : controller.mediaStatus.currentTime
                            let start = cur.isFinite && cur >= 5 ? cur : nil
                            controller.switchToDevice(device, payload: payload, startTime: start)
                        } label: {
                            HStack {
                                Text("\(device.name) (\(device.model))")
                                if !isLocal && controller.selectedDevice?.id == device.id {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
                Button {
                    controller.refreshDevices()
                } label: {
                    Label("Rescan Wi-Fi", systemImage: "arrow.clockwise")
                }
            }
        } label: {
            HStack(spacing: 6) {
                Image(systemName: iconName)
                Text(labelText)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.caption2.weight(.bold))
            }
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 13)
            .padding(.vertical, 8)
            .background(tint.opacity(0.16), in: Capsule())
            .overlay(Capsule().stroke(tint.opacity(0.4), lineWidth: 1))
        }
    }

    // MARK: - Banners & Empty State

    @ViewBuilder
    private var statusAndErrorBanners: some View {
        if let undo = skipEngine.lastAutoSkipUndo {
            bannerView(
                text: "Skipped \(undo.segment.kind.displayLabel) → \(SkipSegment.formatTimestamp(undo.segment.endTime))",
                tint: undo.segment.kind.markerColor,
                icon: "forward.end.fill",
                actionTitle: "Undo",
                onAction: { skipEngine.undoLastAutoSkip() },
                onDismiss: { skipEngine.dismissUndoBanner() }
            )
        }

        if let blockedHost = controller.blockedLocalNetworkHost {
            HStack(spacing: 10) {
                Image(systemName: "network.badge.shield.half.filled")
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Home network streams are off")
                        .font(.caption.weight(.bold))
                    Text("Allow casting from \(blockedHost) and other local servers?")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Enable") {
                    controller.enableLocalNetworkAndRetry()
                }
                .font(.caption.weight(.bold))
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .controlSize(.small)
                Button {
                    controller.dismissLocalNetworkPrompt()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.secondary)
                        .padding(4)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss")
            }
            .padding(12)
            .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 12))
        } else if sharePlay.isLocalModeActive && sharePlay.needsSafariRefresh,
           let refStr = activePayload?.referer,
           let refURL = URL(string: refStr) {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Stream expired or IP-locked")
                        .font(.caption.weight(.bold))
                    Text("Open in Safari to grab your own token while staying synced.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Refresh") {
                    openURL(refURL)
                }
                .font(.caption.weight(.bold))
                .buttonStyle(.borderedProminent)
                .tint(.orange)
                .controlSize(.small)
            }
            .padding(12)
            .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 12))
        } else if sharePlay.isLocalModeActive, let spErr = sharePlay.playbackError {
            bannerView(text: spErr, tint: .red, icon: "exclamationmark.triangle.fill")
        } else if sharePlay.isLocalModeActive, let spStatus = sharePlay.statusMessage, !sharePlay.isWaitingForHostStream {
            bannerView(text: spStatus, tint: .blue, icon: "info.circle.fill", onDismiss: { sharePlay.statusMessage = nil })
        } else if !sharePlay.isLocalModeActive, let error = controller.errorMessage {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.red)
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.primary)
                Spacer()
                if controller.currentPayload != nil {
                    Button("Retry") {
                        controller.retryCurrentCast()
                    }
                    .font(.caption.weight(.bold))
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
            }
            .padding(12)
            .background(Color.red.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
        } else if !sharePlay.isLocalModeActive, let info = controller.statusBanner {
            bannerView(
                text: info,
                tint: controller.statusBannerIsSuccess ? .green : .blue,
                icon: controller.statusBannerIsSuccess ? "checkmark.circle.fill" : "info.circle.fill",
                actionTitle: controller.showRestartInBanner ? "Restart" : nil,
                onAction: controller.showRestartInBanner ? { controller.restartFromBeginning() } : nil,
                onDismiss: { controller.dismissStatusBanner() }
            )
        }
    }

    private func miniPlayerBanner(_ payload: CastPayload) -> some View {
        let isSP = sharePlay.isSharePlayActive
        let isPlayingTV = !sharePlay.isLocalModeActive && (controller.mediaStatus.playerState == .playing || controller.mediaStatus.playerState == .buffering)
        let tint: Color = isSP ? .green : .accentColor
        let subtitle: String = {
            if isSP { return "SharePlay • \(max(1, sharePlay.participantCount)) watching" }
            if let dev = controller.selectedDevice {
                return "\(isPlayingTV ? "Casting" : "Last Cast") • \(dev.name)"
            }
            return "Tap to open player"
        }()

        return HStack(spacing: 12) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    isPlayerExpanded = true
                }
            } label: {
                HStack(spacing: 10) {
                    Circle()
                        .fill(isSP || isPlayingTV ? Color.green : Color.accentColor)
                        .frame(width: 8, height: 8)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(payload.displayTitle)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(subtitle)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(tint)
                }
            }
            .buttonStyle(.plain)

            if !isSP {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        controller.currentPayload = nil
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.secondary)
                        .padding(6)
                        .background(Color(.tertiarySystemGroupedBackground), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss")
            }
        }
        .padding(12)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .stroke(tint.opacity(0.32), lineWidth: 1)
        )
    }

    private var waitingOverlay: some View {
        VStack(spacing: 10) {
            ProgressView()
                .tint(.white)
            Text(sharePlay.statusMessage ?? "Syncing stream with SharePlay…")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
        }
        .padding(16)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
    }

    private var devicePickerCard: some View {
        let tvs = discovery.videoDevices
        return HStack(spacing: 12) {
            Circle()
                .fill(controller.isConnected ? Color.green : (tvs.isEmpty ? Color.orange : Color.blue))
                .frame(width: 10, height: 10)

            VStack(alignment: .leading, spacing: 2) {
                Text(controller.selectedDevice?.name ?? (tvs.isEmpty ? "Searching for TVs…" : "Select a TV"))
                    .font(.headline)
                Text(controller.selectedDevice?.model ?? (discovery.statusMessage ?? "\(tvs.count) Cast TV(s) on Wi-Fi"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Menu {
                if tvs.isEmpty {
                    Text("No Cast TVs found yet")
                } else {
                    ForEach(tvs) { device in
                        Button {
                            controller.selectDevice(device, stopPreviousApp: true)
                        } label: {
                            HStack {
                                Text("\(device.name) (\(device.model))")
                                if controller.selectedDevice?.id == device.id {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
                Divider()
                Button {
                    controller.refreshDevices()
                } label: {
                    Label("Rescan Wi-Fi", systemImage: "arrow.clockwise")
                }
            } label: {
                Label("Switch TV", systemImage: "tv.and.mediabox")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Color.accentColor.opacity(0.14), in: Capsule())
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
    }

    private var emptyCastCard: some View {
        VStack(spacing: 10) {
            Image(systemName: "play.tv.fill")
                .font(.system(size: 38))
                .foregroundStyle(Color.accentColor)
            Text("Ready to Cast or SharePlay")
                .font(.headline)
            Text("Play any video in Safari, tap the floating Cast button or SafariCast extension, and pick a TV or SharePlay.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            if !controller.isExtensionSetupComplete {
                Button("How to Enable Safari Extension") {
                    showSetupSheet = true
                }
                .buttonStyle(.borderedProminent)
                .padding(.top, 4)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
    }

    // MARK: - Recent Videos Queue

    private var recentHistoryHeader: some View {
        HStack {
            Text("Recent")
                .font(.subheadline.weight(.semibold))
            Spacer()
            if isEditingRecents {
                Button("Clear All", role: .destructive) {
                    showClearHistoryAlert = true
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.red)
                .buttonStyle(.plain)

                Button("Done") {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        isEditingRecents = false
                    }
                }
                .font(.caption.weight(.bold))
                .buttonStyle(.plain)
                .padding(.leading, 10)
            } else {
                Button("Edit") {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        isEditingRecents = true
                    }
                }
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
                .buttonStyle(.plain)
            }
        }
    }

    private func recentHistoryRow(_ item: CastHistoryItem) -> some View {
        let saved = controller.savedProgress(for: item.payload)
        return HStack(spacing: 10) {
            if isEditingRecents {
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        controller.removeHistoryItem(item)
                        if controller.history.isEmpty {
                            isEditingRecents = false
                        }
                    }
                } label: {
                    Image(systemName: "minus.circle.fill")
                        .font(.title3)
                        .foregroundStyle(.red)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Remove \(item.payload.displayTitle)")
                .transition(.move(edge: .leading).combined(with: .opacity))
            }

            Button {
                guard !isEditingRecents else { return }
                withAnimation(.easeInOut(duration: 0.2)) {
                    isPlayerExpanded = true
                }
                if sharePlay.isSharePlayActive {
                    controller.startSharePlay(payload: item.payload)
                } else if sharePlay.isLocalModeActive {
                    controller.watchLocally(payload: item.payload)
                } else {
                    controller.startCasting(payload: item.payload)
                }
            } label: {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 12) {
                        if let artStr = item.payload.artworkURL, let artURL = URL(string: artStr) {
                            AsyncImage(url: artURL) { phase in
                                switch phase {
                                case .success(let img):
                                    img
                                        .resizable()
                                        .aspectRatio(contentMode: .fill)
                                default:
                                    ZStack {
                                        Color(.tertiarySystemGroupedBackground)
                                        Image(systemName: "film")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                            .frame(width: 56, height: 36)
                            .clipShape(RoundedRectangle(cornerRadius: 7))
                        }

                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.payload.displayTitle)
                                .font(.subheadline.weight(.medium))
                                .lineLimit(1)
                            HStack(spacing: 6) {
                                Text("\(item.payload.isHLS ? "HLS" : "MP4") • \(item.payload.hostDomain)")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                if let saved {
                                    Text("• Resume \(Self.formatTime(saved.position))")
                                        .font(.caption.monospacedDigit().weight(.semibold))
                                        .foregroundStyle(Color.accentColor)
                                        .lineLimit(1)
                                }
                            }
                        }
                        Spacer()
                        if !isEditingRecents {
                            Image(systemName: "play.circle.fill")
                                .foregroundStyle(sharePlay.isSharePlayActive ? Color.green : Color.accentColor)
                        }
                    }
                    if let saved, saved.duration > 0 {
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule()
                                    .fill(Color.secondary.opacity(0.2))
                                Capsule()
                                    .fill(Color.accentColor)
                                    .frame(width: geo.size.width * min(1, max(0, saved.position / saved.duration)))
                            }
                        }
                        .frame(height: 3)
                    }
                }
                .padding(12)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
            }
            .buttonStyle(.plain)
            .contextMenu {
                if let saved {
                    Button {
                        controller.startCasting(payload: item.payload, startTime: saved.position)
                    } label: {
                        Label("Resume on TV from \(Self.formatTime(saved.position))", systemImage: "tv")
                    }
                }
                Button {
                    controller.startCasting(payload: item.payload, startTime: 0)
                } label: {
                    Label("Cast from Beginning", systemImage: "backward.end.fill")
                }
                Divider()
                Button {
                    controller.startSharePlay(payload: item.payload)
                } label: {
                    Label("Watch with SharePlay", systemImage: "shareplay")
                }
                Divider()
                Button(role: .destructive) {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        controller.removeHistoryItem(item)
                    }
                } label: {
                    Label("Remove from Recent", systemImage: "trash")
                }
            }
        }
    }

    private func bannerView(
        text: String,
        tint: Color,
        icon: String,
        actionTitle: String? = nil,
        onAction: (() -> Void)? = nil,
        onDismiss: (() -> Void)? = nil
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .foregroundStyle(tint)
            Text(text)
                .font(.caption)
                .foregroundStyle(.primary)
            Spacer()
            if let actionTitle, let onAction {
                Button(actionTitle, action: onAction)
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
            }
            if let onDismiss {
                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.secondary)
                        .padding(4)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss")
            }
        }
        .padding(12)
        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
    }

    private static func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0:00" }
        let total = Int(seconds)
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        if h > 0 {
            return String(format: "%d:%02d:%02d", h, m, s)
        }
        return String(format: "%d:%02d", m, s)
    }

    private static func parseTimestamp(_ raw: String) -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let parts = trimmed.split(separator: ":").compactMap { Double($0.trimmingCharacters(in: .whitespaces)) }
        guard !parts.isEmpty else { return nil }
        switch parts.count {
        case 1: return max(0, parts[0])
        case 2: return max(0, parts[0] * 60 + parts[1])
        case 3: return max(0, parts[0] * 3600 + parts[1] * 60 + parts[2])
        default: return nil
        }
    }
}

struct PillFlowLayout: Layout {
    var horizontalSpacing: CGFloat = 8
    var verticalSpacing: CGFloat = 8

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > 0 && x + size.width > maxWidth {
                x = 0
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            usedWidth = max(usedWidth, x + size.width)
            rowHeight = max(rowHeight, size.height)
            x += size.width + horizontalSpacing
        }
        return CGSize(width: proposal.width ?? usedWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if x > bounds.minX && x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            rowHeight = max(rowHeight, size.height)
            x += size.width + horizontalSpacing
        }
    }
}

struct SubtitlePickerSheet: View {
    @ObservedObject var controller: CastController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Button {
                    controller.selectSubtitle(trackId: nil)
                    dismiss()
                } label: {
                    HStack {
                        Text("Off")
                        Spacer()
                        if controller.activeSubtitleTrackId == nil {
                            Image(systemName: "checkmark")
                        }
                    }
                }

                if let subs = controller.currentPayload?.subtitles {
                    ForEach(Array(subs.enumerated()), id: \.offset) { idx, sub in
                        let tid = CastController.subtitleTrackIdBase + idx
                        Button {
                            controller.selectSubtitle(trackId: tid)
                            dismiss()
                        } label: {
                            HStack {
                                VStack(alignment: .leading) {
                                    Text(sub.label)
                                    if let lang = sub.language {
                                        Text(lang).font(.caption).foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                if controller.activeSubtitleTrackId == tid {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Subtitles")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

struct QualityPickerSheet: View {
    @ObservedObject var controller: CastController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                let tracks = controller.currentPayload?.qualityTracks ?? []
                let activeBase = (controller.currentPayload?.url ?? "").components(separatedBy: "#").first ?? ""
                if tracks.isEmpty {
                    Text("This stream exposes a single quality.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(tracks.enumerated()), id: \.element.id) { idx, track in
                        let trackBase = track.url.components(separatedBy: "#").first ?? track.url
                        let isActive = trackBase == activeBase
                        Button {
                            controller.selectQualityTrack(track)
                            dismiss()
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(track.label)
                                            .fontWeight(isActive ? .semibold : .regular)
                                        if idx == 0 {
                                            Text("Highest")
                                                .font(.caption2.weight(.semibold))
                                                .foregroundStyle(.secondary)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(Color.secondary.opacity(0.16), in: Capsule())
                                        }
                                    }
                                    if let detail = track.detailText {
                                        Text(detail)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                if isActive {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Video Quality")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

struct AudioTrackPickerSheet: View {
    @ObservedObject var controller: CastController
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                let tracks = controller.mediaStatus.audioTracks
                if tracks.isEmpty {
                    Text("This stream exposes a single default audio track.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(tracks) { track in
                        Button {
                            controller.selectAudioTrack(trackId: track.id)
                            dismiss()
                        } label: {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(track.displayLabel)
                                    if let lang = track.language, !lang.isEmpty {
                                        Text(lang.uppercased())
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                                if controller.activeAudioTrackId == track.id {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Audio Tracks")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

struct CastLinkSheet: View {
    @ObservedObject var controller: CastController
    @Environment(\.dismiss) private var dismiss
    @State private var urlText: String = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://.../playlist.m3u8 or safaricast://...", text: $urlText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .accessibilityIdentifier("castLink.urlField")
                } header: {
                    Text("Video or SafariCast Link")
                } footer: {
                    Text("Paste a direct .m3u8 / .mp4 stream URL or a link copied from the SafariCast extension.")
                }

                Section {
                    Button {
                        castLink(urlText)
                    } label: {
                        Text("Open in SafariCast")
                            .font(.headline)
                            .frame(maxWidth: .infinity, alignment: .center)
                    }
                    .disabled(urlText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("castLink.openButton")
                }
            }
            .navigationTitle("Open a Link")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Paste") {
                        if let clip = UIPasteboard.general.string {
                            urlText = clip.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    }
                }
            }
        }
    }

    private func castLink(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        if trimmed.lowercased().hasPrefix("safaricast://"), let deep = URL(string: trimmed) {
            controller.handleIncomingURL(deep)
            dismiss()
            return
        }
        let payload = CastPayload(
            url: trimmed,
            title: URL(string: trimmed)?.lastPathComponent,
            artworkURL: nil,
            contentType: nil,
            referer: nil,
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
        controller.requestDeviceConfirmation(for: payload)
        dismiss()
    }
}

struct SettingsSheet: View {
    @ObservedObject var controller: CastController
    @ObservedObject var skipEngine: SkipPlaybackEngine
    @Binding var quickSkipSeconds: Int
    var isExtensionEnabled: Bool
    var onOpenSetupGuide: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var copiedLogs: Bool = false

    private let presets: [(label: String, seconds: Int)] = [
        ("Off", 0),
        ("30s", 30),
        ("85s", 85),
        ("90s", 90)
    ]

    private let sizePresets: [(label: String, scale: Double)] = [
        ("Small", 0.78),
        ("Medium", 0.95),
        ("Large", 1.15)
    ]

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 8) {
                        ForEach(SubtitleStylePreset.allCases) { preset in
                            let selected = controller.subtitleStylePreset == preset
                            Button(preset.label) {
                                controller.setSubtitleStyle(preset)
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(selected ? .white : .primary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(
                                selected ? Color.accentColor : Color(.tertiarySystemGroupedBackground),
                                in: RoundedRectangle(cornerRadius: 8)
                            )
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)

                    HStack(spacing: 8) {
                        ForEach(sizePresets, id: \.scale) { item in
                            let selected = abs(controller.subtitleFontScale - item.scale) < 0.05
                            Button(item.label) {
                                controller.setSubtitleStyle(controller.subtitleStylePreset, fontScale: item.scale)
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(selected ? .white : .primary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(
                                selected ? Color.accentColor : Color(.tertiarySystemGroupedBackground),
                                in: RoundedRectangle(cornerRadius: 8)
                            )
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                } header: {
                    Text("Subtitle Appearance")
                } footer: {
                    Text("Uses a clean sans-serif font with no dark box by default. Changes apply live to your TV.")
                }

                Section {
                    Toggle("Smart Skip Lookup", isOn: $skipEngine.preferences.lookupEnabled)
                    if skipEngine.preferences.lookupEnabled {
                        Toggle("Auto-Skip Opening", isOn: $skipEngine.preferences.autoSkipOpening)
                        Toggle("Auto-Skip Ending", isOn: $skipEngine.preferences.autoSkipEnding)
                        Toggle("Auto-Skip Recap", isOn: $skipEngine.preferences.autoSkipRecap)
                        Toggle("Clean Show Title & Artwork", isOn: $skipEngine.preferences.enrichTitleAndArtwork)
                        if controller.allowLocalNetworkStreams {
                            Toggle("Lookup Titles on Home Network", isOn: $skipEngine.preferences.allowExternalLookupForLAN)
                        }
                    }
                } header: {
                    Text("Opening & Ending Skip")
                } footer: {
                    Text("Automatically detects exact opening, ending, and recap timestamps from embedded player chapters, AniSkip (Anime), IntroDB (TV & Movies), and local ASS subtitles. Auto-Skip is opt-in and shows an Undo button.")
                }

                Section {
                    HStack(spacing: 8) {
                        ForEach(presets, id: \.seconds) { preset in
                            let selected = quickSkipSeconds == preset.seconds
                            Button(preset.label) {
                                quickSkipSeconds = preset.seconds
                            }
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(selected ? .white : .primary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 8)
                            .background(
                                selected ? Color.accentColor : Color(.tertiarySystemGroupedBackground),
                                in: RoundedRectangle(cornerRadius: 8)
                            )
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 4)
                } header: {
                    Text("Quick Skip Button")
                } footer: {
                    Text("Choose how many seconds the quick-skip button jumps forward (great for intros, openings, or recaps). Set to Off to hide it.")
                }

                Section {
                    Toggle(
                        "Allow Home Network Streams",
                        isOn: Binding(
                            get: { controller.allowLocalNetworkStreams },
                            set: { controller.setAllowLocalNetworkStreams($0) }
                        )
                    )
                } header: {
                    Text("Local Network")
                } footer: {
                    Text("Opt in to cast from local servers on your home Wi-Fi or Tailscale (e.g. jellyfin.local, Plex, or 192.168.x.x). Off by default so public websites can't probe your local network.")
                }

                Section("Safari Extension") {
                    Button {
                        onOpenSetupGuide()
                    } label: {
                        HStack {
                            Label("Safari Setup Guide", systemImage: "questionmark.circle")
                            Spacer()
                            if isExtensionEnabled {
                                Text("Enabled")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Image(systemName: "chevron.right")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                    }
                    .foregroundStyle(.primary)
                }

                Section("Troubleshooting") {
                    if controller.debugLogs.isEmpty {
                        Text("No diagnostic logs recorded yet.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        DisclosureGroup("Diagnostics (\(controller.debugLogs.count))") {
                            HStack {
                                Button {
                                    var lines: [String] = []
                                    if let p = controller.currentPayload {
                                        lines.append("URL: \(p.url)")
                                        if let r = p.referer, !r.isEmpty { lines.append("Referer: \(r)") }
                                        let audDesc = (p.audioTracks ?? []).map { "\($0.label)(\($0.language ?? "und"),\($0.inlineManifest?.count ?? 0)B)" }.joined(separator: ", ")
                                        lines.append("InlineV: \(p.inlineManifest?.count ?? 0)B, InlineA: \(p.inlineAudioManifest?.count ?? 0)B, AudioTracks: \(p.audioTracks?.count ?? 0) [\(audDesc)], CastAudio: \(controller.mediaStatus.audioTracks.count), Subs: \(p.subtitles?.count ?? 0)")
                                    }
                                    lines.append(contentsOf: controller.debugLogs)
                                    UIPasteboard.general.string = lines.joined(separator: "\n")
                                    copiedLogs = true
                                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                                        copiedLogs = false
                                    }
                                } label: {
                                    Label(copiedLogs ? "Copied!" : "Copy Logs", systemImage: copiedLogs ? "checkmark" : "doc.on.doc")
                                        .font(.caption.weight(.semibold))
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)

                                Spacer()

                                Button("Clear") {
                                    controller.debugLogs.removeAll()
                                }
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            }
                            .padding(.vertical, 4)

                            ForEach(Array(controller.debugLogs.enumerated()), id: \.offset) { _, line in
                                Text(line)
                                    .font(.caption2.monospaced())
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                    }
                }
            }
            .navigationTitle("Settings")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

struct SafariSetupSheet: View {
    var isAlreadyEnabled: Bool = false
    var onMarkComplete: (() -> Void)? = nil
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("Enable SafariCast in Safari") {
                    Label("1. Open iOS Settings → Apps → Safari → Extensions", systemImage: "gear")
                    Label("2. Tap SafariCast and toggle Allow Extension ON", systemImage: "switch.2")
                    Label("3. Under Permissions, set All Websites to Allow", systemImage: "globe")
                    Label("4. In Safari, tap the extension icon on any video page to Cast & block ads", systemImage: "tv")
                }
                Section("Built-in Ad & Pop-up Shield") {
                    Text("SafariCast includes uBlock Origin-style network rules, pop-under blocking, and clickjack overlay removal. You can toggle the Shield per site right inside the Safari extension popup.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                if !isAlreadyEnabled, let onMarkComplete {
                    Section {
                        Button {
                            onMarkComplete()
                            dismiss()
                        } label: {
                            Label("I've Enabled SafariCast", systemImage: "checkmark.circle.fill")
                                .font(.headline)
                                .frame(maxWidth: .infinity, alignment: .center)
                        }
                    }
                }
            }
            .navigationTitle("Setup Guide")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}

struct ConfirmCastDeviceSheet: View {
    private enum Selection: Equatable {
        case device(String)
        case sharePlay
    }

    let payload: CastPayload
    @ObservedObject var controller: CastController
    @ObservedObject var discovery: CastDiscovery
    @State private var selection: Selection? = nil
    @State private var hasUserChangedSelection: Bool = false

    private func preselectLastUsedIfNeeded() {
        guard !hasUserChangedSelection, selection == nil,
              let lastId = controller.lastSelectedDeviceId,
              discovery.videoDevices.contains(where: { $0.id == lastId }) else { return }
        selection = .device(lastId)
    }

    private var selectedDevice: CastDevice? {
        guard case .device(let id) = selection else { return nil }
        return discovery.videoDevices.first(where: { $0.id == id })
    }

    private var confirmTitle: String {
        switch selection {
        case .device:
            if let device = selectedDevice {
                return "Cast to \(device.name)"
            }
            return "Select a Device"
        case .sharePlay:
            return "Watch with SharePlay"
        case nil:
            return "Select a Device"
        }
    }

    private var canConfirm: Bool {
        switch selection {
        case .device:
            return selectedDevice != nil
        case .sharePlay:
            return true
        case nil:
            return false
        }
    }

    var body: some View {
        NavigationStack {
            List {
                Section("Video") {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(payload.displayTitle)
                            .font(.headline)
                            .lineLimit(2)
                        HStack(spacing: 6) {
                            Text(payload.isHLS ? "HLS" : "MP4")
                                .font(.caption.monospaced().weight(.semibold))
                                .foregroundStyle(.secondary)
                            if let res = payload.resolution, !res.isEmpty {
                                Text("•").font(.caption).foregroundStyle(.secondary)
                                Text(res)
                                    .font(.caption.monospaced().weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                            if let subCount = payload.subtitles?.count, subCount > 0 {
                                Text("•").font(.caption).foregroundStyle(.secondary)
                                Text("CC (\(subCount))")
                                    .font(.caption.monospaced().weight(.semibold))
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .padding(.vertical, 2)
                }

                Section {
                    if discovery.videoDevices.isEmpty {
                        HStack(spacing: 10) {
                            if discovery.isScanning {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "tv.slash")
                                    .foregroundStyle(.secondary)
                            }
                            Text(discovery.statusMessage ?? (discovery.isScanning ? "Searching Wi-Fi for Cast TVs…" : "No Cast TVs found on Wi-Fi"))
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 4)
                    } else {
                        ForEach(discovery.videoDevices) { device in
                            let isSelected = selection == .device(device.id)
                            Button {
                                hasUserChangedSelection = true
                                selection = .device(device.id)
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                        .font(.title3)
                                        .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(device.name)
                                                .font(.body.weight(.semibold))
                                                .foregroundStyle(.primary)
                                            if controller.lastSelectedDeviceId == device.id {
                                                Text("Last used")
                                                    .font(.caption2.weight(.semibold))
                                                    .foregroundStyle(.secondary)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(Color(.tertiarySystemGroupedBackground), in: Capsule())
                                            }
                                        }
                                        Text(device.model)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    Image(systemName: "tv.and.mediabox")
                                        .foregroundStyle(.secondary)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    let isLocalSelected = selection == .sharePlay
                    Button {
                        hasUserChangedSelection = true
                        selection = .sharePlay
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: isLocalSelected ? "checkmark.circle.fill" : "circle")
                                .font(.title3)
                                .foregroundStyle(isLocalSelected ? Color.green : Color.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("SharePlay (This Device)")
                                    .font(.body.weight(.semibold))
                                    .foregroundStyle(.primary)
                                Text("Watch on this device or with FaceTime")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "shareplay")
                                .foregroundStyle(.green)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("confirmCastDevice.sharePlayOption")
                } header: {
                    Text("Choose Destination")
                } footer: {
                    Text("Select a device and tap Confirm to start playback.")
                }
            }
            .navigationTitle("Cast to Device")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Cancel") {
                        controller.cancelPendingDeviceConfirmation()
                    }
                    .accessibilityIdentifier("confirmCastDevice.cancelButton")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        controller.refreshDevices()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("Rescan Wi-Fi")
                }
            }
            .safeAreaInset(edge: .bottom) {
                Button {
                    switch selection {
                    case .device:
                        if let device = selectedDevice {
                            controller.confirmPendingDeviceCast(device: device)
                        }
                    case .sharePlay:
                        controller.confirmPendingDeviceSharePlay()
                    case nil:
                        break
                    }
                } label: {
                    Text(confirmTitle)
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                }
                .buttonStyle(.borderedProminent)
                .tint(selection == .sharePlay ? .green : .accentColor)
                .disabled(!canConfirm)
                .accessibilityIdentifier("confirmCastDevice.confirmButton")
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(.ultraThinMaterial)
            }
        }
        .onAppear {
            preselectLastUsedIfNeeded()
        }
        .onChange(of: discovery.devices) { _, _ in
            if case .device(let selectedId) = selection,
               !discovery.videoDevices.contains(where: { $0.id == selectedId }) {
                selection = nil
            }
            preselectLastUsedIfNeeded()
        }
    }
}
