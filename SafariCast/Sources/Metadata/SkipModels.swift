import Foundation
import SwiftUI

enum SkipSegmentKind: String, Codable, Hashable, CaseIterable {
    case recap
    case opening
    case ending
    case preview
    case postCredits = "post_credits"

    var displayLabel: String {
        switch self {
        case .recap: return "Recap"
        case .opening: return "Opening"
        case .ending: return "Ending"
        case .preview: return "Preview"
        case .postCredits: return "Post-Credits"
        }
    }

    var skipActionLabel: String {
        switch self {
        case .recap: return "Skip Recap"
        case .opening: return "Skip Opening"
        case .ending: return "Skip Ending"
        case .preview: return "Skip Preview"
        case .postCredits: return "Skip Credits"
        }
    }

    var markerColor: Color {
        switch self {
        case .opening: return Color(red: 0.42, green: 0.78, blue: 0.65)
        case .ending: return Color(red: 0.46, green: 0.64, blue: 0.92)
        case .recap: return Color(red: 0.92, green: 0.72, blue: 0.40)
        case .preview: return Color(red: 0.70, green: 0.56, blue: 0.90)
        case .postCredits: return Color(red: 0.90, green: 0.52, blue: 0.64)
        }
    }

    var sortRank: Int {
        switch self {
        case .recap: return 0
        case .opening: return 1
        case .ending: return 2
        case .preview: return 3
        case .postCredits: return 4
        }
    }
}

enum SkipSegmentSource: String, Codable, Hashable {
    case embeddedPlayer
    case webVTTChapters
    case aniSkip
    case introDB
    case subtitleHeuristic

    var displayName: String {
        switch self {
        case .embeddedPlayer: return "Player"
        case .webVTTChapters: return "Chapters"
        case .aniSkip: return "AniSkip"
        case .introDB: return "IntroDB"
        case .subtitleHeuristic: return "Subtitles"
        }
    }

    var priority: Int {
        switch self {
        case .embeddedPlayer: return 100
        case .webVTTChapters: return 90
        case .aniSkip: return 75
        case .introDB: return 75
        case .subtitleHeuristic: return 40
        }
    }

    var allowsAutoSkip: Bool {
        self != .subtitleHeuristic
    }
}

struct SkipSegment: Identifiable, Codable, Hashable {
    let kind: SkipSegmentKind
    var startTime: Double
    var endTime: Double
    let title: String?
    let source: SkipSegmentSource
    var confidence: Double
    let providerEpisodeLength: Double?

    var id: String {
        "\(kind.rawValue)-\(Int((startTime * 10).rounded()))-\(Int((endTime * 10).rounded()))"
    }

    var duration: Double {
        max(0, endTime - startTime)
    }

    var isValid: Bool {
        startTime.isFinite && endTime.isFinite && startTime >= 0 && endTime > startTime && duration >= 5.0
    }

    /// Shows the skip button inside the segment while hiding it in the final 2 seconds (or half the segment if very short).
    func isActive(at playbackTime: Double) -> Bool {
        guard isValid else { return false }
        let endMargin = min(2.0, duration / 2.0)
        return playbackTime >= startTime && playbackTime < (endTime - endMargin)
    }

    func formattedRange() -> String {
        "\(Self.formatTimestamp(startTime)) – \(Self.formatTimestamp(endTime))"
    }

    static func formatTimestamp(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "0:00" }
        let total = Int(seconds.rounded())
        let h = total / 3600
        let m = (total % 3600) / 60
        let s = total % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}

enum MediaKindHint: String, Codable, Hashable {
    case anime
    case tv
    case movie
    case unknown
}

struct ParsedMediaHint: Hashable {
    let rawTitle: String
    let cleanTitle: String
    let season: Int?
    let episode: Int?
    let year: Int?
    let mediaKind: MediaKindHint
    let externalIds: ExternalMediaIDs

    var summaryLabel: String {
        var parts: [String] = []
        if !cleanTitle.isEmpty { parts.append(cleanTitle) }
        if let s = season, let e = episode {
            parts.append("S\(s)E\(e)")
        } else if let e = episode {
            parts.append("Ep \(e)")
        }
        return parts.joined(separator: " · ")
    }
}

struct MetadataCandidate: Identifiable, Hashable {
    let id: String
    let title: String
    let alternateTitle: String?
    let year: Int?
    let mediaKind: MediaKindHint
    let artworkURL: String?
    let externalIds: ExternalMediaIDs
    let episodeCount: Int?
    let matchScore: Double
    let providerName: String
}

struct ResolvedMediaMetadata: Codable, Hashable {
    let canonicalTitle: String
    let season: Int?
    let episode: Int?
    let year: Int?
    let mediaKind: MediaKindHint
    let artworkURL: String?
    let externalIds: ExternalMediaIDs
    var segments: [SkipSegment]
    let matchConfidence: Double
    let providerName: String

    var episodeBadge: String? {
        if let s = season, let e = episode {
            return "S\(s) E\(e)"
        }
        if let e = episode {
            return "Ep \(e)"
        }
        return nil
    }

    var displaySubtitle: String {
        var parts: [String] = []
        if !canonicalTitle.isEmpty { parts.append(canonicalTitle) }
        if let ep = episodeBadge { parts.append(ep) }
        if !providerName.isEmpty { parts.append(providerName) }
        return parts.joined(separator: " · ")
    }
}

enum SkipLookupState: Equatable {
    case idle
    case searching
    case resolved(ResolvedMediaMetadata)
    case noMatch(ParsedMediaHint)
}

struct UndoSkipState: Equatable {
    let segment: SkipSegment
    let previousTime: Double
    let createdAt: Date
}

struct AutoSkipPreferences: Codable, Equatable {
    var lookupEnabled: Bool = true
    var autoSkipOpening: Bool = false
    var autoSkipEnding: Bool = false
    var autoSkipRecap: Bool = false
    var enrichTitleAndArtwork: Bool = false
    var allowExternalLookupForLAN: Bool = false

    func shouldAutoSkip(_ segment: SkipSegment) -> Bool {
        guard lookupEnabled, segment.source.allowsAutoSkip, segment.confidence >= 0.7 else { return false }
        switch segment.kind {
        case .opening: return autoSkipOpening
        case .ending: return autoSkipEnding
        case .recap: return autoSkipRecap
        case .preview, .postCredits: return false
        }
    }
}
