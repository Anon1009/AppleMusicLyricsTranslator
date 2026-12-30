import XCTest
@testable import AppleMusicLyricsTranslator

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func increment() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }

    func reset() {
        lock.lock()
        defer { lock.unlock() }
        value = 0
    }

    var current: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}

private final class DedupStub: URLProtocol {
    static let requestCount = LockedCounter()

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        _ = Self.requestCount.increment()
        let url = request.url!
        // Brief async delay so concurrent subscribers overlap in-flight deterministically.
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.12) { [weak self] in
            guard let self else { return }
            let reply = #"[{"i":0,"zh":"第一句"},{"i":1,"zh":"第二句"}]"#
            let payload = try! JSONSerialization.data(withJSONObject: ["choices": [["delta": ["content": reply]]]])
            let event = "data: " + String(decoding: payload, as: UTF8.self) + "\n\ndata: [DONE]\n\n"
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            self.client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            self.client?.urlProtocol(self, didLoad: Data(event.utf8))
            self.client?.urlProtocolDidFinishLoading(self)
        }
    }
}

final class MigrationAndDedupTests: XCTestCase {
    @MainActor
    func testOfficialDefaultEndpointMatching() {
        XCTAssertTrue(AppSettings.isOfficialDefaultEndpoint(
            preset: .gemini,
            baseURL: "https://generativelanguage.googleapis.com/v1beta/"
        ))
        XCTAssertTrue(AppSettings.isOfficialDefaultEndpoint(
            preset: .openai,
            baseURL: "HTTPS://API.OPENAI.COM:443/v1"
        ))
        XCTAssertTrue(AppSettings.isOfficialDefaultEndpoint(
            preset: .deepseek,
            baseURL: "https://api.deepseek.com/v1"
        ))
        XCTAssertFalse(AppSettings.isOfficialDefaultEndpoint(
            preset: .openai,
            baseURL: "https://proxy.example.com/v1"
        ))
        XCTAssertFalse(AppSettings.isOfficialDefaultEndpoint(
            preset: .customOpenAI,
            baseURL: "https://api.openai.com/v1"
        ))
        XCTAssertFalse(AppSettings.isOfficialDefaultEndpoint(
            preset: .ollama,
            baseURL: "http://127.0.0.1:11434"
        ))
    }

    func testLegacyAPIKeySafeMigration() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("amlt-cred-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let file = tmp.appendingPathComponent("credentials.json")

        let legacyJSON = #"{"apiKey":"legacy-secret-123","appleMusicMediaUserToken":"mut-abc"}"#
        try Data(legacyJSON.utf8).write(to: file)

        let geminiSvc = "Gemini|https://generativelanguage.googleapis.com:443"
        let openaiSvc = "OpenAI|https://api.openai.com:443"

        // First official service migrates legacy key and removes unscoped apiKey.
        let migrated = CredentialsStore.migrateLegacyAPIKeyIfNeeded(to: geminiSvc, fileURL: file)
        XCTAssertEqual(migrated, "legacy-secret-123")
        XCTAssertEqual(CredentialsStore.loadAPIKey(for: geminiSvc, fileURL: file), "legacy-secret-123")
        XCTAssertEqual(CredentialsStore.loadAppleMusicMediaUserToken(fileURL: file), "mut-abc")

        // Second service MUST NOT receive the migrated key.
        XCTAssertNil(CredentialsStore.migrateLegacyAPIKeyIfNeeded(to: openaiSvc, fileURL: file))
        XCTAssertNil(CredentialsStore.loadAPIKey(for: openaiSvc, fileURL: file))

        // Verify raw file no longer holds unscoped `apiKey`.
        let raw = try String(contentsOf: file, encoding: .utf8)
        XCTAssertFalse(raw.contains("\"apiKey\""))
    }

    func testLegacyTrackPreferencesMigrationAndTombstone() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("amlt-prefs-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let cache = LyricsCache(rootDir: tmp)
        let legacyKey = "yoasobi||idol"
        let trackKeyA = "am:1679278167"

        var oldPrefs = TrackPreferences()
        oldPrefs.timeOffset = -0.4
        oldPrefs.manualRawLyrics = "[00:01.00]無敵の笑顔で荒らすメディア"
        oldPrefs.manualSource = .manual
        await cache.saveTrackPreferences(oldPrefs, trackKey: legacyKey)

        // Fresh cache instance simulates cold launch after upgrade.
        let upgradedCache = LyricsCache(rootDir: tmp)
        let inherited = await upgradedCache.loadTrackPreferences(trackKey: trackKeyA, legacyKey: legacyKey)
        XCTAssertEqual(inherited.timeOffset, -0.4, accuracy: 0.001)
        XCTAssertEqual(inherited.manualRawLyrics, oldPrefs.manualRawLyrics)

        // User explicitly clears manual lyrics and resets offset -> must NOT resurrect legacyKey on next launch.
        await upgradedCache.saveTrackPreferences(TrackPreferences(), trackKey: trackKeyA, legacyKey: legacyKey)
        let nextLaunchCache = LyricsCache(rootDir: tmp)
        let afterClear = await nextLaunchCache.loadTrackPreferences(trackKey: trackKeyA, legacyKey: legacyKey)
        XCTAssertEqual(afterClear.timeOffset, 0.0, accuracy: 0.001)
        XCTAssertNil(afterClear.manualRawLyrics)
    }

    func testLegacyTranslationCacheAndContentReuse() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("amlt-cache-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let cache = LyricsCache(rootDir: tmp)
        let legacyKey = "artist||song"
        let newKey = "am:999001"
        let rawLRC = "[00:01.00]Hello world\n[00:03.00]Good night"
        let legacyRawHash = await cache.hashText("\(SongLanguage.english.rawValue)|\(rawLRC)")
        let newRawHash = await cache.hashText("\(SongLanguage.english.rawValue)|\(rawLRC)||gpt-4o-mini|https://api.openai.com/v1|true")

        let legacyEntry = CachedTrackLyrics(
            trackKey: legacyKey,
            rawLyricsHash: legacyRawHash,
            source: .netease,
            isSynced: true,
            language: .english,
            lines: [
                LyricLine(id: 0, time: 1, original: "Hello world", translation: "你好世界"),
                LyricLine(id: 1, time: 3, original: "Good night", translation: "晚安")
            ],
            updatedAt: Date()
        )
        await cache.save(legacyEntry)

        let freshCache = LyricsCache(rootDir: tmp)
        let migrated = await freshCache.load(
            trackKey: newKey,
            rawHash: newRawHash,
            legacyTrackKey: legacyKey,
            legacyRawHash: legacyRawHash
        )
        XCTAssertEqual(migrated?.lines.map(\.translation), ["你好世界", "晚安"])

        // Content-normalized reuse across LRC -> TTML/AMLL upgrade with one split line.
        let cfg = LyricsTranslator.ProviderConfig(preset: .openai, baseURL: "https://api.openai.com/v1", model: "gpt-4o-mini", apiKey: "k")
        let contentKey = LyricsTranslator.contentCacheKey(trackKey: newKey, language: .english, config: cfg)
        await freshCache.save(migrated!, contentKey: contentKey)

        let contentMap = await freshCache.loadContentTranslations(forContentKey: contentKey)
        let upgradedTTML = [
            LyricLine(id: 0, time: 1.05, original: "  Hello   world ", words: [LyricWord(start: 1.05, duration: 0.5, text: "Hello")]),
            LyricLine(id: 1, time: 3.10, original: "Good night"),
            LyricLine(id: 2, time: 5.00, original: "Brand new split line")
        ]
        let reused = LyricsTranslator.applyReusableTranslations(contentMap ?? [:], to: upgradedTTML)
        XCTAssertEqual(reused.filledCount, 2)
        XCTAssertEqual(reused.lines[0].translation, "你好世界")
        XCTAssertEqual(reused.lines[0].words?.count, 1)
        XCTAssertEqual(reused.lines[1].translation, "晚安")
        XCTAssertNil(reused.lines[2].translation)
    }

    func testConcurrentTranslationDeduplicationAndCancellation() async throws {
        DedupStub.requestCount.reset()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [DedupStub.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let plainLines = [
            LyricLine(id: 0, time: 1, original: "Line one"),
            LyricLine(id: 1, time: 2, original: "Line two")
        ]
        let ttmlLines = [
            LyricLine(id: 0, time: 1.05, original: "  Line   one ", words: [LyricWord(start: 1.05, duration: 0.5, text: "Line")]),
            LyricLine(id: 1, time: 2.05, original: "Line two", words: [LyricWord(start: 2.05, duration: 0.5, text: "Line")])
        ]
        let provider = LyricsTranslator.ProviderConfig(
            preset: .openai,
            baseURL: "https://dedup.invalid/v1",
            model: "stub-dedup",
            apiKey: "dummy"
        )

        try await LyricsTranslator.$session.withValue(session) {
            async let first = LyricsTranslator.translateLines(
                plainLines, trackTitle: "Dedup", artist: "A", language: .english,
                config: provider, onProgress: { _ in }, onPartialUpdate: { _ in }
            )
            async let second = LyricsTranslator.translateLines(
                ttmlLines, trackTitle: "Dedup", artist: "A", language: .english,
                config: provider, onProgress: { _ in }, onPartialUpdate: { _ in }
            )

            let (r1, r2) = try await (first, second)
            XCTAssertEqual(DedupStub.requestCount.current, 1, "Concurrent identical translations must coalesce to 1 HTTP request")
            XCTAssertEqual(r1.map(\.translation), ["第一句", "第二句"])
            XCTAssertEqual(r2.map(\.translation), ["第一句", "第二句"])
            XCTAssertEqual(r2[0].words?.count, 1, "TTML subscriber must keep its own syllable words")

            // Cancelling one subscriber must NOT abort another subscriber sharing the same in-flight request.
            DedupStub.requestCount.reset()
            let tCancel = Task {
                try await LyricsTranslator.translateLines(
                    plainLines, trackTitle: "Dedup2", artist: "A", language: .english,
                    config: provider, onProgress: { _ in }, onPartialUpdate: { _ in }
                )
            }
            let tKeep = Task {
                try await LyricsTranslator.translateLines(
                    ttmlLines, trackTitle: "Dedup2", artist: "A", language: .english,
                    config: provider, onProgress: { _ in }, onPartialUpdate: { _ in }
                )
            }
            try await Task.sleep(nanoseconds: 25_000_000)
            tCancel.cancel()
            let kept = try await tKeep.value
            XCTAssertEqual(DedupStub.requestCount.current, 1)
            XCTAssertEqual(kept.map(\.translation), ["第一句", "第二句"])
        }
    }
}
