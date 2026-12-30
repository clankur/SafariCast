import Foundation

/// Provider-agnostic metadata & skip-timestamp lookup actor.
/// Waterfall:
///   Tier 0: Embedded player JSON segments + WebVTT chapter tracks (zero drift, zero external calls)
///   Tier 1: Free zero-API-key identity resolution (AniList GraphQL + Jikan fallback for Anime; TVMaze + Cinemeta for TV/Movies)
///   Tier 2: Free zero-API-key skip segment databases (AniSkip v2 for Anime; IntroDB for TV/Movies)
///   Tier 3: Local ASS/SSA subtitle style heuristics (merged in SkipPlaybackEngine)
actor MetadataLookupService {
    static let shared = MetadataLookupService()

    private struct CacheEntry: Codable {
        let metadata: ResolvedMediaMetadata?
        let cachedAt: Date
        let isNegative: Bool
    }

    private let session: URLSession
    private var cache: [String: CacheEntry] = [:]
    private var cacheLoaded = false
    private let hitTTL: TimeInterval = 7 * 24 * 3600
    private let negativeTTL: TimeInterval = 6 * 3600
    private let cacheFileURL: URL?

    init() {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 8
        cfg.timeoutIntervalForResource = 12
        cfg.httpAdditionalHeaders = [
            "Accept": "application/json",
            "User-Agent": "SafariCast/1.3 (iOS)"
        ]
        self.session = URLSession(configuration: cfg)

        if let cachesDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first {
            let dir = cachesDir.appendingPathComponent("SafariCast", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.cacheFileURL = dir.appendingPathComponent("skip_metadata_cache_v1.json")
        } else {
            self.cacheFileURL = nil
        }
    }

    // MARK: - Primary Resolution Waterfall

    func resolve(
        payload: CastPayload,
        actualDuration: Double?,
        allowExternalLookup: Bool,
        log: (@Sendable (String) -> Void)? = nil
    ) async -> (hint: ParsedMediaHint, metadata: ResolvedMediaMetadata?) {
        loadCacheIfNeeded()

        let hint = MediaTitleParser.parse(payload: payload, actualDuration: actualDuration)
        var collectedSegments: [SkipSegment] = []

        // Tier 0A: Embedded player skip JSON (from detector_main.js)
        if let embedded = payload.pageMeta?.embeddedSegments, !embedded.isEmpty {
            for item in embedded {
                if let kind = mapEmbeddedKind(item.kind) {
                    let seg = SkipSegment(
                        kind: kind,
                        startTime: item.start,
                        endTime: item.end,
                        title: item.title,
                        source: .embeddedPlayer,
                        confidence: 0.98,
                        providerEpisodeLength: actualDuration ?? payload.duration
                    )
                    if seg.isValid {
                        collectedSegments.append(seg)
                    }
                }
            }
            if !collectedSegments.isEmpty {
                log?("[Skip] Tier 0 embedded player segments: \(collectedSegments.count)")
            }
        }

        // Tier 0B: WebVTT chapter track (<track kind="chapters">)
        if let chapterURLStr = payload.pageMeta?.chapterTrackURL,
           !chapterURLStr.isEmpty,
           !LocalMediaProxy.isPrivateLANURL(chapterURLStr),
           let chapterURL = URL(string: chapterURLStr) {
            if let vttText = await fetchText(url: chapterURL, referer: payload.referer) {
                let parsed = MediaTitleParser.parseWebVTTChapters(vttText)
                if !parsed.isEmpty {
                    collectedSegments.append(contentsOf: parsed)
                    log?("[Skip] Tier 0 WebVTT chapters: \(parsed.count)")
                }
            }
        }

        let hasBothOpEd = collectedSegments.contains { $0.kind == .opening } &&
            collectedSegments.contains { $0.kind == .ending }

        // If Tier 0 already gave us exact opening + ending, no external API call needed!
        if hasBothOpEd {
            let merged = Self.mergeAndCalibrate(
                segments: collectedSegments,
                actualDuration: actualDuration ?? payload.duration,
                subtitleHeuristics: []
            )
            let resolved = ResolvedMediaMetadata(
                canonicalTitle: hint.cleanTitle.isEmpty ? payload.displayTitle : hint.cleanTitle,
                season: hint.season,
                episode: hint.episode,
                year: hint.year,
                mediaKind: hint.mediaKind,
                artworkURL: payload.artworkURL,
                externalIds: hint.externalIds,
                segments: merged,
                matchConfidence: 0.98,
                providerName: merged.first?.source.displayName ?? "Player"
            )
            return (hint, resolved)
        }

        // External lookup gate (respect user setting + private LAN privacy)
        guard allowExternalLookup else {
            if !collectedSegments.isEmpty {
                let merged = Self.mergeAndCalibrate(
                    segments: collectedSegments,
                    actualDuration: actualDuration ?? payload.duration,
                    subtitleHeuristics: []
                )
                let resolved = ResolvedMediaMetadata(
                    canonicalTitle: hint.cleanTitle.isEmpty ? payload.displayTitle : hint.cleanTitle,
                    season: hint.season,
                    episode: hint.episode,
                    year: hint.year,
                    mediaKind: hint.mediaKind,
                    artworkURL: payload.artworkURL,
                    externalIds: hint.externalIds,
                    segments: merged,
                    matchConfidence: 0.95,
                    providerName: merged.first?.source.displayName ?? "Player"
                )
                return (hint, resolved)
            }
            return (hint, nil)
        }

        // Check cache first
        let cacheKey = makeCacheKey(hint: hint)
        if let cached = lookupCache(key: cacheKey) {
            if let meta = cached.metadata {
                let merged = Self.mergeAndCalibrate(
                    segments: collectedSegments + meta.segments,
                    actualDuration: actualDuration ?? payload.duration,
                    subtitleHeuristics: []
                )
                var updated = meta
                updated.segments = merged
                log?("[Skip] Cache hit: \(updated.displaySubtitle) (\(merged.count) segments)")
                return (hint, updated)
            } else if !collectedSegments.isEmpty {
                let merged = Self.mergeAndCalibrate(
                    segments: collectedSegments,
                    actualDuration: actualDuration ?? payload.duration,
                    subtitleHeuristics: []
                )
                let partial = ResolvedMediaMetadata(
                    canonicalTitle: hint.cleanTitle.isEmpty ? payload.displayTitle : hint.cleanTitle,
                    season: hint.season,
                    episode: hint.episode,
                    year: hint.year,
                    mediaKind: hint.mediaKind,
                    artworkURL: payload.artworkURL,
                    externalIds: hint.externalIds,
                    segments: merged,
                    matchConfidence: 0.95,
                    providerName: merged.first?.source.displayName ?? "Player"
                )
                return (hint, partial)
            } else {
                return (hint, nil)
            }
        }

        // Tier 1 + Tier 2: External resolution
        let duration = actualDuration ?? payload.duration ?? 0
        var externalResult: ResolvedMediaMetadata?

        switch hint.mediaKind {
        case .anime:
            externalResult = await resolveAnime(hint: hint, duration: duration, log: log)
            if externalResult == nil && hint.season != nil && hint.episode != nil {
                externalResult = await resolveTVOrMovie(hint: hint, isMovie: false, log: log)
            }
        case .tv:
            externalResult = await resolveTVOrMovie(hint: hint, isMovie: false, log: log)
            if externalResult == nil {
                externalResult = await resolveAnime(hint: hint, duration: duration, log: log)
            }
        case .movie:
            externalResult = await resolveTVOrMovie(hint: hint, isMovie: true, log: log)
        case .unknown:
            if hint.episode != nil {
                // Ambiguous episodic title: try Anime first if short (~<32 min), else TV first
                if duration > 0 && duration < 1950 {
                    externalResult = await resolveAnime(hint: hint, duration: duration, log: log)
                    if externalResult == nil {
                        externalResult = await resolveTVOrMovie(hint: hint, isMovie: false, log: log)
                    }
                } else {
                    externalResult = await resolveTVOrMovie(hint: hint, isMovie: false, log: log)
                    if externalResult == nil {
                        externalResult = await resolveAnime(hint: hint, duration: duration, log: log)
                    }
                }
            } else if duration >= 3600 {
                externalResult = await resolveTVOrMovie(hint: hint, isMovie: true, log: log)
            }
        }

        // Store in cache (both positive & negative to respect public API rate limits)
        if !cacheKey.isEmpty {
            storeCache(key: cacheKey, metadata: externalResult)
        }

        if var ext = externalResult {
            let merged = Self.mergeAndCalibrate(
                segments: collectedSegments + ext.segments,
                actualDuration: actualDuration ?? payload.duration,
                subtitleHeuristics: []
            )
            ext.segments = merged
            log?("[Skip] Resolved: \(ext.displaySubtitle) (\(merged.count) segment(s))")
            return (hint, ext)
        }

        if !collectedSegments.isEmpty {
            let merged = Self.mergeAndCalibrate(
                segments: collectedSegments,
                actualDuration: actualDuration ?? payload.duration,
                subtitleHeuristics: []
            )
            let partial = ResolvedMediaMetadata(
                canonicalTitle: hint.cleanTitle.isEmpty ? payload.displayTitle : hint.cleanTitle,
                season: hint.season,
                episode: hint.episode,
                year: hint.year,
                mediaKind: hint.mediaKind,
                artworkURL: payload.artworkURL,
                externalIds: hint.externalIds,
                segments: merged,
                matchConfidence: 0.95,
                providerName: merged.first?.source.displayName ?? "Player"
            )
            return (hint, partial)
        }

        log?("[Skip] No external match for \"\(hint.summaryLabel)\"")
        return (hint, nil)
    }

    // MARK: - Manual Search & Candidate Resolution (Match Fixer Sheet)

    func searchCandidates(query: String) async -> [MetadataCandidate] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { return [] }

        async let animeTask = searchAniList(query: trimmed, season: nil, year: nil)
        async let tvTask = searchTVMaze(query: trimmed, year: nil)
        async let movieTask = searchCinemeta(query: trimmed, isMovie: true, year: nil)

        let anime = await animeTask
        let tv = await tvTask
        let movies = await movieTask

        var seen = Set<String>()
        var combined: [MetadataCandidate] = []
        for item in (anime + tv + movies).sorted(by: { $0.matchScore > $1.matchScore }) {
            let key = "\(item.mediaKind.rawValue)|\(item.externalIds.malId ?? 0)|\(item.externalIds.imdbId ?? item.title.lowercased())"
            if seen.insert(key).inserted {
                combined.append(item)
            }
        }
        return Array(combined.prefix(15))
    }

    func resolveCandidate(
        _ candidate: MetadataCandidate,
        season: Int?,
        episode: Int?,
        actualDuration: Double?,
        existingSegments: [SkipSegment] = []
    ) async -> ResolvedMediaMetadata {
        var fetched: [SkipSegment] = []
        var provider = candidate.providerName

        if candidate.mediaKind == .anime, let malId = candidate.externalIds.malId, let ep = episode, ep > 0 {
            fetched = await fetchAniSkip(malId: malId, episode: ep, episodeLength: actualDuration ?? 0)
            provider = "AniSkip"
        } else if let imdb = candidate.externalIds.imdbId, !imdb.isEmpty {
            let isMovie = candidate.mediaKind == .movie
            fetched = await fetchIntroDB(imdbId: imdb, season: season, episode: episode, isMovie: isMovie)
            provider = "IntroDB"
        }

        let merged = Self.mergeAndCalibrate(
            segments: existingSegments + fetched,
            actualDuration: actualDuration,
            subtitleHeuristics: []
        )

        return ResolvedMediaMetadata(
            canonicalTitle: candidate.title,
            season: season,
            episode: episode,
            year: candidate.year,
            mediaKind: candidate.mediaKind,
            artworkURL: candidate.artworkURL,
            externalIds: candidate.externalIds,
            segments: merged,
            matchConfidence: 1.0,
            providerName: fetched.isEmpty ? candidate.providerName : provider
        )
    }

    // MARK: - Anime Resolution (AniList GraphQL -> Jikan Fallback -> AniSkip v2)

    private func resolveAnime(
        hint: ParsedMediaHint,
        duration: Double,
        log: (@Sendable (String) -> Void)?
    ) async -> ResolvedMediaMetadata? {
        guard let episode = hint.episode, episode > 0 else { return nil }

        var chosen: MetadataCandidate?

        // Direct ID lookup if page already exposed AniList or MAL ID
        if let aniId = hint.externalIds.aniListId {
            chosen = await fetchAniListById(aniListId: aniId, malId: nil, targetSeason: hint.season)
        } else if let malId = hint.externalIds.malId {
            chosen = await fetchAniListById(aniListId: nil, malId: malId, targetSeason: hint.season)
            if chosen == nil {
                chosen = MetadataCandidate(
                    id: "mal-\(malId)",
                    title: hint.cleanTitle,
                    alternateTitle: nil,
                    year: hint.year,
                    mediaKind: .anime,
                    artworkURL: nil,
                    externalIds: ExternalMediaIDs(imdbId: nil, malId: malId, aniListId: nil),
                    episodeCount: nil,
                    matchScore: 0.95,
                    providerName: "MAL"
                )
            }
        }

        if chosen == nil, !hint.cleanTitle.isEmpty {
            let candidates = await searchAniList(query: hint.cleanTitle, season: hint.season, year: hint.year)
            if let top = candidates.first, top.matchScore >= 0.72 {
                chosen = top
            } else {
                // Jikan v4 fallback if AniList rate-limited or missed
                let jikan = await searchJikan(query: hint.cleanTitle, season: hint.season, year: hint.year)
                if let top = jikan.first, top.matchScore >= 0.72 {
                    chosen = top
                }
            }
        }

        guard let match = chosen, let malId = match.externalIds.malId else { return nil }

        let segments = await fetchAniSkip(malId: malId, episode: episode, episodeLength: duration)
        log?("[Skip] AniSkip mal=\(malId) ep=\(episode) -> \(segments.count) segment(s)")

        guard !segments.isEmpty else {
            // Still return resolved metadata (without segments) only if confidence is very high?
            // Return nil when no segments so TV fallback can still try if ambiguous, unless anime ID was explicit.
            if hint.externalIds.malId != nil || hint.externalIds.aniListId != nil {
                return ResolvedMediaMetadata(
                    canonicalTitle: match.title,
                    season: hint.season,
                    episode: episode,
                    year: match.year,
                    mediaKind: .anime,
                    artworkURL: match.artworkURL,
                    externalIds: match.externalIds,
                    segments: [],
                    matchConfidence: match.matchScore,
                    providerName: "AniList"
                )
            }
            return nil
        }

        return ResolvedMediaMetadata(
            canonicalTitle: match.title,
            season: hint.season,
            episode: episode,
            year: match.year,
            mediaKind: .anime,
            artworkURL: match.artworkURL,
            externalIds: match.externalIds,
            segments: segments,
            matchConfidence: match.matchScore,
            providerName: "AniSkip"
        )
    }

    private func fetchAniListById(aniListId: Int?, malId: Int?, targetSeason: Int?) async -> MetadataCandidate? {
        guard aniListId != nil || malId != nil else { return nil }
        let query = """
        query ($id: Int, $idMal: Int) {
          Media(id: $id, idMal: $idMal, type: ANIME) {
            id
            idMal
            title { romaji english native }
            episodes
            seasonYear
            coverImage { large }
            relations {
              edges {
                relationType
                node {
                  id
                  idMal
                  format
                  title { romaji english }
                  episodes
                  seasonYear
                  coverImage { large }
                }
              }
            }
          }
        }
        """
        var vars: [String: Any] = [:]
        if let aniListId { vars["id"] = aniListId }
        if let malId { vars["idMal"] = malId }
        guard let json = await postAniList(query: query, variables: vars),
              let data = json["data"] as? [String: Any],
              var media = data["Media"] as? [String: Any] else { return nil }

        // If user asked for Season 2+ via base AniList ID, walk TV SEQUEL chain once if needed
        if let targetSeason, targetSeason > 1, aniListId != nil {
            if let sequel = findDirectTVSequel(in: media) {
                media = sequel
            }
        }
        return parseAniListMedia(media, query: "", season: targetSeason, year: nil, forcedScore: 0.98)
    }

    private func searchAniList(query: String, season: Int?, year: Int?) async -> [MetadataCandidate] {
        let searchTerm = (season ?? 1) > 1 ? "\(query) Season \(season!)" : query
        let gql = """
        query ($search: String) {
          Page(perPage: 8) {
            media(search: $search, type: ANIME, sort: [SEARCH_MATCH, POPULARITY_DESC]) {
              id
              idMal
              format
              title { romaji english native }
              synonyms
              episodes
              seasonYear
              coverImage { large }
              relations {
                edges {
                  relationType
                  node {
                    id
                    idMal
                    format
                    title { romaji english }
                    episodes
                    seasonYear
                    coverImage { large }
                  }
                }
              }
            }
          }
        }
        """
        guard let json = await postAniList(query: gql, variables: ["search": searchTerm]),
              let data = json["data"] as? [String: Any],
              let page = data["Page"] as? [String: Any],
              let items = page["media"] as? [[String: Any]] else { return [] }

        var results = items.compactMap { parseAniListMedia($0, query: searchTerm, season: season, year: year) }

        // If we searched with "Season N" and didn't get a strong hit, retry base title and inspect SEQUEL relation
        if (season ?? 1) > 1, (results.first?.matchScore ?? 0) < 0.78 {
            if let baseJson = await postAniList(query: gql, variables: ["search": query]),
               let bData = baseJson["data"] as? [String: Any],
               let bPage = bData["Page"] as? [String: Any],
               let bItems = bPage["media"] as? [[String: Any]],
               let first = bItems.first,
               let sequel = findDirectTVSequel(in: first),
               let seqCand = parseAniListMedia(sequel, query: query, season: season, year: year, forcedScore: 0.86) {
                results.append(seqCand)
            }
        }

        return results.sorted { $0.matchScore > $1.matchScore }
    }

    private func findDirectTVSequel(in media: [String: Any]) -> [String: Any]? {
        guard let relations = media["relations"] as? [String: Any],
              let edges = relations["edges"] as? [[String: Any]] else { return nil }
        for edge in edges {
            guard (edge["relationType"] as? String) == "SEQUEL",
                  let node = edge["node"] as? [String: Any] else { continue }
            let fmt = (node["format"] as? String) ?? ""
            if fmt == "TV" || fmt == "TV_SHORT" || fmt == "ONA" {
                return node
            }
        }
        return nil
    }

    private func parseAniListMedia(
        _ media: [String: Any],
        query: String,
        season: Int?,
        year: Int?,
        forcedScore: Double? = nil
    ) -> MetadataCandidate? {
        guard let aniId = media["id"] as? Int else { return nil }
        let malId = media["idMal"] as? Int
        let titleDict = media["title"] as? [String: Any]
        let english = (titleDict?["english"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let romaji = (titleDict?["romaji"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let native = (titleDict?["native"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let synonyms = (media["synonyms"] as? [String]) ?? []

        let display = (english?.isEmpty == false ? english : romaji) ?? native ?? ""
        guard !display.isEmpty else { return nil }
        let alt = (display == english) ? romaji : english
        let seasonYear = media["seasonYear"] as? Int
        let episodes = media["episodes"] as? Int
        let cover = (media["coverImage"] as? [String: Any])?["large"] as? String

        let score: Double
        if let forcedScore {
            score = forcedScore
        } else {
            let allNames = [english, romaji, native].compactMap { $0 } + synonyms
            var bestSim = allNames.map { MediaTitleParser.titleSimilarity(query, $0) }.max() ?? 0
            if let year, let seasonYear {
                if year == seasonYear { bestSim = min(1.0, bestSim + 0.08) }
                else if abs(year - seasonYear) > 2 { bestSim *= 0.85 }
            }
            if let season, season > 1 {
                let joined = allNames.joined(separator: " ").lowercased()
                if joined.contains("season \(season)") || joined.contains("\(season)nd") || joined.contains("\(season)rd") || joined.contains(" \(season)") {
                    bestSim = min(1.0, bestSim + 0.08)
                }
            }
            if malId == nil { bestSim *= 0.7 }
            score = bestSim
        }

        return MetadataCandidate(
            id: "anilist-\(aniId)",
            title: display,
            alternateTitle: alt,
            year: seasonYear,
            mediaKind: .anime,
            artworkURL: cover,
            externalIds: ExternalMediaIDs(imdbId: nil, malId: malId, aniListId: aniId),
            episodeCount: episodes,
            matchScore: score,
            providerName: "AniList"
        )
    }

    private func postAniList(query: String, variables: [String: Any]) async -> [String: Any]? {
        guard let url = URL(string: "https://graphql.anilist.co") else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = ["query": query, "variables": variables]
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return nil }
            return try JSONSerialization.jsonObject(with: data) as? [String: Any]
        } catch {
            return nil
        }
    }

    private func searchJikan(query: String, season: Int?, year: Int?) async -> [MetadataCandidate] {
        let searchTerm = (season ?? 1) > 1 ? "\(query) Season \(season!)" : query
        guard var comps = URLComponents(string: "https://api.jikan.moe/v4/anime") else { return [] }
        comps.queryItems = [
            URLQueryItem(name: "q", value: searchTerm),
            URLQueryItem(name: "limit", value: "6")
        ]
        guard let url = comps.url,
              let json = await fetchJSONObject(url: url),
              let items = json["data"] as? [[String: Any]] else { return [] }

        var results: [MetadataCandidate] = []
        for item in items {
            guard let malId = item["mal_id"] as? Int else { continue }
            let eng = item["title_english"] as? String
            let def = item["title"] as? String
            let display = (eng?.isEmpty == false ? eng : def) ?? ""
            guard !display.isEmpty else { continue }
            let itemYear = item["year"] as? Int
            let eps = item["episodes"] as? Int
            let imgs = item["images"] as? [String: Any]
            let jpg = imgs?["jpg"] as? [String: Any]
            let art = jpg?["large_image_url"] as? String ?? jpg?["image_url"] as? String

            var sim = max(
                MediaTitleParser.titleSimilarity(searchTerm, display),
                MediaTitleParser.titleSimilarity(searchTerm, def ?? "")
            )
            if let year, let itemYear, year == itemYear { sim = min(1.0, sim + 0.08) }
            results.append(MetadataCandidate(
                id: "jikan-\(malId)",
                title: display,
                alternateTitle: def == display ? nil : def,
                year: itemYear,
                mediaKind: .anime,
                artworkURL: art,
                externalIds: ExternalMediaIDs(imdbId: nil, malId: malId, aniListId: nil),
                episodeCount: eps,
                matchScore: sim,
                providerName: "MAL"
            ))
        }
        return results.sorted { $0.matchScore > $1.matchScore }
    }

    private func fetchAniSkip(malId: Int, episode: Int, episodeLength: Double) async -> [SkipSegment] {
        guard var comps = URLComponents(string: "https://api.aniskip.com/v2/skip-times/\(malId)/\(episode)") else {
            return []
        }
        let lenStr = episodeLength > 60 ? String(format: "%.2f", episodeLength) : "0"
        comps.queryItems = [
            URLQueryItem(name: "types[]", value: "op"),
            URLQueryItem(name: "types[]", value: "ed"),
            URLQueryItem(name: "types[]", value: "mixed-op"),
            URLQueryItem(name: "types[]", value: "mixed-ed"),
            URLQueryItem(name: "types[]", value: "recap"),
            URLQueryItem(name: "episodeLength", value: lenStr)
        ]
        guard let url = comps.url,
              let json = await fetchJSONObject(url: url),
              (json["found"] as? Bool) == true,
              let results = json["results"] as? [[String: Any]] else { return [] }

        var segments: [SkipSegment] = []
        for entry in results {
            guard let rawType = entry["skipType"] as? String,
                  let interval = entry["interval"] as? [String: Any],
                  let start = (interval["startTime"] as? NSNumber)?.doubleValue,
                  let end = (interval["endTime"] as? NSNumber)?.doubleValue else { continue }
            let kind: SkipSegmentKind?
            switch rawType.lowercased() {
            case "op", "mixed-op": kind = .opening
            case "ed", "mixed-ed": kind = .ending
            case "recap": kind = .recap
            default: kind = nil
            }
            guard let kind else { continue }
            let epLen = (entry["episodeLength"] as? NSNumber)?.doubleValue
            let seg = SkipSegment(
                kind: kind,
                startTime: start,
                endTime: end,
                title: kind.displayLabel,
                source: .aniSkip,
                confidence: 0.9,
                providerEpisodeLength: (epLen ?? 0) > 60 ? epLen : nil
            )
            if seg.isValid {
                segments.append(seg)
            }
        }
        return segments
    }

    // MARK: - TV & Movie Resolution (TVMaze + Cinemeta -> IntroDB)

    private func resolveTVOrMovie(
        hint: ParsedMediaHint,
        isMovie: Bool,
        log: (@Sendable (String) -> Void)?
    ) async -> ResolvedMediaMetadata? {
        if !isMovie && hint.episode == nil { return nil }
        let season = isMovie ? nil : (hint.season ?? 1)
        let episode = isMovie ? nil : hint.episode

        var chosen: MetadataCandidate?

        if let imdbId = hint.externalIds.imdbId, !imdbId.isEmpty {
            chosen = MetadataCandidate(
                id: "imdb-\(imdbId)",
                title: hint.cleanTitle,
                alternateTitle: nil,
                year: hint.year,
                mediaKind: isMovie ? .movie : .tv,
                artworkURL: nil,
                externalIds: hint.externalIds,
                episodeCount: nil,
                matchScore: 0.98,
                providerName: "IMDb"
            )
        } else if !hint.cleanTitle.isEmpty {
            if isMovie {
                let movies = await searchCinemeta(query: hint.cleanTitle, isMovie: true, year: hint.year)
                if let top = movies.first, top.matchScore >= 0.75 {
                    chosen = top
                }
            } else {
                let tvmaze = await searchTVMaze(query: hint.cleanTitle, year: hint.year)
                if let top = tvmaze.first, top.matchScore >= 0.75 {
                    chosen = top
                } else {
                    let cine = await searchCinemeta(query: hint.cleanTitle, isMovie: false, year: hint.year)
                    if let top = cine.first, top.matchScore >= 0.75 {
                        chosen = top
                    }
                }
            }
        }

        guard let match = chosen, let imdbId = match.externalIds.imdbId, !imdbId.isEmpty else { return nil }

        let segments = await fetchIntroDB(imdbId: imdbId, season: season, episode: episode, isMovie: isMovie)
        log?("[Skip] IntroDB imdb=\(imdbId) s=\(season ?? 0) e=\(episode ?? 0) -> \(segments.count) segment(s)")

        guard !segments.isEmpty else {
            if hint.externalIds.imdbId != nil {
                return ResolvedMediaMetadata(
                    canonicalTitle: match.title,
                    season: season,
                    episode: episode,
                    year: match.year,
                    mediaKind: isMovie ? .movie : .tv,
                    artworkURL: match.artworkURL,
                    externalIds: match.externalIds,
                    segments: [],
                    matchConfidence: match.matchScore,
                    providerName: match.providerName
                )
            }
            return nil
        }

        return ResolvedMediaMetadata(
            canonicalTitle: match.title,
            season: season,
            episode: episode,
            year: match.year,
            mediaKind: isMovie ? .movie : .tv,
            artworkURL: match.artworkURL,
            externalIds: match.externalIds,
            segments: segments,
            matchConfidence: match.matchScore,
            providerName: "IntroDB"
        )
    }

    private func searchTVMaze(query: String, year: Int?) async -> [MetadataCandidate] {
        guard var comps = URLComponents(string: "https://api.tvmaze.com/search/shows") else { return [] }
        comps.queryItems = [URLQueryItem(name: "q", value: query)]
        guard let url = comps.url,
              let arr = await fetchJSONArray(url: url) else { return [] }

        var results: [MetadataCandidate] = []
        for entry in arr.prefix(8) {
            guard let show = entry["show"] as? [String: Any],
                  let name = show["name"] as? String else { continue }
            let externals = show["externals"] as? [String: Any]
            let imdb = (externals?["imdb"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let imdb, !imdb.isEmpty else { continue }

            var premieredYear: Int?
            if let prem = show["premiered"] as? String, prem.count >= 4 {
                premieredYear = Int(prem.prefix(4))
            }
            let img = show["image"] as? [String: Any]
            let poster = (img?["medium"] as? String) ?? (img?["original"] as? String)

            var sim = MediaTitleParser.titleSimilarity(query, name)
            if let year, let premieredYear {
                if year == premieredYear { sim = min(1.0, sim + 0.08) }
                else if abs(year - premieredYear) > 2 { sim *= 0.85 }
            }

            results.append(MetadataCandidate(
                id: "tvmaze-\(imdb)",
                title: name,
                alternateTitle: nil,
                year: premieredYear,
                mediaKind: .tv,
                artworkURL: poster,
                externalIds: ExternalMediaIDs(imdbId: imdb, malId: nil, aniListId: nil),
                episodeCount: nil,
                matchScore: sim,
                providerName: "TVMaze"
            ))
        }
        return results.sorted { $0.matchScore > $1.matchScore }
    }

    private func searchCinemeta(query: String, isMovie: Bool, year: Int?) async -> [MetadataCandidate] {
        let kindPath = isMovie ? "movie" : "series"
        guard let encoded = query.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let url = URL(string: "https://v3-cinemeta.strem.io/catalog/\(kindPath)/top/search=\(encoded).json"),
              let json = await fetchJSONObject(url: url),
              let metas = json["metas"] as? [[String: Any]] else { return [] }

        var results: [MetadataCandidate] = []
        for meta in metas.prefix(8) {
            guard let id = meta["id"] as? String, id.hasPrefix("tt"),
                  let name = meta["name"] as? String else { continue }
            var metaYear: Int?
            if let info = meta["releaseInfo"] as? String, info.count >= 4 {
                metaYear = Int(info.prefix(4))
            }
            let poster = meta["poster"] as? String
            var sim = MediaTitleParser.titleSimilarity(query, name)
            if let year, let metaYear {
                if year == metaYear { sim = min(1.0, sim + 0.08) }
                else if abs(year - metaYear) > 2 { sim *= 0.85 }
            }
            results.append(MetadataCandidate(
                id: "cinemeta-\(id)",
                title: name,
                alternateTitle: nil,
                year: metaYear,
                mediaKind: isMovie ? .movie : .tv,
                artworkURL: poster,
                externalIds: ExternalMediaIDs(imdbId: id, malId: nil, aniListId: nil),
                episodeCount: nil,
                matchScore: sim,
                providerName: "Cinemeta"
            ))
        }
        return results.sorted { $0.matchScore > $1.matchScore }
    }

    private func fetchIntroDB(imdbId: String, season: Int?, episode: Int?, isMovie: Bool) async -> [SkipSegment] {
        guard var comps = URLComponents(string: "https://api.introdb.app/segments") else { return [] }
        var items = [URLQueryItem(name: "imdb_id", value: imdbId)]
        if isMovie {
            items.append(URLQueryItem(name: "is_movie", value: "true"))
        } else {
            if let season { items.append(URLQueryItem(name: "season", value: String(season))) }
            if let episode { items.append(URLQueryItem(name: "episode", value: String(episode))) }
        }
        comps.queryItems = items
        guard let url = comps.url,
              let json = await fetchJSONObject(url: url) else { return [] }

        let keyMap: [(String, SkipSegmentKind)] = [
            ("intro", .opening),
            ("recap", .recap),
            ("outro", .ending),
            ("post_credits", .postCredits),
            ("post-credits", .postCredits)
        ]

        var segments: [SkipSegment] = []
        for (key, kind) in keyMap {
            guard let obj = json[key] as? [String: Any] else { continue }
            let start: Double?
            if let s = (obj["start_sec"] as? NSNumber)?.doubleValue {
                start = s
            } else if let ms = (obj["start_ms"] as? NSNumber)?.doubleValue {
                start = ms / 1000.0
            } else {
                start = nil
            }
            let end: Double?
            if let e = (obj["end_sec"] as? NSNumber)?.doubleValue {
                end = e
            } else if let ms = (obj["end_ms"] as? NSNumber)?.doubleValue {
                end = ms / 1000.0
            } else {
                end = nil
            }
            guard let start, let end, end > start else { continue }
            let conf = (obj["confidence"] as? NSNumber)?.doubleValue ?? 0.85
            let seg = SkipSegment(
                kind: kind,
                startTime: start,
                endTime: end,
                title: kind.displayLabel,
                source: .introDB,
                confidence: min(1.0, max(0.5, conf)),
                providerEpisodeLength: nil
            )
            if seg.isValid {
                segments.append(seg)
            }
        }
        return segments
    }

    // MARK: - Priority Merge & Exact-Timestamp Calibration

    static func mergeAndCalibrate(
        segments: [SkipSegment],
        actualDuration: Double?,
        subtitleHeuristics: [SkipSegment]
    ) -> [SkipSegment] {
        let all = (segments + subtitleHeuristics).filter { $0.isValid }
        guard !all.isEmpty else { return [] }

        // Keep highest-priority segment per kind (so embedded player OP stays while AniSkip can still fill missing ED!)
        var bestByKind: [SkipSegmentKind: SkipSegment] = [:]
        for seg in all {
            if let existing = bestByKind[seg.kind] {
                if seg.source.priority > existing.source.priority ||
                    (seg.source.priority == existing.source.priority && seg.confidence > existing.confidence) {
                    bestByKind[seg.kind] = seg
                }
            } else {
                bestByKind[seg.kind] = seg
            }
        }

        let heuristicByKind = Dictionary(
            subtitleHeuristics.map { ($0.kind, $0) },
            uniquingKeysWith: { a, _ in a }
        )

        var calibrated: [SkipSegment] = []
        for var seg in bestByKind.values {
            if let dur = actualDuration, dur > 60 {
                // Calibrate external provider timestamps against actual stream duration / ASS anchors
                if let provDur = seg.providerEpisodeLength, provDur > 60, seg.source == .aniSkip || seg.source == .introDB {
                    let delta = dur - provDur
                    // Drop clearly corrupt/mismatched-cut crowd submissions (e.g., a 739s submission on a 1456s episode)
                    if abs(delta) > 120.0 {
                        continue
                    }
                    if abs(delta) > 3.0 && abs(delta) <= 15.0 {
                        if let assAnchor = heuristicByKind[seg.kind] {
                            let shift = assAnchor.startTime - seg.startTime
                            if abs(shift) <= 15.0 {
                                seg.startTime = max(0, seg.startTime + shift)
                                seg.endTime = min(dur - 1.0, seg.endTime + shift)
                            }
                        } else if seg.kind == .ending && seg.endTime > dur - 1.0 {
                            seg.startTime = max(0, seg.startTime + delta)
                            seg.endTime = min(dur - 1.0, seg.endTime + delta)
                        }
                    } else if abs(delta) > 45.0 {
                        // Significant duration mismatch (e.g. recap cut or different episode): disable silent auto-skip
                        seg.confidence = min(seg.confidence, 0.55)
                    }
                }

                // Clamp safely within actual playback duration
                if seg.startTime >= dur - 2.0 { continue }
                seg.endTime = min(seg.endTime, dur - 0.5)
            }
            if seg.isValid {
                calibrated.append(seg)
            }
        }

        return calibrated.sorted {
            if abs($0.startTime - $1.startTime) > 1.0 {
                return $0.startTime < $1.startTime
            }
            return $0.kind.sortRank < $1.kind.sortRank
        }
    }

    // MARK: - Helpers & Persistence

    private func mapEmbeddedKind(_ raw: String) -> SkipSegmentKind? {
        switch raw.lowercased() {
        case "opening", "intro", "op": return .opening
        case "ending", "outro", "ed": return .ending
        case "recap": return .recap
        case "preview": return .preview
        case "post_credits", "post-credits": return .postCredits
        default: return nil
        }
    }

    private func fetchJSONObject(url: URL) async -> [String: Any]? {
        do {
            let (data, resp) = try await session.data(from: url)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return nil }
            return try JSONSerialization.jsonObject(with: data) as? [String: Any]
        } catch {
            return nil
        }
    }

    private func fetchJSONArray(url: URL) async -> [[String: Any]]? {
        do {
            let (data, resp) = try await session.data(from: url)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else { return nil }
            return try JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        } catch {
            return nil
        }
    }

    private func fetchText(url: URL, referer: String?) async -> String? {
        var req = URLRequest(url: url)
        if let referer, !referer.isEmpty {
            req.setValue(referer, forHTTPHeaderField: "Referer")
        }
        do {
            let (data, resp) = try await session.data(for: req)
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200, data.count <= 2 * 1024 * 1024 else {
                return nil
            }
            return String(data: data, encoding: .utf8)
        } catch {
            return nil
        }
    }

    private func makeCacheKey(hint: ParsedMediaHint) -> String {
        let idPart = hint.externalIds.malId.map { "mal:\($0)" }
            ?? hint.externalIds.aniListId.map { "al:\($0)" }
            ?? hint.externalIds.imdbId.map { "imdb:\($0)" }
            ?? MediaTitleParser.normalizeForCompare(hint.cleanTitle)
        guard !idPart.isEmpty else { return "" }
        return "\(hint.mediaKind.rawValue)|\(idPart)|s\(hint.season ?? 0)|e\(hint.episode ?? 0)"
    }

    private func lookupCache(key: String) -> CacheEntry? {
        guard !key.isEmpty, let entry = cache[key] else { return nil }
        let ttl = entry.isNegative ? negativeTTL : hitTTL
        if Date().timeIntervalSince(entry.cachedAt) > ttl {
            cache.removeValue(forKey: key)
            return nil
        }
        return entry
    }

    private func storeCache(key: String, metadata: ResolvedMediaMetadata?) {
        let isNeg = (metadata == nil || (metadata?.segments.isEmpty ?? true))
        cache[key] = CacheEntry(metadata: metadata, cachedAt: Date(), isNegative: isNeg)
        if cache.count > 200 {
            let trimmed = cache.sorted { $0.value.cachedAt > $1.value.cachedAt }.prefix(160)
            cache = Dictionary(uniqueKeysWithValues: trimmed.map { ($0.key, $0.value) })
        }
        persistCache()
    }

    private func loadCacheIfNeeded() {
        guard !cacheLoaded else { return }
        cacheLoaded = true
        guard let url = cacheFileURL,
              let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode([String: CacheEntry].self, from: data) else { return }
        cache = decoded
    }

    private func persistCache() {
        guard let url = cacheFileURL,
              let data = try? JSONEncoder().encode(cache) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
