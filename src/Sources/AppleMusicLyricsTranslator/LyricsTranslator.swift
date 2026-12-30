import Foundation
import CryptoKit

enum TranslationError: LocalizedError {
    case missingAPIKey
    case incomplete(Int)
    case invalidURL
    case httpError(Int, String)
    case emptyResponse
    case invalidJSON(String)

    var errorDescription: String? {
        switch self {
        case .incomplete(let count):
            return "本批仍缺少 \(count) 行译文，请重试"
        case .missingAPIKey:
            return "请先在设置中填写 API Key"
        case .invalidURL:
            return "API Base URL 格式无效"
        case .httpError(let code, let body):
            return "HTTP \(code): \(String(body.prefix(160)))"
        case .emptyResponse:
            return "模型返回为空"
        case .invalidJSON(let detail):
            return "解析模型返回的 JSON 失败: \(detail)"
        }
    }
}

actor LyricsCache {
    static let shared = LyricsCache()

    private static let hexDigits: [UInt8] = Array("0123456789abcdef".utf8)
    private static let maxMemLyricsCount = 32
    private static let maxMemFetchedCount = 64
    private static let maxMemPrefsCount = 64
    private static let fetchedCacheTTL: TimeInterval = 7 * 24 * 3600
    private static let maxDiskFetchedFiles = 300
    private static let maxDiskFetchedBytes: Int64 = 25 * 1024 * 1024
    private static let maxDiskLyricsFiles = 500
    private static let maxDiskLyricsBytes: Int64 = 30 * 1024 * 1024
    private static let diskPruneInterval: TimeInterval = 24 * 3600

    private struct CachedFetchedEntry: Codable {
        let fetched: FetchedLyrics
        let savedAt: Date
    }

    struct CachedContentTranslations: Codable {
        let byNormalizedOriginal: [String: String]
        let updatedAt: Date
    }

    private let cacheDir: URL
    private let fetchedDir: URL
    private let prefsDir: URL
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    private var memLyrics: [String: CachedTrackLyrics] = [:]
    private var memLyricsOrder: [String] = []
    private var memContent: [String: CachedContentTranslations] = [:]
    private var memContentOrder: [String] = []
    private var memFetched: [String: CachedFetchedEntry] = [:]
    private var memFetchedOrder: [String] = []
    private var memPrefs: [String: TrackPreferences] = [:]
    private var memPrefsOrder: [String] = []
    private var lastPruneDate: Date = .distantPast
    private var writesSincePrune: Int = 0

    init(rootDir customRoot: URL? = nil) {
        let rootDir: URL
        if let customRoot {
            rootDir = customRoot
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            rootDir = appSupport.appendingPathComponent("AppleMusicLyricsTranslator", isDirectory: true)
        }
        self.cacheDir = rootDir.appendingPathComponent("cache", isDirectory: true)
        self.fetchedDir = rootDir.appendingPathComponent("fetched", isDirectory: true)
        self.prefsDir = rootDir.appendingPathComponent("prefs", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: fetchedDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: prefsDir, withIntermediateDirectories: true)
    }

    func hashText(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        var bytes = [UInt8]()
        bytes.reserveCapacity(64)
        for byte in digest {
            bytes.append(Self.hexDigits[Int(byte >> 4)])
            bytes.append(Self.hexDigits[Int(byte & 0x0F)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    private func cacheKey(trackKey: String, rawHash: String) -> String {
        hashText("\(trackKey)|\(rawHash)")
    }

    private func fileURL(forKey key: String) -> URL {
        cacheDir.appendingPathComponent("\(key).json")
    }

    private func prefsURL(forKey key: String) -> URL {
        prefsDir.appendingPathComponent("\(key).json")
    }

    private func rememberLyrics(_ entry: CachedTrackLyrics, forKey key: String) {
        if memLyrics[key] != nil {
            memLyricsOrder.removeAll { $0 == key }
        } else if memLyricsOrder.count >= Self.maxMemLyricsCount {
            let evicted = memLyricsOrder.removeFirst()
            memLyrics.removeValue(forKey: evicted)
        }
        memLyricsOrder.append(key)
        memLyrics[key] = entry
    }

    private func rememberPrefs(_ prefs: TrackPreferences, forKey key: String) {
        if memPrefs[key] != nil {
            memPrefsOrder.removeAll { $0 == key }
        } else if memPrefsOrder.count >= Self.maxMemPrefsCount {
            let evicted = memPrefsOrder.removeFirst()
            memPrefs.removeValue(forKey: evicted)
        }
        memPrefsOrder.append(key)
        memPrefs[key] = prefs
    }

    private func rememberContent(_ entry: CachedContentTranslations, forKey key: String) {
        if memContent[key] != nil {
            memContentOrder.removeAll { $0 == key }
        } else if memContentOrder.count >= Self.maxMemLyricsCount {
            let evicted = memContentOrder.removeFirst()
            memContent.removeValue(forKey: evicted)
        }
        memContentOrder.append(key)
        memContent[key] = entry
    }

    private func contentFileURL(forKey key: String) -> URL {
        cacheDir.appendingPathComponent("content_\(key).json")
    }

    func load(trackKey: String, rawHash: String, legacyTrackKey: String? = nil, legacyRawHash: String? = nil) -> CachedTrackLyrics? {
        if let exact = loadExact(trackKey: trackKey, rawHash: rawHash) {
            return exact
        }
        // Seamless v1.4.2 migration: inherit previously paid AI translations under old `legacyKey` + `legacyRawHash`
        // and promote a copy into the scoped `(trackKey, rawHash)` slot.
        let fallbackTrack = legacyTrackKey ?? trackKey
        let fallbackHash = legacyRawHash ?? rawHash
        if (fallbackTrack != trackKey || fallbackHash != rawHash),
           let legacyHit = loadExact(trackKey: fallbackTrack, rawHash: fallbackHash) {
            let promoted = CachedTrackLyrics(
                trackKey: trackKey,
                rawLyricsHash: rawHash,
                source: legacyHit.source,
                isSynced: legacyHit.isSynced,
                language: legacyHit.language,
                lines: legacyHit.lines,
                updatedAt: legacyHit.updatedAt
            )
            save(promoted)
            return promoted
        }
        return nil
    }

    private func loadExact(trackKey: String, rawHash: String) -> CachedTrackLyrics? {
        let key = cacheKey(trackKey: trackKey, rawHash: rawHash)
        if let hit = memLyrics[key], hit.lines.allSatisfy({ $0.hasTranslation }) {
            rememberLyrics(hit, forKey: key)
            return hit
        }
        let url = fileURL(forKey: key)
        guard let data = try? Data(contentsOf: url),
              let decoded = try? decoder.decode(CachedTrackLyrics.self, from: data), decoded.lines.allSatisfy({ $0.hasTranslation }) else {
            return nil
        }
        rememberLyrics(decoded, forKey: key)
        return decoded
    }

    func loadContentTranslations(forContentKey key: String) -> [String: String]? {
        if let hit = memContent[key] {
            rememberContent(hit, forKey: key)
            return hit.byNormalizedOriginal
        }
        let url = contentFileURL(forKey: key)
        guard let data = try? Data(contentsOf: url),
              let decoded = try? decoder.decode(CachedContentTranslations.self, from: data),
              !decoded.byNormalizedOriginal.isEmpty else {
            return nil
        }
        rememberContent(decoded, forKey: key)
        return decoded.byNormalizedOriginal
    }

    func saveContentTranslations(_ map: [String: String], forContentKey key: String) {
        guard !Task.isCancelled, !map.isEmpty else { return }
        let entry = CachedContentTranslations(byNormalizedOriginal: map, updatedAt: Date())
        rememberContent(entry, forKey: key)
        let url = contentFileURL(forKey: key)
        if let data = try? encoder.encode(entry) {
            try? data.write(to: url, options: .atomic)
            writesSincePrune += 1
            pruneDiskCachesIfNeeded()
        }
    }

    func save(_ entry: CachedTrackLyrics, contentKey: String? = nil) {
        guard !Task.isCancelled, entry.lines.allSatisfy({ $0.hasTranslation }) else { return }
        let key = cacheKey(trackKey: entry.trackKey, rawHash: entry.rawLyricsHash)
        rememberLyrics(entry, forKey: key)
        let url = fileURL(forKey: key)
        if let data = try? encoder.encode(entry) {
            try? data.write(to: url, options: .atomic)
            writesSincePrune += 1
            pruneDiskCachesIfNeeded()
        }
        if let contentKey {
            var map: [String: String] = [:]
            map.reserveCapacity(entry.lines.count)
            for line in entry.lines {
                let norm = LyricsTranslator.normalizeLyricLineForReuse(line.original)
                if !norm.isEmpty, let zh = line.translation?.trimmingCharacters(in: .whitespacesAndNewlines), !zh.isEmpty {
                    map[norm] = zh
                }
            }
            if !map.isEmpty {
                saveContentTranslations(map, forContentKey: contentKey)
            }
        }
    }

    func loadTrackPreferences(trackKey: String, legacyKey: String? = nil) -> TrackPreferences {
        let key = hashText(trackKey)
        if let hit = memPrefs[key] {
            rememberPrefs(hit, forKey: key)
            return hit
        }
        let fm = FileManager.default
        let url = prefsURL(forKey: key)
        if fm.fileExists(atPath: url.path) {
            let prefs = (try? Data(contentsOf: url)).flatMap { try? decoder.decode(TrackPreferences.self, from: $0) } ?? TrackPreferences()
            rememberPrefs(prefs, forKey: key)
            return prefs
        }
        if let legacyKey, !legacyKey.isEmpty, legacyKey != trackKey {
            let legacyURL = prefsURL(forKey: hashText(legacyKey))
            if let data = try? Data(contentsOf: legacyURL),
               let legacyPrefs = try? decoder.decode(TrackPreferences.self, from: data),
               (legacyPrefs.timeOffset != 0.0 || legacyPrefs.manualRawLyrics != nil) {
                // Promote a copy to the scoped trackKey so future loads and clears stay isolated per recording.
                if let encoded = try? encoder.encode(legacyPrefs) {
                    try? encoded.write(to: url, options: .atomic)
                }
                rememberPrefs(legacyPrefs, forKey: key)
                return legacyPrefs
            }
        }
        let empty = TrackPreferences()
        rememberPrefs(empty, forKey: key)
        return empty
    }

    func saveTrackPreferences(_ prefs: TrackPreferences, trackKey: String, legacyKey: String? = nil) {
        let key = hashText(trackKey)
        rememberPrefs(prefs, forKey: key)
        let url = prefsURL(forKey: key)
        let isEmpty = prefs.timeOffset == 0.0 && prefs.manualRawLyrics == nil
        if isEmpty {
            let hasLegacyFile: Bool = {
                guard let legacyKey, !legacyKey.isEmpty, legacyKey != trackKey else { return false }
                return FileManager.default.fileExists(atPath: prefsURL(forKey: hashText(legacyKey)).path)
            }()
            if hasLegacyFile {
                // Persist an explicit empty tombstone so clearing overrides/offsets never resurrects legacy prefs.
                if let data = try? encoder.encode(prefs) {
                    try? data.write(to: url, options: .atomic)
                }
            } else {
                try? FileManager.default.removeItem(at: url)
            }
            return
        }
        if let data = try? encoder.encode(prefs) {
            try? data.write(to: url, options: .atomic)
        }
    }

    private func fetchedURL(forKey key: String) -> URL {
        fetchedDir.appendingPathComponent("\(key).json")
    }

    private func rememberFetched(_ entry: CachedFetchedEntry, forKey key: String) {
        if memFetched[key] != nil {
            memFetchedOrder.removeAll { $0 == key }
        } else if memFetchedOrder.count >= Self.maxMemFetchedCount {
            let evicted = memFetchedOrder.removeFirst()
            memFetched.removeValue(forKey: evicted)
        }
        memFetchedOrder.append(key)
        memFetched[key] = entry
    }

    private func fetchedCacheKey(trackKey: String, preferredSource: PreferredLyricsSource, hasAppleMusicToken: Bool) -> String {
        hashText("v2|\(trackKey)|\(preferredSource.rawValue)|am:\(hasAppleMusicToken ? 1 : 0)")
    }

    func loadFetched(trackKey: String, preferredSource: PreferredLyricsSource, hasAppleMusicToken: Bool) -> FetchedLyrics? {
        let key = fetchedCacheKey(trackKey: trackKey, preferredSource: preferredSource, hasAppleMusicToken: hasAppleMusicToken)
        let now = Date()
        if let hit = memFetched[key] {
            if now.timeIntervalSince(hit.savedAt) <= Self.fetchedCacheTTL {
                rememberFetched(hit, forKey: key)
                return hit.fetched
            }
            memFetched.removeValue(forKey: key)
            memFetchedOrder.removeAll { $0 == key }
        }
        let url = fetchedURL(forKey: key)
        guard let data = try? Data(contentsOf: url),
              let decoded = try? decoder.decode(CachedFetchedEntry.self, from: data) else {
            return nil
        }
        guard now.timeIntervalSince(decoded.savedAt) <= Self.fetchedCacheTTL else {
            try? FileManager.default.removeItem(at: url)
            return nil
        }
        rememberFetched(decoded, forKey: key)
        return decoded.fetched
    }

    func saveFetched(_ fetched: FetchedLyrics, trackKey: String, preferredSource: PreferredLyricsSource, hasAppleMusicToken: Bool) {
        guard !Task.isCancelled, fetched.source != .manual, fetched.source != .embedded, !fetched.lines.isEmpty else { return }
        let key = fetchedCacheKey(trackKey: trackKey, preferredSource: preferredSource, hasAppleMusicToken: hasAppleMusicToken)
        let entry = CachedFetchedEntry(fetched: fetched, savedAt: Date())
        rememberFetched(entry, forKey: key)
        let url = fetchedURL(forKey: key)
        if let data = try? encoder.encode(entry) {
            try? data.write(to: url, options: .atomic)
            writesSincePrune += 1
            pruneDiskCachesIfNeeded()
        }
    }

    /// Periodically evicts expired `fetched/` files and enforces file/byte caps on `fetched/` and `cache/`
    /// (never touching `prefs/` or `credentials.json`).
    private func pruneDiskCachesIfNeeded() {
        let now = Date()
        let dueByTime = now.timeIntervalSince(lastPruneDate) >= Self.diskPruneInterval
        guard lastPruneDate == .distantPast || writesSincePrune >= 25 || dueByTime else { return }
        lastPruneDate = now
        writesSincePrune = 0

        pruneDirectory(
            fetchedDir,
            maxAge: Self.fetchedCacheTTL,
            maxFiles: Self.maxDiskFetchedFiles,
            maxBytes: Self.maxDiskFetchedBytes,
            now: now
        )
        pruneDirectory(
            cacheDir,
            maxAge: nil,
            maxFiles: Self.maxDiskLyricsFiles,
            maxBytes: Self.maxDiskLyricsBytes,
            now: now
        )
    }

    private func pruneDirectory(
        _ dir: URL,
        maxAge: TimeInterval?,
        maxFiles: Int,
        maxBytes: Int64,
        now: Date
    ) {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        struct FileEntry {
            let url: URL
            let mtime: Date
            let size: Int64
        }

        var kept: [FileEntry] = []
        kept.reserveCapacity(urls.count)
        var totalBytes: Int64 = 0

        for url in urls {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let mtime = values?.contentModificationDate ?? .distantPast
            let size = Int64(values?.fileSize ?? 0)
            if let maxAge, now.timeIntervalSince(mtime) > maxAge {
                try? fm.removeItem(at: url)
                continue
            }
            kept.append(FileEntry(url: url, mtime: mtime, size: size))
            totalBytes += size
        }

        guard kept.count > maxFiles || totalBytes > maxBytes else { return }
        kept.sort { $0.mtime < $1.mtime }

        var remainingFiles = kept.count
        var remainingBytes = totalBytes
        for item in kept {
            if remainingFiles <= maxFiles && remainingBytes <= maxBytes {
                break
            }
            try? fm.removeItem(at: item.url)
            remainingFiles -= 1
            remainingBytes -= item.size
        }
    }

    func clearAll() {
        memLyrics.removeAll()
        memLyricsOrder.removeAll()
        memContent.removeAll()
        memContentOrder.removeAll()
        memFetched.removeAll()
        memFetchedOrder.removeAll()
        for dir in [cacheDir, fetchedDir] {
            guard let files = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
                continue
            }
            for file in files {
                try? FileManager.default.removeItem(at: file)
            }
        }
    }

    func stats() -> (count: Int, bytes: Int64) {
        var count = 0
        var total: Int64 = 0
        for dir in [cacheDir, fetchedDir] {
            guard let files = try? FileManager.default.contentsOfDirectory(
                at: dir,
                includingPropertiesForKeys: [.fileSizeKey]
            ) else {
                continue
            }
            count += files.count
            for file in files {
                let values = try? file.resourceValues(forKeys: [.fileSizeKey])
                total += Int64(values?.fileSize ?? 0)
            }
        }
        return (count, total)
    }
}

enum LyricsTranslator {
    struct ProviderConfig: Sendable {
        let preset: LLMProviderPreset
        let baseURL: String
        let model: String
        let apiKey: String
    }

    private struct TranslatedItem: Decodable {
        let i: Int
        let zh: String?
        let kana: String?
        let romaji: String?
    }

    /// Linear-time O(N) bounded-memory UTF-8 JSON object extractor that yields complete flat
    /// `{"i": ...}` items as SSE tokens arrive — supports both `[...]` arrays and wrapped
    /// `{"lyrics": [...]}` objects (e.g. Ollama `format: "json"`), and compacts consumed bytes.
    private struct IncrementalTranslatedItemScanner {
        private var buffer: [UInt8] = []
        private var cursor: Int = 0
        private var inString: Bool = false
        private var escaped: Bool = false
        private var lastOpenBrace: Int? = nil
        private let decoder = JSONDecoder()

        mutating func feed(_ textDelta: String) -> [TranslatedItem] {
            guard !textDelta.isEmpty else { return [] }
            buffer.append(contentsOf: textDelta.utf8)

            var extracted: [TranslatedItem] = []
            let count = buffer.count

            while cursor < count {
                let b = buffer[cursor]
                if inString {
                    if escaped {
                        escaped = false
                    } else if b == 0x5C { // '\\'
                        escaped = true
                    } else if b == 0x22 { // '"'
                        inString = false
                    }
                } else {
                    if b == 0x22 { // '"'
                        inString = true
                    } else if b == 0x7B { // '{'
                        // TranslatedItem has only flat scalar fields, so the most recent `{` always starts a candidate item
                        lastOpenBrace = cursor
                    } else if b == 0x7D { // '}'
                        if let objStart = lastOpenBrace {
                            let slice = Data(buffer[objStart...cursor])
                            if let item = try? decoder.decode(TranslatedItem.self, from: slice) {
                                extracted.append(item)
                            }
                            lastOpenBrace = nil
                        }
                    }
                }
                cursor += 1
            }

            // Compact consumed prefix so streaming large batches stays O(single-line) in RAM
            if let openStart = lastOpenBrace {
                if openStart > 4096 {
                    buffer.removeFirst(openStart)
                    cursor -= openStart
                    lastOpenBrace = 0
                }
            } else if cursor > 0 {
                buffer.removeAll(keepingCapacity: true)
                cursor = 0
            }

            return extracted
        }
    }

    private static let keyRedactionRegex = try! NSRegularExpression(
        pattern: #"([?&]key=)[^&\s\"']+"#,
        options: [.caseInsensitive]
    )

    static func sanitizeErrorDescription(_ message: String) -> String {
        guard message.lowercased().contains("key=") else { return message }
        let range = NSRange(message.startIndex..<message.endIndex, in: message)
        return keyRedactionRegex.stringByReplacingMatches(in: message, range: range, withTemplate: "$1[REDACTED]")
    }

    @TaskLocal static var session: URLSession = {
        let config = URLSessionConfiguration.default
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 90
        return URLSession(configuration: config)
    }()

    static func normalizeLyricLineForReuse(_ text: String) -> String {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        return trimmed
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .lowercased()
    }

    static func contentCacheKey(trackKey: String, language: SongLanguage, config: ProviderConfig) -> String {
        let raw = "content|\(trackKey)|\(language.rawValue)|\(config.preset.rawValue)|\(config.model)|\(config.baseURL)"
        let digest = SHA256.hash(data: Data(raw.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func extractReusableTranslations(from lines: [LyricLine]) -> [String: String] {
        var map: [String: String] = [:]
        map.reserveCapacity(lines.count)
        for line in lines {
            guard let zh = line.translation?.trimmingCharacters(in: .whitespacesAndNewlines), !zh.isEmpty else { continue }
            let norm = normalizeLyricLineForReuse(line.original)
            if !norm.isEmpty {
                map[norm] = zh
            }
        }
        return map
    }

    static func applyReusableTranslations(_ map: [String: String], to lines: [LyricLine]) -> (lines: [LyricLine], filledCount: Int) {
        guard !map.isEmpty, !lines.isEmpty else { return (lines, 0) }
        var updated = lines
        var filled = 0
        for idx in updated.indices where !updated[idx].hasTranslation {
            let norm = normalizeLyricLineForReuse(updated[idx].original)
            if !norm.isEmpty, let zh = map[norm] {
                updated[idx].translation = zh
                filled += 1
            }
        }
        return (updated, filled)
    }

    /// Merges translations produced for a canonical `[LyricLine]` list onto another caller's `[LyricLine]`
    /// list (preserving the caller's own timestamps, `words`, `id`, and existing `kana`/`romaji`).
    static func mergeTranslatedLines(from source: [LyricLine], into target: [LyricLine]) -> [LyricLine] {
        guard !target.isEmpty else { return target }
        var out = target
        if source.count == target.count {
            var aligned = true
            for i in out.indices {
                if normalizeLyricLineForReuse(source[i].original) != normalizeLyricLineForReuse(out[i].original) {
                    aligned = false
                    break
                }
            }
            if aligned {
                for i in out.indices {
                    if let zh = source[i].translation?.trimmingCharacters(in: .whitespacesAndNewlines), !zh.isEmpty {
                        out[i].translation = zh
                    }
                    if out[i].kana == nil, let k = source[i].kana { out[i].kana = k }
                    if out[i].romaji == nil, let r = source[i].romaji { out[i].romaji = r }
                }
                return out
            }
        }
        let byNorm = extractReusableTranslations(from: source)
        return applyReusableTranslations(byNorm, to: out).lines
    }

    /// Coalesces identical in-flight LLM translation requests (e.g. background prefetch + active track switch,
    /// or plain LRC + concurrent TTML/AMLL upgrade with identical lyric lines) so only one API call runs.
    actor TranslationDeduplicator {
        static let shared = TranslationDeduplicator()

        private struct Subscriber {
            let targetLines: [LyricLine]
            let onProgress: @Sendable (String) -> Void
            let onPartialUpdate: @Sendable ([LyricLine]) -> Void
            let continuation: CheckedContinuation<[LyricLine], Error>
        }

        private final class InFlightGroup {
            var subscribers: [UUID: Subscriber] = [:]
            var latestProgress: String?
            var latestLines: [LyricLine]?
            var workerTask: Task<Void, Never>?
        }

        private var groups: [String: InFlightGroup] = [:]
        private var subscriberKey: [UUID: String] = [:]
        private var earlyCancelled: Set<UUID> = []

        func deduplicatedTranslate(
            key: String,
            lines: [LyricLine],
            trackTitle: String,
            artist: String,
            language: SongLanguage,
            priorityLineIndex: Int,
            preserveExisting: Bool,
            config: ProviderConfig,
            onProgress: @escaping @Sendable (String) -> Void,
            onPartialUpdate: @escaping @Sendable ([LyricLine]) -> Void
        ) async throws -> [LyricLine] {
            let subID = UUID()
            return try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    self.register(
                        subID: subID,
                        key: key,
                        lines: lines,
                        trackTitle: trackTitle,
                        artist: artist,
                        language: language,
                        priorityLineIndex: priorityLineIndex,
                        preserveExisting: preserveExisting,
                        config: config,
                        onProgress: onProgress,
                        onPartialUpdate: onPartialUpdate,
                        continuation: continuation
                    )
                }
            } onCancel: {
                Task {
                    await self.cancelSubscriber(subID)
                }
            }
        }

        private func register(
            subID: UUID,
            key: String,
            lines: [LyricLine],
            trackTitle: String,
            artist: String,
            language: SongLanguage,
            priorityLineIndex: Int,
            preserveExisting: Bool,
            config: ProviderConfig,
            onProgress: @escaping @Sendable (String) -> Void,
            onPartialUpdate: @escaping @Sendable ([LyricLine]) -> Void,
            continuation: CheckedContinuation<[LyricLine], Error>
        ) {
            if earlyCancelled.remove(subID) != nil || Task.isCancelled {
                continuation.resume(throwing: CancellationError())
                return
            }

            let sub = Subscriber(
                targetLines: lines,
                onProgress: onProgress,
                onPartialUpdate: onPartialUpdate,
                continuation: continuation
            )

            if let existing = groups[key] {
                existing.subscribers[subID] = sub
                subscriberKey[subID] = key
                if let prog = existing.latestProgress {
                    onProgress(prog)
                }
                if let partial = existing.latestLines {
                    onPartialUpdate(LyricsTranslator.mergeTranslatedLines(from: partial, into: lines))
                }
                return
            }

            let group = InFlightGroup()
            group.subscribers[subID] = sub
            groups[key] = group
            subscriberKey[subID] = key

            // Use `Task` (not `Task.detached`) so `@TaskLocal LyricsTranslator.session` is preserved.
            group.workerTask = Task {
                do {
                    let translated = try await LyricsTranslator.executeTranslateLines(
                        lines,
                        trackTitle: trackTitle,
                        artist: artist,
                        language: language,
                        priorityLineIndex: priorityLineIndex,
                        preserveExisting: preserveExisting,
                        config: config,
                        onProgress: { progress in
                            Task { await self.broadcastProgress(progress, forKey: key) }
                        },
                        onPartialUpdate: { partial in
                            Task { await self.broadcastPartial(partial, forKey: key) }
                        }
                    )
                    self.complete(key: key, result: .success(translated))
                } catch {
                    self.complete(key: key, result: .failure(error))
                }
            }
        }

        private func broadcastProgress(_ progress: String, forKey key: String) {
            guard let group = groups[key] else { return }
            group.latestProgress = progress
            for sub in group.subscribers.values {
                sub.onProgress(progress)
            }
        }

        private func broadcastPartial(_ partial: [LyricLine], forKey key: String) {
            guard let group = groups[key] else { return }
            group.latestLines = partial
            for sub in group.subscribers.values {
                sub.onPartialUpdate(LyricsTranslator.mergeTranslatedLines(from: partial, into: sub.targetLines))
            }
        }

        private func complete(key: String, result: Result<[LyricLine], Error>) {
            guard let group = groups.removeValue(forKey: key) else { return }
            let subs = group.subscribers
            group.subscribers.removeAll()
            for (subID, sub) in subs {
                subscriberKey.removeValue(forKey: subID)
                switch result {
                case .success(let translated):
                    sub.continuation.resume(returning: LyricsTranslator.mergeTranslatedLines(from: translated, into: sub.targetLines))
                case .failure(let error):
                    sub.continuation.resume(throwing: error)
                }
            }
        }

        private func cancelSubscriber(_ subID: UUID) {
            guard let key = subscriberKey.removeValue(forKey: subID),
                  let group = groups[key],
                  let sub = group.subscribers.removeValue(forKey: subID) else {
                earlyCancelled.insert(subID)
                return
            }
            sub.continuation.resume(throwing: CancellationError())
            if group.subscribers.isEmpty {
                groups.removeValue(forKey: key)
                group.workerTask?.cancel()
            }
        }
    }

    private static func dedupeKey(
        lines: [LyricLine],
        language: SongLanguage,
        preserveExisting: Bool,
        config: ProviderConfig
    ) -> String {
        var sig = "\(language.rawValue)|\(config.preset.rawValue)|\(config.baseURL)|\(config.model)|p:\(preserveExisting ? 1 : 0)\n"
        sig.reserveCapacity(lines.count * 24)
        for line in lines {
            sig.append(normalizeLyricLineForReuse(line.original))
            if preserveExisting, let zh = line.translation?.trimmingCharacters(in: .whitespacesAndNewlines), !zh.isEmpty {
                sig.append("=>")
                sig.append(zh)
            }
            sig.append("\n")
        }
        let digest = SHA256.hash(data: Data(sig.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func translateLines(
        _ lines: [LyricLine],
        trackTitle: String,
        artist: String,
        language: SongLanguage,
        priorityLineIndex: Int = 0,
        preserveExisting: Bool = false,
        bypassDedupe: Bool = false,
        config: ProviderConfig,
        onProgress: @escaping @Sendable (String) -> Void,
        onPartialUpdate: @escaping @Sendable ([LyricLine]) -> Void
    ) async throws -> [LyricLine] {
        guard !lines.isEmpty else { return lines }
        if config.preset.requiresAPIKey && config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw TranslationError.missingAPIKey
        }
        if bypassDedupe {
            return try await executeTranslateLines(
                lines,
                trackTitle: trackTitle,
                artist: artist,
                language: language,
                priorityLineIndex: priorityLineIndex,
                preserveExisting: preserveExisting,
                config: config,
                onProgress: onProgress,
                onPartialUpdate: onPartialUpdate
            )
        }
        let key = dedupeKey(lines: lines, language: language, preserveExisting: preserveExisting, config: config)
        return try await TranslationDeduplicator.shared.deduplicatedTranslate(
            key: key,
            lines: lines,
            trackTitle: trackTitle,
            artist: artist,
            language: language,
            priorityLineIndex: priorityLineIndex,
            preserveExisting: preserveExisting,
            config: config,
            onProgress: onProgress,
            onPartialUpdate: onPartialUpdate
        )
    }

    private static func executeTranslateLines(
        _ lines: [LyricLine],
        trackTitle: String,
        artist: String,
        language: SongLanguage,
        priorityLineIndex: Int = 0,
        preserveExisting: Bool = false,
        config: ProviderConfig,
        onProgress: @escaping @Sendable (String) -> Void,
        onPartialUpdate: @escaping @Sendable ([LyricLine]) -> Void
    ) async throws -> [LyricLine] {
        guard !lines.isEmpty else { return lines }
        if config.preset.requiresAPIKey && config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw TranslationError.missingAPIKey
        }

        var result = lines
        let chunkSize = 25
        let totalChunks = max(1, Int(ceil(Double(lines.count) / Double(chunkSize))))

        // Prioritize the chunk containing current playback line, then subsequent chunks, then earlier chunks
        let clampedPriority = max(0, min(max(0, lines.count - 1), priorityLineIndex))
        let startChunk = min(totalChunks - 1, clampedPriority / chunkSize)
        let orderedChunks = Array(startChunk..<totalChunks) + Array(0..<startChunk)

        for (stepIndex, chunkIndex) in orderedChunks.enumerated() {
            try Task.checkCancellation()

            let start = chunkIndex * chunkSize
            let end = min(start + chunkSize, lines.count)
            let slice = lines[start..<end].filter { !preserveExisting || !$0.hasTranslation }
            if slice.isEmpty { continue }
            let requested = Set(slice.map(\.id))

            onProgress(totalChunks > 1 ? "AI 流式翻译中 (\(stepIndex + 1)/\(totalChunks))…" : "AI 流式翻译中…")

            var streamLookup: [Int: TranslatedItem] = [:]
            var lastStreamEmit = Date.distantPast
            let baseSnapshot = result

            let items = try await translateBatch(
                slice,
                trackTitle: trackTitle,
                artist: artist,
                language: language,
                config: config,
                onIncrementalItems: { newItems in
                    for item in newItems where requested.contains(item.i) {
                        streamLookup[item.i] = item
                    }
                    let now = Date()
                    guard now.timeIntervalSince(lastStreamEmit) >= 0.075 else { return }
                    lastStreamEmit = now
                    var preview = baseSnapshot
                    Self.applyLookup(streamLookup, into: &preview, range: start..<end)
                    onPartialUpdate(preview)
                }
            )

            var lookup: [Int: TranslatedItem] = streamLookup
            for item in items where requested.contains(item.i) {
                lookup[item.i] = item
            }

            let missing = slice.filter { lookup[$0.id]?.zh?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true }
            if !missing.isEmpty {
                try Task.checkCancellation()
                let retry = try await translateBatch(missing, trackTitle: trackTitle, artist: artist,
                                                     language: language, config: config, onIncrementalItems: { _ in })
                let ids = Set(missing.map(\.id))
                for item in retry where ids.contains(item.i) { lookup[item.i] = item }
            }
            Self.applyLookup(lookup, into: &result, range: start..<end)
            let count = slice.filter { lookup[$0.id]?.zh?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true }.count
            if count > 0 {
                onPartialUpdate(result)
                throw TranslationError.incomplete(count)
            }
            onPartialUpdate(result)
        }

        return result
    }

    private static func applyLookup(
        _ lookup: [Int: TranslatedItem],
        into lines: inout [LyricLine],
        range: Range<Int>
    ) {
        for idx in range {
            let lineID = lines[idx].id
            if let translated = lookup[lineID] {
                if let zh = translated.zh?.trimmingCharacters(in: .whitespacesAndNewlines), !zh.isEmpty {
                    lines[idx].translation = zh
                }
                if let kana = translated.kana?.trimmingCharacters(in: .whitespacesAndNewlines), !kana.isEmpty {
                    lines[idx].kana = kana
                }
                if let romaji = translated.romaji?.trimmingCharacters(in: .whitespacesAndNewlines), !romaji.isEmpty {
                    lines[idx].romaji = romaji
                }
            }
        }
    }

    static func testConnection(config: ProviderConfig) async throws -> String {
        if config.preset.requiresAPIKey && config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            throw TranslationError.missingAPIKey
        }
        let sample = [LyricLine(id: 0, time: 0, original: "夜に駆ける")]
        let start = Date()
        let translated = try await translateBatch(
            sample,
            trackTitle: "Test",
            artist: "YOASOBI",
            language: .japanese,
            config: config
        )
        let ms = Int(Date().timeIntervalSince(start) * 1000)
        if let first = translated.first {
            return "连接成功 (\(ms)ms)：\(first.zh ?? "") [\(first.kana ?? "")]"
        }
        return "连接成功 (\(ms)ms)"
    }

    /// Last-resort cross-language title/artist alias lookup via LLM when storefront & artist APIs miss.
    static func resolveNativeAliases(
        trackTitle: String,
        artist: String,
        config: ProviderConfig
    ) async -> (titles: [String], artists: [String]) {
        if config.preset.requiresAPIKey && config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return ([], [])
        }

        let systemPrompt = """
        你是一位精通中日韩欧美流行音乐曲库的元数据专家。
        用户提供在 Apple Music/Spotify 中显示的歌名与歌手（可能是英文译名或罗马音），请推断该歌曲在原发行语种（日文/韩文/中文）以及网易云音乐中可能使用的官方歌名与歌手名。
        严格只输出一个 JSON 对象，不要包含任何解释：
        {"titles": ["原语种官方歌名", "常见中文译名(如有)"], "artists": ["原语种歌手名"]}
        若不确定或本身已是原语种英文歌，请返回空数组 {"titles": [], "artists": []}，切勿胡编。
        """

        let userPrompt = "歌名：\(trackTitle)\n歌手：\(artist)"

        do {
            let rawText: String
            switch config.preset {
            case .gemini:
                rawText = try await callGemini(systemPrompt: systemPrompt, userPrompt: userPrompt, config: config)
            case .openai, .deepseek, .customOpenAI:
                rawText = try await callOpenAICompatible(systemPrompt: systemPrompt, userPrompt: userPrompt, config: config)
            case .ollama:
                rawText = try await callOllama(systemPrompt: systemPrompt, userPrompt: userPrompt, config: config)
            }

            let cleaned = extractJSONObjectString(from: rawText)
            guard let data = cleaned.data(using: .utf8) else { return ([], []) }

            struct AliasResponse: Decodable {
                let titles: [String]?
                let artists: [String]?
            }

            let decoded = try JSONDecoder().decode(AliasResponse.self, from: data)
            let titles = (decoded.titles ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            let artists = (decoded.artists ?? [])
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
            return (titles, artists)
        } catch {
            return ([], [])
        }
    }

    private static func extractJSONObjectString(from raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("```") {
            if let firstNewline = s.firstIndex(of: "\n") {
                s = String(s[s.index(after: firstNewline)...])
            }
            if let lastFence = s.range(of: "```", options: .backwards) {
                s = String(s[..<lastFence.lowerBound])
            }
            s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let start = s.firstIndex(of: "{"), let end = s.lastIndex(of: "}"), start <= end {
            return String(s[start...end])
        }
        return s
    }

    private static func translateBatch(
        _ lines: [LyricLine],
        trackTitle: String,
        artist: String,
        language: SongLanguage,
        config: ProviderConfig,
        onIncrementalItems: (([TranslatedItem]) -> Void)? = nil
    ) async throws -> [TranslatedItem] {
        let numberedLines = lines.map { "\($0.id): \($0.original)" }.joined(separator: "\n")

        let systemPrompt: String
        if language == .japanese {
            systemPrompt = """
            你是一位精通日语歌曲歌词意译与日汉语言学的专业翻译。
            请将给定的歌词逐行处理，并严格只输出一个 JSON 数组（不要输出任何解释或多余文本），每个元素格式如下：
            {"i": 行号整数, "zh": "自然流畅的简体中文歌词翻译", "kana": "汉字注音版原文（仅在汉字词后用括号标假名，如 交差点(こうさてん)の真(ま)ん中(なか)；纯假名或英文保持原样）", "romaji": "该行日语的平文式罗马音"}
            要求：
            1. 保持每行与原歌词的对应关系，不可合并或遗漏行号 i。
            2. 中文翻译需符合歌曲意境与中文歌词节奏，信达雅，避免机翻腔。
            3. 若某行本身是纯英文、音效词或人名，zh 可保留或给出恰当译法，kana 与 romaji 合理填写。
            4. 输出必须是合法的 JSON 数组。
            """
        } else {
            systemPrompt = """
            你是一位精通多语种（英语、韩语、法语、西班牙语等）歌曲歌词意译的专业翻译。
            请将给定的歌词逐行翻译为自然流畅的简体中文，并严格只输出一个 JSON 数组（不要输出任何解释或多余文本），每个元素格式如下：
            {"i": 行号整数, "zh": "自然流畅的简体中文歌词翻译"}
            要求：
            1. 保持每行与原歌词的对应关系，不可合并或遗漏行号 i。
            2. 中文翻译需符合歌曲意境、押韵与节奏感，信达雅，避免生硬机翻腔。
            3. 若某行本身已是简体中文、纯语气词或人名，zh 保留原意或简洁处理。
            4. 输出必须是合法的 JSON 数组。
            """
        }

        let userPrompt = """
        歌曲：\(trackTitle) - \(artist)
        语种：\(language.rawValue)
        歌词列表：
        \(numberedLines)
        """

        var scanner = IncrementalTranslatedItemScanner()
        var streamedItems: [TranslatedItem] = []
        let handleDelta: (String) -> Void = { delta in
            guard onIncrementalItems != nil else { return }
            let found = scanner.feed(delta)
            if !found.isEmpty {
                streamedItems.append(contentsOf: found)
                onIncrementalItems?(found)
            }
        }

        let rawText: String
        if onIncrementalItems != nil {
            do {
                switch config.preset {
                case .gemini:
                    rawText = try await callGeminiStreaming(
                        systemPrompt: systemPrompt,
                        userPrompt: userPrompt,
                        config: config,
                        onDelta: handleDelta
                    )
                case .openai, .deepseek, .customOpenAI:
                    rawText = try await callOpenAICompatibleStreaming(
                        systemPrompt: systemPrompt,
                        userPrompt: userPrompt,
                        config: config,
                        onDelta: handleDelta
                    )
                case .ollama:
                    rawText = try await callOllamaStreaming(
                        systemPrompt: systemPrompt,
                        userPrompt: userPrompt,
                        config: config,
                        onDelta: handleDelta
                    )
                }
            } catch {
                // Automatic non-streaming fallback when a proxy/provider fails SSE before emitting items
                if streamedItems.isEmpty && !Task.isCancelled && shouldFallbackFromStreamingError(error) {
                    switch config.preset {
                    case .gemini:
                        rawText = try await callGemini(systemPrompt: systemPrompt, userPrompt: userPrompt, config: config)
                    case .openai, .deepseek, .customOpenAI:
                        rawText = try await callOpenAICompatible(systemPrompt: systemPrompt, userPrompt: userPrompt, config: config)
                    case .ollama:
                        rawText = try await callOllama(systemPrompt: systemPrompt, userPrompt: userPrompt, config: config)
                    }
                } else {
                    throw error
                }
            }
        } else {
            switch config.preset {
            case .gemini:
                rawText = try await callGemini(systemPrompt: systemPrompt, userPrompt: userPrompt, config: config)
            case .openai, .deepseek, .customOpenAI:
                rawText = try await callOpenAICompatible(systemPrompt: systemPrompt, userPrompt: userPrompt, config: config)
            case .ollama:
                rawText = try await callOllama(systemPrompt: systemPrompt, userPrompt: userPrompt, config: config)
            }
        }

        let cleaned = extractJSONArrayString(from: rawText)
        if let data = cleaned.data(using: .utf8),
           let fullDecoded = try? JSONDecoder().decode([TranslatedItem].self, from: data),
           !fullDecoded.isEmpty {
            return fullDecoded
        }
        if !streamedItems.isEmpty {
            return streamedItems
        }
        guard let data = cleaned.data(using: .utf8) else {
            throw TranslationError.invalidJSON("UTF-8 编码失败")
        }
        do {
            return try JSONDecoder().decode([TranslatedItem].self, from: data)
        } catch {
            throw TranslationError.invalidJSON(error.localizedDescription)
        }
    }

    private static func shouldFallbackFromStreamingError(_ error: Error) -> Bool {
        if error is CancellationError { return false }
        if let urlErr = error as? URLError, urlErr.code == .cancelled { return false }
        if let trErr = error as? TranslationError {
            switch trErr {
            case .missingAPIKey, .invalidURL, .incomplete:
                return false
            case .httpError(let code, _):
                return code != 401 && code != 403 && code != 429
            case .emptyResponse, .invalidJSON:
                return true
            }
        }
        return true
    }

    // MARK: - Streaming SSE Providers

    /// Byte-level UTF-8 line reader over `URLSession.AsyncBytes`.
    /// Splits strictly on LF (`0x0A`) so multi-byte UTF-8 sequences split across TCP segments decode intact,
    /// preserves blank SSE event delimiter lines, and flushes any final unterminated line at EOF.
    private static func forEachUTF8Line(
        in bytes: URLSession.AsyncBytes,
        handleLine: (String) throws -> Bool
    ) async throws {
        var lineBuf: [UInt8] = []
        lineBuf.reserveCapacity(512)
        for try await byte in bytes {
            try Task.checkCancellation()
            if byte == 0x0A {
                if lineBuf.last == 0x0D {
                    lineBuf.removeLast()
                }
                let line = String(decoding: lineBuf, as: UTF8.self)
                lineBuf.removeAll(keepingCapacity: true)
                if try !handleLine(line) {
                    return
                }
            } else {
                lineBuf.append(byte)
            }
        }
        if !lineBuf.isEmpty {
            if lineBuf.last == 0x0D {
                lineBuf.removeLast()
            }
            let line = String(decoding: lineBuf, as: UTF8.self)
            _ = try handleLine(line)
        }
    }

    private static func makeGeminiRequest(
        baseURL: String,
        model: String,
        apiKey: String,
        streaming: Bool,
        body: Data
    ) throws -> URLRequest {
        let base = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let cleanModel = model.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let suffix = streaming ? ":streamGenerateContent?alt=sse" : ":generateContent"
        guard let probeURL = URL(string: "\(base)/models/\(cleanModel)\(suffix)") else {
            throw TranslationError.invalidURL
        }
        var request = URLRequest(url: probeURL)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !key.isEmpty {
            request.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        }
        request.httpBody = body
        return request
    }

    private struct GeminiResponsePayload: Decodable {
        struct Candidate: Decodable {
            struct Content: Decodable {
                struct Part: Decodable {
                    let text: String?
                    let thought: Bool?
                }
                let parts: [Part]?
            }
            let content: Content?
        }
        let candidates: [Candidate]?

        var primaryText: String? {
            guard let parts = candidates?.first?.content?.parts, !parts.isEmpty else { return nil }
            let visible = parts.compactMap { ($0.thought == true) ? nil : $0.text }.joined()
            return visible.isEmpty ? nil : visible
        }
    }

    private static func callGeminiStreaming(
        systemPrompt: String,
        userPrompt: String,
        config: ProviderConfig,
        onDelta: (String) -> Void
    ) async throws -> String {
        let payload: [String: Any] = [
            "systemInstruction": ["parts": [["text": systemPrompt]]],
            "contents": [["role": "user", "parts": [["text": userPrompt]]]],
            "generationConfig": ["temperature": 0.2, "responseMimeType": "application/json"]
        ]
        let body = try JSONSerialization.data(withJSONObject: payload)
        let request = try makeGeminiRequest(
            baseURL: config.baseURL,
            model: config.model,
            apiKey: config.apiKey,
            streaming: true,
            body: body
        )

        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw TranslationError.emptyResponse }
        guard (200...299).contains(http.statusCode) else {
            var errBytes: [UInt8] = []
            for try await b in bytes.prefix(512) { errBytes.append(b) }
            throw TranslationError.httpError(http.statusCode, String(decoding: errBytes, as: UTF8.self))
        }

        let decoder = JSONDecoder()
        var accumulated = ""
        var nonSSELines: [String] = []
        var pendingDataLines: [String] = []

        func flushPendingEvent() {
            guard !pendingDataLines.isEmpty else { return }
            let joined = pendingDataLines.joined(separator: "\n")
            pendingDataLines.removeAll(keepingCapacity: true)
            if let data = joined.data(using: .utf8),
               let chunk = try? decoder.decode(GeminiResponsePayload.self, from: data),
               let text = chunk.primaryText {
                accumulated += text
                onDelta(text)
            }
        }

        try await forEachUTF8Line(in: bytes) { line in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                flushPendingEvent()
                return true
            }
            if trimmed.hasPrefix("data:") {
                let jsonStr = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if jsonStr == "[DONE]" {
                    flushPendingEvent()
                    return false
                }
                pendingDataLines.append(jsonStr)
                // Fast path: emit single-line SSE JSON immediately without waiting for blank delimiter line
                if pendingDataLines.count == 1,
                   let data = jsonStr.data(using: .utf8),
                   let chunk = try? decoder.decode(GeminiResponsePayload.self, from: data) {
                    pendingDataLines.removeAll(keepingCapacity: true)
                    if let text = chunk.primaryText {
                        accumulated += text
                        onDelta(text)
                    }
                }
            } else if trimmed.hasPrefix("event:") || trimmed.hasPrefix("id:") || trimmed.hasPrefix("retry:") || trimmed.hasPrefix(":") {
                return true
            } else {
                nonSSELines.append(line)
            }
            return true
        }
        flushPendingEvent()

        if accumulated.isEmpty && !nonSSELines.isEmpty {
            let joined = nonSSELines.joined(separator: "\n")
            if let data = joined.data(using: .utf8),
               let chunk = try? decoder.decode(GeminiResponsePayload.self, from: data),
               let text = chunk.primaryText {
                onDelta(text)
                return text
            }
        }
        guard !accumulated.isEmpty else { throw TranslationError.emptyResponse }
        return accumulated
    }

    private static func callOpenAICompatibleStreaming(
        systemPrompt: String,
        userPrompt: String,
        config: ProviderConfig,
        onDelta: (String) -> Void
    ) async throws -> String {
        let base = config.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let endpoint = base.hasSuffix("/chat/completions") ? base : "\(base)/chat/completions"
        guard let url = URL(string: endpoint) else {
            throw TranslationError.invalidURL
        }

        let payload: [String: Any] = [
            "model": config.model.trimmingCharacters(in: .whitespacesAndNewlines),
            "temperature": 0.2,
            "stream": true,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": userPrompt]
            ]
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw TranslationError.emptyResponse }
        guard (200...299).contains(http.statusCode) else {
            var errBytes: [UInt8] = []
            for try await b in bytes.prefix(512) { errBytes.append(b) }
            throw TranslationError.httpError(http.statusCode, String(decoding: errBytes, as: UTF8.self))
        }

        struct OpenAIStreamChunk: Decodable {
            struct Choice: Decodable {
                struct Delta: Decodable { let content: String? }
                let delta: Delta?
                let message: Delta?
            }
            let choices: [Choice]?
        }

        let decoder = JSONDecoder()
        var accumulated = ""
        var nonSSELines: [String] = []
        var pendingDataLines: [String] = []

        func flushPendingEvent() {
            guard !pendingDataLines.isEmpty else { return }
            let joined = pendingDataLines.joined(separator: "\n")
            pendingDataLines.removeAll(keepingCapacity: true)
            if let data = joined.data(using: .utf8),
               let chunk = try? decoder.decode(OpenAIStreamChunk.self, from: data),
               let delta = chunk.choices?.first?.delta?.content ?? chunk.choices?.first?.message?.content,
               !delta.isEmpty {
                accumulated += delta
                onDelta(delta)
            }
        }

        try await forEachUTF8Line(in: bytes) { line in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                flushPendingEvent()
                return true
            }
            if trimmed.hasPrefix("data:") {
                let jsonStr = trimmed.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if jsonStr == "[DONE]" {
                    flushPendingEvent()
                    return false
                }
                pendingDataLines.append(jsonStr)
                if pendingDataLines.count == 1,
                   let data = jsonStr.data(using: .utf8),
                   let chunk = try? decoder.decode(OpenAIStreamChunk.self, from: data) {
                    pendingDataLines.removeAll(keepingCapacity: true)
                    if let delta = chunk.choices?.first?.delta?.content ?? chunk.choices?.first?.message?.content,
                       !delta.isEmpty {
                        accumulated += delta
                        onDelta(delta)
                    }
                }
            } else if trimmed.hasPrefix("event:") || trimmed.hasPrefix("id:") || trimmed.hasPrefix("retry:") || trimmed.hasPrefix(":") {
                return true
            } else {
                nonSSELines.append(line)
            }
            return true
        }
        flushPendingEvent()

        if accumulated.isEmpty && !nonSSELines.isEmpty {
            let joined = nonSSELines.joined(separator: "\n")
            if let data = joined.data(using: .utf8),
               let chunk = try? decoder.decode(OpenAIStreamChunk.self, from: data),
               let text = chunk.choices?.first?.message?.content ?? chunk.choices?.first?.delta?.content,
               !text.isEmpty {
                onDelta(text)
                return text
            }
        }
        guard !accumulated.isEmpty else { throw TranslationError.emptyResponse }
        return accumulated
    }

    private static func callOllamaStreaming(
        systemPrompt: String,
        userPrompt: String,
        config: ProviderConfig,
        onDelta: (String) -> Void
    ) async throws -> String {
        let base = config.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard let url = URL(string: "\(base)/api/chat") else {
            throw TranslationError.invalidURL
        }

        let payload: [String: Any] = [
            "model": config.model.trimmingCharacters(in: .whitespacesAndNewlines),
            "stream": true,
            "format": "json",
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": userPrompt]
            ]
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (bytes, response) = try await session.bytes(for: request)
        guard let http = response as? HTTPURLResponse else { throw TranslationError.emptyResponse }
        guard (200...299).contains(http.statusCode) else {
            var errBytes: [UInt8] = []
            for try await b in bytes.prefix(512) { errBytes.append(b) }
            throw TranslationError.httpError(http.statusCode, String(decoding: errBytes, as: UTF8.self))
        }

        struct OllamaChunk: Decodable {
            struct Message: Decodable { let content: String? }
            let message: Message?
        }

        let decoder = JSONDecoder()
        var accumulated = ""

        try await forEachUTF8Line(in: bytes) { line in
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return true }
            if let data = trimmed.data(using: .utf8),
               let chunk = try? decoder.decode(OllamaChunk.self, from: data),
               let delta = chunk.message?.content,
               !delta.isEmpty {
                accumulated += delta
                onDelta(delta)
            }
            return true
        }

        guard !accumulated.isEmpty else { throw TranslationError.emptyResponse }
        return accumulated
    }

    // MARK: - Providers

    private static func callGemini(systemPrompt: String, userPrompt: String, config: ProviderConfig) async throws -> String {
        let payload: [String: Any] = [
            "systemInstruction": [
                "parts": [["text": systemPrompt]]
            ],
            "contents": [
                ["role": "user", "parts": [["text": userPrompt]]]
            ],
            "generationConfig": [
                "temperature": 0.2,
                "responseMimeType": "application/json"
            ]
        ]

        let body = try JSONSerialization.data(withJSONObject: payload)
        let request = try makeGeminiRequest(
            baseURL: config.baseURL,
            model: config.model,
            apiKey: config.apiKey,
            streaming: false,
            body: body
        )

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw TranslationError.emptyResponse }
        guard (200...299).contains(http.statusCode) else {
            throw TranslationError.httpError(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }

        let decoded = try JSONDecoder().decode(GeminiResponsePayload.self, from: data)
        guard let text = decoded.primaryText else {
            throw TranslationError.emptyResponse
        }
        return text
    }

    private static func callOpenAICompatible(systemPrompt: String, userPrompt: String, config: ProviderConfig) async throws -> String {
        let base = config.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let endpoint = base.hasSuffix("/chat/completions") ? base : "\(base)/chat/completions"
        guard let url = URL(string: endpoint) else {
            throw TranslationError.invalidURL
        }

        let payload: [String: Any] = [
            "model": config.model.trimmingCharacters(in: .whitespacesAndNewlines),
            "temperature": 0.2,
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": userPrompt]
            ]
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines))", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw TranslationError.emptyResponse }
        guard (200...299).contains(http.statusCode) else {
            throw TranslationError.httpError(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }

        struct OpenAIResponse: Decodable {
            struct Choice: Decodable {
                struct Message: Decodable { let content: String? }
                let message: Message?
            }
            let choices: [Choice]?
        }

        let decoded = try JSONDecoder().decode(OpenAIResponse.self, from: data)
        guard let text = decoded.choices?.first?.message?.content, !text.isEmpty else {
            throw TranslationError.emptyResponse
        }
        return text
    }

    private static func callOllama(systemPrompt: String, userPrompt: String, config: ProviderConfig) async throws -> String {
        let base = config.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard let url = URL(string: "\(base)/api/chat") else {
            throw TranslationError.invalidURL
        }

        let payload: [String: Any] = [
            "model": config.model.trimmingCharacters(in: .whitespacesAndNewlines),
            "stream": false,
            "format": "json",
            "messages": [
                ["role": "system", "content": systemPrompt],
                ["role": "user", "content": userPrompt]
            ]
        ]

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw TranslationError.emptyResponse }
        guard (200...299).contains(http.statusCode) else {
            throw TranslationError.httpError(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }

        struct OllamaResponse: Decodable {
            struct Message: Decodable { let content: String? }
            let message: Message?
        }

        let decoded = try JSONDecoder().decode(OllamaResponse.self, from: data)
        guard let text = decoded.message?.content, !text.isEmpty else {
            throw TranslationError.emptyResponse
        }
        return text
    }

    private static func extractJSONArrayString(from raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("```") {
            if let firstNewline = s.firstIndex(of: "\n") {
                s = String(s[s.index(after: firstNewline)...])
            }
            if let lastFence = s.range(of: "```", options: .backwards) {
                s = String(s[..<lastFence.lowerBound])
            }
            s = s.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let start = s.firstIndex(of: "["), let end = s.lastIndex(of: "]"), start <= end {
            return String(s[start...end])
        }
        return s
    }
}
