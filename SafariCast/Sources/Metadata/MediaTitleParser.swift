import Foundation

enum MediaTitleParser {

    /// Parses a `CastPayload` (title, referer URL, pageMeta, duration) into a clean search hint.
    static func parse(payload: CastPayload, actualDuration: Double? = nil) -> ParsedMediaHint {
        let rawTitle = payload.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hintMeta = payload.pageMeta
        let urlCandidates = [hintMeta?.canonicalURL, payload.referer, payload.url].compactMap { $0 }

        var externalIds = hintMeta?.externalIds ?? ExternalMediaIDs()
        for rawURL in urlCandidates {
            extractExternalIds(from: rawURL, into: &externalIds)
        }

        var season = hintMeta?.season
        var episode = hintMeta?.episode
        var year = hintMeta?.year

        // 1. Parse season / episode / year from title first
        let titleExtracted = extractSeasonEpisodeAndCleanTitle(rawTitle)
        if season == nil { season = titleExtracted.season }
        if episode == nil { episode = titleExtracted.episode }
        if year == nil { year = titleExtracted.year }

        // 2. Supplement missing season/episode (or fallback title slug) from URL path/query
        var urlSlugTitle = ""
        for rawURL in urlCandidates {
            let parsedURL = parseFromURL(rawURL)
            if season == nil { season = parsedURL.season }
            if episode == nil { episode = parsedURL.episode }
            if urlSlugTitle.isEmpty, let slug = parsedURL.slugTitle, !slug.isEmpty {
                urlSlugTitle = slug
            }
        }

        // 3. Choose cleanest title candidate
        var cleanTitle = hintMeta?.seriesName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if cleanTitle.isEmpty {
            cleanTitle = titleExtracted.cleanTitle
        } else {
            cleanTitle = cleanNoise(from: cleanTitle)
        }
        if cleanTitle.isEmpty || isGenericTitle(cleanTitle) {
            cleanTitle = urlSlugTitle
        }

        // 4. Classify media kind (anime vs tv vs movie)
        let effectiveDuration = actualDuration ?? payload.duration ?? 0
        let mediaKind = inferMediaKind(
            rawTitle: rawTitle,
            urls: urlCandidates,
            hintMeta: hintMeta,
            externalIds: externalIds,
            season: season,
            episode: episode,
            duration: effectiveDuration
        )

        return ParsedMediaHint(
            rawTitle: rawTitle,
            cleanTitle: cleanTitle,
            season: season,
            episode: episode,
            year: year,
            mediaKind: mediaKind,
            externalIds: externalIds
        )
    }

    // MARK: - Title Parsing

    private struct TitleExtraction {
        var cleanTitle: String
        var season: Int?
        var episode: Int?
        var year: Int?
    }

    private static func extractSeasonEpisodeAndCleanTitle(_ raw: String) -> TitleExtraction {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return TitleExtraction(cleanTitle: "", season: nil, episode: nil, year: nil) }

        var season: Int?
        var episode: Int?
        var year: Int?

        // Strip trailing site suffix separated by " | ", " — ", " – ", or " - SiteName"
        if let range = s.range(of: #"\s+[|•·—–]\s+.*$"#, options: .regularExpression) {
            let left = String(s[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
            if left.count >= 2 { s = left }
        }
        // Strip leading "Watch " / "Stream "
        s = s.replacingOccurrences(of: #"^(?i)(?:watch|stream|play)\s+"#, with: "", options: .regularExpression)

        // Extract explicit S02E05 / S2 E5 / 2x05
        if let m = firstMatch(#"(?i)\bS(\d{1,2})\s*[\.\-_ ]*E(?:P)?(\d{1,4})\b"#, in: s) {
            season = Int(m[1])
            episode = Int(m[2])
            s = truncateBeforeOrRemove(m[0], in: s)
        } else if let m = firstMatch(#"(?i)\b(\d{1,2})x(\d{1,4})\b"#, in: s) {
            season = Int(m[1])
            episode = Int(m[2])
            s = truncateBeforeOrRemove(m[0], in: s)
        } else {
            // Separate Season N and Episode N
            if let sm = firstMatch(#"(?i)\b(?:season|series)\s*(\d{1,2})\b"#, in: s) {
                season = Int(sm[1])
                s = removeSubstring(sm[0], in: s)
            } else if let sm = firstMatch(#"(?i)\b(\d{1,2})(?:st|nd|rd|th)\s+season\b"#, in: s) {
                season = Int(sm[1])
                s = removeSubstring(sm[0], in: s)
            }
            if let em = firstMatch(#"(?i)\b(?:episode|ep\.?|e)\s*(\d{1,4})\b"#, in: s) {
                episode = Int(em[1])
                s = truncateBeforeOrRemove(em[0], in: s)
            } else if let em = firstMatch(#"\s+-\s+(\d{1,4})(?:\s|$|\(|\[)"#, in: s) {
                episode = Int(em[1])
                s = truncateBeforeOrRemove(em[0], in: s)
            }
        }

        // Extract year e.g. (2024)
        if let ym = firstMatch(#"[\(\[]\s*(19\d{2}|20\d{2})\s*[\)\]]"#, in: s) {
            year = Int(ym[1])
            s = removeSubstring(ym[0], in: s)
        }

        s = cleanNoise(from: s)
        return TitleExtraction(cleanTitle: s, season: season, episode: episode, year: year)
    }

    static func cleanNoise(from raw: String) -> String {
        var s = raw
        // Remove bracketed/parenthesized quality/language tags
        let noisePatterns = [
            #"(?i)[\(\[](?:sub|dub|subbed|dubbed|eng\s*sub|english\s*sub|english\s*dub|raw|uncensored|hd|fhd|4k|1080p|720p|480p|tv|ova|bd|web-?dl|h\.?264|x264|x265|hevc)[^\)\]]*[\)\]]"#,
            #"(?i)\b(?:online\s+free|free\s+online|watch\s+online|full\s+episode|full\s+movie|english\s+sub(?:bed)?|english\s+dub(?:bed)?|eng\s*sub|sub\s*/\s*dub|subbed|dubbed|1080p|720p|480p|hd\s+free)\b"#,
            #"(?i)\s+-\s+(?:watch|stream|anime|episode|season|free|hd|online).*$"#
        ]
        for pat in noisePatterns {
            s = s.replacingOccurrences(of: pat, with: " ", options: .regularExpression)
        }
        // Collapse whitespace and trim stray punctuation
        s = s.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        s = s.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "-–—:|•·")))
        return s
    }

    // MARK: - URL Parsing

    private struct URLExtraction {
        var season: Int?
        var episode: Int?
        var slugTitle: String?
    }

    private static func parseFromURL(_ rawURL: String) -> URLExtraction {
        guard let url = URL(string: rawURL) else { return URLExtraction() }
        let path = url.path
        var season: Int?
        var episode: Int?
        var slugTitle: String?

        // Check query params: ?ep=12, ?episode=12, ?season=2
        if let comps = URLComponents(url: url, resolvingAgainstBaseURL: false),
           let items = comps.queryItems {
            for item in items {
                let k = item.name.lowercased()
                let v = item.value ?? ""
                if (k == "ep" || k == "episode" || k == "e"), let n = Int(v), n > 0, n < 5000 {
                    episode = n
                } else if (k == "s" || k == "season"), let n = Int(v), n > 0, n < 100 {
                    season = n
                }
            }
        }

        // Common path patterns:
        // /anime/<slug-or-id>/<season>/<episode>
        if let m = firstMatch(#"(?i)/(?:anime|tv|series|show|watch)/([^/]+)/(\d{1,2})/(\d{1,4})(?:/|$)"#, in: path) {
            if season == nil { season = Int(m[2]) }
            if episode == nil { episode = Int(m[3]) }
            let candidateSlug = m[1]
            if Int(candidateSlug) == nil {
                slugTitle = humanizeSlug(candidateSlug)
            }
        }
        // /season-2/episode-14 or /s02e14
        if season == nil, let m = firstMatch(#"(?i)(?:season|s)[-_ ]?(\d{1,2})\b"#, in: path) {
            season = Int(m[1])
        }
        if episode == nil, let m = firstMatch(#"(?i)(?:episode|ep)[-_ ]?(\d{1,4})\b"#, in: path) {
            episode = Int(m[1])
        }

        // Fallback slug from longest non-numeric path component
        if slugTitle == nil {
            let comps = path.split(separator: "/").map(String.init)
            let ignored: Set<String> = ["watch", "anime", "tv", "series", "show", "movie", "movies", "episode", "episodes", "season", "stream", "video", "embed", "player", "en", "v1", "v2"]
            for comp in comps {
                let lower = comp.lowercased()
                if ignored.contains(lower) || Int(comp) != nil || comp.count < 3 { continue }
                if lower.hasSuffix(".m3u8") || lower.hasSuffix(".mp4") || lower.hasSuffix(".html") { continue }
                let stripped = lower.replacingOccurrences(of: #"-(?:episode|ep)-?\d+.*$"#, with: "", options: .regularExpression)
                    .replacingOccurrences(of: #"-[a-z0-9]{4,8}$"#, with: "", options: .regularExpression)
                let h = humanizeSlug(stripped)
                if h.count >= 3 {
                    slugTitle = h
                    break
                }
            }
        }

        return URLExtraction(season: season, episode: episode, slugTitle: slugTitle)
    }

    private static func humanizeSlug(_ slug: String) -> String {
        let decoded = slug.removingPercentEncoding ?? slug
        let cleaned = decoded
            .replacingOccurrences(of: #"[-_+]+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return cleanNoise(from: cleaned)
    }

    private static func extractExternalIds(from rawURL: String, into ids: inout ExternalMediaIDs) {
        if ids.imdbId == nil, let m = firstMatch(#"(?i)imdb\.com/title/(tt\d{6,10})"#, in: rawURL) {
            ids.imdbId = m[1].lowercased()
        }
        if ids.malId == nil, let m = firstMatch(#"(?i)myanimelist\.net/anime/(\d+)"#, in: rawURL) {
            ids.malId = Int(m[1])
        }
        if ids.aniListId == nil, let m = firstMatch(#"(?i)anilist\.co/anime/(\d+)"#, in: rawURL) {
            ids.aniListId = Int(m[1])
        }
    }

    private static func inferMediaKind(
        rawTitle: String,
        urls: [String],
        hintMeta: PageMetadataHint?,
        externalIds: ExternalMediaIDs,
        season: Int?,
        episode: Int?,
        duration: Double
    ) -> MediaKindHint {
        if externalIds.malId != nil || externalIds.aniListId != nil {
            return .anime
        }
        let joined = ([rawTitle] + urls).joined(separator: " ").lowercased()
        let hasAnimeCue = joined.contains("/anime") ||
            joined.contains("crunchyroll") ||
            joined.contains("sub/dub") ||
            joined.contains("eng sub") ||
            joined.contains("english sub") ||
            joined.contains("subbed") ||
            joined.contains("dubbed") ||
            joined.contains("anilist") ||
            joined.contains("myanimelist")
        if hasAnimeCue {
            return .anime
        }
        if let mt = hintMeta?.mediaType?.lowercased() {
            if mt == "movie" { return .movie }
            if mt == "tv" || mt == "series" { return .tv }
        }
        if externalIds.imdbId != nil {
            return (episode != nil || season != nil) ? .tv : .movie
        }
        if season != nil && episode != nil {
            // Typical anime episode is ~20–27 min; TV dramas are ~38–65 min, sitcoms ~22 min
            return .tv
        }
        if episode != nil {
            if duration > 900 && duration < 1900 {
                return .anime
            }
            return .tv
        }
        if duration >= 3900 {
            return .movie
        }
        return .unknown
    }

    private static func isGenericTitle(_ title: String) -> Bool {
        let lower = title.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let generic: Set<String> = ["web video", "video", "player", "embed", "stream", "index", "playlist", "master", "home"]
        return generic.contains(lower) || lower.count < 2
    }

    // MARK: - Chapter & WebVTT Classification (Provider-Agnostic)

    /// Classifies chapter titles (from player JSON or WebVTT chapter tracks) into skippable segment kinds.
    /// Applies a 35–125s duration guard on generic "intro" titles to avoid skipping story cold-opens.
    static func classifyChapterTitle(_ rawTitle: String, duration: Double) -> SkipSegmentKind? {
        let t = rawTitle.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty else { return nil }
        let has: (String...) -> Bool = { words in words.contains { t.contains($0) } }
        let hasWord: (String) -> Bool = { word in
            t.range(of: "(^|[^a-z])\(word)([^a-z]|$)", options: .regularExpression) != nil
        }

        if has("opening", "theme") || hasWord("op") {
            return .opening
        }
        if has("outro", "closing", "credits", "credit", "ending") || hasWord("ed") {
            return .ending
        }
        if has("intro") {
            if duration >= 35 && duration <= 125 {
                return .opening
            }
            return nil
        }
        if has("recap", "previously") && !t.contains("prologue") {
            return .recap
        }
        if has("next episode", "on the next", "preview", "to be continued") {
            return .preview
        }
        if has("post-credit", "post credit", "after credit") {
            return .postCredits
        }
        return nil
    }

    /// Parses a WebVTT chapter track (`<track kind="chapters">`) into classified `SkipSegment`s.
    static func parseWebVTTChapters(_ vtt: String) -> [SkipSegment] {
        let normalized = vtt
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let blocks = normalized.components(separatedBy: "\n\n")
        var segments: [SkipSegment] = []

        for block in blocks {
            let lines = block
                .components(separatedBy: "\n")
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            guard let arrowIdx = lines.firstIndex(where: { $0.contains("-->") }) else { continue }
            let timingLine = lines[arrowIdx]
            let parts = timingLine.components(separatedBy: "-->")
            guard parts.count == 2,
                  let start = parseVTTTimestamp(parts[0]),
                  let end = parseVTTTimestamp(parts[1]),
                  end > start else { continue }

            let title = lines.dropFirst(arrowIdx + 1).joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
            if let kind = classifyChapterTitle(title, duration: end - start) {
                let seg = SkipSegment(
                    kind: kind,
                    startTime: start,
                    endTime: end,
                    title: title,
                    source: .webVTTChapters,
                    confidence: 0.95,
                    providerEpisodeLength: nil
                )
                if seg.isValid {
                    segments.append(seg)
                }
            }
        }

        return segments
    }

    static func parseVTTTimestamp(_ raw: String) -> Double? {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: " ").first.map(String.init) ?? ""
        let clean = token.replacingOccurrences(of: ",", with: ".")
        let parts = clean.split(separator: ":")
        switch parts.count {
        case 2:
            guard let m = Double(parts[0]), let s = Double(parts[1]) else { return nil }
            return m * 60 + s
        case 3:
            guard let h = Double(parts[0]), let m = Double(parts[1]), let s = Double(parts[2]) else { return nil }
            return h * 3600 + m * 60 + s
        default:
            return nil
        }
    }

    // MARK: - Title Fuzzy Similarity

    static func normalizeForCompare(_ s: String) -> String {
        let folded = s.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
        let alnum = folded.replacingOccurrences(of: #"[^a-z0-9\s]+"#, with: " ", options: .regularExpression)
        return alnum.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func titleSimilarity(_ a: String, _ b: String) -> Double {
        let na = normalizeForCompare(a)
        let nb = normalizeForCompare(b)
        guard !na.isEmpty, !nb.isEmpty else { return 0 }
        if na == nb { return 1.0 }
        if na.contains(nb) || nb.contains(na) {
            let ratio = Double(min(na.count, nb.count)) / Double(max(na.count, nb.count))
            return 0.72 + 0.25 * ratio
        }
        let ta = Set(na.split(separator: " ").map(String.init))
        let tb = Set(nb.split(separator: " ").map(String.init))
        let intersection = Double(ta.intersection(tb).count)
        let union = Double(ta.union(tb).count)
        let jaccard = union > 0 ? (intersection / union) : 0
        let lev = 1.0 - (Double(levenshtein(Array(na), Array(nb))) / Double(max(na.count, nb.count)))
        return max(jaccard * 0.95, 0.55 * jaccard + 0.45 * max(0, lev))
    }

    private static func levenshtein(_ a: [Character], _ b: [Character]) -> Int {
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        if max(a.count, b.count) > 80 { return abs(a.count - b.count) + 20 }
        var prev = Array(0...b.count)
        var curr = Array(repeating: 0, count: b.count + 1)
        for i in 1...a.count {
            curr[0] = i
            for j in 1...b.count {
                let cost = a[i - 1] == b[j - 1] ? 0 : 1
                curr[j] = min(prev[j] + 1, curr[j - 1] + 1, prev[j - 1] + cost)
            }
            swap(&prev, &curr)
        }
        return prev[b.count]
    }

    // MARK: - Regex Helpers

    private static func firstMatch(_ pattern: String, in text: String) -> [String]? {
        guard let re = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
        let ns = text as NSString
        guard let m = re.firstMatch(in: text, options: [], range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        var out: [String] = []
        for idx in 0..<m.numberOfRanges {
            let r = m.range(at: idx)
            out.append(r.location != NSNotFound ? ns.substring(with: r) : "")
        }
        return out
    }

    private static func truncateBeforeOrRemove(_ match: String, in text: String) -> String {
        guard let r = text.range(of: match) else { return text }
        let prefix = String(text[..<r.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        if prefix.count >= 2 {
            return prefix
        }
        return removeSubstring(match, in: text)
    }

    private static func removeSubstring(_ sub: String, in text: String) -> String {
        text.replacingOccurrences(of: sub, with: " ")
    }
}
