import Foundation
import CryptoKit

enum TranslationError: LocalizedError {
    case missingAPIKey
    case invalidURL
    case httpError(Int, String)
    case emptyResponse
    case invalidJSON(String)

    var errorDescription: String? {
        switch self {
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

    private let cacheDir: URL
    private let prefsDir: URL

    init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let rootDir = appSupport.appendingPathComponent("AppleMusicLyricsTranslator", isDirectory: true)
        self.cacheDir = rootDir.appendingPathComponent("cache", isDirectory: true)
        self.prefsDir = rootDir.appendingPathComponent("prefs", isDirectory: true)
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: prefsDir, withIntermediateDirectories: true)
    }

    func hashText(_ text: String) -> String {
        let digest = SHA256.hash(data: Data(text.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    private func fileURL(trackKey: String, rawHash: String) -> URL {
        let key = hashText("\(trackKey)|\(rawHash)")
        return cacheDir.appendingPathComponent("\(key).json")
    }

    private func prefsURL(trackKey: String) -> URL {
        let key = hashText(trackKey)
        return prefsDir.appendingPathComponent("\(key).json")
    }

    func load(trackKey: String, rawHash: String) -> CachedTrackLyrics? {
        let url = fileURL(trackKey: trackKey, rawHash: rawHash)
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(CachedTrackLyrics.self, from: data)
    }

    func save(_ entry: CachedTrackLyrics) {
        let url = fileURL(trackKey: entry.trackKey, rawHash: entry.rawLyricsHash)
        if let data = try? JSONEncoder().encode(entry) {
            try? data.write(to: url, options: .atomic)
        }
    }

    func loadTrackPreferences(trackKey: String) -> TrackPreferences {
        let url = prefsURL(trackKey: trackKey)
        guard let data = try? Data(contentsOf: url),
              let prefs = try? JSONDecoder().decode(TrackPreferences.self, from: data) else {
            return TrackPreferences()
        }
        return prefs
    }

    func saveTrackPreferences(_ prefs: TrackPreferences, trackKey: String) {
        let url = prefsURL(trackKey: trackKey)
        let isEmpty = prefs.timeOffset == 0.0 && prefs.manualRawLyrics == nil
        if isEmpty {
            try? FileManager.default.removeItem(at: url)
            return
        }
        if let data = try? JSONEncoder().encode(prefs) {
            try? data.write(to: url, options: .atomic)
        }
    }

    func clearAll() {
        guard let files = try? FileManager.default.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: nil) else {
            return
        }
        for file in files {
            try? FileManager.default.removeItem(at: file)
        }
    }

    func stats() -> (count: Int, bytes: Int64) {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: cacheDir,
            includingPropertiesForKeys: [.fileSizeKey]
        ) else {
            return (0, 0)
        }
        var total: Int64 = 0
        for file in files {
            let values = try? file.resourceValues(forKeys: [.fileSizeKey])
            total += Int64(values?.fileSize ?? 0)
        }
        return (files.count, total)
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

    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 90
        return URLSession(configuration: config)
    }()

    static func translateLines(
        _ lines: [LyricLine],
        trackTitle: String,
        artist: String,
        language: SongLanguage,
        priorityLineIndex: Int = 0,
        config: ProviderConfig,
        onProgress: @escaping @Sendable (String) -> Void,
        onPartialUpdate: @escaping @Sendable ([LyricLine]) -> Void
    ) async throws -> [LyricLine] {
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
            let slice = Array(lines[start..<end])

            onProgress(totalChunks > 1 ? "AI 翻译中 (\(stepIndex + 1)/\(totalChunks))…" : "AI 翻译中…")

            let items = try await translateBatch(
                slice,
                trackTitle: trackTitle,
                artist: artist,
                language: language,
                config: config
            )

            var lookup: [Int: TranslatedItem] = [:]
            for item in items {
                lookup[item.i] = item
            }

            for idx in start..<end {
                let lineID = result[idx].id
                if let translated = lookup[lineID] {
                    if let zh = translated.zh?.trimmingCharacters(in: .whitespacesAndNewlines), !zh.isEmpty {
                        result[idx].translation = zh
                    }
                    if let kana = translated.kana?.trimmingCharacters(in: .whitespacesAndNewlines), !kana.isEmpty {
                        result[idx].kana = kana
                    }
                    if let romaji = translated.romaji?.trimmingCharacters(in: .whitespacesAndNewlines), !romaji.isEmpty {
                        result[idx].romaji = romaji
                    }
                }
            }

            onPartialUpdate(result)
        }

        return result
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
        config: ProviderConfig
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

        let rawText: String
        switch config.preset {
        case .gemini:
            rawText = try await callGemini(systemPrompt: systemPrompt, userPrompt: userPrompt, config: config)
        case .openai, .deepseek, .customOpenAI:
            rawText = try await callOpenAICompatible(systemPrompt: systemPrompt, userPrompt: userPrompt, config: config)
        case .ollama:
            rawText = try await callOllama(systemPrompt: systemPrompt, userPrompt: userPrompt, config: config)
        }

        let cleaned = extractJSONArrayString(from: rawText)
        guard let data = cleaned.data(using: .utf8) else {
            throw TranslationError.invalidJSON("UTF-8 编码失败")
        }
        do {
            return try JSONDecoder().decode([TranslatedItem].self, from: data)
        } catch {
            throw TranslationError.invalidJSON(error.localizedDescription)
        }
    }

    // MARK: - Providers

    private static func callGemini(systemPrompt: String, userPrompt: String, config: ProviderConfig) async throws -> String {
        let base = config.baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        let model = config.model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: "\(base)/models/\(model):generateContent?key=\(config.apiKey.trimmingCharacters(in: .whitespacesAndNewlines))") else {
            throw TranslationError.invalidURL
        }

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

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw TranslationError.emptyResponse }
        guard (200...299).contains(http.statusCode) else {
            throw TranslationError.httpError(http.statusCode, String(data: data, encoding: .utf8) ?? "")
        }

        struct GeminiResponse: Decodable {
            struct Candidate: Decodable {
                struct Content: Decodable {
                    struct Part: Decodable { let text: String? }
                    let parts: [Part]?
                }
                let content: Content?
            }
            let candidates: [Candidate]?
        }

        let decoded = try JSONDecoder().decode(GeminiResponse.self, from: data)
        guard let text = decoded.candidates?.first?.content?.parts?.first?.text, !text.isEmpty else {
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
