import Foundation
import Network
import Compression

enum SubtitleStylePreset: String, Codable, CaseIterable, Identifiable {
    case cinema       // Clean white bold sans-serif + crisp black outline, no box (Crunchyroll/Netflix style)
    case yellowCinema // Warm cinema yellow bold sans-serif + crisp black outline, no box
    case classicBox   // Clean white sans-serif with subtle translucent pill background

    var id: String { rawValue }

    var label: String {
        switch self {
        case .cinema: return "Cinema"
        case .yellowCinema: return "Yellow"
        case .classicBox: return "Soft Box"
        }
    }

    func castTextTrackStyle(fontScale: Double = 0.95) -> [String: Any] {
        switch self {
        case .cinema:
            return [
                "backgroundColor": "#00000000",
                "windowType": "NONE",
                "windowColor": "#00000000",
                "windowRoundedCornerRadius": 0,
                "foregroundColor": "#FFFFFFFF",
                "edgeType": "OUTLINE",
                "edgeColor": "#000000FF",
                "fontGenericFamily": "SANS_SERIF",
                "fontFamily": "sans-serif",
                "fontStyle": "BOLD",
                "fontScale": fontScale
            ]
        case .yellowCinema:
            return [
                "backgroundColor": "#00000000",
                "windowType": "NONE",
                "windowColor": "#00000000",
                "windowRoundedCornerRadius": 0,
                "foregroundColor": "#FFF066FF",
                "edgeType": "OUTLINE",
                "edgeColor": "#000000FF",
                "fontGenericFamily": "SANS_SERIF",
                "fontFamily": "sans-serif",
                "fontStyle": "BOLD",
                "fontScale": fontScale
            ]
        case .classicBox:
            return [
                "backgroundColor": "#00000000",
                "windowType": "ROUNDED_CORNERS",
                "windowColor": "#00000099",
                "windowRoundedCornerRadius": 8,
                "foregroundColor": "#FFFFFFFF",
                "edgeType": "DROP_SHADOW",
                "edgeColor": "#000000CC",
                "fontGenericFamily": "SANS_SERIF",
                "fontFamily": "sans-serif",
                "fontStyle": "NORMAL",
                "fontScale": fontScale
            ]
        }
    }
}

struct SubtitleTrack: Codable, Identifiable, Hashable {
    var id: String { url }
    let url: String
    let label: String
    let language: String?

    /// Re-ranks subtitle tracks so full English dialogue is always index 0 (never Chinese/non-English),
    /// even for older History or SharePlay payloads.
    static func rankedForEnglishDefault(_ tracks: [SubtitleTrack]) -> [SubtitleTrack] {
        func rank(_ s: SubtitleTrack) -> Int {
            let lbl = s.label.lowercased()
            let lang = (s.language ?? "und").lowercased().split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? "und"
            let mentionsOther = lbl.contains("chinese") || lbl.contains("中文") || lbl.contains("简体") ||
                lbl.contains("繁體") || lbl.contains("spanish") || lbl.contains("french") ||
                lbl.contains("arabic") || lbl.contains("japanese") || lbl.contains("korean") ||
                lbl.contains("bilingual") || lbl.contains("双语") || lbl.contains("雙語")
            let isEn = (lang == "en" && !mentionsOther) || (lang == "und" && (lbl.contains("english") || lbl.contains("full subtitle")) && !mentionsOther)
            let isSecondary = lbl.contains("dubtitle") || lbl.contains("signs") || lbl.contains("songs") ||
                lbl.contains("forced") || lbl.contains("(cc)") || lbl.contains("sdh") || lbl.contains("hearing impaired")
            if isEn && !isSecondary { return 0 }
            if isEn { return 1 }
            if lang == "und" && !mentionsOther { return 2 }
            return 3
        }
        return tracks.sorted { a, b in
            let ra = rank(a)
            let rb = rank(b)
            if ra != rb { return ra < rb }
            return a.label.localizedCaseInsensitiveCompare(b.label) == .orderedAscending
        }
    }
}

struct AudioTrackSource: Codable, Identifiable, Hashable {
    var id: String { url }
    let url: String
    let label: String
    let language: String?
    let inlineManifest: String?
}

struct CastAudioTrack: Identifiable, Hashable {
    let id: Int
    let name: String
    let language: String?

    var displayLabel: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        let baseFromName = lower.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? lower
        let isOpaqueCode = trimmed.isEmpty ||
            lower == "und" || lower == "default" || lower == "audio" || lower == "stereo" || lower == "aac" || lower == "mp4a" ||
            lower.range(of: #"^(?:[a-z]{2,3}(?:[-_][a-z0-9]{2,4})?|(?:track|audio|a)[-_ ]?\d+)$"#, options: .regularExpression) != nil
        if !isOpaqueCode { return trimmed }

        let rawLang = language?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let baseFromLang = rawLang.split(whereSeparator: { $0 == "-" || $0 == "_" }).first.map(String.init) ?? rawLang
        let code = (!baseFromLang.isEmpty && baseFromLang != "und")
            ? baseFromLang
            : ((!trimmed.isEmpty && lower != "und" && lower != "default" && lower != "audio") ? baseFromName : "")
        switch code {
        case "ja", "jpn", "jp": return "Japanese"
        case "en", "eng": return "English"
        case "zh", "zho", "chi": return "Chinese"
        case "es", "spa": return "Spanish"
        case "fr", "fra", "fre": return "French"
        case "de", "deu", "ger": return "German"
        case "pt", "por": return "Portuguese"
        case "it", "ita": return "Italian"
        case "ko", "kor": return "Korean"
        case "ru", "rus": return "Russian"
        case "ar", "ara": return "Arabic"
        case "hi", "hin": return "Hindi"
        case "id", "ind": return "Indonesian"
        case "vi", "vie": return "Vietnamese"
        case "th", "tha": return "Thai"
        case "tr", "tur": return "Turkish"
        case "pl", "pol": return "Polish"
        case "ro", "ron", "rum": return "Romanian"
        default:
            if !code.isEmpty && code != "und" {
                return Locale.current.localizedString(forLanguageCode: code)?.capitalized ?? code.uppercased()
            }
            return "Audio \(id)"
        }
    }
}

struct EmbeddedSkipSegment: Codable, Hashable {
    let kind: String
    let start: Double
    let end: Double
    let title: String?
}

struct ExternalMediaIDs: Codable, Hashable {
    var imdbId: String?
    var malId: Int?
    var aniListId: Int?

    var isEmpty: Bool {
        (imdbId?.isEmpty ?? true) && malId == nil && aniListId == nil
    }
}

struct PageMetadataHint: Codable, Hashable {
    let canonicalURL: String?
    let mediaType: String?
    let seriesName: String?
    let season: Int?
    let episode: Int?
    let year: Int?
    let externalIds: ExternalMediaIDs?
    let embeddedSegments: [EmbeddedSkipSegment]?
    let chapterTrackURL: String?
}

struct CastPayload: Codable, Hashable {
    static let localDeviceId = "__local__"

    let url: String
    let title: String?
    let artworkURL: String?
    let contentType: String?
    let referer: String?
    let userAgent: String?
    let cookies: String?
    let subtitles: [SubtitleTrack]?
    let audioTracks: [AudioTrackSource]?
    let duration: Double?
    let resolution: String?
    let deviceId: String?
    let deviceName: String?
    let inlineManifest: String?
    let inlineAudioManifest: String?
    let audioBaseURL: String?
    let audioPlaylistURL: String?
    let pageMeta: PageMetadataHint?

    init(
        url: String,
        title: String?,
        artworkURL: String?,
        contentType: String?,
        referer: String?,
        userAgent: String?,
        cookies: String?,
        subtitles: [SubtitleTrack]?,
        audioTracks: [AudioTrackSource]?,
        duration: Double?,
        resolution: String?,
        deviceId: String?,
        deviceName: String?,
        inlineManifest: String?,
        inlineAudioManifest: String?,
        audioBaseURL: String?,
        audioPlaylistURL: String?,
        pageMeta: PageMetadataHint? = nil
    ) {
        self.url = url
        self.title = title
        self.artworkURL = artworkURL
        self.contentType = contentType
        self.referer = referer
        self.userAgent = userAgent
        self.cookies = cookies
        self.subtitles = subtitles
        self.audioTracks = audioTracks
        self.duration = duration
        self.resolution = resolution
        self.deviceId = deviceId
        self.deviceName = deviceName
        self.inlineManifest = inlineManifest
        self.inlineAudioManifest = inlineAudioManifest
        self.audioBaseURL = audioBaseURL
        self.audioPlaylistURL = audioPlaylistURL
        self.pageMeta = pageMeta
    }

    var wantsLocalPlayback: Bool {
        deviceId == Self.localDeviceId
    }

    func withTargetDevice(id: String?, name: String?) -> CastPayload {
        CastPayload(
            url: url,
            title: title,
            artworkURL: artworkURL,
            contentType: contentType,
            referer: referer,
            userAgent: userAgent,
            cookies: cookies,
            subtitles: subtitles,
            audioTracks: audioTracks,
            duration: duration,
            resolution: resolution,
            deviceId: id,
            deviceName: name,
            inlineManifest: inlineManifest,
            inlineAudioManifest: inlineAudioManifest,
            audioBaseURL: audioBaseURL,
            audioPlaylistURL: audioPlaylistURL,
            pageMeta: pageMeta
        )
    }

    /// Strips sensitive browser cookies before sharing a stream payload with other FaceTime participants.
    func strippedForSharePlay() -> CastPayload {
        CastPayload(
            url: url,
            title: title,
            artworkURL: artworkURL,
            contentType: contentType,
            referer: referer,
            userAgent: userAgent,
            cookies: nil,
            subtitles: subtitles,
            audioTracks: audioTracks,
            duration: duration,
            resolution: resolution,
            deviceId: deviceId,
            deviceName: deviceName,
            inlineManifest: inlineManifest,
            inlineAudioManifest: inlineAudioManifest,
            audioBaseURL: audioBaseURL,
            audioPlaylistURL: audioPlaylistURL,
            pageMeta: pageMeta
        )
    }

    var displayTitle: String {
        if let t = title?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty {
            return t
        }
        return URL(string: url)?.lastPathComponent ?? "Web Video"
    }

    var hostDomain: String {
        URL(string: url)?.host ?? ""
    }

    var inferredContentType: String {
        if let ct = contentType, !ct.isEmpty { return ct }
        let lower = url.lowercased()
        if lower.contains(".m3u8") { return "application/x-mpegurl" }
        if lower.contains(".mpd") { return "application/dash+xml" }
        if lower.contains(".webm") { return "video/webm" }
        if lower.contains(".mov") { return "video/quicktime" }
        return "video/mp4"
    }

    var isHLS: Bool {
        inferredContentType.lowercased().contains("mpegurl") || url.lowercased().contains(".m3u8")
    }

    var shouldUseProxyByDefault: Bool {
        if let inline = inlineManifest, !inline.isEmpty { return true }
        if isHLS { return true }
        if let ref = referer, !ref.isEmpty { return true }
        if let ck = cookies, !ck.isEmpty { return true }
        return false
    }

    static func decodeBase64URL(_ encoded: String) -> CastPayload? {
        guard let data = decodeRawBase64URL(encoded) else { return nil }
        return try? JSONDecoder().decode(CastPayload.self, from: data)
    }

    static func decodeDeflateBase64URL(_ encoded: String) -> CastPayload? {
        guard let compressed = decodeRawBase64URL(encoded), !compressed.isEmpty else { return nil }
        let maxOutputSize = 1024 * 1024 // 1 MB max safety cap
        var dst = Data(count: maxOutputSize)
        let decodedSize = compressed.withUnsafeBytes { srcPtr -> Int in
            guard let srcBase = srcPtr.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return dst.withUnsafeMutableBytes { dstPtr -> Int in
                guard let dstBase = dstPtr.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(
                    dstBase,
                    maxOutputSize,
                    srcBase,
                    compressed.count,
                    nil,
                    COMPRESSION_ZLIB
                )
            }
        }
        guard decodedSize > 0 else { return nil }
        dst.count = decodedSize
        return try? JSONDecoder().decode(CastPayload.self, from: dst)
    }

    private static func decodeRawBase64URL(_ encoded: String) -> Data? {
        var b64 = encoded
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = b64.count % 4
        if rem > 0 {
            b64 += String(repeating: "=", count: 4 - rem)
        }
        return Data(base64Encoded: b64)
    }
}

struct CastDevice: Identifiable, Hashable {
    let id: String
    let name: String
    let model: String
    let endpoint: NWEndpoint
    let supportsVideo: Bool

    init(id: String, name: String, model: String, endpoint: NWEndpoint, supportsVideo: Bool = true) {
        self.id = id
        self.name = name
        self.model = model
        self.endpoint = endpoint
        self.supportsVideo = supportsVideo
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(id)
    }

    static func == (lhs: CastDevice, rhs: CastDevice) -> Bool {
        lhs.id == rhs.id && lhs.name == rhs.name && lhs.model == rhs.model && lhs.supportsVideo == rhs.supportsVideo
    }
}

enum CastPlayerState: String {
    case idle = "IDLE"
    case buffering = "BUFFERING"
    case playing = "PLAYING"
    case paused = "PAUSED"
    case loading = "LOADING"
    case unknown = "UNKNOWN"

    var displayLabel: String {
        switch self {
        case .idle: return "Idle"
        case .buffering: return "Buffering"
        case .playing: return "Playing"
        case .paused: return "Paused"
        case .loading: return "Loading"
        case .unknown: return "Connected"
        }
    }
}

struct CastMediaStatus {
    var mediaSessionId: Int = 0
    var playerState: CastPlayerState = .idle
    var currentTime: Double = 0
    var duration: Double = 0
    var volumeLevel: Double = 0.7
    var isMuted: Bool = false
    var activeTrackIds: [Int] = []
    var audioTracks: [CastAudioTrack] = []
    var idleReason: String?
}

struct CastHistoryItem: Codable, Identifiable, Hashable {
    var id: String { payload.url }
    let payload: CastPayload
    let timestamp: Date
}
