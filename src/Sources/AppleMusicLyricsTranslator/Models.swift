import Foundation
import SwiftUI

enum MediaPlayerSource: String, Equatable {
    case none = ""
    case appleMusic = "Apple Music"
    case spotify = "Spotify"
    case qqMusic = "QQ 音乐"
}

struct TrackInfo: Equatable {
    let name: String
    let artist: String
    let album: String
    let duration: TimeInterval
    let position: TimeInterval
    let isPlaying: Bool
    let isRunning: Bool
    let embeddedLyrics: String
    let player: MediaPlayerSource
    let artworkURL: String
    let appleMusicTrackId: String

    init(
        name: String,
        artist: String,
        album: String,
        duration: TimeInterval,
        position: TimeInterval,
        isPlaying: Bool,
        isRunning: Bool,
        embeddedLyrics: String,
        player: MediaPlayerSource,
        artworkURL: String,
        appleMusicTrackId: String = ""
    ) {
        self.name = name
        self.artist = artist
        self.album = album
        self.duration = duration
        self.position = position
        self.isPlaying = isPlaying
        self.isRunning = isRunning
        self.embeddedLyrics = embeddedLyrics
        self.player = player
        self.artworkURL = artworkURL
        self.appleMusicTrackId = appleMusicTrackId
    }

    var trackKey: String {
        guard !isEmpty else { return "" }
        if player == .appleMusic && !appleMusicTrackId.isEmpty { return "am:" + appleMusicTrackId }
        if player == .qqMusic { return "qq:" + legacyKey }
        return [player.rawValue, legacyKey, album.lowercased(), String(duration.rounded())].joined(separator: "||")
    }

    var legacyKey: String {
        "\(artist.lowercased().trimmingCharacters(in: .whitespacesAndNewlines))||\(name.lowercased().trimmingCharacters(in: .whitespacesAndNewlines))"
    }

    var isEmpty: Bool {
        name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    static let idle = TrackInfo(
        name: "",
        artist: "",
        album: "",
        duration: 0,
        position: 0,
        isPlaying: false,
        isRunning: false,
        embeddedLyrics: "",
        player: .none,
        artworkURL: ""
    )
}

struct LyricWord: Codable, Equatable {
    let start: TimeInterval
    let duration: TimeInterval
    let text: String
}

/// Represents an instrumental intro (`afterLineIndex == -1`) or mid-song interlude
/// (`afterLineIndex == idx`) rendered as Apple Music-style 3-dot progress indicator.
struct LyricInterlude: Equatable {
    let afterLineIndex: Int
    let startTime: TimeInterval
    let endTime: TimeInterval
}

struct LyricLine: Identifiable, Codable, Equatable {
    let id: Int
    let time: TimeInterval
    var lineDuration: TimeInterval? = nil
    let original: String
    var words: [LyricWord]? = nil
    var kana: String?
    var romaji: String?
    var translation: String?
    var hasTranslation: Bool { !(translation?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true) }
}

enum SongLanguage: String, Codable, Equatable {
    case japanese = "日语"
    case chinese = "中文"
    case korean = "韩语"
    case english = "英语"
    case other = "外语"

    var needsTranslation: Bool {
        self != .chinese
    }

    var isJapanese: Bool {
        self == .japanese
    }
}

enum LyricsSource: String, Codable {
    case appleMusic = "Apple Music"
    case embedded = "Apple Music 内嵌"
    case lrclib = "LRCLIB"
    case netease = "网易云音乐"
    case qqMusic = "QQ 音乐"
    case manual = "手动导入"
}

struct CachedTrackLyrics: Codable {
    let trackKey: String
    let rawLyricsHash: String
    let source: LyricsSource
    let isSynced: Bool
    let isJapanese: Bool
    let language: SongLanguage
    let lines: [LyricLine]
    let updatedAt: Date

    init(
        trackKey: String,
        rawLyricsHash: String,
        source: LyricsSource,
        isSynced: Bool,
        language: SongLanguage,
        lines: [LyricLine],
        updatedAt: Date
    ) {
        self.trackKey = trackKey
        self.rawLyricsHash = rawLyricsHash
        self.source = source
        self.isSynced = isSynced
        self.isJapanese = language.isJapanese
        self.language = language
        self.lines = lines
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case trackKey, rawLyricsHash, source, isSynced, isJapanese, language, lines, updatedAt
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        trackKey = try c.decode(String.self, forKey: .trackKey)
        rawLyricsHash = try c.decode(String.self, forKey: .rawLyricsHash)
        source = try c.decode(LyricsSource.self, forKey: .source)
        isSynced = try c.decode(Bool.self, forKey: .isSynced)
        isJapanese = try c.decodeIfPresent(Bool.self, forKey: .isJapanese) ?? false
        if let decodedLang = try c.decodeIfPresent(SongLanguage.self, forKey: .language) {
            language = decodedLang
        } else {
            language = isJapanese ? .japanese : .other
        }
        lines = try c.decode([LyricLine].self, forKey: .lines)
        updatedAt = try c.decode(Date.self, forKey: .updatedAt)
    }
}

struct TrackPreferences: Codable, Equatable {
    var timeOffset: TimeInterval = 0.0
    var manualRawLyrics: String?
    var manualTranslatedLyrics: String?
    var manualRomajiLyrics: String?
    var manualYrcLyrics: String?
    var manualSource: LyricsSource?
}

enum LyricsStatus: Equatable {
    case idle
    case waitingForMusic
    case fetchingLyrics
    case translating(progress: String)
    case ready(source: LyricsSource, isSynced: Bool, language: SongLanguage, builtInTranslation: Bool, ai: Bool = false, hasWordTiming: Bool = false)
    case notFound(String)
    case permissionDenied(String)
    case error(String)

    var badgeText: String {
        switch self {
        case .idle: return "待机"
        case .waitingForMusic: return "等待 Apple Music 播放"
        case .fetchingLyrics: return "正在匹配歌词…"
        case .translating(let progress): return progress
        case .ready(let source, let isSynced, let language, let builtInTranslation, let ai, let hasWordTiming):
            let syncTag = hasWordTiming ? "逐字" : (isSynced ? "同步" : "纯文本")
            let transTag: String
            if !ai && !builtInTranslation {
                transTag = "\(language.rawValue)原文"
            } else if builtInTranslation && !ai {
                transTag = "\(language.rawValue)·自带译文"
            } else {
                transTag = "\(language.rawValue)·AI 翻译"
            }
            return "\(source.rawValue) · \(syncTag) · \(transTag)"
        case .notFound(let msg): return msg
        case .permissionDenied: return "需要自动化权限"
        case .error(let msg): return "错误: \(msg)"
        }
    }
}

enum LLMProviderPreset: String, CaseIterable, Identifiable, Codable {
    case gemini = "Gemini"
    case deepseek = "DeepSeek"
    case openai = "OpenAI"
    case customOpenAI = "自定义 OpenAI 兼容"
    case ollama = "本地 Ollama"

    var id: String { rawValue }

    var defaultBaseURL: String {
        switch self {
        case .gemini:
            return "https://generativelanguage.googleapis.com/v1beta"
        case .deepseek:
            return "https://api.deepseek.com/v1"
        case .openai:
            return "https://api.openai.com/v1"
        case .customOpenAI:
            return "https://api.openai.com/v1"
        case .ollama:
            return "http://127.0.0.1:11434"
        }
    }

    var defaultModel: String {
        switch self {
        case .gemini:
            return "gemini-2.5-flash"
        case .deepseek:
            return "deepseek-chat"
        case .openai:
            return "gpt-4o-mini"
        case .customOpenAI:
            return "gpt-4o-mini"
        case .ollama:
            return "qwen2.5:7b"
        }
    }

    var requiresAPIKey: Bool {
        self != .ollama
    }
}

enum ReadingMode: String, CaseIterable, Identifiable, Codable {
    case none = "关闭注音"
    case kana = "假名注音"
    case romaji = "罗马音"
    case both = "假名 + 罗马音"

    var id: String { rawValue }
}

enum TranslationLanguageScope: String, CaseIterable, Identifiable, Codable {
    case allForeign = "所有外语歌曲（跳过中文）"
    case japaneseOnly = "仅日语歌曲"
    case manualOnly = "仅手动触发 AI 翻译"

    var id: String { rawValue }
}

enum PreferredLyricsSource: String, CaseIterable, Identifiable, Codable {
    case neteaseFirst = "网易云音乐优先（中日韩推荐）"
    case qqMusicFirst = "QQ 音乐优先（华语/日韩曲库）"
    case lrclibFirst = "LRCLIB 优先（欧美推荐）"

    var id: String { rawValue }
}

@MainActor
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    private var keys: [String: String] = [:]

    static func serviceIdentifier(preset: LLMProviderPreset, baseURL: String) -> String? {
        guard let url = URL(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host?.lowercased(), !host.isEmpty, url.user == nil, url.password == nil else { return nil }
        return "\(preset.rawValue)|\(scheme)://\(host):\(url.port ?? (scheme == "https" ? 443 : 80))"
    }

    static func isOfficialDefaultEndpoint(preset: LLMProviderPreset, baseURL: String) -> Bool {
        guard preset != .customOpenAI, preset.requiresAPIKey else { return false }
        let clean = baseURL.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let official = preset.defaultBaseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard let u1 = URL(string: clean), let u2 = URL(string: official) else { return false }
        let s1 = u1.scheme?.lowercased()
        let s2 = u2.scheme?.lowercased()
        let h1 = u1.host?.lowercased()
        let h2 = u2.host?.lowercased()
        let p1 = u1.port ?? (s1 == "https" ? 443 : 80)
        let p2 = u2.port ?? (s2 == "https" ? 443 : 80)
        return s1 == s2 && h1 == h2 && p1 == p2 && u1.path == u2.path
            && u1.user == nil && u1.password == nil && u1.query == nil && u1.fragment == nil
    }

    private var service: String? {
        Self.serviceIdentifier(preset: providerPreset, baseURL: apiBaseURL)
    }
    private var lastSavedAppleMusicToken: String = ""

    @AppStorage("providerPreset") var providerPresetRaw: String = LLMProviderPreset.gemini.rawValue
    @AppStorage("apiBaseURL") var apiBaseURL: String = LLMProviderPreset.gemini.defaultBaseURL
    @AppStorage("modelName") var modelName: String = LLMProviderPreset.gemini.defaultModel

    var apiKey: String {
        get {
            guard let service else { return "" }
            if let key = keys[service] { return key }
            let key = CredentialsStore.loadAPIKey(for: service) ?? ""
            keys[service] = key
            return key
        }
        set {
            guard let service else { return }
            objectWillChange.send()
            keys[service] = newValue
            CredentialsStore.saveAPIKey(newValue, for: service)
        }
    }

    @Published var appleMusicMediaUserToken: String = "" {
        didSet {
            guard appleMusicMediaUserToken != lastSavedAppleMusicToken else { return }
            if CredentialsStore.saveAppleMusicMediaUserToken(appleMusicMediaUserToken) {
                lastSavedAppleMusicToken = appleMusicMediaUserToken
            }
        }
    }

    @AppStorage("readingMode") var readingModeRaw: String = ReadingMode.kana.rawValue
    @AppStorage("translationScope") var translationScopeRaw: String = TranslationLanguageScope.allForeign.rawValue
    @AppStorage("preferredLyricsSource") var preferredLyricsSourceRaw: String = PreferredLyricsSource.neteaseFirst.rawValue
    @AppStorage("preferBuiltInTranslation") var preferBuiltInTranslation: Bool = true
    @AppStorage("showTranslation") var showTranslation: Bool = true
    @AppStorage("showPlaybackControls") var showPlaybackControls: Bool = true
    @AppStorage("showFloatingWindow") var showFloatingWindow: Bool = true
    @AppStorage("showMenuBarLyrics") var showMenuBarLyrics: Bool = true
    @AppStorage("clickThroughLocked") var clickThroughLocked: Bool = false
    @AppStorage("autoHideWhenPaused") var autoHideWhenPaused: Bool = false
    @AppStorage("enableGlobalHotkeys") var enableGlobalHotkeys: Bool = true

    @AppStorage("fontSize") var fontSize: Double = 18.0
    @AppStorage("backgroundOpacity") var backgroundOpacity: Double = 0.72

    private init() {
        // Safely migrate a legacy unscoped key ONLY when the saved endpoint exactly matches
        // the active preset's official default URL; custom endpoints still require re-entry.
        if Self.isOfficialDefaultEndpoint(preset: providerPreset, baseURL: apiBaseURL),
           let svc = service,
           let migrated = CredentialsStore.migrateLegacyAPIKeyIfNeeded(to: svc) {
            self.keys[svc] = migrated
        }
        if let storedMut = CredentialsStore.loadAppleMusicMediaUserToken() {
            self.lastSavedAppleMusicToken = storedMut
            self.appleMusicMediaUserToken = storedMut
        }
    }

    var providerPreset: LLMProviderPreset {
        get { LLMProviderPreset(rawValue: providerPresetRaw) ?? .gemini }
        set {
            providerPresetRaw = newValue.rawValue
            objectWillChange.send()
        }
    }

    var readingMode: ReadingMode {
        get { ReadingMode(rawValue: readingModeRaw) ?? .kana }
        set {
            readingModeRaw = newValue.rawValue
            objectWillChange.send()
        }
    }

    var translationScope: TranslationLanguageScope {
        get { TranslationLanguageScope(rawValue: translationScopeRaw) ?? .allForeign }
        set {
            translationScopeRaw = newValue.rawValue
            objectWillChange.send()
        }
    }

    var preferredLyricsSource: PreferredLyricsSource {
        get { PreferredLyricsSource(rawValue: preferredLyricsSourceRaw) ?? .neteaseFirst }
        set {
            preferredLyricsSourceRaw = newValue.rawValue
            objectWillChange.send()
        }
    }

    func applyPreset(_ preset: LLMProviderPreset) {
        providerPresetRaw = preset.rawValue
        apiBaseURL = preset.defaultBaseURL
        modelName = preset.defaultModel
        objectWillChange.send()
    }
}
