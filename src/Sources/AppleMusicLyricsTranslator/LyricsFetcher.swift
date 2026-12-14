import Foundation

struct FetchedLyrics {
    let rawText: String
    let translatedRawText: String?
    let romajiRawText: String?
    let source: LyricsSource
    let isSynced: Bool
    let hasBuiltInTranslation: Bool
    let lines: [LyricLine]
}

struct LyricSearchCandidate: Identifiable {
    let id: String
    let title: String
    let artist: String
    let album: String
    let duration: TimeInterval?
    let source: LyricsSource
    let isSynced: Bool
    let hasBuiltInTranslation: Bool
    let rawText: String
    let translatedRawText: String?
    let romajiRawText: String?
}

enum LyricsFetcher {
    private static let maxDurationTolerance: TimeInterval = 15.0

    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 18
        return URLSession(configuration: config)
    }()

    // MARK: - Strict Matching Context

    private struct TrackMatchContext {
        let originalTitle: String
        let originalArtist: String
        let originalAlbum: String
        let duration: TimeInterval
        var validTitles: [String]
        var validArtists: [String]

        init(track: TrackInfo) {
            let cleanTitle = LRCParser.normalizeQuery(track.name)
            let cleanArtist = LRCParser.normalizeQuery(track.artist)
            self.originalTitle = track.name
            self.originalArtist = track.artist
            self.originalAlbum = track.album
            self.duration = track.duration
            self.validTitles = Self.deduplicated([cleanTitle, track.name])
            self.validArtists = Self.deduplicated([cleanArtist, track.artist])
        }

        mutating func addTitles(_ newTitles: [String]) {
            var expanded: [String] = []
            for t in newTitles {
                let trimmed = t.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                expanded.append(LRCParser.normalizeQuery(trimmed))
                expanded.append(trimmed)
            }
            validTitles = Self.deduplicated(validTitles + expanded)
        }

        mutating func addArtists(_ newArtists: [String]) {
            var expanded: [String] = []
            for a in newArtists {
                let trimmed = a.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                expanded.append(LRCParser.normalizeQuery(trimmed))
                expanded.append(trimmed)
            }
            validArtists = Self.deduplicated(validArtists + expanded)
        }

        private static func deduplicated(_ items: [String]) -> [String] {
            var seen = Set<String>()
            var result: [String] = []
            for item in items {
                let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let key = normalizeKey(trimmed)
                if !key.isEmpty && seen.insert(key).inserted {
                    result.append(trimmed)
                }
            }
            return result
        }

        func isUnwantedVariant(candidateTitle: String, candidateArtists: [String]) -> Bool {
            let origLower = "\(originalTitle) \(originalAlbum)".lowercased()
            let candLower = "\(candidateTitle) \(candidateArtists.joined(separator: " "))".lowercased()

            let unwantedSubstrings = [
                "instrumental", "off vocal", "off-vocal", "karaoke", "ringtone",
                "marimba", "8-bit", "8 bit", "music box", "lullaby",
                "english ver", "eng ver", "japanese ver", "jp ver", "jpn ver",
                "chinese ver", "korean ver", "dome live", "sped up", "slowed", "nightcore",
                "伴奏", "纯音乐", "消音", "翻唱", "dj版", "dj remix", "メロディー",
                "ライブ", "现场版", "演唱会"
            ]
            for token in unwantedSubstrings {
                if candLower.contains(token) && !origLower.contains(token) {
                    return true
                }
            }

            let origTokens = Self.wordTokens("\(originalTitle) \(originalAlbum)")
            let candTokens = Self.wordTokens(candidateTitle)
            let unwantedWords = ["live", "cover", "remix", "acoustic", "concert", "unplugged"]
            for word in unwantedWords {
                if candTokens.contains(word) && !origTokens.contains(word) {
                    return true
                }
            }
            return false
        }

        struct TitleMatchDetail {
            let score: Double
            let isPrimaryMatch: Bool
            let matchesOriginalDirectly: Bool
        }

        func titleMatchDetail(title: String, aliases: [String] = []) -> TitleMatchDetail {
            let primaryVariants = (Self.splitBilingualSegments(title) + [LRCParser.normalizeQuery(title), title])
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

            var primaryBest = 0.0
            for cand in primaryVariants {
                for valid in validTitles {
                    primaryBest = max(primaryBest, Self.similarityScore(cand, valid))
                    if primaryBest >= 1.0 { break }
                }
                if primaryBest >= 1.0 { break }
            }

            let origVariants = [LRCParser.normalizeQuery(originalTitle), originalTitle]
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            var directOrigBest = 0.0
            for cand in primaryVariants {
                for orig in origVariants {
                    directOrigBest = max(directOrigBest, Self.similarityScore(cand, orig))
                    if directOrigBest >= 1.0 { break }
                }
                if directOrigBest >= 1.0 { break }
            }

            if primaryBest >= 0.6 {
                return TitleMatchDetail(
                    score: primaryBest,
                    isPrimaryMatch: true,
                    matchesOriginalDirectly: directOrigBest >= 0.85
                )
            }

            let aliasVariants = aliases
                .flatMap { Self.splitBilingualSegments($0) + [LRCParser.normalizeQuery($0), $0] }
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

            var rawAliasBest = 0.0
            for cand in aliasVariants {
                for valid in validTitles {
                    rawAliasBest = max(rawAliasBest, Self.similarityScore(cand, valid))
                    if rawAliasBest >= 1.0 { break }
                }
                if rawAliasBest >= 1.0 { break }
            }

            // Discount alias-only matches so foreign-language covers (e.g. "Just a Little Step" with alias "もう少しだけ")
            // never tie or beat the actual primary-title match, while still allowing cross-language matches when no primary match exists.
            let origHasNonLatin = Self.containsCJKOrKanaOrHangul(originalTitle)
            let candHasNonLatin = Self.containsCJKOrKanaOrHangul(title)
            let aliasWeight = (origHasNonLatin && !candHasNonLatin) ? 0.68 : 0.78
            let discountedAlias = rawAliasBest * aliasWeight

            if discountedAlias > primaryBest {
                return TitleMatchDetail(
                    score: discountedAlias,
                    isPrimaryMatch: false,
                    matchesOriginalDirectly: false
                )
            }
            return TitleMatchDetail(
                score: primaryBest,
                isPrimaryMatch: primaryBest > 0,
                matchesOriginalDirectly: directOrigBest >= 0.85
            )
        }

        func titleMatchScore(title: String, aliases: [String] = []) -> Double {
            titleMatchDetail(title: title, aliases: aliases).score
        }

        func albumMatchScore(album: String?) -> Double {
            let origClean = LRCParser.normalizeQuery(originalAlbum)
            guard !origClean.isEmpty, let album, !album.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return 0.0
            }
            let candClean = LRCParser.normalizeQuery(album)
            return max(Self.similarityScore(candClean, origClean), Self.similarityScore(album, originalAlbum))
        }

        func artistMatchScore(artists: [String]) -> Double {
            if validArtists.isEmpty { return 1.0 }
            let joined = artists.joined(separator: " ")
            let candidateVariants = artists + [joined]

            var best = 0.0
            for cand in candidateVariants {
                for valid in validArtists {
                    best = max(best, Self.similarityScore(cand, valid))
                    if best >= 1.0 { return 1.0 }
                }
            }
            return best
        }

        func durationDiff(from candidateDuration: TimeInterval?) -> TimeInterval {
            guard duration > 10, let candDur = candidateDuration, candDur > 0 else { return 0 }
            return abs(candDur - duration)
        }

        func isDurationAcceptable(_ candidateDuration: TimeInterval?, maxDiff: TimeInterval = LyricsFetcher.maxDurationTolerance) -> Bool {
            guard duration > 10, let candDur = candidateDuration, candDur > 0 else { return true }
            return abs(candDur - duration) <= maxDiff
        }

        static func normalizeKey(_ raw: String) -> String {
            var s = raw.precomposedStringWithCompatibilityMapping
            if let simplified = s.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) {
                s = simplified
            }
            s = s.lowercased()
            let filtered = s.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }
            return String(String.UnicodeScalarView(filtered))
        }

        static func wordTokens(_ raw: String) -> Set<String> {
            var s = raw.precomposedStringWithCompatibilityMapping
            if let simplified = s.applyingTransform(StringTransform("Traditional-Simplified"), reverse: false) {
                s = simplified
            }
            s = s.lowercased()
            let parts = s.components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { !$0.isEmpty }
            return Set(parts)
        }

        static func similarityScore(_ a: String, _ b: String) -> Double {
            let ka = normalizeKey(a)
            let kb = normalizeKey(b)
            guard !ka.isEmpty, !kb.isEmpty else { return 0.0 }
            if ka == kb { return 1.0 }

            let shorter = min(ka.count, kb.count)
            let longer = max(ka.count, kb.count)
            let hasNonLatin = containsCJKOrKanaOrHangul(ka) || containsCJKOrKanaOrHangul(kb)

            // Substring match when meaningful length
            let minSubLen = hasNonLatin ? 2 : 4
            if shorter >= minSubLen && (ka.contains(kb) || kb.contains(ka)) {
                let ratio = Double(shorter) / Double(longer)
                return 0.72 + 0.23 * ratio
            }

            // Word-token Jaccard overlap for Latin/English titles
            let ta = wordTokens(a)
            let tb = wordTokens(b)
            if ta.count >= 2 && tb.count >= 2 {
                let inter = ta.intersection(tb).count
                let union = ta.union(tb).count
                if union > 0 {
                    let jaccard = Double(inter) / Double(union)
                    if jaccard >= 0.6 {
                        return 0.78 * jaccard
                    }
                }
            }

            // Character bigram overlap for CJK/Kana/Hangul slight variations (e.g. 老人と海 vs 老人ト海)
            if hasNonLatin && shorter >= 2 {
                let ca = Array(ka)
                let cb = Array(kb)
                let setA = Set(ca)
                let setB = Set(cb)
                let overlap = Double(setA.intersection(setB).count) / Double(max(1, setA.union(setB).count))
                if overlap >= 0.65 {
                    return 0.75 * overlap
                }
            }

            return 0.0
        }

        static func containsCJKOrKanaOrHangul(_ s: String) -> Bool {
            for scalar in s.unicodeScalars {
                let v = scalar.value
                if (0x3040...0x30FF).contains(v) || (0x4E00...0x9FFF).contains(v) ||
                   (0x3400...0x4DBF).contains(v) || (0xAC00...0xD7AF).contains(v) {
                    return true
                }
            }
            return false
        }

        static func splitBilingualSegments(_ text: String) -> [String] {
            var segments: [String] = []
            let separators = [" - ", " / ", " | ", "（", "("]
            for sep in separators {
                if text.contains(sep) {
                    let parts = text.components(separatedBy: sep)
                        .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: " ()（）[]【】")) }
                        .filter { !$0.isEmpty }
                    segments.append(contentsOf: parts)
                }
            }
            return segments
        }
    }

    // MARK: - Public Entry Points

    static func fetchBestLyrics(
        for track: TrackInfo,
        preferredSource: PreferredLyricsSource = .neteaseFirst,
        providerConfig: LyricsTranslator.ProviderConfig? = nil
    ) async -> FetchedLyrics? {
        // 1. Check embedded lyrics in Apple Music if synced
        let embedded = track.embeddedLyrics.trimmingCharacters(in: .whitespacesAndNewlines)
        if !embedded.isEmpty {
            let parsed = LRCParser.parse(embedded)
            if parsed.isSynced && !parsed.lines.isEmpty {
                return FetchedLyrics(
                    rawText: embedded,
                    translatedRawText: nil,
                    romajiRawText: nil,
                    source: .embedded,
                    isSynced: true,
                    hasBuiltInTranslation: false,
                    lines: parsed.lines
                )
            }
        }

        var ctx = TrackMatchContext(track: track)

        // 2. Enrich artist aliases from NetEase (e.g. "Yorushika" -> "ヨルシカ", "夜鹿")
        if !ctx.originalArtist.isEmpty {
            let artistAliases = await fetchNetEaseArtistAliases(artist: LRCParser.normalizeQuery(ctx.originalArtist))
            ctx.addArtists(artistAliases)
        }

        switch preferredSource {
        case .neteaseFirst:
            // 2a. Fast direct NetEase -> QQ Music attempt with strict title + artist + duration verification
            if let netease = await fetchFromNetEase(ctx: ctx) {
                return netease
            }
            if let qq = await fetchFromQQMusic(ctx: ctx) {
                return qq
            }

            // 2b. Cross-region iTunes resolution (e.g. "The Old Man and the Sea" -> "老人と海 | ヨルシカ")
            let itunesAliases = await resolveAliasesViaITunes(ctx: ctx)
            if !itunesAliases.titles.isEmpty || !itunesAliases.artists.isEmpty {
                ctx.addTitles(itunesAliases.titles)
                ctx.addArtists(itunesAliases.artists)
                if let netease = await fetchFromNetEase(ctx: ctx, prioritizedQueries: itunesAliases.queries) {
                    return netease
                }
                if let qq = await fetchFromQQMusic(ctx: ctx, prioritizedQueries: itunesAliases.queries) {
                    return qq
                }
            }

            // 2c. Query LRCLIB; if LRCLIB returns a bilingual title (e.g. "老人と海 - The Old Man and the Sea"),
            // try NetEase/QQ once more with the native segment to get built-in translation, else return verified LRCLIB
            let lrcCandidate = await fetchBestLRCLIBMatch(ctx: ctx)
            if let lrcCandidate {
                let nativeHints = TrackMatchContext.splitBilingualSegments(lrcCandidate.trackName)
                    .filter { TrackMatchContext.containsCJKOrKanaOrHangul($0) }
                if !nativeHints.isEmpty {
                    ctx.addTitles(nativeHints)
                    let hintArtist = ctx.validArtists.first(where: { TrackMatchContext.containsCJKOrKanaOrHangul($0) })
                        ?? LRCParser.normalizeQuery(ctx.originalArtist)
                    let queries = nativeHints.map { "\($0) \(hintArtist)".trimmingCharacters(in: .whitespaces) }
                    if let netease = await fetchFromNetEase(ctx: ctx, prioritizedQueries: queries) {
                        return netease
                    }
                    if let qq = await fetchFromQQMusic(ctx: ctx, prioritizedQueries: queries) {
                        return qq
                    }
                }
            }

            // 2d. Last-resort LLM native title resolver (still strictly verified by artist + title + duration!)
            if let config = providerConfig {
                let llmAliases = await LyricsTranslator.resolveNativeAliases(
                    trackTitle: LRCParser.normalizeQuery(ctx.originalTitle),
                    artist: LRCParser.normalizeQuery(ctx.originalArtist),
                    config: config
                )
                if !llmAliases.titles.isEmpty || !llmAliases.artists.isEmpty {
                    ctx.addTitles(llmAliases.titles)
                    ctx.addArtists(llmAliases.artists)
                    let targetArtist = llmAliases.artists.first
                        ?? ctx.validArtists.first(where: { TrackMatchContext.containsCJKOrKanaOrHangul($0) })
                        ?? LRCParser.normalizeQuery(ctx.originalArtist)
                    let llmQueries = llmAliases.titles.prefix(2).map { "\($0) \(targetArtist)".trimmingCharacters(in: .whitespaces) }
                    if let netease = await fetchFromNetEase(ctx: ctx, prioritizedQueries: llmQueries) {
                        return netease
                    }
                    if let qq = await fetchFromQQMusic(ctx: ctx, prioritizedQueries: llmQueries) {
                        return qq
                    }
                }
            }

            // 2e. Fallback to verified LRCLIB match
            if let lrcCandidate {
                return lrcCandidate.fetched
            }

        case .qqMusicFirst:
            if let qq = await fetchFromQQMusic(ctx: ctx) {
                return qq
            }
            if let netease = await fetchFromNetEase(ctx: ctx) {
                return netease
            }

            let itunesAliases = await resolveAliasesViaITunes(ctx: ctx)
            if !itunesAliases.titles.isEmpty || !itunesAliases.artists.isEmpty {
                ctx.addTitles(itunesAliases.titles)
                ctx.addArtists(itunesAliases.artists)
                if let qq = await fetchFromQQMusic(ctx: ctx, prioritizedQueries: itunesAliases.queries) {
                    return qq
                }
                if let netease = await fetchFromNetEase(ctx: ctx, prioritizedQueries: itunesAliases.queries) {
                    return netease
                }
            }

            let lrcCandidate = await fetchBestLRCLIBMatch(ctx: ctx)
            if let lrcCandidate {
                let nativeHints = TrackMatchContext.splitBilingualSegments(lrcCandidate.trackName)
                    .filter { TrackMatchContext.containsCJKOrKanaOrHangul($0) }
                if !nativeHints.isEmpty {
                    ctx.addTitles(nativeHints)
                    let hintArtist = ctx.validArtists.first(where: { TrackMatchContext.containsCJKOrKanaOrHangul($0) })
                        ?? LRCParser.normalizeQuery(ctx.originalArtist)
                    let queries = nativeHints.map { "\($0) \(hintArtist)".trimmingCharacters(in: .whitespaces) }
                    if let qq = await fetchFromQQMusic(ctx: ctx, prioritizedQueries: queries) {
                        return qq
                    }
                    if let netease = await fetchFromNetEase(ctx: ctx, prioritizedQueries: queries) {
                        return netease
                    }
                }
            }

            if let config = providerConfig {
                let llmAliases = await LyricsTranslator.resolveNativeAliases(
                    trackTitle: LRCParser.normalizeQuery(ctx.originalTitle),
                    artist: LRCParser.normalizeQuery(ctx.originalArtist),
                    config: config
                )
                if !llmAliases.titles.isEmpty || !llmAliases.artists.isEmpty {
                    ctx.addTitles(llmAliases.titles)
                    ctx.addArtists(llmAliases.artists)
                    let targetArtist = llmAliases.artists.first
                        ?? ctx.validArtists.first(where: { TrackMatchContext.containsCJKOrKanaOrHangul($0) })
                        ?? LRCParser.normalizeQuery(ctx.originalArtist)
                    let llmQueries = llmAliases.titles.prefix(2).map { "\($0) \(targetArtist)".trimmingCharacters(in: .whitespaces) }
                    if let qq = await fetchFromQQMusic(ctx: ctx, prioritizedQueries: llmQueries) {
                        return qq
                    }
                    if let netease = await fetchFromNetEase(ctx: ctx, prioritizedQueries: llmQueries) {
                        return netease
                    }
                }
            }

            if let lrcCandidate {
                return lrcCandidate.fetched
            }

        case .lrclibFirst:
            if let lrc = await fetchBestLRCLIBMatch(ctx: ctx) {
                return lrc.fetched
            }
            if let netease = await fetchFromNetEase(ctx: ctx) {
                return netease
            }
            if let qq = await fetchFromQQMusic(ctx: ctx) {
                return qq
            }
            let itunesAliases = await resolveAliasesViaITunes(ctx: ctx)
            if !itunesAliases.titles.isEmpty || !itunesAliases.artists.isEmpty {
                ctx.addTitles(itunesAliases.titles)
                ctx.addArtists(itunesAliases.artists)
                if let lrc = await fetchBestLRCLIBMatch(ctx: ctx) {
                    return lrc.fetched
                }
                if let netease = await fetchFromNetEase(ctx: ctx, prioritizedQueries: itunesAliases.queries) {
                    return netease
                }
                if let qq = await fetchFromQQMusic(ctx: ctx, prioritizedQueries: itunesAliases.queries) {
                    return qq
                }
            }
            if let config = providerConfig {
                let llmAliases = await LyricsTranslator.resolveNativeAliases(
                    trackTitle: LRCParser.normalizeQuery(ctx.originalTitle),
                    artist: LRCParser.normalizeQuery(ctx.originalArtist),
                    config: config
                )
                if !llmAliases.titles.isEmpty || !llmAliases.artists.isEmpty {
                    ctx.addTitles(llmAliases.titles)
                    ctx.addArtists(llmAliases.artists)
                    let targetArtist = llmAliases.artists.first ?? LRCParser.normalizeQuery(ctx.originalArtist)
                    let llmQueries = llmAliases.titles.prefix(2).map { "\($0) \(targetArtist)".trimmingCharacters(in: .whitespaces) }
                    if let netease = await fetchFromNetEase(ctx: ctx, prioritizedQueries: llmQueries) {
                        return netease
                    }
                    if let qq = await fetchFromQQMusic(ctx: ctx, prioritizedQueries: llmQueries) {
                        return qq
                    }
                    if let lrc = await fetchBestLRCLIBMatch(ctx: ctx) {
                        return lrc.fetched
                    }
                }
            }
        }

        // 3. Plain embedded lyrics fallback
        if !embedded.isEmpty {
            let parsed = LRCParser.parse(embedded)
            if !parsed.lines.isEmpty {
                return FetchedLyrics(
                    rawText: embedded,
                    translatedRawText: nil,
                    romajiRawText: nil,
                    source: .embedded,
                    isSynced: parsed.isSynced,
                    hasBuiltInTranslation: false,
                    lines: parsed.lines
                )
            }
        }

        return nil
    }

    static func searchCandidates(query: String) async -> [LyricSearchCandidate] {
        var results: [LyricSearchCandidate] = []
        async let neteaseResults = searchNetEaseCandidates(query: query)
        async let qqResults = searchQQMusicCandidates(query: query)
        async let lrcResults = searchLRCLIB(trackName: query, artistName: nil, genericQuery: query)

        let (ne, qq, lrc) = await (neteaseResults, qqResults, lrcResults)
        results.append(contentsOf: ne)
        results.append(contentsOf: qq)
        for item in lrc {
            let raw = item.syncedLyrics ?? item.plainLyrics ?? ""
            guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            results.append(LyricSearchCandidate(
                id: "lrclib-\(item.id)",
                title: item.trackName ?? item.name ?? query,
                artist: item.artistName ?? "",
                album: item.albumName ?? "",
                duration: item.duration,
                source: .lrclib,
                isSynced: !(item.syncedLyrics ?? "").isEmpty,
                hasBuiltInTranslation: false,
                rawText: raw,
                translatedRawText: nil,
                romajiRawText: nil
            ))
        }
        return results
    }

    // MARK: - Cross-Region iTunes Storefront Alias Resolution

    private struct ITunesSearchResponse: Decodable {
        struct Item: Decodable {
            let trackId: Int?
            let trackName: String?
            let artistName: String?
            let trackTimeMillis: Double?
        }
        let results: [Item]?
    }

    private static func resolveAliasesViaITunes(
        ctx: TrackMatchContext
    ) async -> (titles: [String], artists: [String], queries: [String]) {
        let cleanTitle = LRCParser.normalizeQuery(ctx.originalTitle)
        let cleanArtist = LRCParser.normalizeQuery(ctx.originalArtist)
        guard !cleanTitle.isEmpty else { return ([], [], []) }

        let searchTerm = cleanArtist.isEmpty ? cleanTitle : "\(cleanTitle) \(cleanArtist)"
        let storefronts = ["jp", "kr", "cn"]

        var resolvedTitles: [String] = []
        var resolvedArtists: [String] = []
        var queries: [String] = []

        for country in storefronts {
            guard var comps = URLComponents(string: "https://itunes.apple.com/search") else { continue }
            comps.queryItems = [
                URLQueryItem(name: "term", value: searchTerm),
                URLQueryItem(name: "entity", value: "song"),
                URLQueryItem(name: "limit", value: "10"),
                URLQueryItem(name: "country", value: country)
            ]
            guard let url = comps.url,
                  let resp = await fetchJSON(ITunesSearchResponse.self, url: url),
                  let items = resp.results, !items.isEmpty else {
                continue
            }

            let candidates = items.filter { item in
                guard let tName = item.trackName, !tName.isEmpty else { return false }
                let aName = item.artistName ?? ""
                if ctx.isUnwantedVariant(candidateTitle: tName, candidateArtists: [aName]) { return false }
                let dur = item.trackTimeMillis.map { $0 / 1000.0 }
                return ctx.isDurationAcceptable(dur, maxDiff: 5.5)
            }.sorted { lhs, rhs in
                let lDiff = ctx.durationDiff(from: lhs.trackTimeMillis.map { $0 / 1000.0 })
                let rDiff = ctx.durationDiff(from: rhs.trackTimeMillis.map { $0 / 1000.0 })
                return lDiff < rDiff
            }

            for item in candidates.prefix(3) {
                guard let tName = item.trackName, let aName = item.artistName else { continue }
                let cleanResolvedTitle = LRCParser.normalizeQuery(tName)
                let cleanResolvedArtist = LRCParser.normalizeQuery(aName)

                // Verify artist identity either via known NetEase artist aliases OR via Apple US storefront trackId lookup
                var verified = ctx.artistMatchScore(artists: [cleanResolvedArtist, aName]) >= 0.6
                if !verified, let tid = item.trackId {
                    verified = await verifyITunesTrackId(trackId: tid, ctx: ctx)
                }
                guard verified else { continue }

                // Accept if it yields a genuinely different localized title or artist (especially native CJK/Kana/Hangul)
                let titleChanged = TrackMatchContext.normalizeKey(cleanResolvedTitle) != TrackMatchContext.normalizeKey(cleanTitle)
                let artistChanged = TrackMatchContext.normalizeKey(cleanResolvedArtist) != TrackMatchContext.normalizeKey(cleanArtist)
                if titleChanged || artistChanged {
                    resolvedTitles.append(cleanResolvedTitle)
                    resolvedArtists.append(cleanResolvedArtist)
                    queries.append("\(cleanResolvedTitle) \(cleanResolvedArtist)".trimmingCharacters(in: .whitespaces))
                    return (resolvedTitles, resolvedArtists, queries)
                }
            }
        }

        return (resolvedTitles, resolvedArtists, queries)
    }

    private static func verifyITunesTrackId(trackId: Int, ctx: TrackMatchContext) async -> Bool {
        for country in ["us", "cn"] {
            guard let url = URL(string: "https://itunes.apple.com/lookup?id=\(trackId)&country=\(country)"),
                  let resp = await fetchJSON(ITunesSearchResponse.self, url: url),
                  let first = resp.results?.first else {
                continue
            }
            let tName = first.trackName ?? ""
            let aName = first.artistName ?? ""
            if ctx.titleMatchScore(title: tName) >= 0.65 && ctx.artistMatchScore(artists: [aName]) >= 0.6 {
                return true
            }
        }
        return false
    }

    // MARK: - LRCLIB

    private struct LRCLIBRecord: Decodable {
        let id: Int
        let name: String?
        let trackName: String?
        let artistName: String?
        let albumName: String?
        let duration: Double?
        let instrumental: Bool?
        let plainLyrics: String?
        let syncedLyrics: String?
    }

    private static func fetchBestLRCLIBMatch(
        ctx: TrackMatchContext
    ) async -> (fetched: FetchedLyrics, trackName: String)? {
        let cleanTitle = LRCParser.normalizeQuery(ctx.originalTitle)
        let cleanArtist = LRCParser.normalizeQuery(ctx.originalArtist)
        let cleanAlbum = LRCParser.normalizeQuery(ctx.originalAlbum)

        // 1. Try /api/get first when duration is valid
        if ctx.duration > 10, !cleanTitle.isEmpty, !cleanArtist.isEmpty {
            var comps = URLComponents(string: "https://lrclib.net/api/get")!
            comps.queryItems = [
                URLQueryItem(name: "track_name", value: cleanTitle),
                URLQueryItem(name: "artist_name", value: cleanArtist),
                URLQueryItem(name: "album_name", value: cleanAlbum),
                URLQueryItem(name: "duration", value: String(Int(round(ctx.duration))))
            ]
            if let url = comps.url, let record = await fetchJSON(LRCLIBRecord.self, url: url) {
                if let fetched = convertLRCLIBRecord(record) {
                    return (fetched, record.trackName ?? record.name ?? cleanTitle)
                }
            }
        }

        // 2. Search across original and resolved titles
        var collected: [LRCLIBRecord] = []
        let primaryArtist = ctx.validArtists.first ?? cleanArtist
        for title in ctx.validTitles.prefix(3) {
            let exact = await searchLRCLIB(trackName: title, artistName: primaryArtist, genericQuery: nil)
            collected.append(contentsOf: exact)
            if collected.isEmpty {
                let broad = await searchLRCLIB(trackName: nil, artistName: nil, genericQuery: "\(title) \(primaryArtist)")
                collected.append(contentsOf: broad)
            }
        }

        if let best = pickBestLRCLIBRecord(collected, ctx: ctx),
           let fetched = convertLRCLIBRecord(best) {
            return (fetched, best.trackName ?? best.name ?? cleanTitle)
        }
        return nil
    }

    private static func searchLRCLIB(trackName: String?, artistName: String?, genericQuery: String?) async -> [LRCLIBRecord] {
        var comps = URLComponents(string: "https://lrclib.net/api/search")!
        var items: [URLQueryItem] = []
        if let q = genericQuery, !q.trimmingCharacters(in: .whitespaces).isEmpty {
            items.append(URLQueryItem(name: "q", value: q))
        } else {
            if let t = trackName, !t.isEmpty { items.append(URLQueryItem(name: "track_name", value: t)) }
            if let a = artistName, !a.isEmpty { items.append(URLQueryItem(name: "artist_name", value: a)) }
        }
        guard !items.isEmpty else { return [] }
        comps.queryItems = items
        guard let url = comps.url else { return [] }
        return await fetchJSON([LRCLIBRecord].self, url: url) ?? []
    }

    private static func pickBestLRCLIBRecord(_ records: [LRCLIBRecord], ctx: TrackMatchContext) -> LRCLIBRecord? {
        var scored: [(record: LRCLIBRecord, score: Double)] = []
        for record in records {
            guard !(record.syncedLyrics ?? "").isEmpty || !(record.plainLyrics ?? "").isEmpty else { continue }
            guard record.instrumental != true else { continue }

            let title = record.trackName ?? record.name ?? ""
            let artist = record.artistName ?? ""
            guard !ctx.isUnwantedVariant(candidateTitle: title, candidateArtists: [artist]) else { continue }
            guard ctx.isDurationAcceptable(record.duration) else { continue }

            let tScore = ctx.titleMatchScore(title: title)
            let aScore = ctx.artistMatchScore(artists: [artist])
            guard tScore >= 0.6 && aScore >= 0.55 else { continue }

            let syncedBonus = !(record.syncedLyrics ?? "").isEmpty ? 3.0 : 0.0
            let durPenalty = ctx.durationDiff(from: record.duration) / 10.0
            let total = syncedBonus + tScore * 2.0 + aScore * 1.5 - durPenalty
            scored.append((record, total))
        }
        return scored.max(by: { $0.score < $1.score })?.record
    }

    private static func convertLRCLIBRecord(_ record: LRCLIBRecord) -> FetchedLyrics? {
        if let synced = record.syncedLyrics, !synced.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let parsed = LRCParser.parse(synced)
            if !parsed.lines.isEmpty {
                return FetchedLyrics(
                    rawText: synced,
                    translatedRawText: nil,
                    romajiRawText: nil,
                    source: .lrclib,
                    isSynced: parsed.isSynced,
                    hasBuiltInTranslation: false,
                    lines: parsed.lines
                )
            }
        }
        if let plain = record.plainLyrics, !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let parsed = LRCParser.parse(plain)
            if !parsed.lines.isEmpty {
                return FetchedLyrics(
                    rawText: plain,
                    translatedRawText: nil,
                    romajiRawText: nil,
                    source: .lrclib,
                    isSynced: false,
                    hasBuiltInTranslation: false,
                    lines: parsed.lines
                )
            }
        }
        return nil
    }

    // MARK: - NetEase Cloud Music

    private struct NetEaseArtistSearchResponse: Decodable {
        struct Result: Decodable {
            struct Artist: Decodable {
                let id: Int
                let name: String?
                let alias: [String]?
                let trans: String?
            }
            let artists: [Artist]?
        }
        let result: Result?
    }

    private struct NetEaseSearchResponse: Decodable {
        struct Result: Decodable {
            struct Song: Decodable {
                struct Artist: Decodable { let name: String? }
                struct Album: Decodable { let name: String? }
                let id: Int
                let name: String
                let duration: Int?
                let artists: [Artist]?
                let album: Album?
                let alias: [String]?
                let transNames: [String]?
            }
            let songs: [Song]?
        }
        let result: Result?
    }

    private struct NetEaseLyricResponse: Decodable {
        struct LyricBlock: Decodable {
            let lyric: String?
        }
        let lrc: LyricBlock?
        let tlyric: LyricBlock?
        let romalrc: LyricBlock?
    }

    private struct NetEaseLyricBundle {
        let rawLRC: String
        let translatedLRC: String?
        let romajiLRC: String?
    }

    private static func fetchNetEaseArtistAliases(artist: String) async -> [String] {
        let trimmed = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              var comps = URLComponents(string: "https://music.163.com/api/search/get") else {
            return []
        }
        comps.queryItems = [
            URLQueryItem(name: "s", value: trimmed),
            URLQueryItem(name: "type", value: "100"),
            URLQueryItem(name: "limit", value: "3")
        ]
        guard let url = comps.url,
              let res = await fetchJSON(NetEaseArtistSearchResponse.self, url: url, headers: ["User-Agent": "Mozilla/5.0"]),
              let artists = res.result?.artists, !artists.isEmpty else {
            return []
        }

        let targetKey = TrackMatchContext.normalizeKey(trimmed)
        for item in artists {
            let names = ([item.name, item.trans].compactMap { $0 }) + (item.alias ?? [])
            let directMatch = names.contains { name in
                let k = TrackMatchContext.normalizeKey(name)
                return !k.isEmpty && (k == targetKey || k.contains(targetKey) || targetKey.contains(k))
            }
            // NetEase's top artist result for romanized Japanese/Chinese names (e.g. "Kenshi Yonezu" -> "米津玄師")
            if directMatch || (item.id == artists.first?.id && !TrackMatchContext.containsCJKOrKanaOrHangul(trimmed)) {
                return names.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            }
        }
        return []
    }

    private static func fetchFromNetEase(
        ctx: TrackMatchContext,
        prioritizedQueries: [String]? = nil
    ) async -> FetchedLyrics? {
        let queries: [String]
        if let prioritizedQueries, !prioritizedQueries.isEmpty {
            queries = prioritizedQueries
        } else {
            let cleanTitle = LRCParser.normalizeQuery(ctx.originalTitle)
            let cleanArtist = LRCParser.normalizeQuery(ctx.originalArtist)
            var list: [String] = []
            if !cleanTitle.isEmpty {
                list.append("\(cleanTitle) \(cleanArtist)".trimmingCharacters(in: .whitespaces))
                if let nativeArtist = ctx.validArtists.first(where: {
                    TrackMatchContext.normalizeKey($0) != TrackMatchContext.normalizeKey(cleanArtist)
                }) {
                    list.append("\(cleanTitle) \(nativeArtist)".trimmingCharacters(in: .whitespaces))
                }
            }
            queries = list
        }

        var scoredSongs: [(song: NetEaseSearchResponse.Result.Song, score: Double, isPrimaryMatch: Bool)] = []
        var seenIds = Set<Int>()

        for q in queries where !q.isEmpty {
            let candidates = await searchNetEaseSongs(query: q, limit: 10)
            for song in candidates where seenIds.insert(song.id).inserted {
                let songArtists = song.artists?.compactMap(\.name) ?? []
                guard !ctx.isUnwantedVariant(candidateTitle: song.name, candidateArtists: songArtists) else { continue }

                let durSeconds = song.duration.map { Double($0) / 1000.0 }
                guard ctx.isDurationAcceptable(durSeconds) else { continue }

                let allAliases = (song.alias ?? []) + (song.transNames ?? [])
                let tDetail = ctx.titleMatchDetail(title: song.name, aliases: allAliases)
                let aScore = ctx.artistMatchScore(artists: songArtists)

                // Strict gate: MUST match BOTH title AND artist (prevents wrong songs by same artist!)
                guard tDetail.score >= 0.6 && aScore >= 0.55 else { continue }

                let directBonus = tDetail.matchesOriginalDirectly ? 0.30 : 0.0
                let albumBonus = ctx.albumMatchScore(album: song.album?.name) >= 0.8 ? 0.25 : 0.0
                let durPenalty = ctx.durationDiff(from: durSeconds) / 10.0
                let score = tDetail.score * 2.5 + directBonus + aScore * 1.8 + albumBonus - durPenalty
                scoredSongs.append((song, score, tDetail.isPrimaryMatch))
            }
            if scoredSongs.contains(where: { $0.isPrimaryMatch && $0.score >= 4.0 }) {
                break
            }
        }

        let ranked = scoredSongs.sorted { $0.score > $1.score }
        guard let topEntry = ranked.first else { return nil }

        var bestSyncedWithoutTrans: FetchedLyrics?
        var bestPlain: FetchedLyrics?

        for entry in ranked.prefix(4) {
            // Never let a weaker alias-only or far-lower-scoring version (e.g. English cover) steal the match
            // when a primary-title candidate already exists in the top tier.
            if topEntry.isPrimaryMatch && !entry.isPrimaryMatch && bestSyncedWithoutTrans != nil {
                continue
            }
            let sameTierAsTop = (topEntry.score - entry.score) <= 0.55 && (!topEntry.isPrimaryMatch || entry.isPrimaryMatch)
            if bestSyncedWithoutTrans != nil && !sameTierAsTop {
                break
            }

            if let bundle = await fetchNetEaseLyricBundle(songId: entry.song.id) {
                let parsed = LRCParser.parse(bundle.rawLRC)
                guard !parsed.lines.isEmpty else { continue }
                let merged = LRCParser.mergeAnnotations(
                    into: parsed.lines,
                    translatedLRC: bundle.translatedLRC,
                    romajiLRC: bundle.romajiLRC
                )
                let fetched = FetchedLyrics(
                    rawText: bundle.rawLRC,
                    translatedRawText: bundle.translatedLRC,
                    romajiRawText: bundle.romajiLRC,
                    source: .netease,
                    isSynced: parsed.isSynced,
                    hasBuiltInTranslation: merged.hasTranslation,
                    lines: merged.lines
                )
                if fetched.isSynced && fetched.hasBuiltInTranslation {
                    return fetched
                }
                if fetched.isSynced && bestSyncedWithoutTrans == nil {
                    bestSyncedWithoutTrans = fetched
                } else if bestPlain == nil {
                    bestPlain = fetched
                }
            }
        }

        return bestSyncedWithoutTrans ?? bestPlain
    }

    private static func searchNetEaseCandidates(query: String) async -> [LyricSearchCandidate] {
        let songs = await searchNetEaseSongs(query: query, limit: 6)
        var output: [LyricSearchCandidate] = []
        for song in songs {
            if let bundle = await fetchNetEaseLyricBundle(songId: song.id) {
                let parsed = LRCParser.parse(bundle.rawLRC)
                guard !parsed.lines.isEmpty else { continue }
                let merged = LRCParser.mergeAnnotations(
                    into: parsed.lines,
                    translatedLRC: bundle.translatedLRC,
                    romajiLRC: bundle.romajiLRC
                )
                let aliasSuffix: String
                if let firstTrans = (song.transNames?.first ?? song.alias?.first), !firstTrans.isEmpty {
                    aliasSuffix = " (\(firstTrans))"
                } else {
                    aliasSuffix = ""
                }
                output.append(LyricSearchCandidate(
                    id: "netease-\(song.id)",
                    title: "\(song.name)\(aliasSuffix)",
                    artist: song.artists?.compactMap(\.name).joined(separator: ", ") ?? "",
                    album: song.album?.name ?? "",
                    duration: song.duration.map { Double($0) / 1000.0 },
                    source: .netease,
                    isSynced: parsed.isSynced,
                    hasBuiltInTranslation: merged.hasTranslation,
                    rawText: bundle.rawLRC,
                    translatedRawText: bundle.translatedLRC,
                    romajiRawText: bundle.romajiLRC
                ))
            }
        }
        return output
    }

    private static func searchNetEaseSongs(query: String, limit: Int) async -> [NetEaseSearchResponse.Result.Song] {
        var comps = URLComponents(string: "https://music.163.com/api/search/get")!
        comps.queryItems = [
            URLQueryItem(name: "s", value: query),
            URLQueryItem(name: "type", value: "1"),
            URLQueryItem(name: "limit", value: "\(limit)")
        ]
        guard let url = comps.url else { return [] }
        let res = await fetchJSON(NetEaseSearchResponse.self, url: url, headers: ["User-Agent": "Mozilla/5.0"])
        return res?.result?.songs ?? []
    }

    private static func fetchNetEaseLyricBundle(songId: Int) async -> NetEaseLyricBundle? {
        var comps = URLComponents(string: "https://music.163.com/api/song/lyric")!
        comps.queryItems = [
            URLQueryItem(name: "id", value: "\(songId)"),
            URLQueryItem(name: "lv", value: "1"),
            URLQueryItem(name: "tv", value: "1"),
            URLQueryItem(name: "rv", value: "1")
        ]
        guard let url = comps.url else { return nil }
        let res = await fetchJSON(NetEaseLyricResponse.self, url: url, headers: ["User-Agent": "Mozilla/5.0"])
        let raw = res?.lrc?.lyric?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !raw.isEmpty else { return nil }

        let trans = res?.tlyric?.lyric?.trimmingCharacters(in: .whitespacesAndNewlines)
        let roma = res?.romalrc?.lyric?.trimmingCharacters(in: .whitespacesAndNewlines)
        return NetEaseLyricBundle(
            rawLRC: raw,
            translatedLRC: (trans?.isEmpty == false) ? trans : nil,
            romajiLRC: (roma?.isEmpty == false) ? roma : nil
        )
    }

    // MARK: - QQ Music Lyrics Source

    private struct QQMusicSearchResponse: Decodable {
        struct DataBlock: Decodable {
            struct SongBlock: Decodable {
                struct Singer: Decodable {
                    let name: String
                }
                struct Song: Decodable {
                    let songmid: String
                    let songname: String
                    let singer: [Singer]?
                    let albumname: String?
                    let interval: Int?
                }
                let list: [Song]?
            }
            let song: SongBlock?
        }
        let data: DataBlock?
    }

    private struct QQMusicLyricResponse: Decodable {
        let lyric: String?
        let trans: String?
    }

    private struct QQMusicLyricBundle {
        let rawLRC: String
        let translatedLRC: String?
    }

    private static func fetchFromQQMusic(
        ctx: TrackMatchContext,
        prioritizedQueries: [String]? = nil
    ) async -> FetchedLyrics? {
        let queries: [String]
        if let prioritizedQueries, !prioritizedQueries.isEmpty {
            queries = prioritizedQueries
        } else {
            let cleanTitle = LRCParser.normalizeQuery(ctx.originalTitle)
            let cleanArtist = LRCParser.normalizeQuery(ctx.originalArtist)
            var list: [String] = []
            if !cleanTitle.isEmpty {
                list.append("\(cleanTitle) \(cleanArtist)".trimmingCharacters(in: .whitespaces))
                if let nativeArtist = ctx.validArtists.first(where: {
                    TrackMatchContext.normalizeKey($0) != TrackMatchContext.normalizeKey(cleanArtist)
                }) {
                    list.append("\(cleanTitle) \(nativeArtist)".trimmingCharacters(in: .whitespaces))
                }
            }
            queries = list
        }

        var scoredSongs: [(song: QQMusicSearchResponse.DataBlock.SongBlock.Song, score: Double, isPrimaryMatch: Bool)] = []
        var seenMids = Set<String>()

        for q in queries where !q.isEmpty {
            let candidates = await searchQQMusicSongs(query: q, limit: 10)
            for song in candidates where !song.songmid.isEmpty && seenMids.insert(song.songmid).inserted {
                let songArtists = song.singer?.map(\.name) ?? []
                guard !ctx.isUnwantedVariant(candidateTitle: song.songname, candidateArtists: songArtists) else { continue }

                let durSeconds = song.interval.map { Double($0) }
                guard ctx.isDurationAcceptable(durSeconds) else { continue }

                let tDetail = ctx.titleMatchDetail(title: song.songname)
                let aScore = ctx.artistMatchScore(artists: songArtists)
                guard tDetail.score >= 0.6 && aScore >= 0.55 else { continue }

                let directBonus = tDetail.matchesOriginalDirectly ? 0.30 : 0.0
                let albumBonus = ctx.albumMatchScore(album: song.albumname) >= 0.8 ? 0.25 : 0.0
                let durPenalty = ctx.durationDiff(from: durSeconds) / 10.0
                let score = tDetail.score * 2.5 + directBonus + aScore * 1.8 + albumBonus - durPenalty
                scoredSongs.append((song, score, tDetail.isPrimaryMatch))
            }
            if scoredSongs.contains(where: { $0.isPrimaryMatch && $0.score >= 4.0 }) {
                break
            }
        }

        let ranked = scoredSongs.sorted { $0.score > $1.score }
        guard let topEntry = ranked.first else { return nil }

        var bestSyncedWithoutTrans: FetchedLyrics?
        var bestPlain: FetchedLyrics?

        for entry in ranked.prefix(4) {
            if topEntry.isPrimaryMatch && !entry.isPrimaryMatch && bestSyncedWithoutTrans != nil {
                continue
            }
            let sameTierAsTop = (topEntry.score - entry.score) <= 0.55 && (!topEntry.isPrimaryMatch || entry.isPrimaryMatch)
            if bestSyncedWithoutTrans != nil && !sameTierAsTop {
                break
            }

            if let bundle = await fetchQQMusicLyricBundle(songMid: entry.song.songmid) {
                let parsed = LRCParser.parse(bundle.rawLRC)
                guard !parsed.lines.isEmpty else { continue }
                let merged = LRCParser.mergeAnnotations(
                    into: parsed.lines,
                    translatedLRC: bundle.translatedLRC,
                    romajiLRC: nil
                )
                let fetched = FetchedLyrics(
                    rawText: bundle.rawLRC,
                    translatedRawText: bundle.translatedLRC,
                    romajiRawText: nil,
                    source: .qqMusic,
                    isSynced: parsed.isSynced,
                    hasBuiltInTranslation: merged.hasTranslation,
                    lines: merged.lines
                )
                if fetched.isSynced && fetched.hasBuiltInTranslation {
                    return fetched
                }
                if fetched.isSynced && bestSyncedWithoutTrans == nil {
                    bestSyncedWithoutTrans = fetched
                } else if bestPlain == nil {
                    bestPlain = fetched
                }
            }
        }

        return bestSyncedWithoutTrans ?? bestPlain
    }

    private static func searchQQMusicCandidates(query: String) async -> [LyricSearchCandidate] {
        let songs = await searchQQMusicSongs(query: query, limit: 6)
        var output: [LyricSearchCandidate] = []
        for song in songs where !song.songmid.isEmpty {
            if let bundle = await fetchQQMusicLyricBundle(songMid: song.songmid) {
                let parsed = LRCParser.parse(bundle.rawLRC)
                guard !parsed.lines.isEmpty else { continue }
                let merged = LRCParser.mergeAnnotations(
                    into: parsed.lines,
                    translatedLRC: bundle.translatedLRC,
                    romajiLRC: nil
                )
                output.append(LyricSearchCandidate(
                    id: "qqmusic-\(song.songmid)",
                    title: song.songname,
                    artist: song.singer?.map(\.name).joined(separator: ", ") ?? "",
                    album: song.albumname ?? "",
                    duration: song.interval.map { Double($0) },
                    source: .qqMusic,
                    isSynced: parsed.isSynced,
                    hasBuiltInTranslation: merged.hasTranslation,
                    rawText: bundle.rawLRC,
                    translatedRawText: bundle.translatedLRC,
                    romajiRawText: nil
                ))
            }
        }
        return output
    }

    private static func searchQQMusicSongs(
        query: String,
        limit: Int
    ) async -> [QQMusicSearchResponse.DataBlock.SongBlock.Song] {
        var comps = URLComponents(string: "https://c.y.qq.com/soso/fcgi-bin/client_search_cp")!
        comps.queryItems = [
            URLQueryItem(name: "p", value: "1"),
            URLQueryItem(name: "n", value: "\(limit)"),
            URLQueryItem(name: "w", value: query),
            URLQueryItem(name: "format", value: "json")
        ]
        guard let url = comps.url else { return [] }
        let res = await fetchJSON(
            QQMusicSearchResponse.self,
            url: url,
            headers: ["User-Agent": "Mozilla/5.0", "Referer": "https://y.qq.com/"]
        )
        return res?.data?.song?.list ?? []
    }

    private static func fetchQQMusicLyricBundle(songMid: String) async -> QQMusicLyricBundle? {
        var comps = URLComponents(string: "https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg")!
        comps.queryItems = [
            URLQueryItem(name: "songmid", value: songMid),
            URLQueryItem(name: "g_tk", value: "5381"),
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "inCharset", value: "utf8"),
            URLQueryItem(name: "outCharset", value: "utf-8"),
            URLQueryItem(name: "nobase64", value: "0")
        ]
        guard let url = comps.url else { return nil }
        let res = await fetchJSON(
            QQMusicLyricResponse.self,
            url: url,
            headers: ["User-Agent": "Mozilla/5.0", "Referer": "https://y.qq.com/"]
        )
        guard let raw = decodeQQBase64Lyric(res?.lyric), !raw.isEmpty else { return nil }
        let trans = decodeQQBase64Lyric(res?.trans)
        return QQMusicLyricBundle(
            rawLRC: raw,
            translatedLRC: (trans?.isEmpty == false) ? trans : nil
        )
    }

    private static func decodeQQBase64Lyric(_ base64: String?) -> String? {
        guard let base64, !base64.isEmpty,
              let data = Data(base64Encoded: base64, options: .ignoreUnknownCharacters),
              var text = String(data: data, encoding: .utf8) else {
            return nil
        }
        // Unescape common HTML entities that appear in QQ Music LRC payloads
        text = text
            .replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&#39;", with: "'")
            .replacingOccurrences(of: "&quot;", with: "\"")
            .replacingOccurrences(of: "&amp;", with: "&")
            .replacingOccurrences(of: "&lt;", with: "<")
            .replacingOccurrences(of: "&gt;", with: ">")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    private static func fetchJSON<T: Decodable>(_ type: T.Type, url: URL, headers: [String: String] = [:]) async -> T? {
        var request = URLRequest(url: url)
        request.setValue("AppleMusicLyricsTranslator/1.2", forHTTPHeaderField: "User-Agent")
        for (k, v) in headers {
            request.setValue(v, forHTTPHeaderField: k)
        }
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return nil
            }
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            return nil
        }
    }
}
