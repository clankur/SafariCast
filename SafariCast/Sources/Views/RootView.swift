import SwiftUI

struct RootView: View {
    @ObservedObject var controller: CastController
    @ObservedObject var discovery: CastDiscovery

    @State private var manualURLText: String = ""
    @State private var isScrubbing: Bool = false
    @State private var scrubPosition: Double = 0
    @State private var showSubtitleSheet: Bool = false
    @State private var showAudioSheet: Bool = false
    @State private var showSetupSheet: Bool = false
    @State private var showSettingsSheet: Bool = false
    @State private var showJumpAlert: Bool = false
    @State private var jumpTimeInput: String = ""
    @State private var copiedLogs: Bool = false
    @AppStorage("SafariCast.quickSkipSeconds") private var quickSkipSeconds: Int = 85

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 16) {
                    devicePickerCard

                    if let error = controller.errorMessage {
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
                    } else if let info = controller.statusBanner {
                        bannerView(
                            text: info,
                            tint: controller.statusBannerIsSuccess ? .green : .blue,
                            icon: controller.statusBannerIsSuccess ? "checkmark.circle.fill" : "info.circle.fill",
                            actionTitle: controller.showRestartInBanner ? "Restart" : nil,
                            onAction: controller.showRestartInBanner ? { controller.restartFromBeginning() } : nil,
                            onDismiss: { controller.dismissStatusBanner() }
                        )
                    }

                    if let payload = controller.currentPayload {
                        nowCastingCard(payload)
                        proxyControlCard
                        remoteControlCard(payload)
                    } else {
                        emptyCastCard
                    }

                    manualPasteCard

                    if !controller.history.isEmpty {
                        recentHistorySection
                    }

                    if !controller.debugLogs.isEmpty {
                        DisclosureGroup {
                            VStack(alignment: .leading, spacing: 6) {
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
                                .padding(.top, 4)

                                ForEach(Array(controller.debugLogs.enumerated()), id: \.offset) { _, line in
                                    Text(line)
                                        .font(.caption2.monospaced())
                                        .foregroundStyle(.secondary)
                                        .textSelection(.enabled)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                            .padding(.top, 4)
                        } label: {
                            Text("Diagnostics (\(controller.debugLogs.count))")
                                .font(.subheadline.weight(.semibold))
                        }
                        .padding(14)
                        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
                    }
                }
                .padding()
                .frame(maxWidth: 680)
                .frame(maxWidth: .infinity)
            }
            .background(Color(.systemGroupedBackground))
            .navigationTitle("SafariCast")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        showSettingsSheet = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("Settings")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        controller.refreshDevices()
                    } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .accessibilityLabel("Rescan TVs")
                }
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
            .onChange(of: discovery.devices) { _, _ in
                controller.autoSelectPreferredDeviceIfNeeded()
            }
        }
    }

    // MARK: - Device Picker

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

    // MARK: - Now Casting Hero

    private func nowCastingCard(_ payload: CastPayload) -> some View {
        HStack(alignment: .center, spacing: 14) {
            if let artStr = payload.artworkURL, let artURL = URL(string: artStr) {
                AsyncImage(url: artURL) { phase in
                    switch phase {
                    case .success(let img):
                        img
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    default:
                        ZStack {
                            Color.blue.opacity(0.18)
                            Image(systemName: "play.tv.fill")
                                .font(.title3)
                                .foregroundStyle(Color.accentColor.opacity(0.7))
                        }
                    }
                }
                .frame(width: 64, height: 84)
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .overlay(
                    RoundedRectangle(cornerRadius: 10)
                        .stroke(Color.white.opacity(0.12), lineWidth: 0.5)
                )
            }

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("CASTING • \(controller.mediaStatus.playerState.displayLabel.uppercased())")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.secondary)
                    Spacer()
                    if let res = payload.resolution, !res.isEmpty {
                        Text(res)
                            .font(.caption2.monospaced().weight(.bold))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(Color.accentColor.opacity(0.16), in: Capsule())
                    }
                    Text(payload.isHLS ? "HLS" : "MP4")
                        .font(.caption2.monospaced().weight(.bold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.secondary.opacity(0.16), in: Capsule())
                }

                Text(payload.displayTitle)
                    .font(.title3.weight(.bold))
                    .lineLimit(2)

                Text(controller.useLocalProxy && !controller.proxyAddressLabel.isEmpty
                     ? "\(payload.hostDomain) → \(controller.proxyAddressLabel)"
                     : payload.hostDomain)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            LinearGradient(
                colors: [Color.blue.opacity(0.18), Color.indigo.opacity(0.10)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ),
            in: RoundedRectangle(cornerRadius: 16)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(Color.blue.opacity(0.25), lineWidth: 1)
        )
    }

    // MARK: - Proxy Toggle Strip

    private var proxyControlCard: some View {
        HStack(spacing: 12) {
            Circle()
                .fill(controller.useLocalProxy ? Color.green : Color.secondary)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 2) {
                Text(controller.useLocalProxy ? "Local Proxy Active" : "Direct Stream Mode")
                    .font(.subheadline.weight(.semibold))
                Text(controller.useLocalProxy
                     ? "Rewriting HLS & injecting Referer, Cookie + CORS"
                     : "TV fetches media URL directly (no phone relay)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Toggle("", isOn: Binding(
                get: { controller.useLocalProxy },
                set: { controller.toggleLocalProxy($0) }
            ))
            .labelsHidden()
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
    }

    // MARK: - Playback Controls

    private func remoteControlCard(_ payload: CastPayload) -> some View {
        let duration = max(1, controller.mediaStatus.duration > 0 ? controller.mediaStatus.duration : (payload.duration ?? 0))
        let displayTime = isScrubbing ? scrubPosition : controller.mediaStatus.currentTime
        let progress = min(1, max(0, displayTime / duration))

        return VStack(spacing: 16) {
            VStack(spacing: 8) {
                // Custom interactive scrubber: supports BOTH tap-anywhere and smooth drag (unlike stock SwiftUI Slider)
                GeometryReader { geo in
                    let width = max(1, geo.size.width)
                    let thumbX = width * progress
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.secondary.opacity(0.25))
                            .frame(height: 6)
                        Capsule()
                            .fill(Color.accentColor)
                            .frame(width: thumbX, height: 6)
                        Circle()
                            .fill(Color.white)
                            .shadow(color: .black.opacity(0.25), radius: 3, y: 1)
                            .frame(width: isScrubbing ? 24 : 18, height: isScrubbing ? 24 : 18)
                            .offset(x: min(max(0, thumbX - (isScrubbing ? 12 : 9)), width - (isScrubbing ? 24 : 18)))
                    }
                    .frame(height: 32)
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
                .frame(height: 32)

                HStack {
                    Button {
                        jumpTimeInput = Self.formatTime(displayTime)
                        showJumpAlert = true
                    } label: {
                        HStack(spacing: 4) {
                            Text(Self.formatTime(displayTime))
                            Image(systemName: "arrow.right.to.line")
                                .font(.caption2)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color(.tertiarySystemGroupedBackground), in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Text(duration > 1 ? Self.formatTime(duration) : "--:--")
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            }

            HStack(spacing: 14) {
                Button { controller.seekRelative(-15) } label: {
                    Image(systemName: "gobackward.15")
                        .font(.title3.weight(.semibold))
                        .frame(width: 48, height: 48)
                        .background(Color(.tertiarySystemGroupedBackground), in: Circle())
                }

                Button { controller.togglePlayPause() } label: {
                    Image(systemName: controller.mediaStatus.playerState == .playing ? "pause.fill" : "play.fill")
                        .font(.title2.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(width: 64, height: 64)
                        .background(Color.accentColor, in: Circle())
                }

                Button { controller.seekRelative(15) } label: {
                    Image(systemName: "goforward.15")
                        .font(.title3.weight(.semibold))
                        .frame(width: 48, height: 48)
                        .background(Color(.tertiarySystemGroupedBackground), in: Circle())
                }

                if quickSkipSeconds > 0 {
                    Button { controller.seekRelative(Double(quickSkipSeconds)) } label: {
                        Text("+\(quickSkipSeconds)s")
                            .font(.caption.monospacedDigit().weight(.bold))
                            .foregroundStyle(Color.accentColor)
                            .frame(minWidth: 52, minHeight: 48)
                            .padding(.horizontal, 6)
                            .background(Color.accentColor.opacity(0.14), in: Capsule())
                    }
                    .accessibilityLabel("Skip forward \(quickSkipSeconds) seconds")
                }

                Button { controller.stopCasting() } label: {
                    Image(systemName: "stop.fill")
                        .font(.headline)
                        .foregroundStyle(.red)
                        .frame(width: 48, height: 48)
                        .background(Color.red.opacity(0.14), in: Circle())
                }
            }
            .buttonStyle(.plain)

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
                                (controller.mediaStatus.isMuted ? Color.orange.opacity(0.18) : Color(.secondarySystemGroupedBackground)),
                                in: RoundedRectangle(cornerRadius: 10)
                            )
                    }
                    .accessibilityLabel(controller.mediaStatus.isMuted ? "Unmute" : "Mute")

                    Button { controller.stepVolume(-0.05) } label: {
                        Image(systemName: "minus")
                            .font(.subheadline.weight(.bold))
                            .frame(width: 40, height: 36)
                            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
                    }
                    .accessibilityLabel("Volume Down")

                    Button { controller.stepVolume(0.05) } label: {
                        Image(systemName: "plus")
                            .font(.subheadline.weight(.bold))
                            .frame(width: 40, height: 36)
                            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))
                    }
                    .accessibilityLabel("Volume Up")
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))

            HStack(spacing: 10) {
                Button {
                    showSubtitleSheet = true
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Subtitles")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        let subCount = payload.subtitles?.count ?? 0
                        Text(subCount == 0 ? "None detected" : (controller.activeSubtitleTrackId == nil ? "Off (\(subCount) avail)" : "On (.vtt)"))
                            .font(.subheadline.weight(.semibold))
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(11)
                    .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain)

                Button {
                    showAudioSheet = true
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Audio Track")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        let tracks = controller.mediaStatus.audioTracks
                        let activeName = tracks.first(where: { $0.id == controller.activeAudioTrackId })?.displayLabel
                        Text(tracks.isEmpty
                             ? "Default"
                             : (tracks.count > 1 ? "\(activeName ?? "Default") (\(tracks.count))" : (activeName ?? "Default")))
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(11)
                    .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 12))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
    }

    // MARK: - Empty / Setup / Manual Paste / History

    private var emptyCastCard: some View {
        VStack(spacing: 10) {
            Image(systemName: "play.tv.fill")
                .font(.system(size: 38))
                .foregroundStyle(Color.accentColor)
            Text("Ready to Cast from Safari")
                .font(.headline)
            Text("Play any video in Safari, tap the SafariCast extension icon in the address bar, and tap Cast to TV. Ads and pop-unders are filtered automatically.")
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

    private var manualPasteCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Cast a Direct Video Link")
                .font(.subheadline.weight(.semibold))
            HStack(spacing: 8) {
                TextField("https://.../playlist.m3u8 or .mp4", text: $manualURLText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    .padding(10)
                    .background(Color(.tertiarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))

                Button("Cast") {
                    let trimmed = manualURLText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { return }
                    if trimmed.lowercased().hasPrefix("safaricast://"), let deep = URL(string: trimmed) {
                        controller.handleIncomingURL(deep)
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
                        routing: .auto,
                        duration: nil,
                        resolution: nil,
                        deviceId: nil,
                        deviceName: nil,
                        inlineManifest: nil,
                        inlineAudioManifest: nil,
                        audioBaseURL: nil,
                        audioPlaylistURL: nil
                    )
                    controller.startCasting(payload: payload)
                }
                .buttonStyle(.borderedProminent)
                .disabled(manualURLText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16))
    }

    private var recentHistorySection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Recent Casts")
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 4)
            ForEach(controller.history) { item in
                let saved = controller.savedProgress(for: item.payload)
                Button {
                    controller.startCasting(payload: item.payload)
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
                                .frame(width: 40, height: 50)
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
                            Image(systemName: "play.circle.fill")
                                .foregroundStyle(Color.accentColor)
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
                            Label("Resume from \(Self.formatTime(saved.position))", systemImage: "play.fill")
                        }
                    }
                    Button {
                        controller.startCasting(payload: item.payload, startTime: 0)
                    } label: {
                        Label("Play from Beginning", systemImage: "backward.end.fill")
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

struct SettingsSheet: View {
    @ObservedObject var controller: CastController
    @Binding var quickSkipSeconds: Int
    var isExtensionEnabled: Bool
    var onOpenSetupGuide: () -> Void
    @Environment(\.dismiss) private var dismiss

    private let presets: [(label: String, seconds: Int)] = [
        ("Off", 0),
        ("30s", 30),
        ("60s", 60),
        ("85s", 85),
        ("90s", 90),
        ("120s", 120)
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

                    Stepper(
                        value: $quickSkipSeconds,
                        in: 0...300,
                        step: 5
                    ) {
                        HStack {
                            Text("Custom Skip")
                            Spacer()
                            Text(quickSkipSeconds == 0 ? "Off" : "+\(quickSkipSeconds)s")
                                .font(.body.monospacedDigit().weight(.semibold))
                                .foregroundStyle(.secondary)
                        }
                    }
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
