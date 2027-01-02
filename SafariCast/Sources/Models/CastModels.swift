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

struct VideoQualityTrack: Codable, Identifiable, Hashable {
    var id: String { url }
    let url: String
    let label: String
    let width: Int?
    let height: Int?
    let bandwidth: Int?
    let inlineManifest: String?

    var detailText: String? {
        var parts: [String] = []
        if let w = width, let h = height, w > 0, h > 0 {
            parts.append("\(w)×\(h)")
        }
        if let bw = bandwidth, bw > 0 {
            let mbps = Double(bw) / 1_000_000.0
            parts.append(mbps >= 1.0 ? String(format: "%.1f Mbps", mbps) : "\(bw / 1000) kbps")
        }
        return parts.isEmpty ? nil : parts.joined(separator: " • ")
    }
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
    let qualityTracks: [VideoQualityTrack]?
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
        qualityTracks: [VideoQualityTrack]? = nil,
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
        self.qualityTracks = qualityTracks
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
            qualityTracks: qualityTracks,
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

    /// Switches the active video stream to a different quality tier while preserving cached inline manifests
    /// across all tiers so switching up and down remains lossless even on IP-locked hosts.
    func withSelectedQuality(_ target: VideoQualityTrack) -> CastPayload {
        let currentBase = url.components(separatedBy: "#").first ?? url
        let targetBase = target.url.components(separatedBy: "#").first ?? target.url
        let nextInline: String? = (targetBase == currentBase)
            ? (inlineManifest ?? target.inlineManifest)
            : target.inlineManifest

        let updatedTracks: [VideoQualityTrack]? = qualityTracks?.map { item in
            let itemBase = item.url.components(separatedBy: "#").first ?? item.url
            if itemBase == targetBase {
                // Active track's manifest lives in top-level inlineManifest to avoid duplicating it
                return VideoQualityTrack(
                    url: item.url,
                    label: item.label,
                    width: item.width,
                    height: item.height,
                    bandwidth: item.bandwidth,
                    inlineManifest: nil
                )
            }
            if itemBase == currentBase, let outgoing = inlineManifest, !outgoing.isEmpty, (item.inlineManifest?.isEmpty ?? true) {
                return VideoQualityTrack(
                    url: item.url,
                    label: item.label,
                    width: item.width,
                    height: item.height,
                    bandwidth: item.bandwidth,
                    inlineManifest: outgoing
                )
            }
            return item
        }

        let targetLower = target.url.lowercased()
        let nextContentType: String?
        if targetLower.contains(".m3u8") {
            nextContentType = "application/x-mpegurl"
        } else if targetLower.contains(".mpd") {
            nextContentType = "application/dash+xml"
        } else if targetLower.contains(".webm") {
            nextContentType = "video/webm"
        } else if targetLower.contains(".mov") {
            nextContentType = "video/quicktime"
        } else if targetLower.contains(".mp4") {
            nextContentType = "video/mp4"
        } else {
            nextContentType = contentType
        }

        return CastPayload(
            url: target.url,
            title: title,
            artworkURL: artworkURL,
            contentType: nextContentType,
            referer: referer,
            userAgent: userAgent,
            cookies: cookies,
            subtitles: subtitles,
            audioTracks: audioTracks,
            qualityTracks: updatedTracks,
            duration: duration,
            resolution: target.label,
            deviceId: deviceId,
            deviceName: deviceName,
            inlineManifest: nextInline,
            inlineAudioManifest: inlineAudioManifest,
            audioBaseURL: audioBaseURL,
            audioPlaylistURL: audioPlaylistURL,
            pageMeta: pageMeta
        )
    }

    /// Strips large ephemeral inline manifests before saving to UserDefaults history (4 MB iOS plist cap).
    func strippedInlineManifestsForPersistence() -> CastPayload {
        let lightAudioTracks = audioTracks?.map {
            AudioTrackSource(url: $0.url, label: $0.label, language: $0.language, inlineManifest: nil)
        }
        let lightQualityTracks = qualityTracks?.map {
            VideoQualityTrack(url: $0.url, label: $0.label, width: $0.width, height: $0.height, bandwidth: $0.bandwidth, inlineManifest: nil)
        }
        return CastPayload(
            url: url,
            title: title,
            artworkURL: artworkURL,
            contentType: contentType,
            referer: referer,
            userAgent: userAgent,
            cookies: cookies,
            subtitles: subtitles,
            audioTracks: lightAudioTracks,
            qualityTracks: lightQualityTracks,
            duration: duration,
            resolution: resolution,
            deviceId: deviceId,
            deviceName: deviceName,
            inlineManifest: nil,
            inlineAudioManifest: nil,
            audioBaseURL: audioBaseURL,
            audioPlaylistURL: audioPlaylistURL,
            pageMeta: pageMeta
        )
    }

    /// Strips sensitive browser cookies and bulky inactive quality manifests before sharing over FaceTime SharePlay.
    func strippedForSharePlay() -> CastPayload {
        let lightQualityTracks = qualityTracks?.map {
            VideoQualityTrack(url: $0.url, label: $0.label, width: $0.width, height: $0.height, bandwidth: $0.bandwidth, inlineManifest: nil)
        }
        return CastPayload(
            url: url,
            title: title,
            artworkURL: artworkURL,
            contentType: contentType,
            referer: referer,
            userAgent: userAgent,
            cookies: nil,
            subtitles: subtitles,
            audioTracks: audioTracks,
            qualityTracks: lightQualityTracks,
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
        let maxOutputSize = 4 * 1024 * 1024 // 4 MB max safety cap (supports 3-4h multi-dub VOD inline manifests)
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
        guard decodedSize > 0, decodedSize < maxOutputSize else { return nil }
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

    /// True for Cast smart displays (e.g. Nest Hub / Home Hub), which are not Google TVs.
    var isSmartDisplay: Bool {
        let lower = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return lower.contains("nest hub") || lower.contains("home hub") || lower.contains("smart display")
    }

    /// True when the receiver is a Google TV / Android TV television or streaming box
    /// rather than a classic Chromecast dongle, smart display, or audio-only Cast speaker.
    var isGoogleTV: Bool {
        guard supportsVideo else { return false }
        let lower = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        if isSmartDisplay { return false }

        if lower.contains("google tv") || lower.contains("googletv") ||
            lower.contains("android tv") || lower.contains("androidtv") ||
            lower.contains("tv streamer") || lower.contains("chromecast hd") ||
            lower.contains("bravia") || lower.contains("shield") {
            return true
        }

        if lower.contains("chromecast") || lower == "google cast" || lower.contains("eureka") {
            return false
        }

        return true
    }

    var volumeProfile: CastVolumeProfile {
        isGoogleTV ? .googleTV : .chromecast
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

enum CastVolumeProfile: Equatable {
    /// Classic Chromecasts (Ultra, Gen 1–3), smart displays, and Cast speakers:
    /// bidirectional iOS <-> Cast volume sync with ~5% UI button steps aligned to receiver stepInterval.
    case chromecast
    /// Google TV / Android TV televisions and boxes:
    /// discrete +1% / -1% (or 1 native TV step if coarser than 1%) relative volume stepping
    /// for both in-app remote buttons and hardware volume buttons, without 5% jumps or 1:1 iOS slider sync.
    case googleTV
}

enum CastVolumeControlType: String, Equatable {
    case master = "master"
    case attenuation = "attenuation"
    case fixed = "fixed"
    case unknown = "unknown"

    var isAdjustable: Bool {
        self != .fixed
    }
}

struct CastVolumeStatus: Equatable {
    var level: Double = 0.7
    var isMuted: Bool = false
    var stepInterval: Double = 0.05
    var controlType: CastVolumeControlType = .unknown
    /// True once at least one `RECEIVER_STATUS` volume block has arrived on the current connection.
    var isKnown: Bool = false
    /// CastV2 `requestId` of the `RECEIVER_STATUS` message (`0` for unsolicited broadcasts).
    var requestId: Int = 0
    /// True when the receiver explicitly included `stepInterval` in `RECEIVER_STATUS.volume`.
    var hasReportedStepInterval: Bool = true

    /// Cleans IEEE-754 Float32-widened-to-Double noise emitted by Cast receivers
    /// (e.g. `0.6000000238418579` -> `0.6`, `0.23999999463558197` -> `0.24`)
    /// while preserving exact fractional levels like `0.5625` (9/16).
    static func cleanFloat32Noise(_ raw: Double) -> Double {
        let clamped = min(1.0, max(0.0, raw.isFinite ? raw : 0.0))
        return (clamped * 10_000).rounded() / 10_000
    }

    /// Normalizes a receiver's reported `stepInterval` (e.g. `0.009999999776482582` -> `0.01`,
    /// `0.03999999910593033` -> `0.04`, `0.05000000074505806` -> `0.05`).
    static func normalizedStepInterval(_ raw: Double?) -> Double {
        guard let raw, raw.isFinite, raw >= 0.005, raw <= 0.25 else {
            return 0.05
        }
        let inv = 1.0 / raw
        let nearestInt = inv.rounded()
        if nearestInt >= 4 && nearestInt <= 200 && abs(inv - nearestInt) < 0.02 {
            return 1.0 / nearestInt
        }
        return cleanFloat32Noise(raw)
    }

    /// Quantizes a desired volume level to the receiver's discrete step grid.
    static func quantize(_ level: Double, stepInterval: Double) -> Double {
        let clamped = min(1.0, max(0.0, level.isFinite ? level : 0.0))
        let step = normalizedStepInterval(stepInterval)
        let steps = (clamped / step).rounded()
        let snapped = min(1.0, max(0.0, steps * step))
        return cleanFloat32Noise(snapped)
    }

    /// Step increment used for remote volume up/down controls:
    /// - Google TV: 1% (`0.01`) per press, or 1 native TV step if the TV's `stepInterval` is coarser
    ///   (e.g. `0.01` on 100-step BRAVIA / Google TV, `0.04` on 25-step Google TV).
    /// - Chromecast / speakers: ~5% aligned cleanly to the receiver's step grid
    ///   (e.g. `0.05` on 20-step Ultra, `0.04` on 25-step Chromecast, `0.06` on 50-step Nest Audio).
    static func uiButtonStep(for stepInterval: Double, profile: CastVolumeProfile = .chromecast) -> Double {
        let step = normalizedStepInterval(stepInterval)
        switch profile {
        case .googleTV:
            if step >= 0.01 {
                return step
            }
            let multiple = max(1.0, (0.01 / step).rounded())
            return cleanFloat32Noise(min(0.2, multiple * step))
        case .chromecast:
            if step >= 0.04 {
                return step
            }
            let multiple = max(1.0, (0.05 / step).rounded())
            return cleanFloat32Noise(min(0.2, multiple * step))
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
    var volumeStepInterval: Double = 0.05
    var volumeControlType: CastVolumeControlType = .unknown
    var hasReceivedVolume: Bool = false
    var activeTrackIds: [Int] = []
    var audioTracks: [CastAudioTrack] = []
    var idleReason: String?
}

struct CastHistoryItem: Codable, Identifiable, Hashable {
    var id: String { payload.url }
    let payload: CastPayload
    let timestamp: Date
}
