import Foundation
import SwiftUI

struct TrackInfo: Equatable {
    let name: String
    let artist: String
    let album: String
    let duration: TimeInterval
    let position: TimeInterval
    let isPlaying: Bool
    let isRunning: Bool
    let embeddedLyrics: String

    var trackKey: String {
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
        embeddedLyrics: ""
    )
}

struct LyricLine: Identifiable, Codable, Equatable {
    let id: Int
    let time: TimeInterval
    let original: String
    var kana: String?
    var romaji: String?
    var translation: String?
}

enum LyricsSource: String, Codable {
    case embedded = "Apple Music 内嵌"
    case lrclib = "LRCLIB"
    case netease = "网易云音乐"
    case manual = "手动导入"
}

struct CachedTrackLyrics: Codable {
    let trackKey: String
    let rawLyricsHash: String
    let source: LyricsSource
    let isSynced: Bool
    let isJapanese: Bool
    let lines: [LyricLine]
    let updatedAt: Date
}

enum LyricsStatus: Equatable {
    case idle
    case waitingForMusic
    case fetchingLyrics
    case translating(progress: String)
    case ready(source: LyricsSource, isSynced: Bool, isJapanese: Bool)
    case notFound(String)
    case permissionDenied(String)
    case error(String)

    var badgeText: String {
        switch self {
        case .idle: return "待机"
        case .waitingForMusic: return "等待 Apple Music 播放"
        case .fetchingLyrics: return "正在匹配歌词…"
        case .translating(let progress): return progress
        case .ready(let source, let isSynced, let isJapanese):
            let syncTag = isSynced ? "同步" : "纯文本"
            let langTag = isJapanese ? "日语翻译" : "非日语原文"
            return "\(source.rawValue) · \(syncTag) · \(langTag)"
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

enum DisplayLineMode: String, CaseIterable, Identifiable, Codable {
    case currentAndNext = "双行（当前 + 下句）"
    case threeLines = "三行（上句 + 当前 + 下句）"
    case singleLine = "单行精简"

    var id: String { rawValue }
}

@MainActor
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    @AppStorage("providerPreset") var providerPresetRaw: String = LLMProviderPreset.gemini.rawValue
    @AppStorage("apiBaseURL") var apiBaseURL: String = LLMProviderPreset.gemini.defaultBaseURL
    @AppStorage("modelName") var modelName: String = LLMProviderPreset.gemini.defaultModel
    @AppStorage("apiKey") var apiKey: String = ""

    @AppStorage("readingMode") var readingModeRaw: String = ReadingMode.kana.rawValue
    @AppStorage("displayLineMode") var displayLineModeRaw: String = DisplayLineMode.currentAndNext.rawValue
    @AppStorage("showTranslation") var showTranslation: Bool = true
    @AppStorage("onlyTranslateJapanese") var onlyTranslateJapanese: Bool = true
    @AppStorage("showFloatingWindow") var showFloatingWindow: Bool = true
    @AppStorage("clickThroughLocked") var clickThroughLocked: Bool = false

    @AppStorage("fontSize") var fontSize: Double = 18.0
    @AppStorage("backgroundOpacity") var backgroundOpacity: Double = 0.72
    @AppStorage("panelWidth") var panelWidth: Double = 620.0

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

    var displayLineMode: DisplayLineMode {
        get { DisplayLineMode(rawValue: displayLineModeRaw) ?? .currentAndNext }
        set {
            displayLineModeRaw = newValue.rawValue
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
