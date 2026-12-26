using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.IO;
using System.Linq;
using System.Runtime.CompilerServices;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Threading;

namespace AppleMusicLyricsTranslator;

public enum SongLanguage
{
    Japanese,
    Chinese,
    Korean,
    English,
    Other
}

public static class SongLanguageExtensions
{
    public static string ToDisplayName(this SongLanguage lang) => lang switch
    {
        SongLanguage.Japanese => "日语",
        SongLanguage.Chinese => "中文",
        SongLanguage.Korean => "韩语",
        SongLanguage.English => "英语",
        _ => "外语"
    };

    public static bool NeedsTranslation(this SongLanguage lang) => lang != SongLanguage.Chinese;
}

public enum LyricsSource
{
    AppleMusic,
    NetEase,
    QQMusic,
    Lrclib,
    Manual
}

public static class LyricsSourceExtensions
{
    public static string ToDisplayName(this LyricsSource source) => source switch
    {
        LyricsSource.AppleMusic => "Apple Music",
        LyricsSource.NetEase => "网易云音乐",
        LyricsSource.QQMusic => "QQ 音乐",
        LyricsSource.Lrclib => "LRCLIB",
        LyricsSource.Manual => "手动导入",
        _ => "未知"
    };
}

public enum LLMProviderPreset
{
    Gemini,
    DeepSeek,
    OpenAI,
    CustomOpenAI,
    Ollama
}

public static class LLMProviderPresetExtensions
{
    public static string ToDisplayName(this LLMProviderPreset preset) => preset switch
    {
        LLMProviderPreset.Gemini => "Gemini",
        LLMProviderPreset.DeepSeek => "DeepSeek",
        LLMProviderPreset.OpenAI => "OpenAI",
        LLMProviderPreset.CustomOpenAI => "自定义 OpenAI 兼容",
        LLMProviderPreset.Ollama => "本地 Ollama",
        _ => "Gemini"
    };

    public static string DefaultBaseUrl(this LLMProviderPreset preset) => preset switch
    {
        LLMProviderPreset.Gemini => "https://generativelanguage.googleapis.com/v1beta",
        LLMProviderPreset.DeepSeek => "https://api.deepseek.com/v1",
        LLMProviderPreset.OpenAI => "https://api.openai.com/v1",
        LLMProviderPreset.CustomOpenAI => "https://api.openai.com/v1",
        LLMProviderPreset.Ollama => "http://127.0.0.1:11434",
        _ => "https://generativelanguage.googleapis.com/v1beta"
    };

    public static string DefaultModel(this LLMProviderPreset preset) => preset switch
    {
        LLMProviderPreset.Gemini => "gemini-2.5-flash",
        LLMProviderPreset.DeepSeek => "deepseek-chat",
        LLMProviderPreset.OpenAI => "gpt-4o-mini",
        LLMProviderPreset.CustomOpenAI => "gpt-4o-mini",
        LLMProviderPreset.Ollama => "qwen2.5:7b",
        _ => "gemini-2.5-flash"
    };

    public static bool RequiresApiKey(this LLMProviderPreset preset) => preset != LLMProviderPreset.Ollama;
}

public enum ReadingMode
{
    None,
    Kana,
    Romaji,
    Both
}

public enum TranslationLanguageScope
{
    AllForeign,
    JapaneseOnly,
    ManualOnly
}

public enum PreferredLyricsSource
{
    NetEaseFirst,
    QQMusicFirst,
    LrclibFirst
}

public enum PlayerFilterMode
{
    AppleMusicAndSpotify,
    AllSystemPlayers
}

public sealed record TrackInfo(
    string Name,
    string Artist,
    string Album,
    double Duration,
    double Position,
    bool IsPlaying,
    bool IsRunning,
    string PlayerName,
    string SourceAppId
)
{
    public string TrackKey =>
        $"{Artist.Trim().ToLowerInvariant()}||{Name.Trim().ToLowerInvariant()}";

    public bool IsEmpty => string.IsNullOrWhiteSpace(Name);

    public static TrackInfo Idle => new("", "", "", 0, 0, false, false, "", "");
}

public sealed class LyricWord
{
    public double Start { get; set; }
    public double Duration { get; set; }
    public string Text { get; set; } = "";

    public LyricWord Clone() => new()
    {
        Start = Start,
        Duration = Duration,
        Text = Text
    };
}

/// <summary>
/// Represents an instrumental intro (AfterLineIndex == -1) or mid-song interlude
/// rendered as an Apple Music-style 3-dot progress indicator.
/// </summary>
public sealed record LyricInterlude(int AfterLineIndex, double StartTime, double EndTime);

public sealed class LyricLine
{
    public int Id { get; set; }
    public double Time { get; set; }
    public double? LineDuration { get; set; }
    public string Original { get; set; } = "";
    public List<LyricWord>? Words { get; set; }
    public string? Kana { get; set; }
    public string? Romaji { get; set; }
    public string? Translation { get; set; }

    public LyricLine Clone() => new()
    {
        Id = Id,
        Time = Time,
        LineDuration = LineDuration,
        Original = Original,
        Words = Words?.Select(w => w.Clone()).ToList(),
        Kana = Kana,
        Romaji = Romaji,
        Translation = Translation
    };
}

public sealed class CachedTrackLyrics
{
    public string TrackKey { get; set; } = "";
    public string RawLyricsHash { get; set; } = "";
    public LyricsSource Source { get; set; }
    public bool IsSynced { get; set; }
    public SongLanguage Language { get; set; }
    public List<LyricLine> Lines { get; set; } = new();
    public DateTime UpdatedAt { get; set; } = DateTime.UtcNow;
}

public sealed class TrackPreferences
{
    public double TimeOffset { get; set; }
    public string? ManualRawLyrics { get; set; }
    public string? ManualTranslatedLyrics { get; set; }
    public string? ManualRomajiLyrics { get; set; }
    public string? ManualYrcLyrics { get; set; }
    public LyricsSource? ManualSource { get; set; }
}

public sealed class AppSettings : INotifyPropertyChanged
{
    public static AppSettings Shared { get; } = Load();

    private static readonly string AppDataDir = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
        "AppleMusicLyricsTranslator");

    private static readonly string SettingsPath = Path.Combine(AppDataDir, "settings.json");
    private static readonly string CredentialsPath = Path.Combine(AppDataDir, "credentials.json");

    private static readonly JsonSerializerOptions JsonOpts = new()
    {
        WriteIndented = true,
        NumberHandling = JsonNumberHandling.AllowNamedFloatingPointLiterals,
        Converters = { new JsonStringEnumConverter() }
    };

    public event PropertyChangedEventHandler? PropertyChanged;

    private LLMProviderPreset _providerPreset = LLMProviderPreset.Gemini;
    private string _apiBaseUrl = LLMProviderPreset.Gemini.DefaultBaseUrl();
    private string _modelName = LLMProviderPreset.Gemini.DefaultModel();
    private string _apiKey = "";
    private string _appleMusicMediaUserToken = "";

    private ReadingMode _readingMode = ReadingMode.Kana;
    private TranslationLanguageScope _translationScope = TranslationLanguageScope.AllForeign;
    private PreferredLyricsSource _preferredLyricsSource = PreferredLyricsSource.NetEaseFirst;
    private PlayerFilterMode _playerFilterMode = PlayerFilterMode.AppleMusicAndSpotify;
    private bool _preferBuiltInTranslation = true;
    private bool _showTranslation = true;
    private bool _showPlaybackControls = true;
    private bool _showFloatingWindow = true;
    private bool _clickThroughLocked = false;
    private bool _autoHideWhenPaused = false;
    private bool _enableGlobalHotkeys = true;

    private double _fontSize = 18.0;
    private double _backgroundOpacity = 0.72;
    private double _windowLeft = double.NaN;
    private double _windowTop = double.NaN;
    private double _windowWidth = 420.0;
    private double _windowHeight = 112.0;

    private bool _suppressSave;
    private readonly object _saveLock = new();
    private Timer? _debouncedSaveTimer;
    private bool _hasPendingSave;

    public LLMProviderPreset ProviderPreset
    {
        get => _providerPreset;
        set => SetField(ref _providerPreset, value);
    }

    public string ApiBaseUrl
    {
        get => _apiBaseUrl;
        set => SetField(ref _apiBaseUrl, value);
    }

    public string ModelName
    {
        get => _modelName;
        set => SetField(ref _modelName, value);
    }

    [JsonIgnore]
    public string ApiKey
    {
        get => _apiKey;
        set
        {
            if (_apiKey == value) return;
            _apiKey = value;
            if (!_suppressSave) SaveCredentials();
            OnPropertyChanged();
        }
    }

    [JsonIgnore]
    public string AppleMusicMediaUserToken
    {
        get => _appleMusicMediaUserToken;
        set
        {
            if (_appleMusicMediaUserToken == value) return;
            _appleMusicMediaUserToken = value;
            if (!_suppressSave) SaveCredentials();
            OnPropertyChanged();
        }
    }

    public ReadingMode ReadingMode
    {
        get => _readingMode;
        set => SetField(ref _readingMode, value);
    }

    public TranslationLanguageScope TranslationScope
    {
        get => _translationScope;
        set => SetField(ref _translationScope, value);
    }

    public PreferredLyricsSource PreferredLyricsSource
    {
        get => _preferredLyricsSource;
        set => SetField(ref _preferredLyricsSource, value);
    }

    public PlayerFilterMode PlayerFilterMode
    {
        get => _playerFilterMode;
        set => SetField(ref _playerFilterMode, value);
    }

    public bool PreferBuiltInTranslation
    {
        get => _preferBuiltInTranslation;
        set => SetField(ref _preferBuiltInTranslation, value);
    }

    public bool ShowTranslation
    {
        get => _showTranslation;
        set => SetField(ref _showTranslation, value);
    }

    public bool ShowPlaybackControls
    {
        get => _showPlaybackControls;
        set => SetField(ref _showPlaybackControls, value);
    }

    public bool ShowFloatingWindow
    {
        get => _showFloatingWindow;
        set => SetField(ref _showFloatingWindow, value);
    }

    public bool ClickThroughLocked
    {
        get => _clickThroughLocked;
        set => SetField(ref _clickThroughLocked, value);
    }

    public bool AutoHideWhenPaused
    {
        get => _autoHideWhenPaused;
        set => SetField(ref _autoHideWhenPaused, value);
    }

    public bool EnableGlobalHotkeys
    {
        get => _enableGlobalHotkeys;
        set => SetField(ref _enableGlobalHotkeys, value);
    }

    public double FontSize
    {
        get => _fontSize;
        set => SetField(ref _fontSize, Math.Clamp(value, 13.0, 30.0));
    }

    public double BackgroundOpacity
    {
        get => _backgroundOpacity;
        set => SetField(ref _backgroundOpacity, Math.Clamp(value, 0.2, 0.95));
    }

    public double WindowLeft
    {
        get => _windowLeft;
        set => SetFieldDebounced(ref _windowLeft, value);
    }

    public double WindowTop
    {
        get => _windowTop;
        set => SetFieldDebounced(ref _windowTop, value);
    }

    public double WindowWidth
    {
        get => _windowWidth;
        set => SetFieldDebounced(ref _windowWidth, Math.Clamp(value, 220.0, 1600.0));
    }

    public double WindowHeight
    {
        get => _windowHeight;
        set => SetFieldDebounced(ref _windowHeight, Math.Clamp(value, 72.0, 900.0));
    }

    public void ApplyPreset(LLMProviderPreset preset)
    {
        _suppressSave = true;
        ProviderPreset = preset;
        ApiBaseUrl = preset.DefaultBaseUrl();
        ModelName = preset.DefaultModel();
        _suppressSave = false;
        Save();
    }

    private void SetField<T>(ref T field, T value, [CallerMemberName] string? propertyName = null)
    {
        if (EqualityComparer<T>.Default.Equals(field, value)) return;
        field = value;
        if (!_suppressSave) Save();
        OnPropertyChanged(propertyName);
    }

    private void SetFieldDebounced<T>(ref T field, T value, [CallerMemberName] string? propertyName = null)
    {
        if (EqualityComparer<T>.Default.Equals(field, value)) return;
        field = value;
        if (!_suppressSave) ScheduleDebouncedSave();
        OnPropertyChanged(propertyName);
    }

    private void ScheduleDebouncedSave()
    {
        lock (_saveLock)
        {
            _hasPendingSave = true;
            if (_debouncedSaveTimer is null)
            {
                _debouncedSaveTimer = new Timer(_ => FlushPendingSave(), null, 400, Timeout.Infinite);
            }
            else
            {
                _debouncedSaveTimer.Change(400, Timeout.Infinite);
            }
        }
    }

    public void FlushPendingSave()
    {
        bool shouldSave;
        lock (_saveLock)
        {
            shouldSave = _hasPendingSave;
            _hasPendingSave = false;
        }
        if (shouldSave) Save();
    }

    private void OnPropertyChanged([CallerMemberName] string? propertyName = null)
    {
        PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(propertyName));
    }

    public void Save()
    {
        lock (_saveLock)
        {
            _hasPendingSave = false;
            try
            {
                Directory.CreateDirectory(AppDataDir);
                var json = JsonSerializer.Serialize(this, JsonOpts);
                WriteFileAtomically(SettingsPath, json);
            }
            catch
            {
                // Ignore disk write failures
            }
        }
    }

    private sealed class CredentialsFile
    {
        public string ApiKey { get; set; } = "";
        public string AppleMusicMediaUserToken { get; set; } = "";
    }

    private void SaveCredentials()
    {
        lock (_saveLock)
        {
            try
            {
                Directory.CreateDirectory(AppDataDir);
                var trimmedKey = _apiKey.Trim();
                var trimmedMut = _appleMusicMediaUserToken.Trim();
                if (string.IsNullOrEmpty(trimmedKey) && string.IsNullOrEmpty(trimmedMut))
                {
                    if (File.Exists(CredentialsPath)) File.Delete(CredentialsPath);
                    return;
                }
                var json = JsonSerializer.Serialize(new CredentialsFile
                {
                    ApiKey = trimmedKey,
                    AppleMusicMediaUserToken = trimmedMut
                }, JsonOpts);
                WriteFileAtomically(CredentialsPath, json);
            }
            catch
            {
                // Ignore disk write failures
            }
        }
    }

    private static void WriteFileAtomically(string path, string content)
    {
        var tmpPath = $"{path}.{Guid.NewGuid():N}.tmp";
        try
        {
            File.WriteAllText(tmpPath, content);
            File.Move(tmpPath, path, overwrite: true);
        }
        finally
        {
            if (File.Exists(tmpPath))
            {
                try { File.Delete(tmpPath); } catch { }
            }
        }
    }

    private static AppSettings Load()
    {
        var settings = new AppSettings { _suppressSave = true };
        try
        {
            if (File.Exists(SettingsPath))
            {
                var json = File.ReadAllText(SettingsPath);
                var loaded = JsonSerializer.Deserialize<AppSettings>(json, JsonOpts);
                if (loaded is not null)
                {
                    settings = loaded;
                    settings._suppressSave = true;
                }
            }
            if (File.Exists(CredentialsPath))
            {
                var credJson = File.ReadAllText(CredentialsPath);
                var cred = JsonSerializer.Deserialize<CredentialsFile>(credJson, JsonOpts);
                if (cred is not null)
                {
                    settings._apiKey = cred.ApiKey ?? "";
                    settings._appleMusicMediaUserToken = cred.AppleMusicMediaUserToken ?? "";
                }
            }
        }
        catch
        {
            // Fallback to defaults
        }
        settings._suppressSave = false;
        return settings;
    }
}
