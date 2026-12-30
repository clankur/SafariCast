import SwiftUI

/// Displays detected Opening / Ending / Recap timestamps with 1-tap exact jumps,
/// plus a manual Search & Match picker when a page title is ambiguous.
struct SkipChaptersSheet: View {
    @ObservedObject var controller: CastController
    @ObservedObject var skipEngine: SkipPlaybackEngine
    @Environment(\.dismiss) private var dismiss

    @State private var searchQuery: String = ""
    @State private var seasonText: String = ""
    @State private var episodeText: String = ""
    @State private var isSearching: Bool = false
    @State private var candidates: [MetadataCandidate] = []
    @State private var hasSearched: Bool = false
    @State private var showMatcher: Bool = false

    private func jump(to seconds: Double) {
        if controller.sharePlay.isLocalModeActive {
            controller.sharePlay.seek(to: seconds)
        } else {
            controller.seek(to: seconds)
        }
        dismiss()
    }

    var body: some View {
        NavigationStack {
            List {
                // Current match summary
                Section {
                    switch skipEngine.lookupState {
                    case .searching:
                        HStack(spacing: 10) {
                            ProgressView()
                            Text("Looking up episode metadata & skip timestamps…")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                    case .resolved(let meta):
                        HStack(spacing: 12) {
                            if let artStr = meta.artworkURL, let url = URL(string: artStr) {
                                AsyncImage(url: url) { phase in
                                    if case .success(let img) = phase {
                                        img.resizable().aspectRatio(contentMode: .fill)
                                    } else {
                                        Color(.tertiarySystemGroupedBackground)
                                    }
                                }
                                .frame(width: 44, height: 62)
                                .clipShape(RoundedRectangle(cornerRadius: 6))
                            }
                            VStack(alignment: .leading, spacing: 3) {
                                Text(meta.canonicalTitle)
                                    .font(.headline)
                                    .lineLimit(2)
                                HStack(spacing: 6) {
                                    if let ep = meta.episodeBadge {
                                        Text(ep)
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(Color.accentColor)
                                    }
                                    if let yr = meta.year {
                                        Text("• \(String(yr))")
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    Text("• \(meta.providerName)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                        }
                        Button {
                            prefillFromState()
                            withAnimation { showMatcher.toggle() }
                        } label: {
                            Label(showMatcher ? "Hide Manual Match" : "Wrong Match? Search Manually", systemImage: "magnifyingglass")
                                .font(.subheadline)
                        }
                    case .noMatch(let hint):
                        VStack(alignment: .leading, spacing: 4) {
                            Text("No automatic match found")
                                .font(.subheadline.weight(.semibold))
                            if !hint.summaryLabel.isEmpty {
                                Text("Parsed as: \(hint.summaryLabel)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    case .idle:
                        Text(skipEngine.preferences.lookupEnabled
                             ? "Start playing a video to look up skip timestamps."
                             : "Smart Skip Lookup is turned off in Settings.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Matched Content")
                }

                // Detected skip segments
                if !skipEngine.segments.isEmpty {
                    Section {
                        ForEach(skipEngine.segments) { seg in
                            HStack(spacing: 12) {
                                Circle()
                                    .fill(seg.kind.markerColor)
                                    .frame(width: 10, height: 10)
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(seg.kind.displayLabel)
                                            .font(.subheadline.weight(.semibold))
                                        Text(seg.source.displayName)
                                            .font(.caption2.weight(.medium))
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color(.tertiarySystemGroupedBackground), in: Capsule())
                                            .foregroundStyle(.secondary)
                                    }
                                    Text(seg.formattedRange())
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button {
                                    jump(to: seg.endTime)
                                } label: {
                                    Text("Jump to \(SkipSegment.formatTimestamp(seg.endTime))")
                                        .font(.caption.monospacedDigit().weight(.semibold))
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            }
                            .contextMenu {
                                Button {
                                    jump(to: seg.endTime)
                                } label: {
                                    Label("Skip to End (\(SkipSegment.formatTimestamp(seg.endTime)))", systemImage: "forward.end.fill")
                                }
                                Button {
                                    jump(to: seg.startTime)
                                } label: {
                                    Label("Jump to Start (\(SkipSegment.formatTimestamp(seg.startTime)))", systemImage: "play.fill")
                                }
                            }
                        }
                    } header: {
                        Text("Skip Timestamps")
                    } footer: {
                        Text("Tap any button to jump straight to the exact timestamp where content resumes. Long-press to jump to the start of a segment.")
                    }
                }

                // Manual search & override
                if shouldShowMatcher {
                    Section {
                        HStack {
                            TextField("Show or movie title", text: $searchQuery)
                                .textInputAutocapitalization(.words)
                                .submitLabel(.search)
                                .onSubmit { performSearch() }
                            if isSearching {
                                ProgressView()
                            } else {
                                Button("Search") { performSearch() }
                                    .font(.subheadline.weight(.semibold))
                                    .disabled(searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).count < 2)
                            }
                        }

                        HStack(spacing: 12) {
                            HStack(spacing: 6) {
                                Text("Season")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                TextField("1", text: $seasonText)
                                    .keyboardType(.numberPad)
                                    .multilineTextAlignment(.trailing)
                                    .frame(width: 44)
                            }
                            Divider()
                            HStack(spacing: 6) {
                                Text("Episode")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                TextField("1", text: $episodeText)
                                    .keyboardType(.numberPad)
                                    .multilineTextAlignment(.trailing)
                                    .frame(width: 52)
                            }
                        }

                        if hasSearched && candidates.isEmpty && !isSearching {
                            Text("No shows found for \"\(searchQuery)\".")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        ForEach(candidates) { cand in
                            Button {
                                let s = Int(seasonText.trimmingCharacters(in: .whitespaces))
                                let e = Int(episodeText.trimmingCharacters(in: .whitespaces))
                                skipEngine.applyManualMatch(cand, season: s, episode: e)
                                showMatcher = false
                            } label: {
                                HStack(spacing: 10) {
                                    if let artStr = cand.artworkURL, let url = URL(string: artStr) {
                                        AsyncImage(url: url) { phase in
                                            if case .success(let img) = phase {
                                                img.resizable().aspectRatio(contentMode: .fill)
                                            } else {
                                                Color(.tertiarySystemGroupedBackground)
                                            }
                                        }
                                        .frame(width: 34, height: 48)
                                        .clipShape(RoundedRectangle(cornerRadius: 5))
                                    }
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(cand.title)
                                            .font(.subheadline.weight(.medium))
                                            .foregroundStyle(.primary)
                                            .lineLimit(2)
                                        HStack(spacing: 5) {
                                            Text(cand.mediaKind.rawValue.uppercased())
                                                .font(.caption2.weight(.bold))
                                                .foregroundStyle(Color.accentColor)
                                            if let yr = cand.year {
                                                Text("• \(String(yr))")
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                            }
                                            if let eps = cand.episodeCount {
                                                Text("• \(eps) ep")
                                                    .font(.caption2)
                                                    .foregroundStyle(.secondary)
                                            }
                                            Text("• \(cand.providerName)")
                                                .font(.caption2)
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                    Spacer()
                                    Image(systemName: "chevron.right")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(.tertiary)
                                }
                            }
                            .buttonStyle(.plain)
                        }
                    } header: {
                        Text("Find Show or Movie")
                    } footer: {
                        Text("Searches AniList (for AniSkip anime timestamps) and TVMaze / Cinemeta (for IntroDB TV & movie timestamps).")
                    }
                }
            }
            .navigationTitle("Skip Timestamps")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                prefillFromState()
                if case .noMatch = skipEngine.lookupState {
                    showMatcher = true
                }
            }
        }
    }

    private var shouldShowMatcher: Bool {
        if showMatcher { return true }
        if case .noMatch = skipEngine.lookupState { return true }
        if skipEngine.segments.isEmpty { return true }
        return false
    }

    private func prefillFromState() {
        guard searchQuery.isEmpty else { return }
        switch skipEngine.lookupState {
        case .resolved(let meta):
            searchQuery = meta.canonicalTitle
            if let s = meta.season { seasonText = String(s) }
            if let e = meta.episode { episodeText = String(e) }
        case .noMatch(let hint):
            searchQuery = hint.cleanTitle
            if let s = hint.season { seasonText = String(s) }
            if let e = hint.episode { episodeText = String(e) }
        default:
            if let payload = controller.currentPayload {
                let hint = MediaTitleParser.parse(payload: payload)
                searchQuery = hint.cleanTitle
                if let s = hint.season { seasonText = String(s) }
                if let e = hint.episode { episodeText = String(e) }
            }
        }
    }

    private func performSearch() {
        let q = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard q.count >= 2 else { return }
        isSearching = true
        hasSearched = true
        Task {
            let results = await MetadataLookupService.shared.searchCandidates(query: q)
            await MainActor.run {
                candidates = results
                isSearching = false
            }
        }
    }
}
