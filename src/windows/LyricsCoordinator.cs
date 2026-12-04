using System;
using System.Collections.Generic;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;

namespace AppleMusicLyricsTranslator;

public enum LyricsStatusKind
{
    WaitingForMusic,
    FetchingLyrics,
    Translating,
    Ready,
    NotFound,
    Error
}

public sealed class LyricsCoordinator
{
    public MediaMonitor MediaMonitor { get; }
    public AppSettings Settings { get; }

    public TrackInfo Track { get; private set; } = TrackInfo.Idle;
    public List<LyricLine> Lines { get; private set; } = new();
    public int ActiveLineIndex { get; private set; }
    public bool IsSynced { get; private set; }
    public SongLanguage SongLanguage { get; private set; } = SongLanguage.Other;
    public bool HasManualOverride { get; private set; }
    public double TimeOffset { get; private set; }
    public LyricsStatusKind StatusKind { get; private set; } = LyricsStatusKind.WaitingForMusic;
    public string StatusMessage { get; private set; } = "等待 Apple Music / Spotify / 网易云 / QQ 音乐播放…";
    public string BadgeText { get; private set; } = "等待音乐播放";

    public event Action? StateChanged;

    private CancellationTokenSource? _loadCts;
    private string _loadedTrackKey = "";
    private string _currentRawLyrics = "";
    private string? _currentTranslatedRaw;
    private string? _currentRomajiRaw;
    private LyricsSource _currentSource = LyricsSource.NetEase;
    private TrackPreferences _currentPrefs = new();

    public LyricsCoordinator(MediaMonitor mediaMonitor, AppSettings settings)
    {
        MediaMonitor = mediaMonitor;
        Settings = settings;

        MediaMonitor.TrackUpdated += HandleTrackUpdate;
        MediaMonitor.PositionUpdated += UpdateActiveLine;
    }

    public void AdjustOffset(double delta)
    {
        TimeOffset = Math.Clamp(Math.Round((TimeOffset + delta) * 10.0) / 10.0, -10.0, 10.0);
        UpdateActiveLine(MediaMonitor.InterpolatedPosition);
        PersistTrackPrefs();
        NotifyChanged();
    }

    public void ResetOffset()
    {
        TimeOffset = 0.0;
        UpdateActiveLine(MediaMonitor.InterpolatedPosition);
        PersistTrackPrefs();
        NotifyChanged();
    }

    public async Task SeekToLineAsync(LyricLine line)
    {
        if (!IsSynced) return;
        double targetPos = Math.Max(0, line.Time - TimeOffset);
        await MediaMonitor.SeekAsync(targetPos);
        UpdateActiveLine(targetPos);
    }

    public void RetranslateCurrentTrack()
    {
        if (Track.IsEmpty) return;
        if (!string.IsNullOrEmpty(_currentRawLyrics))
        {
            var cleanLines = Lines.Select(l => new LyricLine { Id = l.Id, Time = l.Time, Original = l.Original }).ToList();
            var fetched = new FetchedLyrics(
                _currentRawLyrics,
                _currentTranslatedRaw,
                _currentRomajiRaw,
                _currentSource,
                IsSynced,
                false,
                cleanLines);
            StartTranslationPipeline(Track, fetched, forceRetranslate: true);
        }
        else
        {
            _loadedTrackKey = "";
            LoadLyrics(Track, forceRetranslate: true);
        }
    }

    public void ApplyManualLyrics(string rawText, string? translatedRaw = null, string? romajiRaw = null, LyricsSource source = LyricsSource.Manual)
    {
        var parsed = LrcParser.Parse(rawText);
        if (parsed.Lines.Count == 0) return;

        var merged = LrcParser.MergeAnnotations(parsed.Lines, translatedRaw, romajiRaw);
        var fetched = new FetchedLyrics(
            rawText,
            translatedRaw,
            romajiRaw,
            source,
            parsed.IsSynced,
            merged.HasTranslation,
            merged.Lines);

        _currentPrefs.ManualRawLyrics = rawText;
        _currentPrefs.ManualTranslatedLyrics = translatedRaw;
        _currentPrefs.ManualRomajiLyrics = romajiRaw;
        _currentPrefs.ManualSource = source;
        HasManualOverride = true;
        PersistTrackPrefs();

        StartTranslationPipeline(Track, fetched, forceRetranslate: false);
    }

    public void ClearManualLyricsOverride()
    {
        if (Track.IsEmpty) return;
        _currentPrefs.ManualRawLyrics = null;
        _currentPrefs.ManualTranslatedLyrics = null;
        _currentPrefs.ManualRomajiLyrics = null;
        _currentPrefs.ManualSource = null;
        HasManualOverride = false;
        PersistTrackPrefs();
        LoadLyrics(Track, forceRetranslate: false);
    }

    private void PersistTrackPrefs()
    {
        if (Track.IsEmpty) return;
        _currentPrefs.TimeOffset = TimeOffset;
        LyricsCache.Shared.SaveTrackPreferences(_currentPrefs, Track.TrackKey);
    }

    private void HandleTrackUpdate(TrackInfo newTrack)
    {
        Track = newTrack;
        if (!newTrack.IsRunning || newTrack.IsEmpty)
        {
            _loadCts?.Cancel();
            _loadedTrackKey = "";
            Lines = new List<LyricLine>();
            ActiveLineIndex = 0;
            _currentRawLyrics = "";
            HasManualOverride = false;
            StatusKind = LyricsStatusKind.WaitingForMusic;
            StatusMessage = "等待 Apple Music / Spotify 播放歌曲…";
            BadgeText = "等待播放";
            NotifyChanged();
            return;
        }

        if (newTrack.TrackKey != _loadedTrackKey)
        {
            _loadedTrackKey = newTrack.TrackKey;
            LoadLyrics(newTrack, forceRetranslate: false);
        }
        else
        {
            NotifyChanged();
        }
    }

    private void LoadLyrics(TrackInfo track, bool forceRetranslate)
    {
        _loadCts?.Cancel();
        var cts = new CancellationTokenSource();
        _loadCts = cts;

        Lines = new List<LyricLine>();
        ActiveLineIndex = 0;
        _currentRawLyrics = "";
        _currentTranslatedRaw = null;
        _currentRomajiRaw = null;
        HasManualOverride = false;
        TimeOffset = 0;
        StatusKind = LyricsStatusKind.FetchingLyrics;
        StatusMessage = $"正在获取时间轴歌词：《{track.Name}》";
        BadgeText = "正在匹配歌词…";
        NotifyChanged();

        var targetKey = track.TrackKey;
        var preferredSource = Settings.PreferredLyricsSource;
        var providerConfig = new LyricsTranslator.ProviderConfig(
            Settings.ProviderPreset,
            Settings.ApiBaseUrl,
            Settings.ModelName,
            Settings.ApiKey);

        _ = Task.Run(async () =>
        {
            try
            {
                var prefs = LyricsCache.Shared.LoadTrackPreferences(targetKey);
                if (cts.IsCancellationRequested || _loadedTrackKey != targetKey) return;

                _currentPrefs = prefs;
                TimeOffset = prefs.TimeOffset;

                if (!string.IsNullOrWhiteSpace(prefs.ManualRawLyrics))
                {
                    var parsed = LrcParser.Parse(prefs.ManualRawLyrics);
                    if (parsed.Lines.Count > 0)
                    {
                        var merged = LrcParser.MergeAnnotations(parsed.Lines, prefs.ManualTranslatedLyrics, prefs.ManualRomajiLyrics);
                        var manualFetched = new FetchedLyrics(
                            prefs.ManualRawLyrics,
                            prefs.ManualTranslatedLyrics,
                            prefs.ManualRomajiLyrics,
                            prefs.ManualSource ?? LyricsSource.Manual,
                            parsed.IsSynced,
                            merged.HasTranslation,
                            merged.Lines);
                        HasManualOverride = true;
                        StartTranslationPipeline(track, manualFetched, forceRetranslate);
                        return;
                    }
                }

                var fetched = await LyricsFetcher.FetchBestLyricsAsync(track, preferredSource, providerConfig, cts.Token);
                if (cts.IsCancellationRequested || _loadedTrackKey != targetKey) return;

                if (fetched is null)
                {
                    StatusKind = LyricsStatusKind.NotFound;
                    StatusMessage = "未找到匹配歌词（可点击设置手动搜词/导入）";
                    BadgeText = "未找到匹配歌词";
                    NotifyChanged();
                    return;
                }

                StartTranslationPipeline(track, fetched, forceRetranslate);
            }
            catch (OperationCanceledException)
            {
                // Ignore
            }
            catch (Exception ex)
            {
                if (!cts.IsCancellationRequested && _loadedTrackKey == targetKey)
                {
                    StatusKind = LyricsStatusKind.Error;
                    StatusMessage = ex.Message;
                    BadgeText = $"错误: {ex.Message}";
                    NotifyChanged();
                }
            }
        });
    }

    private bool ShouldRunAiTranslation(SongLanguage lang, bool forceRetranslate)
    {
        if (forceRetranslate) return true;
        return Settings.TranslationScope switch
        {
            TranslationLanguageScope.AllForeign => lang.NeedsTranslation(),
            TranslationLanguageScope.JapaneseOnly => lang == SongLanguage.Japanese,
            TranslationLanguageScope.ManualOnly => false,
            _ => false
        };
    }

    private void StartTranslationPipeline(TrackInfo track, FetchedLyrics fetched, bool forceRetranslate)
    {
        _loadCts?.Cancel();
        var cts = new CancellationTokenSource();
        _loadCts = cts;

        var targetKey = track.TrackKey;
        var detectedLanguage = LrcParser.DetectLanguage(fetched.Lines);

        _currentRawLyrics = fetched.RawText;
        _currentTranslatedRaw = fetched.TranslatedRawText;
        _currentRomajiRaw = fetched.RomajiRawText;
        _currentSource = fetched.Source;
        IsSynced = fetched.IsSynced;
        SongLanguage = detectedLanguage;
        Lines = fetched.Lines;
        UpdateActiveLineInternal(MediaMonitor.InterpolatedPosition);

        if (!forceRetranslate &&
            Settings.PreferBuiltInTranslation &&
            fetched.HasBuiltInTranslation &&
            detectedLanguage.NeedsTranslation())
        {
            SetReadyBadge(fetched.Source, fetched.IsSynced, detectedLanguage, builtInTranslation: true);
            NotifyChanged();
            return;
        }

        if (!ShouldRunAiTranslation(detectedLanguage, forceRetranslate))
        {
            SetReadyBadge(fetched.Source, fetched.IsSynced, detectedLanguage, builtInTranslation: fetched.HasBuiltInTranslation);
            NotifyChanged();
            return;
        }

        var config = new LyricsTranslator.ProviderConfig(
            Settings.ProviderPreset,
            Settings.ApiBaseUrl,
            Settings.ModelName,
            Settings.ApiKey);

        int priorityIdx = ActiveLineIndex;

        _ = Task.Run(async () =>
        {
            try
            {
                var rawHash = LyricsCache.Shared.HashText($"{detectedLanguage}|{fetched.RawText}");
                if (!forceRetranslate)
                {
                    var cached = LyricsCache.Shared.Load(targetKey, rawHash);
                    if (cached is not null && cached.Lines.Count == fetched.Lines.Count)
                    {
                        if (cts.IsCancellationRequested || _loadedTrackKey != targetKey) return;
                        Lines = cached.Lines;
                        SetReadyBadge(fetched.Source, fetched.IsSynced, detectedLanguage, builtInTranslation: false);
                        UpdateActiveLineInternal(MediaMonitor.InterpolatedPosition);
                        NotifyChanged();
                        return;
                    }
                }

                if (cts.IsCancellationRequested || _loadedTrackKey != targetKey) return;
                StatusKind = LyricsStatusKind.Translating;
                StatusMessage = "AI 翻译中…";
                BadgeText = "AI 翻译中…";
                NotifyChanged();

                var translated = await LyricsTranslator.TranslateLinesAsync(
                    fetched.Lines,
                    track.Name,
                    track.Artist,
                    detectedLanguage,
                    priorityIdx,
                    config,
                    progress =>
                    {
                        if (cts.IsCancellationRequested || _loadedTrackKey != targetKey) return;
                        StatusKind = LyricsStatusKind.Translating;
                        StatusMessage = progress;
                        BadgeText = progress;
                        NotifyChanged();
                    },
                    partialLines =>
                    {
                        if (cts.IsCancellationRequested || _loadedTrackKey != targetKey) return;
                        Lines = partialLines;
                        NotifyChanged();
                    },
                    cts.Token);

                if (cts.IsCancellationRequested || _loadedTrackKey != targetKey) return;
                Lines = translated;
                SetReadyBadge(fetched.Source, fetched.IsSynced, detectedLanguage, builtInTranslation: false);
                UpdateActiveLineInternal(MediaMonitor.InterpolatedPosition);
                NotifyChanged();

                LyricsCache.Shared.Save(new CachedTrackLyrics
                {
                    TrackKey = targetKey,
                    RawLyricsHash = rawHash,
                    Source = fetched.Source,
                    IsSynced = fetched.IsSynced,
                    Language = detectedLanguage,
                    Lines = translated,
                    UpdatedAt = DateTime.UtcNow
                });
            }
            catch (OperationCanceledException)
            {
                // Ignore
            }
            catch (Exception ex)
            {
                if (!cts.IsCancellationRequested && _loadedTrackKey == targetKey)
                {
                    StatusKind = LyricsStatusKind.Error;
                    StatusMessage = ex.Message;
                    BadgeText = $"错误: {ex.Message}";
                    NotifyChanged();
                }
            }
        });
    }

    private void SetReadyBadge(LyricsSource source, bool isSynced, SongLanguage language, bool builtInTranslation)
    {
        StatusKind = LyricsStatusKind.Ready;
        string syncTag = isSynced ? "同步" : "纯文本";
        string transTag = !language.NeedsTranslation()
            ? $"{language.ToDisplayName()}原文"
            : (builtInTranslation ? $"{language.ToDisplayName()}·自带译文" : $"{language.ToDisplayName()}·AI 翻译");
        string playerPrefix = string.IsNullOrEmpty(Track.PlayerName) ? "" : $"{Track.PlayerName} · ";
        BadgeText = $"{playerPrefix}{source.ToDisplayName()} · {syncTag} · {transTag}";
        StatusMessage = BadgeText;
    }

    private void UpdateActiveLine(double position)
    {
        int oldIdx = ActiveLineIndex;
        UpdateActiveLineInternal(position);
        if (oldIdx != ActiveLineIndex)
        {
            NotifyChanged();
        }
    }

    private void UpdateActiveLineInternal(double position)
    {
        if (Lines.Count == 0)
        {
            ActiveLineIndex = 0;
            return;
        }

        if (!IsSynced)
        {
            if (Track.Duration > 0)
            {
                double ratio = Math.Clamp(position / Track.Duration, 0, 1);
                ActiveLineIndex = Math.Min(Lines.Count - 1, (int)(ratio * Lines.Count));
            }
            else
            {
                ActiveLineIndex = 0;
            }
            return;
        }

        double effectiveTime = position + TimeOffset + 0.15;
        int low = 0, high = Lines.Count - 1, matched = 0;
        while (low <= high)
        {
            int mid = (low + high) / 2;
            if (Lines[mid].Time <= effectiveTime)
            {
                matched = mid;
                low = mid + 1;
            }
            else
            {
                high = mid - 1;
            }
        }
        ActiveLineIndex = matched;
    }

    private void NotifyChanged() => StateChanged?.Invoke();
}
