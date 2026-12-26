import Foundation
import CryptoKit

struct FetchedLyrics: Codable {
    let rawText: String
    let translatedRawText: String?
    let romajiRawText: String?
    let yrcRawText: String?
    let source: LyricsSource
    let isSynced: Bool
    let hasBuiltInTranslation: Bool
    let lines: [LyricLine]
    let amllPlatformFolder: String?
    let amllTrackId: String?

    init(
        rawText: String,
        translatedRawText: String?,
        romajiRawText: String?,
        yrcRawText: String? = nil,
        source: LyricsSource,
        isSynced: Bool,
        hasBuiltInTranslation: Bool,
        lines: [LyricLine],
        amllPlatformFolder: String? = nil,
        amllTrackId: String? = nil
    ) {
        self.rawText = rawText
        self.translatedRawText = translatedRawText
        self.romajiRawText = romajiRawText
        self.yrcRawText = yrcRawText
        self.source = source
        self.isSynced = isSynced
        self.hasBuiltInTranslation = hasBuiltInTranslation
        self.lines = lines
        self.amllPlatformFolder = amllPlatformFolder
        self.amllTrackId = amllTrackId
    }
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
    let yrcRawText: String?

    init(
        id: String,
        title: String,
        artist: String,
        album: String,
        duration: TimeInterval?,
        source: LyricsSource,
        isSynced: Bool,
        hasBuiltInTranslation: Bool,
        rawText: String,
        translatedRawText: String?,
        romajiRawText: String?,
        yrcRawText: String? = nil
    ) {
        self.id = id
        self.title = title
        self.artist = artist
        self.album = album
        self.duration = duration
        self.source = source
        self.isSynced = isSynced
        self.hasBuiltInTranslation = hasBuiltInTranslation
        self.rawText = rawText
        self.translatedRawText = translatedRawText
        self.romajiRawText = romajiRawText
        self.yrcRawText = yrcRawText
    }
}

enum LyricsFetcher {
    private static let maxDurationTolerance: TimeInterval = 15.0
    private static let jsonDecoder = JSONDecoder()

    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 18
        return URLSession(configuration: config)
    }()

    private static let fastSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.timeoutIntervalForRequest = 3.0
        config.timeoutIntervalForResource = 5.5
        return URLSession(configuration: config)
    }()

    private static let jwtPrefixBytes = Data("eyJ".utf8)
    private static let jwtRegex = try! NSRegularExpression(
        pattern: #"eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}"#
    )
    private static let appleMusicAssetJSRegex = try! NSRegularExpression(
        pattern: #"(/assets/index[A-Za-z0-9._~-]*\.js)"#
    )

    private actor ArtistAliasCache {
        static let shared = ArtistAliasCache()
        private var cache: [String: [String]] = [:]
        private var order: [String] = []
        private let maxEntries = 128

        func get(_ key: String) -> [String]? {
            cache[key]
        }

        func set(_ key: String, aliases: [String]) {
            if cache[key] != nil {
                order.removeAll { $0 == key }
            } else if order.count >= maxEntries {
                let evicted = order.removeFirst()
                cache.removeValue(forKey: evicted)
            }
            order.append(key)
            cache[key] = aliases
        }
    }

    /// Bounded negative cache for tracks confirmed HTTP 404 on all `amll-ttml-db` mirrors,
    /// avoiding repeat CDN 404 requests when replaying cached tracks.
    private actor AMLLMissCache {
        static let shared = AMLLMissCache()
        private var misses: [String: Date] = [:]
        private var order: [String] = []
        private let maxEntries = 256
        private let ttl: TimeInterval = 24 * 3600

        func isKnownMiss(_ key: String) -> Bool {
            guard let ts = misses[key] else { return false }
            if Date().timeIntervalSince(ts) <= ttl {
                return true
            }
            misses.removeValue(forKey: key)
            order.removeAll { $0 == key }
            return false
        }

        func markMiss(_ key: String) {
            if misses[key] != nil {
                order.removeAll { $0 == key }
            } else if order.count >= maxEntries {
                let evicted = order.removeFirst()
                misses.removeValue(forKey: evicted)
            }
            order.append(key)
            misses[key] = Date()
        }
    }

    private actor AppleMusicAuthCache {
        static let shared = AppleMusicAuthCache()

        private struct DiskPayload: Codable {
            var developerToken: String?
            var developerTokenExpiresAt: Date?
            var storefrontByMutHash: [String: String]?
        }

        private var developerToken: String?
        private var developerTokenExpiresAt: Date = .distantPast
        private var storefrontCache: [String: String] = [:]
        private var loadedFromDisk = false
        private var inFlightRefreshTask: Task<String?, Never>?
        private let maxStorefrontEntries = 16

        private static var cacheURL: URL {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            let dir = appSupport.appendingPathComponent("AppleMusicLyricsTranslator", isDirectory: true)
            return dir.appendingPathComponent("am_auth_cache.json")
        }

        private static func hashToken(_ token: String) -> String {
            let digest = SHA256.hash(data: Data(token.utf8))
            return digest.map { String(format: "%02x", $0) }.joined()
        }

        private static func decodeJWTExpiry(_ jwt: String) -> Date? {
            let parts = jwt.split(separator: ".")
            guard parts.count >= 2 else { return nil }
            var b64 = String(parts[1])
                .replacingOccurrences(of: "-", with: "+")
                .replacingOccurrences(of: "_", with: "/")
            while b64.count % 4 != 0 { b64 += "=" }
            guard let data = Data(base64Encoded: b64),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let exp = obj["exp"] as? TimeInterval else {
                return nil
            }
            return Date(timeIntervalSince1970: exp)
        }

        private func loadFromDiskIfNeeded() {
            guard !loadedFromDisk else { return }
            loadedFromDisk = true
            guard let data = try? Data(contentsOf: Self.cacheURL),
                  let payload = try? JSONDecoder().decode(DiskPayload.self, from: data) else {
                return
            }
            if let tok = payload.developerToken, !tok.isEmpty,
               let exp = payload.developerTokenExpiresAt, exp > Date().addingTimeInterval(3600) {
                developerToken = tok
                developerTokenExpiresAt = exp
            }
            if let map = payload.storefrontByMutHash {
                storefrontCache = map
            }
        }

        private func persistToDisk() {
            let url = Self.cacheURL
            let fm = FileManager.default
            try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            let payload = DiskPayload(
                developerToken: developerToken,
                developerTokenExpiresAt: developerTokenExpiresAt > Date() ? developerTokenExpiresAt : nil,
                storefrontByMutHash: storefrontCache
            )
            if let data = try? JSONEncoder().encode(payload) {
                try? data.write(to: url, options: .atomic)
                try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            }
        }

        func getDeveloperToken(forceRefresh: Bool = false) async -> String? {
            loadFromDiskIfNeeded()
            if !forceRefresh,
               let cached = developerToken,
               developerTokenExpiresAt > Date().addingTimeInterval(3600) {
                return cached
            }
            // Coalesce concurrent scrapes so launch warmup + first track fetch never download multi-MB JS twice
            if let existingTask = inFlightRefreshTask {
                return await existingTask.value
            }
            let task = Task<String?, Never> {
                await LyricsFetcher.scrapeAppleMusicDeveloperToken()
            }
            inFlightRefreshTask = task
            let fresh = await task.value
            inFlightRefreshTask = nil

            if let fresh {
                developerToken = fresh
                developerTokenExpiresAt = Self.decodeJWTExpiry(fresh) ?? Date().addingTimeInterval(24 * 3600)
                persistToDisk()
                return fresh
            }
            return developerToken
        }

        func invalidateDeveloperToken() {
            loadFromDiskIfNeeded()
            developerToken = nil
            developerTokenExpiresAt = .distantPast
            persistToDisk()
        }

        func cachedStorefront(for tokenKey: String) -> String? {
            loadFromDiskIfNeeded()
            return storefrontCache[Self.hashToken(tokenKey)]
        }

        func setStorefront(_ sf: String, for tokenKey: String) {
            loadFromDiskIfNeeded()
            let key = Self.hashToken(tokenKey)
            if storefrontCache[key] != sf {
                if storefrontCache[key] == nil && storefrontCache.count >= maxStorefrontEntries,
                   let firstKey = storefrontCache.keys.first {
                    storefrontCache.removeValue(forKey: firstKey)
                }
                storefrontCache[key] = sf
                persistToDisk()
            }
        }
    }

    static func warmUpAppleMusicAuthIfNeeded(mediaUserToken: String) async {
        let cleanMut = mediaUserToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanMut.isEmpty else { return }
        if let devToken = await AppleMusicAuthCache.shared.getDeveloperToken() {
            _ = await resolveAppleMusicStorefront(devToken: devToken, mediaUserToken: cleanMut)
        }
    }

    // MARK: - Strict Matching Context

    private struct TrackMatchContext {
        private static let traditionalToSimplified = StringTransform("Traditional-Simplified")
        private static let alphanumerics = CharacterSet.alphanumerics
        private static let nonAlphanumerics = CharacterSet.alphanumerics.inverted
        private static let bilingualTrimSet = CharacterSet(charactersIn: " ()（）[]【】")
        private static let bilingualSeparators = [" - ", " / ", " | ", "（", "("]
        private static let unwantedSubstrings = [
            "instrumental", "off vocal", "off-vocal", "karaoke", "ringtone",
            "marimba", "8-bit", "8 bit", "music box", "lullaby",
            "english ver", "eng ver", "japanese ver", "jp ver", "jpn ver",
            "chinese ver", "korean ver", "dome live", "sped up", "slowed", "nightcore",
            "伴奏", "纯音乐", "消音", "翻唱", "dj版", "dj remix", "メロディー",
            "ライブ", "现场版", "演唱会"
        ]
        private static let unwantedWords = ["live", "cover", "remix", "acoustic", "concert", "unplugged"]

        struct NormalizedEntry {
            let raw: String
            let key: String
            let tokens: Set<String>
            let hasNonLatin: Bool

            init(_ raw: String) {
                self.raw = raw
                var s = raw.precomposedStringWithCompatibilityMapping
                if TrackMatchContext.containsCJKIdeograph(s),
                   let simplified = s.applyingTransform(TrackMatchContext.traditionalToSimplified, reverse: false) {
                    s = simplified
                }
                s = s.lowercased()
                let filtered = s.unicodeScalars.filter { TrackMatchContext.alphanumerics.contains($0) }
                let k = String(String.UnicodeScalarView(filtered))
                self.key = k
                let parts = s.components(separatedBy: TrackMatchContext.nonAlphanumerics).filter { !$0.isEmpty }
                self.tokens = Set(parts)
                self.hasNonLatin = TrackMatchContext.containsCJKOrKanaOrHangul(k)
            }
        }

        let originalTitle: String
        let originalArtist: String
        let originalAlbum: String
        let duration: TimeInterval
        var validTitles: [String]
        var validArtists: [String]

        private var validTitleEntries: [NormalizedEntry]
        private var validArtistEntries: [NormalizedEntry]
        private let origTitleEntries: [NormalizedEntry]
        private let origHasNonLatin: Bool
        private let origTitleAlbumLower: String
        private let origTitleAlbumTokens: Set<String>
        private let origAlbumCleanEntry: NormalizedEntry?
        private let origAlbumRawEntry: NormalizedEntry?

        init(track: TrackInfo) {
            let cleanTitle = LRCParser.normalizeQuery(track.name)
            let cleanArtist = LRCParser.normalizeQuery(track.artist)
            self.originalTitle = track.name
            self.originalArtist = track.artist
            self.originalAlbum = track.album
            self.duration = track.duration

            let dedupTitles = Self.deduplicatedEntries([cleanTitle, track.name])
            let dedupArtists = Self.deduplicatedEntries([cleanArtist, track.artist])
            self.validTitles = dedupTitles.map(\.raw)
            self.validTitleEntries = dedupTitles
            self.validArtists = dedupArtists.map(\.raw)
            self.validArtistEntries = dedupArtists

            self.origTitleEntries = [cleanTitle, track.name]
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .map { NormalizedEntry($0) }
            self.origHasNonLatin = Self.containsCJKOrKanaOrHangul(track.name)
            let combinedOrig = "\(track.name) \(track.album)"
            self.origTitleAlbumLower = combinedOrig.lowercased()
            self.origTitleAlbumTokens = Self.wordTokens(combinedOrig)

            let origAlbumClean = LRCParser.normalizeQuery(track.album)
            if !origAlbumClean.isEmpty {
                self.origAlbumCleanEntry = NormalizedEntry(origAlbumClean)
                self.origAlbumRawEntry = NormalizedEntry(track.album)
            } else {
                self.origAlbumCleanEntry = nil
                self.origAlbumRawEntry = nil
            }
        }

        mutating func addTitles(_ newTitles: [String]) {
            var expanded: [String] = []
            for t in newTitles {
                let trimmed = t.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                expanded.append(LRCParser.normalizeQuery(trimmed))
                expanded.append(trimmed)
            }
            let dedup = Self.deduplicatedEntries(validTitles + expanded)
            validTitles = dedup.map(\.raw)
            validTitleEntries = dedup
        }

        mutating func addArtists(_ newArtists: [String]) {
            var expanded: [String] = []
            for a in newArtists {
                let trimmed = a.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                expanded.append(LRCParser.normalizeQuery(trimmed))
                expanded.append(trimmed)
            }
            let dedup = Self.deduplicatedEntries(validArtists + expanded)
            validArtists = dedup.map(\.raw)
            validArtistEntries = dedup
        }

        private static func deduplicatedEntries(_ items: [String]) -> [NormalizedEntry] {
            var seen = Set<String>()
            var result: [NormalizedEntry] = []
            for item in items {
                let trimmed = item.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let entry = NormalizedEntry(trimmed)
                if !entry.key.isEmpty && seen.insert(entry.key).inserted {
                    result.append(entry)
                }
            }
            return result
        }

        func isUnwantedVariant(candidateTitle: String, candidateArtists: [String]) -> Bool {
            let candLower = "\(candidateTitle) \(candidateArtists.joined(separator: " "))".lowercased()

            for token in Self.unwantedSubstrings {
                if candLower.contains(token) && !origTitleAlbumLower.contains(token) {
                    return true
                }
            }

            let candTokens = Self.wordTokens(candidateTitle)
            for word in Self.unwantedWords {
                if candTokens.contains(word) && !origTitleAlbumTokens.contains(word) {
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
            let primaryEntries = (Self.splitBilingualSegments(title) + [LRCParser.normalizeQuery(title), title])
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .map { NormalizedEntry($0) }

            var primaryBest = 0.0
            for cand in primaryEntries {
                for valid in validTitleEntries {
                    primaryBest = max(primaryBest, Self.similarityScore(cand, valid))
                    if primaryBest >= 1.0 { break }
                }
                if primaryBest >= 1.0 { break }
            }

            var directOrigBest = 0.0
            for cand in primaryEntries {
                for orig in origTitleEntries {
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

            let aliasEntries = aliases
                .flatMap { Self.splitBilingualSegments($0) + [LRCParser.normalizeQuery($0), $0] }
                .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                .map { NormalizedEntry($0) }

            var rawAliasBest = 0.0
            for cand in aliasEntries {
                for valid in validTitleEntries {
                    rawAliasBest = max(rawAliasBest, Self.similarityScore(cand, valid))
                    if rawAliasBest >= 1.0 { break }
                }
                if rawAliasBest >= 1.0 { break }
            }

            // Discount alias-only matches so foreign-language covers (e.g. "Just a Little Step" with alias "もう少しだけ")
            // never tie or beat the actual primary-title match, while still allowing cross-language matches when no primary match exists.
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
            guard let origClean = origAlbumCleanEntry,
                  let origRaw = origAlbumRawEntry,
                  let album,
                  !album.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return 0.0
            }
            let candClean = NormalizedEntry(LRCParser.normalizeQuery(album))
            let candRaw = NormalizedEntry(album)
            return max(Self.similarityScore(candClean, origClean), Self.similarityScore(candRaw, origRaw))
        }

        func artistMatchScore(artists: [String]) -> Double {
            if validArtistEntries.isEmpty { return 1.0 }
            let joined = artists.joined(separator: " ")
            let candidateVariants = (artists + [joined]).map { NormalizedEntry($0) }

            var best = 0.0
            for cand in candidateVariants {
                for valid in validArtistEntries {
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
            if containsCJKIdeograph(s),
               let simplified = s.applyingTransform(traditionalToSimplified, reverse: false) {
                s = simplified
            }
            s = s.lowercased()
            let filtered = s.unicodeScalars.filter { alphanumerics.contains($0) }
            return String(String.UnicodeScalarView(filtered))
        }

        static func wordTokens(_ raw: String) -> Set<String> {
            var s = raw.precomposedStringWithCompatibilityMapping
            if containsCJKIdeograph(s),
               let simplified = s.applyingTransform(traditionalToSimplified, reverse: false) {
                s = simplified
            }
            s = s.lowercased()
            let parts = s.components(separatedBy: nonAlphanumerics)
                .filter { !$0.isEmpty }
            return Set(parts)
        }

        static func containsCJKIdeograph(_ s: String) -> Bool {
            for scalar in s.unicodeScalars {
                let v = scalar.value
                if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) || (0xF900...0xFAFF).contains(v) {
                    return true
                }
            }
            return false
        }

        static func similarityScore(_ a: String, _ b: String) -> Double {
            similarityScore(NormalizedEntry(a), NormalizedEntry(b))
        }

        static func similarityScore(_ a: NormalizedEntry, _ b: NormalizedEntry) -> Double {
            let ka = a.key
            let kb = b.key
            guard !ka.isEmpty, !kb.isEmpty else { return 0.0 }
            if ka == kb { return 1.0 }

            let shorter = min(ka.count, kb.count)
            let longer = max(ka.count, kb.count)
            let hasNonLatin = a.hasNonLatin || b.hasNonLatin

            // Substring match when meaningful length
            let minSubLen = hasNonLatin ? 2 : 4
            if shorter >= minSubLen && (ka.contains(kb) || kb.contains(ka)) {
                let ratio = Double(shorter) / Double(longer)
                return 0.72 + 0.23 * ratio
            }

            // Word-token Jaccard overlap for Latin/English titles
            let ta = a.tokens
            let tb = b.tokens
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
                let setA = Set(ka)
                let setB = Set(kb)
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
            for sep in bilingualSeparators {
                if text.contains(sep) {
                    let parts = text.components(separatedBy: sep)
                        .map { $0.trimmingCharacters(in: bilingualTrimSet) }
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
        providerConfig: LyricsTranslator.ProviderConfig? = nil,
        appleMusicMediaUserToken: String? = nil,
        preferBuiltInTranslation: Bool = true
    ) async -> FetchedLyrics? {
        await fetchBestLyricsStreaming(
            for: track,
            preferredSource: preferredSource,
            providerConfig: providerConfig,
            appleMusicMediaUserToken: appleMusicMediaUserToken,
            preferBuiltInTranslation: preferBuiltInTranslation,
            onIntermediate: nil
        )
    }

    /// Streams the fastest available synced lyrics via `onIntermediate` immediately (e.g. ~350ms NetEase)
    /// without blocking on slower parallel sources, then returns the final best result (e.g. official
    /// Apple Music syllable TTML enriched with built-in translation) for seamless in-place upgrade.
    static func fetchBestLyricsStreaming(
        for track: TrackInfo,
        preferredSource: PreferredLyricsSource = .neteaseFirst,
        providerConfig: LyricsTranslator.ProviderConfig? = nil,
        appleMusicMediaUserToken: String? = nil,
        preferBuiltInTranslation: Bool = true,
        onIntermediate: (@Sendable (FetchedLyrics) -> Void)? = nil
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

        // 1b. Streaming concurrent race: when Media-User-Token is configured, run official Apple Music TTML
        //     and primary lyrics source in parallel. Whichever arrives first immediately updates the UI!
        let cleanMut = appleMusicMediaUserToken?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var appleLineOnlyFallback: FetchedLyrics?
        if !cleanMut.isEmpty {
            let amCtx = ctx
            let directAdamId = track.appleMusicTrackId
            let emit = onIntermediate

            actor RaceGate {
                var emittedFirst = false
                var emittedAppleSyllables = false
                func shouldEmitPrimary() -> Bool {
                    if emittedAppleSyllables { return false }
                    if !emittedFirst {
                        emittedFirst = true
                        return true
                    }
                    return false
                }
                func markAppleSyllables() -> Bool {
                    emittedAppleSyllables = true
                    emittedFirst = true
                    return true
                }
            }
            let gate = RaceGate()

            enum RaceOutcome {
                case apple(FetchedLyrics?)
                case primary(FetchedLyrics?, [String])
            }

            var amResult: FetchedLyrics?
            var primaryResult: FetchedLyrics?
            var discoveredAliases: [String] = []

            await withTaskGroup(of: RaceOutcome.self) { group in
                group.addTask {
                    let res = await fetchFromAppleMusicOfficial(
                        ctx: amCtx,
                        mediaUserToken: cleanMut,
                        directTrackId: directAdamId
                    )
                    if !Task.isCancelled,
                       let res,
                       res.lines.contains(where: { !($0.words?.isEmpty ?? true) }) {
                        if await gate.markAppleSyllables() {
                            emit?(res)
                        }
                    }
                    return .apple(res)
                }

                group.addTask {
                    var localCtx = amCtx
                    var aliases: [String] = []
                    let cleanArtist = LRCParser.normalizeQuery(localCtx.originalArtist)
                    // Use cached aliases immediately without extra network RTT; if uncached, search directly first!
                    if !cleanArtist.isEmpty {
                        let aliasKey = TrackMatchContext.normalizeKey(cleanArtist)
                        if let cached = await ArtistAliasCache.shared.get(aliasKey) {
                            aliases = cached
                            localCtx.addArtists(cached)
                        }
                    }

                    func runPrimary(_ c: TrackMatchContext) async -> FetchedLyrics? {
                        if Task.isCancelled { return nil }
                        switch preferredSource {
                        case .neteaseFirst:
                            if let ne = await fetchFromNetEase(ctx: c) { return ne }
                            if Task.isCancelled { return nil }
                            return await fetchFromQQMusic(ctx: c)
                        case .qqMusicFirst:
                            if let qq = await fetchFromQQMusic(ctx: c) { return qq }
                            if Task.isCancelled { return nil }
                            return await fetchFromNetEase(ctx: c)
                        case .lrclibFirst:
                            if let lrc = await fetchBestLRCLIBMatch(ctx: c) { return lrc.fetched }
                            if Task.isCancelled { return nil }
                            return await fetchFromNetEase(ctx: c)
                        }
                    }

                    var hit = await runPrimary(localCtx)
                    if !Task.isCancelled && hit == nil && aliases.isEmpty && !cleanArtist.isEmpty {
                        aliases = await fetchNetEaseArtistAliases(artist: cleanArtist)
                        if !Task.isCancelled && !aliases.isEmpty {
                            localCtx.addArtists(aliases)
                            hit = await runPrimary(localCtx)
                        }
                    }
                    if !Task.isCancelled, let hit, hit.isSynced, await gate.shouldEmitPrimary() {
                        emit?(hit)
                    }
                    return .primary(hit, aliases)
                }

                for await outcome in group {
                    switch outcome {
                    case .apple(let res):
                        amResult = res
                        // If Apple Music official syllable TTML needs no built-in translation enrichment, cancel primary immediately!
                        if let res, res.lines.contains(where: { !($0.words?.isEmpty ?? true) }) {
                            let needsEnrichment = preferBuiltInTranslation
                                && !res.hasBuiltInTranslation
                                && LRCParser.detectLanguage(lines: res.lines).needsTranslation
                            if !needsEnrichment {
                                group.cancelAll()
                            }
                        }
                    case .primary(let res, let aliases):
                        primaryResult = res
                        discoveredAliases = aliases
                    }
                }
            }

            if Task.isCancelled { return nil }
            if !discoveredAliases.isEmpty {
                ctx.addArtists(discoveredAliases)
            }

            if let amResult {
                let amHasSyllables = amResult.lines.contains { !($0.words?.isEmpty ?? true) }
                if amHasSyllables {
                    // Enrich Apple Music official syllable TTML with built-in translation from concurrent primary result (0 extra latency)
                    if preferBuiltInTranslation,
                       !amResult.hasBuiltInTranslation,
                       let primary = primaryResult,
                       primary.translatedRawText != nil || primary.romajiRawText != nil,
                       LRCParser.detectLanguage(lines: amResult.lines).needsTranslation {
                        let merged = LRCParser.mergeAnnotations(
                            into: amResult.lines,
                            translatedLRC: primary.translatedRawText,
                            romajiLRC: primary.romajiRawText
                        )
                        return FetchedLyrics(
                            rawText: amResult.rawText,
                            translatedRawText: primary.translatedRawText,
                            romajiRawText: primary.romajiRawText,
                            yrcRawText: amResult.yrcRawText,
                            source: .appleMusic,
                            isSynced: true,
                            hasBuiltInTranslation: merged.hasTranslation,
                            lines: merged.lines
                        )
                    }
                    return amResult
                }
                appleLineOnlyFallback = amResult
            }

            if let primaryResult {
                return primaryResult
            }
        } else {
            // 2. Direct search first when artist alias isn't cached yet to save ~227ms RTT
            let cleanArtist = LRCParser.normalizeQuery(ctx.originalArtist)
            var usedCachedAliases = false
            if !cleanArtist.isEmpty {
                let aliasKey = TrackMatchContext.normalizeKey(cleanArtist)
                if let cached = await ArtistAliasCache.shared.get(aliasKey) {
                    ctx.addArtists(cached)
                    usedCachedAliases = true
                }
            }

            func runDirectPrimary(_ c: TrackMatchContext) async -> FetchedLyrics? {
                if Task.isCancelled { return nil }
                switch preferredSource {
                case .neteaseFirst:
                    if let ne = await fetchFromNetEase(ctx: c) { return ne }
                    if Task.isCancelled { return nil }
                    return await fetchFromQQMusic(ctx: c)
                case .qqMusicFirst:
                    if let qq = await fetchFromQQMusic(ctx: c) { return qq }
                    if Task.isCancelled { return nil }
                    return await fetchFromNetEase(ctx: c)
                case .lrclibFirst:
                    if let lrc = await fetchBestLRCLIBMatch(ctx: c) { return lrc.fetched }
                    if Task.isCancelled { return nil }
                    if let ne = await fetchFromNetEase(ctx: c) { return ne }
                    if Task.isCancelled { return nil }
                    return await fetchFromQQMusic(ctx: c)
                }
            }

            if let directHit = await runDirectPrimary(ctx) {
                return directHit
            }
            if Task.isCancelled { return nil }

            // Only pay the artist-alias lookup RTT when direct search missed
            if !usedCachedAliases && !cleanArtist.isEmpty {
                let artistAliases = await fetchNetEaseArtistAliases(artist: cleanArtist)
                if Task.isCancelled { return nil }
                if !artistAliases.isEmpty {
                    ctx.addArtists(artistAliases)
                    if let aliasHit = await runDirectPrimary(ctx) {
                        return aliasHit
                    }
                }
            }
        }

        if Task.isCancelled { return nil }
        // Both branches above already ran direct primary search; only fallback stages remain below
        switch preferredSource {
        case .neteaseFirst:
            // 2b. Cross-region iTunes resolution (e.g. "The Old Man and the Sea" -> "老人と海 | ヨルシカ")
            if Task.isCancelled { return nil }
            let itunesAliases = await resolveAliasesViaITunes(ctx: ctx)
            if Task.isCancelled { return nil }
            if !itunesAliases.titles.isEmpty || !itunesAliases.artists.isEmpty {
                ctx.addTitles(itunesAliases.titles)
                ctx.addArtists(itunesAliases.artists)
                if let netease = await fetchFromNetEase(ctx: ctx, prioritizedQueries: itunesAliases.queries) {
                    return netease
                }
                if Task.isCancelled { return nil }
                if let qq = await fetchFromQQMusic(ctx: ctx, prioritizedQueries: itunesAliases.queries) {
                    return qq
                }
            }

            // 2c. Query LRCLIB; if LRCLIB returns a bilingual title (e.g. "老人と海 - The Old Man and the Sea"),
            // try NetEase/QQ once more with the native segment to get built-in translation, else return verified LRCLIB
            if Task.isCancelled { return nil }
            let lrcCandidate = await fetchBestLRCLIBMatch(ctx: ctx)
            if Task.isCancelled { return nil }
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
                    if Task.isCancelled { return nil }
                    if let qq = await fetchFromQQMusic(ctx: ctx, prioritizedQueries: queries) {
                        return qq
                    }
                }
            }

            // 2d. Last-resort LLM native title resolver (still strictly verified by artist + title + duration!)
            if Task.isCancelled { return nil }
            if let config = providerConfig {
                let llmAliases = await LyricsTranslator.resolveNativeAliases(
                    trackTitle: LRCParser.normalizeQuery(ctx.originalTitle),
                    artist: LRCParser.normalizeQuery(ctx.originalArtist),
                    config: config
                )
                if Task.isCancelled { return nil }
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
                    if Task.isCancelled { return nil }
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
            if Task.isCancelled { return nil }
            let itunesAliases = await resolveAliasesViaITunes(ctx: ctx)
            if Task.isCancelled { return nil }
            if !itunesAliases.titles.isEmpty || !itunesAliases.artists.isEmpty {
                ctx.addTitles(itunesAliases.titles)
                ctx.addArtists(itunesAliases.artists)
                if let qq = await fetchFromQQMusic(ctx: ctx, prioritizedQueries: itunesAliases.queries) {
                    return qq
                }
                if Task.isCancelled { return nil }
                if let netease = await fetchFromNetEase(ctx: ctx, prioritizedQueries: itunesAliases.queries) {
                    return netease
                }
            }

            if Task.isCancelled { return nil }
            let lrcCandidate = await fetchBestLRCLIBMatch(ctx: ctx)
            if Task.isCancelled { return nil }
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
                    if Task.isCancelled { return nil }
                    if let netease = await fetchFromNetEase(ctx: ctx, prioritizedQueries: queries) {
                        return netease
                    }
                }
            }

            if Task.isCancelled { return nil }
            if let config = providerConfig {
                let llmAliases = await LyricsTranslator.resolveNativeAliases(
                    trackTitle: LRCParser.normalizeQuery(ctx.originalTitle),
                    artist: LRCParser.normalizeQuery(ctx.originalArtist),
                    config: config
                )
                if Task.isCancelled { return nil }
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
                    if Task.isCancelled { return nil }
                    if let netease = await fetchFromNetEase(ctx: ctx, prioritizedQueries: llmQueries) {
                        return netease
                    }
                }
            }

            if let lrcCandidate {
                return lrcCandidate.fetched
            }

        case .lrclibFirst:
            if Task.isCancelled { return nil }
            let itunesAliases = await resolveAliasesViaITunes(ctx: ctx)
            if Task.isCancelled { return nil }
            if !itunesAliases.titles.isEmpty || !itunesAliases.artists.isEmpty {
                ctx.addTitles(itunesAliases.titles)
                ctx.addArtists(itunesAliases.artists)
                if let lrc = await fetchBestLRCLIBMatch(ctx: ctx) {
                    return lrc.fetched
                }
                if Task.isCancelled { return nil }
                if let netease = await fetchFromNetEase(ctx: ctx, prioritizedQueries: itunesAliases.queries) {
                    return netease
                }
                if Task.isCancelled { return nil }
                if let qq = await fetchFromQQMusic(ctx: ctx, prioritizedQueries: itunesAliases.queries) {
                    return qq
                }
            }
            if Task.isCancelled { return nil }
            if let config = providerConfig {
                let llmAliases = await LyricsTranslator.resolveNativeAliases(
                    trackTitle: LRCParser.normalizeQuery(ctx.originalTitle),
                    artist: LRCParser.normalizeQuery(ctx.originalArtist),
                    config: config
                )
                if Task.isCancelled { return nil }
                if !llmAliases.titles.isEmpty || !llmAliases.artists.isEmpty {
                    ctx.addTitles(llmAliases.titles)
                    ctx.addArtists(llmAliases.artists)
                    let targetArtist = llmAliases.artists.first ?? LRCParser.normalizeQuery(ctx.originalArtist)
                    let llmQueries = llmAliases.titles.prefix(2).map { "\($0) \(targetArtist)".trimmingCharacters(in: .whitespaces) }
                    if let netease = await fetchFromNetEase(ctx: ctx, prioritizedQueries: llmQueries) {
                        return netease
                    }
                    if Task.isCancelled { return nil }
                    if let qq = await fetchFromQQMusic(ctx: ctx, prioritizedQueries: llmQueries) {
                        return qq
                    }
                    if Task.isCancelled { return nil }
                    if let lrc = await fetchBestLRCLIBMatch(ctx: ctx) {
                        return lrc.fetched
                    }
                }
            }
        }

        // 2f. Official Apple Music line-only TTML fallback if no other synced source matched
        if let appleLineOnlyFallback {
            return appleLineOnlyFallback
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
        let cleanTitleKey = TrackMatchContext.normalizeKey(cleanTitle)
        let cleanArtistKey = TrackMatchContext.normalizeKey(cleanArtist)

        var storefrontResults = Array(repeating: [ITunesSearchResponse.Item](), count: storefronts.count)
        await withTaskGroup(of: (Int, [ITunesSearchResponse.Item]).self) { group in
            for (idx, country) in storefronts.enumerated() {
                group.addTask {
                    guard var comps = URLComponents(string: "https://itunes.apple.com/search") else {
                        return (idx, [])
                    }
                    comps.queryItems = [
                        URLQueryItem(name: "term", value: searchTerm),
                        URLQueryItem(name: "entity", value: "song"),
                        URLQueryItem(name: "limit", value: "10"),
                        URLQueryItem(name: "country", value: country)
                    ]
                    guard let url = comps.url,
                          let resp = await fetchJSON(ITunesSearchResponse.self, url: url),
                          let items = resp.results else {
                        return (idx, [])
                    }
                    return (idx, items)
                }
            }
            for await (idx, items) in group {
                storefrontResults[idx] = items
            }
        }

        var resolvedTitles: [String] = []
        var resolvedArtists: [String] = []
        var queries: [String] = []

        for items in storefrontResults where !items.isEmpty {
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
                let titleChanged = TrackMatchContext.normalizeKey(cleanResolvedTitle) != cleanTitleKey
                let artistChanged = TrackMatchContext.normalizeKey(cleanResolvedArtist) != cleanArtistKey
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
                if record.instrumental != true, let fetched = convertLRCLIBRecord(record) {
                    return (fetched, record.trackName ?? record.name ?? cleanTitle)
                }
            }
        }
        if Task.isCancelled { return nil }

        // 2. Search across original and resolved titles
        var collected: [LRCLIBRecord] = []
        let primaryArtist = ctx.validArtists.first ?? cleanArtist
        for title in ctx.validTitles.prefix(3) {
            if Task.isCancelled { return nil }
            let exact = await searchLRCLIB(trackName: title, artistName: primaryArtist, genericQuery: nil)
            collected.append(contentsOf: exact)
            if collected.isEmpty && !Task.isCancelled {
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
        let yrc: LyricBlock?
        let ytlrc: LyricBlock?
        let yromalrc: LyricBlock?
    }

    private struct NetEaseLyricBundle {
        let rawLRC: String
        let translatedLRC: String?
        let romajiLRC: String?
        let yrcLRC: String?
    }

    private static func fetchNetEaseArtistAliases(artist: String) async -> [String] {
        let trimmed = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        let cacheKey = TrackMatchContext.normalizeKey(trimmed)
        if !cacheKey.isEmpty, let cached = await ArtistAliasCache.shared.get(cacheKey) {
            return cached
        }
        guard var comps = URLComponents(string: "https://music.163.com/api/search/get") else {
            return []
        }
        comps.queryItems = [
            URLQueryItem(name: "s", value: trimmed),
            URLQueryItem(name: "type", value: "100"),
            URLQueryItem(name: "limit", value: "3")
        ]
        guard let url = comps.url,
              let res = await fetchJSON(NetEaseArtistSearchResponse.self, url: url, headers: ["User-Agent": "Mozilla/5.0"]) else {
            // Do NOT cache empty aliases on network failure or task cancellation
            return []
        }
        guard let artists = res.result?.artists, !artists.isEmpty else {
            if !cacheKey.isEmpty { await ArtistAliasCache.shared.set(cacheKey, aliases: []) }
            return []
        }

        let targetKey = cacheKey
        for item in artists {
            let names = ([item.name, item.trans].compactMap { $0 }) + (item.alias ?? [])
            let directMatch = names.contains { name in
                let k = TrackMatchContext.normalizeKey(name)
                return !k.isEmpty && (k == targetKey || k.contains(targetKey) || targetKey.contains(k))
            }
            // NetEase's top artist result for romanized Japanese/Chinese names (e.g. "Kenshi Yonezu" -> "米津玄師")
            if directMatch || (item.id == artists.first?.id && !TrackMatchContext.containsCJKOrKanaOrHangul(trimmed)) {
                let resolved = names.filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
                if !cacheKey.isEmpty { await ArtistAliasCache.shared.set(cacheKey, aliases: resolved) }
                return resolved
            }
        }
        if !cacheKey.isEmpty { await ArtistAliasCache.shared.set(cacheKey, aliases: []) }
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
                    romajiLRC: bundle.romajiLRC,
                    yrcLRC: bundle.yrcLRC
                )
                let fetched = FetchedLyrics(
                    rawText: bundle.rawLRC,
                    translatedRawText: bundle.translatedLRC,
                    romajiRawText: bundle.romajiLRC,
                    yrcRawText: bundle.yrcLRC,
                    source: .netease,
                    isSynced: parsed.isSynced,
                    hasBuiltInTranslation: merged.hasTranslation,
                    lines: merged.lines,
                    amllPlatformFolder: "ncm-lyrics",
                    amllTrackId: "\(entry.song.id)"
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
        guard !songs.isEmpty else { return [] }
        var ordered = Array<LyricSearchCandidate?>(repeating: nil, count: songs.count)

        await withTaskGroup(of: (Int, LyricSearchCandidate?).self) { group in
            for (idx, song) in songs.enumerated() {
                group.addTask {
                    guard let bundle = await fetchNetEaseLyricBundle(songId: song.id) else {
                        return (idx, nil)
                    }
                    let parsed = LRCParser.parse(bundle.rawLRC)
                    guard !parsed.lines.isEmpty else { return (idx, nil) }
                    let merged = LRCParser.mergeAnnotations(
                        into: parsed.lines,
                        translatedLRC: bundle.translatedLRC,
                        romajiLRC: bundle.romajiLRC,
                        yrcLRC: bundle.yrcLRC
                    )
                    let aliasSuffix: String
                    if let firstTrans = (song.transNames?.first ?? song.alias?.first), !firstTrans.isEmpty {
                        aliasSuffix = " (\(firstTrans))"
                    } else {
                        aliasSuffix = ""
                    }
                    return (idx, LyricSearchCandidate(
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
                        romajiRawText: bundle.romajiLRC,
                        yrcRawText: bundle.yrcLRC
                    ))
                }
            }
            for await (idx, candidate) in group {
                ordered[idx] = candidate
            }
        }

        return ordered.compactMap { $0 }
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
        var comps = URLComponents(string: "https://interface3.music.163.com/api/song/lyric/v1")!
        comps.queryItems = [
            URLQueryItem(name: "id", value: "\(songId)"),
            URLQueryItem(name: "lv", value: "0"),
            URLQueryItem(name: "kv", value: "0"),
            URLQueryItem(name: "tv", value: "0"),
            URLQueryItem(name: "rv", value: "0"),
            URLQueryItem(name: "yv", value: "0"),
            URLQueryItem(name: "ytv", value: "0"),
            URLQueryItem(name: "yrv", value: "0")
        ]
        var res: NetEaseLyricResponse?
        if let v1URL = comps.url {
            res = await fetchJSON(NetEaseLyricResponse.self, url: v1URL, headers: ["User-Agent": "Mozilla/5.0"])
        }
        if res?.lrc?.lyric == nil && res?.yrc?.lyric == nil {
            var legacy = URLComponents(string: "https://music.163.com/api/song/lyric")!
            legacy.queryItems = [
                URLQueryItem(name: "id", value: "\(songId)"),
                URLQueryItem(name: "lv", value: "1"),
                URLQueryItem(name: "tv", value: "1"),
                URLQueryItem(name: "rv", value: "1")
            ]
            if let legacyURL = legacy.url {
                res = await fetchJSON(NetEaseLyricResponse.self, url: legacyURL, headers: ["User-Agent": "Mozilla/5.0"])
            }
        }

        let yrcRaw = res?.yrc?.lyric?.trimmingCharacters(in: .whitespacesAndNewlines)
        var raw = res?.lrc?.lyric?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if raw.isEmpty, let yrcRaw, !yrcRaw.isEmpty {
            raw = yrcRaw
        }
        guard !raw.isEmpty else { return nil }

        let transRaw = res?.tlyric?.lyric?.trimmingCharacters(in: .whitespacesAndNewlines)
        let yTransRaw = res?.ytlrc?.lyric?.trimmingCharacters(in: .whitespacesAndNewlines)
        let trans = (transRaw?.isEmpty == false) ? transRaw : ((yTransRaw?.isEmpty == false) ? yTransRaw : nil)

        let romaRaw = res?.romalrc?.lyric?.trimmingCharacters(in: .whitespacesAndNewlines)
        let yRomaRaw = res?.yromalrc?.lyric?.trimmingCharacters(in: .whitespacesAndNewlines)
        let roma = (romaRaw?.isEmpty == false) ? romaRaw : ((yRomaRaw?.isEmpty == false) ? yRomaRaw : nil)

        return NetEaseLyricBundle(
            rawLRC: raw,
            translatedLRC: trans,
            romajiLRC: roma,
            yrcLRC: (yrcRaw?.isEmpty == false) ? yrcRaw : nil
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
                    let songid: Int?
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
                let qqIdStr = entry.song.songid.flatMap { $0 > 0 ? "\($0)" : nil }
                let fetched = FetchedLyrics(
                    rawText: bundle.rawLRC,
                    translatedRawText: bundle.translatedLRC,
                    romajiRawText: nil,
                    source: .qqMusic,
                    isSynced: parsed.isSynced,
                    hasBuiltInTranslation: merged.hasTranslation,
                    lines: merged.lines,
                    amllPlatformFolder: qqIdStr != nil ? "qq-lyrics" : nil,
                    amllTrackId: qqIdStr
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
        let songs = await searchQQMusicSongs(query: query, limit: 6).filter { !$0.songmid.isEmpty }
        guard !songs.isEmpty else { return [] }
        var ordered = Array<LyricSearchCandidate?>(repeating: nil, count: songs.count)

        await withTaskGroup(of: (Int, LyricSearchCandidate?).self) { group in
            for (idx, song) in songs.enumerated() {
                group.addTask {
                    guard let bundle = await fetchQQMusicLyricBundle(songMid: song.songmid) else {
                        return (idx, nil)
                    }
                    let parsed = LRCParser.parse(bundle.rawLRC)
                    guard !parsed.lines.isEmpty else { return (idx, nil) }
                    let merged = LRCParser.mergeAnnotations(
                        into: parsed.lines,
                        translatedLRC: bundle.translatedLRC,
                        romajiLRC: nil
                    )
                    return (idx, LyricSearchCandidate(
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
            for await (idx, candidate) in group {
                ordered[idx] = candidate
            }
        }

        return ordered.compactMap { $0 }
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
        if Task.isCancelled { return nil }
        var request = URLRequest(url: url)
        request.setValue("AppleMusicLyricsTranslator/1.2", forHTTPHeaderField: "User-Agent")
        for (k, v) in headers {
            request.setValue(v, forHTTPHeaderField: k)
        }
        do {
            let (data, response) = try await session.data(for: request)
            if Task.isCancelled { return nil }
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return nil
            }
            return try jsonDecoder.decode(T.self, from: data)
        } catch {
            return nil
        }
    }

    // MARK: - Apple Music Official Syllable Lyrics (TTML)

    private struct AppleMusicStorefrontResponse: Decodable {
        struct Item: Decodable {
            let id: String?
        }
        let data: [Item]?
    }

    private struct AppleMusicCatalogSearchResponse: Decodable {
        struct Results: Decodable {
            struct Songs: Decodable {
                struct Song: Decodable {
                    struct Attributes: Decodable {
                        let name: String?
                        let artistName: String?
                        let albumName: String?
                        let durationInMillis: Double?
                    }
                    let id: String
                    let attributes: Attributes?
                }
                let data: [Song]?
            }
            let songs: Songs?
        }
        let results: Results?
    }

    private struct AppleMusicLyricsResponse: Decodable {
        struct Item: Decodable {
            struct Attributes: Decodable {
                let ttml: String?
                let ttmlLocalizations: String?
            }
            let attributes: Attributes?
        }
        let data: [Item]?
    }

    enum AppleMusicTokenError: LocalizedError {
        case emptyToken
        case developerTokenUnavailable
        case unauthorized
        case network(String)

        var errorDescription: String? {
            switch self {
            case .emptyToken:
                return "请先粘贴 music.apple.com 的 media-user-token"
            case .developerTokenUnavailable:
                return "无法获取 Apple Music 网页端公开令牌，请检查网络或代理"
            case .unauthorized:
                return "Token 无效或已过期，请重新登录 music.apple.com 复制 media-user-token"
            case .network(let msg):
                return "连接 Apple Music 失败：\(msg)"
            }
        }
    }

    static func testAppleMusicToken(_ mediaUserToken: String) async throws -> String {
        let trimmed = mediaUserToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw AppleMusicTokenError.emptyToken }

        guard var devToken = await AppleMusicAuthCache.shared.getDeveloperToken() else {
            throw AppleMusicTokenError.developerTokenUnavailable
        }

        let (code, storefront) = await queryAppleMusicStorefront(devToken: devToken, mediaUserToken: trimmed)
        if code == 401 {
            await AppleMusicAuthCache.shared.invalidateDeveloperToken()
            if let refreshed = await AppleMusicAuthCache.shared.getDeveloperToken(forceRefresh: true) {
                devToken = refreshed
                let retry = await queryAppleMusicStorefront(devToken: devToken, mediaUserToken: trimmed)
                if let sf = retry.storefront {
                    await AppleMusicAuthCache.shared.setStorefront(sf, for: trimmed)
                    return "连接成功 · Apple Music 区域：\(sf.uppercased())"
                }
                if retry.statusCode == 401 || retry.statusCode == 403 {
                    throw AppleMusicTokenError.unauthorized
                }
            }
            throw AppleMusicTokenError.unauthorized
        }

        if let storefront {
            await AppleMusicAuthCache.shared.setStorefront(storefront, for: trimmed)
            return "连接成功 · Apple Music 区域：\(storefront.uppercased())"
        }
        if code == 403 {
            throw AppleMusicTokenError.unauthorized
        }
        throw AppleMusicTokenError.network("HTTP \(code)")
    }

    /// Scans raw UTF-8 bytes directly for `"eyJ"` and validates only tiny slices around matches,
    /// avoiding converting multi-MB Apple Music JS bundles into 10+ MB UTF-16 `NSString` copies.
    private static func extractJWT(from data: Data) -> String? {
        var searchStart = data.startIndex
        while searchStart < data.endIndex,
              let found = data.range(of: jwtPrefixBytes, in: searchStart..<data.endIndex) {
            let sliceEnd = data.index(found.lowerBound, offsetBy: 640, limitedBy: data.endIndex) ?? data.endIndex
            if let snippet = String(data: data[found.lowerBound..<sliceEnd], encoding: .ascii)
                ?? String(decoding: data[found.lowerBound..<sliceEnd], as: UTF8.self) as String? {
                let range = NSRange(snippet.startIndex..<snippet.endIndex, in: snippet)
                if let match = jwtRegex.firstMatch(in: snippet, range: range),
                   let r = Range(match.range, in: snippet) {
                    return String(snippet[r])
                }
            }
            searchStart = found.upperBound
        }
        return nil
    }

    private static func scrapeAppleMusicDeveloperToken() async -> String? {
        if Task.isCancelled { return nil }
        guard let browseURL = URL(string: "https://music.apple.com/us/browse") else { return nil }
        var req = URLRequest(url: browseURL)
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15", forHTTPHeaderField: "User-Agent")
        guard let (htmlData, htmlResp) = try? await session.data(for: req),
              let http = htmlResp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            return nil
        }

        if let directJWT = extractJWT(from: htmlData) {
            return directJWT
        }

        guard let html = String(data: htmlData, encoding: .utf8) else { return nil }
        let htmlRange = NSRange(html.startIndex..<html.endIndex, in: html)
        var jsPaths: [String] = []
        var seen = Set<String>()
        for match in appleMusicAssetJSRegex.matches(in: html, range: htmlRange) {
            if let r = Range(match.range(at: 1), in: html) {
                let path = String(html[r])
                if seen.insert(path).inserted {
                    jsPaths.append(path)
                }
            }
        }

        for path in jsPaths.prefix(5) {
            if Task.isCancelled { return nil }
            guard let jsURL = URL(string: "https://music.apple.com\(path)") else { continue }
            var jsReq = URLRequest(url: jsURL)
            jsReq.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)", forHTTPHeaderField: "User-Agent")
            guard let (jsData, jsResp) = try? await session.data(for: jsReq),
                  let jsHttp = jsResp as? HTTPURLResponse, (200...299).contains(jsHttp.statusCode) else {
                continue
            }
            if let jwt = extractJWT(from: jsData) {
                return jwt
            }
        }
        return nil
    }

    private static func queryAppleMusicStorefront(
        devToken: String,
        mediaUserToken: String
    ) async -> (statusCode: Int, storefront: String?) {
        guard let url = URL(string: "https://amp-api.music.apple.com/v1/me/storefront") else {
            return (0, nil)
        }
        var req = URLRequest(url: url)
        req.setValue("Bearer \(devToken)", forHTTPHeaderField: "Authorization")
        req.setValue(mediaUserToken, forHTTPHeaderField: "Media-User-Token")
        req.setValue("https://music.apple.com", forHTTPHeaderField: "Origin")
        req.setValue("https://music.apple.com/", forHTTPHeaderField: "Referer")
        req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)", forHTTPHeaderField: "User-Agent")
        do {
            let (data, resp) = try await session.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if (200...299).contains(code),
               let decoded = try? jsonDecoder.decode(AppleMusicStorefrontResponse.self, from: data),
               let sf = decoded.data?.first?.id?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !sf.isEmpty {
                return (code, sf)
            }
            return (code, nil)
        } catch {
            return (0, nil)
        }
    }

    private static func resolveAppleMusicStorefront(
        devToken: String,
        mediaUserToken: String
    ) async -> String? {
        if let cached = await AppleMusicAuthCache.shared.cachedStorefront(for: mediaUserToken) {
            return cached
        }
        let (_, sf) = await queryAppleMusicStorefront(devToken: devToken, mediaUserToken: mediaUserToken)
        if let sf {
            await AppleMusicAuthCache.shared.setStorefront(sf, for: mediaUserToken)
        }
        return sf
    }

    private static func fetchFromAppleMusicOfficial(
        ctx: TrackMatchContext,
        mediaUserToken: String,
        directTrackId: String = ""
    ) async -> FetchedLyrics? {
        guard let devToken = await AppleMusicAuthCache.shared.getDeveloperToken() else {
            return nil
        }
        let userStorefront = await resolveAppleMusicStorefront(devToken: devToken, mediaUserToken: mediaUserToken) ?? "us"

        // Fast path: if `com.apple.Music.playerInfo` Store URL already gave us the exact Adam ID,
        // jump straight to `/syllable-lyrics` (saves ~480ms catalog search RTT!).
        let cleanDirectId = directTrackId.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanDirectId.isEmpty {
            if let ttml = await fetchAppleMusicSyllableTTML(
                songId: cleanDirectId,
                storefront: userStorefront,
                devToken: devToken,
                mediaUserToken: mediaUserToken
            ) {
                let lines = LRCParser.parseTTML(ttml)
                if !lines.isEmpty {
                    let hasSyllables = lines.contains { !($0.words?.isEmpty ?? true) }
                    let hasBuiltInTrans = lines.filter {
                        !LRCParser.isCreditLine($0.original) && !($0.translation?.isEmpty ?? true)
                    }.count >= 3
                    return FetchedLyrics(
                        rawText: ttml,
                        translatedRawText: nil,
                        romajiRawText: nil,
                        yrcRawText: hasSyllables ? ttml : nil,
                        source: .appleMusic,
                        isSynced: true,
                        hasBuiltInTranslation: hasBuiltInTrans,
                        lines: lines,
                        amllPlatformFolder: hasSyllables ? nil : "am-lyrics",
                        amllTrackId: hasSyllables ? nil : cleanDirectId
                    )
                }
            }
        }

        let candidates = await findAppleMusicTrackCandidates(
            ctx: ctx,
            devToken: devToken,
            mediaUserToken: mediaUserToken,
            userStorefront: userStorefront
        )
        guard !candidates.isEmpty else { return nil }

        var lineOnlyFallback: FetchedLyrics?
        for cand in candidates.prefix(2) {
            let regionsToTry = cand.storefront == userStorefront
                ? [userStorefront]
                : [userStorefront, cand.storefront]
            for region in regionsToTry {
                guard let ttml = await fetchAppleMusicSyllableTTML(
                    songId: cand.id,
                    storefront: region,
                    devToken: devToken,
                    mediaUserToken: mediaUserToken
                ) else {
                    continue
                }
                let lines = LRCParser.parseTTML(ttml)
                guard !lines.isEmpty else { continue }
                let hasSyllables = lines.contains { !($0.words?.isEmpty ?? true) }
                let hasBuiltInTrans = lines.filter {
                    !LRCParser.isCreditLine($0.original) && !($0.translation?.isEmpty ?? true)
                }.count >= 3

                let fetched = FetchedLyrics(
                    rawText: ttml,
                    translatedRawText: nil,
                    romajiRawText: nil,
                    yrcRawText: hasSyllables ? ttml : nil,
                    source: .appleMusic,
                    isSynced: true,
                    hasBuiltInTranslation: hasBuiltInTrans,
                    lines: lines,
                    amllPlatformFolder: hasSyllables ? nil : "am-lyrics",
                    amllTrackId: hasSyllables ? nil : cand.id
                )
                if hasSyllables {
                    return fetched
                }
                if lineOnlyFallback == nil {
                    lineOnlyFallback = fetched
                }
                // Got HTTP 200 line-only TTML for this song; no need to re-query other regions for the same ID
                break
            }
        }
        return lineOnlyFallback
    }

    private static func findAppleMusicTrackCandidates(
        ctx: TrackMatchContext,
        devToken: String,
        mediaUserToken: String,
        userStorefront: String
    ) async -> [(id: String, storefront: String, score: Double)] {
        let cleanTitle = LRCParser.normalizeQuery(ctx.originalTitle)
        let cleanArtist = LRCParser.normalizeQuery(ctx.originalArtist)
        guard !cleanTitle.isEmpty else { return [] }
        let term = cleanArtist.isEmpty ? cleanTitle : "\(cleanTitle) \(cleanArtist)"

        var scored: [(id: String, storefront: String, score: Double)] = []
        var seen = Set<String>()

        // 1. Direct Apple Music Catalog Search in user's own storefront (with single 401 dev-token refresh)
        if var comps = URLComponents(string: "https://amp-api.music.apple.com/v1/catalog/\(userStorefront)/search") {
            comps.queryItems = [
                URLQueryItem(name: "types", value: "songs"),
                URLQueryItem(name: "limit", value: "10"),
                URLQueryItem(name: "term", value: term)
            ]
            if let url = comps.url {
                var activeDevToken = devToken
                var resp: AppleMusicCatalogSearchResponse?
                for attempt in 0..<2 {
                    if Task.isCancelled { return [] }
                    var req = URLRequest(url: url)
                    req.setValue("Bearer \(activeDevToken)", forHTTPHeaderField: "Authorization")
                    req.setValue(mediaUserToken, forHTTPHeaderField: "Media-User-Token")
                    req.setValue("https://music.apple.com", forHTTPHeaderField: "Origin")
                    req.setValue("https://music.apple.com/", forHTTPHeaderField: "Referer")
                    req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)", forHTTPHeaderField: "User-Agent")
                    do {
                        let (data, response) = try await session.data(for: req)
                        guard let http = response as? HTTPURLResponse else { break }
                        if http.statusCode == 401 && attempt == 0 {
                            await AppleMusicAuthCache.shared.invalidateDeveloperToken()
                            if let refreshed = await AppleMusicAuthCache.shared.getDeveloperToken(forceRefresh: true) {
                                activeDevToken = refreshed
                                continue
                            }
                            break
                        }
                        if (200...299).contains(http.statusCode) {
                            resp = try? jsonDecoder.decode(AppleMusicCatalogSearchResponse.self, from: data)
                        }
                        break
                    } catch {
                        break
                    }
                }
                if let songs = resp?.results?.songs?.data {
                    for s in songs {
                        guard seen.insert(s.id).inserted else { continue }
                        let name = s.attributes?.name ?? ""
                        let artist = s.attributes?.artistName ?? ""
                        let album = s.attributes?.albumName ?? ""
                        let dur = s.attributes?.durationInMillis.map { $0 / 1000.0 }
                        guard !name.isEmpty,
                              !ctx.isUnwantedVariant(candidateTitle: name, candidateArtists: [artist]),
                              ctx.isDurationAcceptable(dur, maxDiff: 6.0) else { continue }
                        let tDetail = ctx.titleMatchDetail(title: name)
                        let aScore = ctx.artistMatchScore(artists: [artist])
                        guard tDetail.score >= 0.55 && aScore >= 0.55 else { continue }
                        let albumBonus = ctx.albumMatchScore(album: album) >= 0.8 ? 0.30 : 0.0
                        let directBonus = tDetail.matchesOriginalDirectly ? 0.35 : 0.0
                        let durPenalty = ctx.durationDiff(from: dur) / 10.0
                        let score = tDetail.score * 2.5 + directBonus + aScore * 1.8 + albumBonus - durPenalty
                        scored.append((id: s.id, storefront: userStorefront, score: score))
                    }
                }
            }
        }

        if !scored.isEmpty {
            return scored.sorted { $0.score > $1.score }
        }

        // 2. Fallback: concurrent iTunes Search across user storefront + jp / us / cn
        var storefronts = [userStorefront]
        for sf in ["jp", "us", "cn"] where !storefronts.contains(sf) {
            storefronts.append(sf)
        }
        var regionItems: [(String, [ITunesSearchResponse.Item])] = []
        await withTaskGroup(of: (String, [ITunesSearchResponse.Item]).self) { group in
            for sf in storefronts {
                group.addTask {
                    guard var comps = URLComponents(string: "https://itunes.apple.com/search") else {
                        return (sf, [])
                    }
                    comps.queryItems = [
                        URLQueryItem(name: "term", value: term),
                        URLQueryItem(name: "entity", value: "song"),
                        URLQueryItem(name: "limit", value: "8"),
                        URLQueryItem(name: "country", value: sf)
                    ]
                    guard let url = comps.url,
                          let resp = await fetchJSON(ITunesSearchResponse.self, url: url),
                          let items = resp.results else {
                        return (sf, [])
                    }
                    return (sf, items)
                }
            }
            for await pair in group {
                regionItems.append(pair)
            }
        }

        for (sf, items) in regionItems {
            for item in items {
                guard let tid = item.trackId else { continue }
                let idStr = "\(tid)"
                guard seen.insert(idStr).inserted else { continue }
                let name = item.trackName ?? ""
                let artist = item.artistName ?? ""
                let dur = item.trackTimeMillis.map { $0 / 1000.0 }
                guard !name.isEmpty,
                      !ctx.isUnwantedVariant(candidateTitle: name, candidateArtists: [artist]),
                      ctx.isDurationAcceptable(dur, maxDiff: 6.0) else { continue }
                let tDetail = ctx.titleMatchDetail(title: name)
                let aScore = ctx.artistMatchScore(artists: [artist])
                guard tDetail.score >= 0.55 && aScore >= 0.55 else { continue }
                let directBonus = tDetail.matchesOriginalDirectly ? 0.35 : 0.0
                let durPenalty = ctx.durationDiff(from: dur) / 10.0
                let score = tDetail.score * 2.5 + directBonus + aScore * 1.8 - durPenalty
                scored.append((id: idStr, storefront: sf, score: score))
            }
        }

        return scored.sorted { $0.score > $1.score }
    }

    private static func fetchAppleMusicSyllableTTML(
        songId: String,
        storefront: String,
        devToken: String,
        mediaUserToken: String
    ) async -> String? {
        var activeDevToken = devToken
        var didRefreshToken = false

        for endpoint in ["syllable-lyrics", "lyrics"] {
            if Task.isCancelled { return nil }
            guard let url = URL(string: "https://amp-api.music.apple.com/v1/catalog/\(storefront)/songs/\(songId)/\(endpoint)") else {
                continue
            }
            var retriedEndpoint = false
            while true {
                if Task.isCancelled { return nil }
                var req = URLRequest(url: url)
                req.setValue("Bearer \(activeDevToken)", forHTTPHeaderField: "Authorization")
                req.setValue(mediaUserToken, forHTTPHeaderField: "Media-User-Token")
                req.setValue("https://music.apple.com", forHTTPHeaderField: "Origin")
                req.setValue("https://music.apple.com/", forHTTPHeaderField: "Referer")
                req.setValue("Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7)", forHTTPHeaderField: "User-Agent")
                do {
                    let (data, resp) = try await session.data(for: req)
                    guard let http = resp as? HTTPURLResponse else { break }
                    if http.statusCode == 401 {
                        if !didRefreshToken && !retriedEndpoint {
                            didRefreshToken = true
                            retriedEndpoint = true
                            await AppleMusicAuthCache.shared.invalidateDeveloperToken()
                            if let refreshed = await AppleMusicAuthCache.shared.getDeveloperToken(forceRefresh: true) {
                                activeDevToken = refreshed
                                continue
                            }
                        }
                        return nil
                    }
                    guard (200...299).contains(http.statusCode),
                          let decoded = try? jsonDecoder.decode(AppleMusicLyricsResponse.self, from: data),
                          let attrs = decoded.data?.first?.attributes else {
                        break
                    }
                    if let ttml = attrs.ttml?.trimmingCharacters(in: .whitespacesAndNewlines), !ttml.isEmpty {
                        return ttml
                    }
                    if let loc = attrs.ttmlLocalizations?.trimmingCharacters(in: .whitespacesAndNewlines), !loc.isEmpty {
                        return loc
                    }
                    break
                } catch {
                    break
                }
            }
        }
        return nil
    }

    // MARK: - Tier 2: Community AMLL TTML DB (Non-Blocking Background Enrichment, Race Mirrors)

    static func fetchAMLLSyllableUpgrade(for base: FetchedLyrics) async -> FetchedLyrics? {
        guard let folder = base.amllPlatformFolder,
              let trackId = base.amllTrackId,
              !base.lines.contains(where: { !($0.words?.isEmpty ?? true) }),
              let ttml = await fetchAMLLSyllableTTML(platformFolder: folder, id: trackId) else {
            return nil
        }

        // Always use the complete community TTML as the authoritative lyric line list so
        // split lines (like "僕らは今歩き出す" + "潮風は肌を舐む") never truncate combined LRC lines!
        let ttmlLines = LRCParser.parseTTML(ttml)
        guard !ttmlLines.isEmpty, ttmlLines.contains(where: { !($0.words?.isEmpty ?? true) }) else {
            return nil
        }

        let ttmlBuiltInTransCount = ttmlLines.filter {
            !LRCParser.isCreditLine($0.original) && !($0.translation?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        }.count
        let contentCount = max(1, ttmlLines.filter { !LRCParser.isCreditLine($0.original) }.count)
        let ttmlHasOwnTranslation = ttmlBuiltInTransCount >= 3 && Double(ttmlBuiltInTransCount) / Double(contentCount) >= 0.35

        let finalLines: [LyricLine]
        let hasTrans: Bool
        if ttmlHasOwnTranslation {
            // Preserve TTML's own line-aligned translations; only fill missing romaji from base
            let merged = LRCParser.mergeAnnotations(into: ttmlLines, translatedLRC: nil, romajiLRC: base.romajiRawText)
            finalLines = merged.lines
            hasTrans = true
        } else {
            let merged = LRCParser.mergeAnnotations(
                into: ttmlLines,
                translatedLRC: base.translatedRawText,
                romajiLRC: base.romajiRawText
            )
            finalLines = merged.lines
            hasTrans = merged.hasTranslation
        }

        return FetchedLyrics(
            rawText: ttml,
            translatedRawText: base.translatedRawText,
            romajiRawText: base.romajiRawText,
            yrcRawText: ttml,
            source: base.source,
            isSynced: true,
            hasBuiltInTranslation: hasTrans,
            lines: finalLines
        )
    }

    private static func fetchAMLLSyllableTTML(platformFolder: String, id: String) async -> String? {
        let cleanId = id.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanId.isEmpty else { return nil }
        let missKey = "\(platformFolder)/\(cleanId)"
        if await AMLLMissCache.shared.isKnownMiss(missKey) {
            return nil
        }

        let urls = [
            "https://fastly.jsdelivr.net/gh/amll-dev/amll-ttml-db@main/\(platformFolder)/\(cleanId).ttml",
            "https://raw.githubusercontent.com/amll-dev/amll-ttml-db/refs/heads/main/\(platformFolder)/\(cleanId).ttml"
        ]

        enum MirrorOutcome {
            case hit(String)
            case notFound
            case transientError
        }

        var notFoundCount = 0
        let hit: String? = await withTaskGroup(of: MirrorOutcome.self) { group in
            for rawUrl in urls {
                group.addTask {
                    if Task.isCancelled { return .transientError }
                    guard let url = URL(string: rawUrl) else { return .transientError }
                    var req = URLRequest(url: url)
                    req.setValue("AppleMusicLyricsTranslator/1.4", forHTTPHeaderField: "User-Agent")
                    do {
                        let (data, resp) = try await fastSession.data(for: req)
                        guard let http = resp as? HTTPURLResponse else { return .transientError }
                        if http.statusCode == 404 {
                            return .notFound
                        }
                        guard (200...299).contains(http.statusCode),
                              let text = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                              text.contains("<p") else {
                            return .transientError
                        }
                        return .hit(text)
                    } catch {
                        return .transientError
                    }
                }
            }
            for await outcome in group {
                switch outcome {
                case .hit(let text):
                    group.cancelAll()
                    return text
                case .notFound:
                    notFoundCount += 1
                case .transientError:
                    break
                }
            }
            return nil
        }

        if hit == nil && notFoundCount == urls.count && !Task.isCancelled {
            await AMLLMissCache.shared.markMiss(missKey)
        }
        return hit
    }
}
