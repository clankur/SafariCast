import SwiftUI

struct RootView: View {
    @ObservedObject var controller: CastController
    @ObservedObject var discovery: CastDiscovery
    @ObservedObject var sharePlay: SharePlayCoordinator

    @State private var isScrubbing: Bool = false
    @State private var scrubPosition: Double = 0
    @State private var showSubtitleSheet: Bool = false
    @State private var showAudioSheet: Bool = false
    @State private var showSetupSheet: Bool = false
    @State private var showSettingsSheet: Bool = false
    @State private var showCastLinkSheet: Bool = false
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

    var body: some View {
        let isLandscapeVideo = (verticalSizeClass == .compact && sharePlay.isLocalModeActive && isPlayerExpanded)

        if isLandscapeVideo {
            ZStack {
                Color.black.ignoresSafeArea()
                EmbeddedAVPlayerView(player: sharePlay.player)
                    .ignoresSafeArea()
                if sharePlay.isWaitingForHostStream {
                    waitingOverlay
                }
            }
            .sheet(item: $sharePlay.shareSheetActivity) { activity in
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

                    ScrollView {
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

                            if !controller.history.isEmpty {
                                recentHistorySection
                            }
                        }
                        .padding()
                        .frame(maxWidth: 680)
                        .frame(maxWidth: .infinity)
                    }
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
                .sheet(isPresented: $showCastLinkSheet) {
                    CastLinkSheet(controller: controller)
                }
                .sheet(isPresented: $showSettingsSheet) {
                    SettingsSheet(
                        controller: controller,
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
                .sheet(isPresented: $showSetupSheet) {
                    SafariSetupSheet(
                        isAlreadyEnabled: controller.isExtensionSetupComplete,
                        onMarkComplete: { controller.markExtensionSetupComplete() }
                    )
                }
                .sheet(isPresented: $showSubtitleSheet) {
                    SubtitlePickerSheet(controller: controller)
                }
                .sheet(isPresented: $showAudioSheet) {
                    AudioTrackPickerSheet(controller: controller)
                }
                .sheet(item: $sharePlay.shareSheetActivity) { activity in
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
                .onChange(of: discovery.devices) { _, _ in
                    controller.autoSelectPreferredDeviceIfNeeded()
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
                .padding(.top, 10)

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

                // Bottom interactive scrubber + timestamps
                VStack(spacing: 4) {
                    GeometryReader { geo in
                        let width = max(1, geo.size.width)
                        let thumbX = width * progress
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(Color.white.opacity(0.28))
                                .frame(height: 4)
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
                if let artStr = payload.artworkURL, let artURL = URL(string: artStr) {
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
                Text(payload.displayTitle)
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

            // Single YouTube-style horizontal control pill bar
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    outputDestinationMenu(for: payload)

                    if quickSkipSeconds > 0 {
                        Button {
                            if sharePlay.isLocalModeActive {
                                sharePlay.seekRelative(Double(quickSkipSeconds))
                            } else {
                                controller.seekRelative(Double(quickSkipSeconds))
                            }
                        } label: {
                            Label("+\(quickSkipSeconds)s", systemImage: "goforward")
                                .font(.subheadline.monospacedDigit().weight(.semibold))
                                .padding(.horizontal, 13)
                                .padding(.vertical, 8)
                                .background(Color(.secondarySystemGroupedBackground), in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }

                    if !sharePlay.isLocalModeActive {
                        let subCount = payload.subtitles?.count ?? 0
                        if subCount > 0 {
                            Button {
                                showSubtitleSheet = true
                            } label: {
                                Label(
                                    controller.activeSubtitleTrackId == nil ? "CC (\(subCount))" : "CC On",
                                    systemImage: controller.activeSubtitleTrackId == nil ? "captions.bubble" : "captions.bubble.fill"
                                )
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(controller.activeSubtitleTrackId == nil ? Color.primary : Color.accentColor)
                                .padding(.horizontal, 13)
                                .padding(.vertical, 8)
                                .background(Color(.secondarySystemGroupedBackground), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }

                        let audioTracks = controller.mediaStatus.audioTracks
                        if audioTracks.count > 1 {
                            Button {
                                showAudioSheet = true
                            } label: {
                                let activeName = audioTracks.first(where: { $0.id == controller.activeAudioTrackId })?.displayLabel
                                Label(activeName ?? "Audio", systemImage: "waveform")
                                    .font(.subheadline.weight(.semibold))
                                    .padding(.horizontal, 13)
                                    .padding(.vertical, 8)
                                    .background(Color(.secondarySystemGroupedBackground), in: Capsule())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }

            // Safe stepped TV Volume strip (shown only when casting to a TV)
            if !sharePlay.isLocalModeActive {
                HStack(spacing: 12) {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 6) {
                            Text("Volume")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(controller.mediaStatus.isMuted ? "Muted" : "\(Int((controller.mediaStatus.volumeLevel * 100).rounded()))%")
                                .font(.caption.monospacedDigit().weight(.semibold))
                                .foregroundStyle(controller.mediaStatus.isMuted ? .orange : .primary)
                        }
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule()
                                    .fill(Color.secondary.opacity(0.22))
                                Capsule()
                                    .fill(controller.mediaStatus.isMuted ? Color.orange.opacity(0.45) : Color.accentColor)
                                    .frame(width: geo.size.width * min(1, max(0, controller.mediaStatus.volumeLevel)))
                            }
                        }
                        .frame(height: 5)
                    }
                    .allowsHitTesting(false)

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

                        Button { controller.stepVolume(-0.05) } label: {
                            Image(systemName: "minus")
                                .font(.subheadline.weight(.bold))
                                .frame(width: 40, height: 36)
                                .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
                        }
                        .accessibilityLabel("Volume Down")

                        Button { controller.stepVolume(0.05) } label: {
                            Image(systemName: "plus")
                                .font(.subheadline.weight(.bold))
                                .frame(width: 40, height: 36)
                                .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
                        }
                        .accessibilityLabel("Volume Up")
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14))
            }
        }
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
        let iconName = isSP ? "shareplay" : (isLocal ? "iphone" : "tv.and.mediabox")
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
                if discovery.devices.isEmpty {
                    Text("No Chromecasts found on Wi-Fi")
                } else {
                    ForEach(discovery.devices) { device in
                        Button {
                            let cur = isLocal ? sharePlay.player.currentTime().seconds : controller.mediaStatus.currentTime
                            let start = cur.isFinite && cur >= 5 ? cur : nil
                            let needsCast = isLocal || controller.selectedDevice?.id != device.id
                            controller.selectDevice(device)
                            if needsCast {
                                controller.startCasting(payload: payload, startTime: start)
                            }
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
        if sharePlay.isLocalModeActive && sharePlay.needsSafariRefresh,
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
        HStack(spacing: 12) {
            Circle()
                .fill(controller.isConnected ? Color.green : (discovery.devices.isEmpty ? Color.orange : Color.blue))
                .frame(width: 10, height: 10)

            VStack(alignment: .leading, spacing: 2) {
                Text(controller.selectedDevice?.name ?? (discovery.devices.isEmpty ? "Searching for Chromecasts…" : "Select a TV"))
                    .font(.headline)
                Text(controller.selectedDevice?.model ?? (discovery.statusMessage ?? "\(discovery.devices.count) Cast device(s) on Wi-Fi"))
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Menu {
                if discovery.devices.isEmpty {
                    Text("No Chromecasts found yet")
                } else {
                    ForEach(discovery.devices) { device in
                        Button {
                            controller.selectDevice(device)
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

    private var recentHistorySection: some View {
        VStack(alignment: .leading, spacing: 8) {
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

                    Button("Done") {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            isEditingRecents = false
                        }
                    }
                    .font(.caption.weight(.bold))
                    .padding(.leading, 8)
                } else {
                    Button("Edit") {
                        withAnimation(.easeInOut(duration: 0.2)) {
                            isEditingRecents = true
                        }
                    }
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 4)

            ForEach(controller.history) { item in
                let saved = controller.savedProgress(for: item.payload)
                SwipeToDeleteRow(
                    isEnabled: !isEditingRecents,
                    onDelete: {
                        withAnimation(.easeInOut(duration: 0.22)) {
                            controller.removeHistoryItem(item)
                            if controller.history.isEmpty {
                                isEditingRecents = false
                            }
                        }
                    }
                ) {
                    HStack(spacing: 10) {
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

struct SwipeToDeleteRow<Content: View>: View {
    let isEnabled: Bool
    let onDelete: () -> Void
    @ViewBuilder let content: () -> Content

    @State private var offsetX: CGFloat = 0
    @State private var isOpen: Bool = false

    private let revealWidth: CGFloat = 82
    private let fullSwipeThreshold: CGFloat = 175

    var body: some View {
        ZStack(alignment: .trailing) {
            if offsetX < -2 {
                Button(role: .destructive) {
                    offsetX = 0
                    isOpen = false
                    onDelete()
                } label: {
                    VStack(spacing: 3) {
                        Image(systemName: "trash.fill")
                            .font(.subheadline.weight(.semibold))
                        Text("Delete")
                            .font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(.white)
                    .frame(width: max(revealWidth, -offsetX))
                    .frame(maxHeight: .infinity)
                    .background(Color.red, in: RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Delete")
            }

            content()
                .offset(x: offsetX)
                .simultaneousGesture(
                    DragGesture(minimumDistance: 16, coordinateSpace: .local)
                        .onChanged { value in
                            guard isEnabled else { return }
                            let dx = value.translation.width
                            let dy = value.translation.height
                            // Only claim horizontal swipes so vertical ScrollView scrolling stays smooth
                            guard isOpen || abs(dx) > abs(dy) * 1.25 else { return }
                            let base: CGFloat = isOpen ? -revealWidth : 0
                            offsetX = min(0, base + dx)
                        }
                        .onEnded { value in
                            guard isEnabled else { return }
                            let dx = value.translation.width
                            let predicted = value.predictedEndTranslation.width
                            let base: CGFloat = isOpen ? -revealWidth : 0
                            let finalX = base + dx
                            let predictedX = base + predicted

                            if finalX < -fullSwipeThreshold || predictedX < -(fullSwipeThreshold + 70) {
                                withAnimation(.easeOut(duration: 0.2)) {
                                    offsetX = -420
                                }
                                DispatchQueue.main.asyncAfter(deadline: .now() + 0.16) {
                                    offsetX = 0
                                    isOpen = false
                                    onDelete()
                                }
                            } else if finalX < -(revealWidth * 0.45) {
                                withAnimation(.spring(response: 0.26, dampingFraction: 0.85)) {
                                    offsetX = -revealWidth
                                    isOpen = true
                                }
                            } else {
                                withAnimation(.spring(response: 0.26, dampingFraction: 0.85)) {
                                    offsetX = 0
                                    isOpen = false
                                }
                            }
                        }
                )
        }
        .clipped()
        .onChange(of: isEnabled) { _, enabled in
            if !enabled && offsetX != 0 {
                withAnimation(.easeOut(duration: 0.18)) {
                    offsetX = 0
                    isOpen = false
                }
            }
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
        if controller.discovery.devices.isEmpty {
            controller.watchLocally(payload: payload)
        } else {
            controller.startCasting(payload: payload)
        }
        dismiss()
    }
}

struct SettingsSheet: View {
    @ObservedObject var controller: CastController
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
                                        lines.append("InlineV: \(p.inlineManifest?.count ?? 0)B, InlineA: \(p.inlineAudioManifest?.count ?? 0)B, Subs: \(p.subtitles?.count ?? 0)")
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
