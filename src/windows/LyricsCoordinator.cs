using System;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Text;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Threading;
using Microsoft.Win32;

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
    public int LyricsVersion { get; private set; }
    public int ActiveLineIndex { get; private set; }
    public LyricInterlude? ActiveInterlude { get; private set; }
    public bool IsSynced { get; private set; }
    public SongLanguage SongLanguage { get; private set; } = SongLanguage.Other;
    public bool HasManualOverride { get; private set; }
    public double TimeOffset { get; private set; }
    public LyricsStatusKind StatusKind { get; private set; } = LyricsStatusKind.WaitingForMusic;
    public string StatusMessage { get; private set; } = "等待 Apple Music / Spotify / 网易云 / QQ 音乐播放…";
    public string BadgeText { get; private set; } = "等待音乐播放";

    public event Action? StateChanged;

    private readonly Dispatcher _dispatcher;
    private CancellationTokenSource? _loadCts;
    private CancellationTokenSource? _amllCts;
    private int _pipelineGeneration;
    private string _loadedTrackKey = "";
    private string _currentRawLyrics = "";
    private string? _currentTranslatedRaw;
    private string? _currentRomajiRaw;
    private string? _currentYrcRaw;
    private LyricsSource _currentSource = LyricsSource.NetEase;
    private TrackPreferences _currentPrefs = new();

    public LyricsCoordinator(MediaMonitor mediaMonitor, AppSettings settings)
    {
        MediaMonitor = mediaMonitor;
        Settings = settings;
        _dispatcher = mediaMonitor.Dispatcher;

        MediaMonitor.TrackUpdated += HandleTrackUpdate;
        MediaMonitor.PositionUpdated += UpdateActiveLine;
    }

    private void SetLines(List<LyricLine> lines)
    {
        Lines = lines;
        LyricsVersion++;
    }

    private static void CancelAndDispose(ref CancellationTokenSource? field)
    {
        var prev = field;
        field = null;
        if (prev is not null)
        {
            try { prev.Cancel(); } catch { }
            prev.Dispose();
        }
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
            var cleanLines = Lines.Select(l => new LyricLine
            {
                Id = l.Id,
                Time = l.Time,
                LineDuration = l.LineDuration,
                Original = l.Original,
                Words = l.Words?.Select(w => w.Clone()).ToList()
            }).ToList();
            var fetched = new FetchedLyrics(
                _currentRawLyrics,
                _currentTranslatedRaw,
                _currentRomajiRaw,
                _currentSource,
                IsSynced,
                false,
                cleanLines,
                _currentYrcRaw);
            StartTranslationPipeline(Track, fetched, forceRetranslate: true);
        }
        else
        {
            _loadedTrackKey = Track.TrackKey;
            LoadLyrics(Track, forceRetranslate: true);
        }
    }

    public void ApplyManualLyrics(
        string rawText,
        string? translatedRaw = null,
        string? romajiRaw = null,
        LyricsSource source = LyricsSource.Manual,
        string? yrcRaw = null)
    {
        var parsed = LrcParser.Parse(rawText);
        if (parsed.Lines.Count == 0) return;

        var merged = LrcParser.MergeAnnotations(parsed.Lines, translatedRaw, romajiRaw, yrcRaw);
        var fetched = new FetchedLyrics(
            rawText,
            translatedRaw,
            romajiRaw,
            source,
            parsed.IsSynced,
            merged.HasTranslation,
            merged.Lines,
            yrcRaw);

        _currentPrefs.ManualRawLyrics = rawText;
        _currentPrefs.ManualTranslatedLyrics = translatedRaw;
        _currentPrefs.ManualRomajiLyrics = romajiRaw;
        _currentPrefs.ManualYrcLyrics = yrcRaw;
        _currentPrefs.ManualSource = source;
        HasManualOverride = true;
        PersistTrackPrefs();

        StartTranslationPipeline(Track, fetched, forceRetranslate: false);
    }

    public void ExportCurrentBilingualLrc()
    {
        if (Lines.Count == 0) return;
        var content = LrcParser.ExportBilingualLrc(
            Lines,
            Track,
            TimeOffset,
            Settings.ReadingMode,
            SongLanguage,
            Settings.ShowTranslation);

        var rawName = Track.IsEmpty ? "lyrics" : $"{Track.Name} - {Track.Artist}";
        foreach (var ch in Path.GetInvalidFileNameChars())
        {
            rawName = rawName.Replace(ch, '_');
        }
        rawName = rawName.Trim();

        var dlg = new SaveFileDialog
        {
            Title = "导出双语 LRC 歌词",
            Filter = "LRC 歌词文件 (*.lrc)|*.lrc|所有文件 (*.*)|*.*",
            DefaultExt = ".lrc",
            FileName = string.IsNullOrEmpty(rawName) ? "lyrics.lrc" : $"{rawName}.lrc"
        };
        if (dlg.ShowDialog() == true && !string.IsNullOrWhiteSpace(dlg.FileName))
        {
            try
            {
                File.WriteAllText(dlg.FileName, content, new UTF8Encoding(false));
            }
            catch
            {
                // Ignore disk write failure
            }
        }
    }

    public void ClearManualLyricsOverride()
    {
        if (Track.IsEmpty) return;
        _currentPrefs.ManualRawLyrics = null;
        _currentPrefs.ManualTranslatedLyrics = null;
        _currentPrefs.ManualRomajiLyrics = null;
        _currentPrefs.ManualYrcLyrics = null;
        _currentPrefs.ManualSource = null;
        HasManualOverride = false;
        PersistTrackPrefs();
        LoadLyrics(Track, forceRetranslate: false);
    }

    public void ReloadCurrentTrackLyrics()
    {
        if (Track.IsEmpty) return;
        _loadedTrackKey = Track.TrackKey;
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
            _pipelineGeneration++;
            CancelAndDispose(ref _loadCts);
            CancelAndDispose(ref _amllCts);
            _loadedTrackKey = "";
            SetLines(new List<LyricLine>());
            ActiveLineIndex = 0;
            ActiveInterlude = null;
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
        int gen = ++_pipelineGeneration;
        CancelAndDispose(ref _loadCts);
        CancelAndDispose(ref _amllCts);
        var cts = new CancellationTokenSource();
        _loadCts = cts;
        var token = cts.Token;

        SetLines(new List<LyricLine>());
        ActiveLineIndex = 0;
        ActiveInterlude = null;
        _currentRawLyrics = "";
        _currentTranslatedRaw = null;
        _currentRomajiRaw = null;
        _currentYrcRaw = null;
        HasManualOverride = false;
        TimeOffset = 0;
        StatusKind = LyricsStatusKind.FetchingLyrics;
        StatusMessage = $"正在获取时间轴歌词：《{track.Name}》";
        BadgeText = "正在匹配歌词…";
        NotifyChanged();

        var targetKey = track.TrackKey;
        var preferredSource = Settings.PreferredLyricsSource;
        var preferBuiltIn = Settings.PreferBuiltInTranslation;
        var appleMusicToken = Settings.AppleMusicMediaUserToken;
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
                if (token.IsCancellationRequested) return;

                if (!string.IsNullOrWhiteSpace(prefs.ManualRawLyrics))
                {
                    var parsed = LrcParser.Parse(prefs.ManualRawLyrics);
                    if (parsed.Lines.Count > 0)
                    {
                        var merged = LrcParser.MergeAnnotations(
                            parsed.Lines,
                            prefs.ManualTranslatedLyrics,
                            prefs.ManualRomajiLyrics,
                            prefs.ManualYrcLyrics);
                        var manualFetched = new FetchedLyrics(
                            prefs.ManualRawLyrics,
                            prefs.ManualTranslatedLyrics,
                            prefs.ManualRomajiLyrics,
                            prefs.ManualSource ?? LyricsSource.Manual,
                            parsed.IsSynced,
                            merged.HasTranslation,
                            merged.Lines,
                            prefs.ManualYrcLyrics);

                        await _dispatcher.InvokeAsync(() =>
                        {
                            if (token.IsCancellationRequested || _loadedTrackKey != targetKey || _pipelineGeneration != gen) return;
                            _currentPrefs = prefs;
                            TimeOffset = prefs.TimeOffset;
                            HasManualOverride = true;
                            StartTranslationPipeline(track, manualFetched, forceRetranslate);
                        });
                        return;
                    }
                }

                var fetched = await LyricsFetcher.FetchBestLyricsAsync(
                    track,
                    preferredSource,
                    providerConfig,
                    token,
                    appleMusicToken,
                    preferBuiltIn);
                if (token.IsCancellationRequested) return;

                await _dispatcher.InvokeAsync(() =>
                {
                    if (token.IsCancellationRequested || _loadedTrackKey != targetKey || _pipelineGeneration != gen) return;
                    _currentPrefs = prefs;
                    TimeOffset = prefs.TimeOffset;

                    if (fetched is null)
                    {
                        StatusKind = LyricsStatusKind.NotFound;
                        StatusMessage = "未找到匹配歌词（可点击设置手动搜词/导入）";
                        BadgeText = "未找到匹配歌词";
                        NotifyChanged();
                        return;
                    }

                    StartTranslationPipeline(track, fetched, forceRetranslate);
                });
            }
            catch (OperationCanceledException)
            {
                // Ignore
            }
            catch (Exception ex)
            {
                if (token.IsCancellationRequested) return;
                await _dispatcher.InvokeAsync(() =>
                {
                    if (token.IsCancellationRequested || _loadedTrackKey != targetKey || _pipelineGeneration != gen) return;
                    StatusKind = LyricsStatusKind.Error;
                    StatusMessage = ex.Message;
                    BadgeText = $"错误: {ex.Message}";
                    NotifyChanged();
                });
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
        int gen = ++_pipelineGeneration;
        CancelAndDispose(ref _loadCts);
        CancelAndDispose(ref _amllCts);
        var cts = new CancellationTokenSource();
        _loadCts = cts;
        var token = cts.Token;

        var targetKey = track.TrackKey;
        var detectedLanguage = LrcParser.DetectLanguage(fetched.Lines);
        bool hasWordTiming = fetched.Lines.Any(l => l.Words is { Count: > 0 });

        _currentRawLyrics = fetched.RawText;
        _currentTranslatedRaw = fetched.TranslatedRawText;
        _currentRomajiRaw = fetched.RomajiRawText;
        _currentYrcRaw = fetched.YrcRawText;
        _currentSource = fetched.Source;
        IsSynced = fetched.IsSynced;
        SongLanguage = detectedLanguage;
        SetLines(fetched.Lines);
        UpdateActiveLineInternal(MediaMonitor.InterpolatedPosition);

        if (!hasWordTiming && !HasManualOverride && !string.IsNullOrWhiteSpace(fetched.AmllTrackId))
        {
            var amllCts = new CancellationTokenSource();
            _amllCts = amllCts;
            var amllToken = amllCts.Token;
            _ = Task.Run(async () =>
            {
                try
                {
                    var upgraded = await LyricsFetcher.FetchAmllSyllableUpgradeAsync(fetched, amllToken);
                    if (upgraded is null || amllToken.IsCancellationRequested) return;
                    await _dispatcher.InvokeAsync(() =>
                    {
                        if (amllToken.IsCancellationRequested || _loadedTrackKey != targetKey || _pipelineGeneration != gen) return;
                        StartTranslationPipeline(track, upgraded, forceRetranslate);
                    });
                }
                catch
                {
                    // Non-blocking background upgrade; ignore failure
                }
            });
        }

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
                        if (token.IsCancellationRequested) return;
                        for (int i = 0; i < cached.Lines.Count; i++)
                        {
                            cached.Lines[i].Words ??= fetched.Lines[i].Words;
                            cached.Lines[i].LineDuration ??= fetched.Lines[i].LineDuration;
                        }
                        await _dispatcher.InvokeAsync(() =>
                        {
                            if (token.IsCancellationRequested || _loadedTrackKey != targetKey || _pipelineGeneration != gen) return;
                            SetLines(cached.Lines);
                            SetReadyBadge(fetched.Source, fetched.IsSynced, detectedLanguage, builtInTranslation: false);
                            UpdateActiveLineInternal(MediaMonitor.InterpolatedPosition);
                            NotifyChanged();
                        });
                        return;
                    }
                }

                if (token.IsCancellationRequested) return;
                _ = _dispatcher.InvokeAsync(() =>
                {
                    if (token.IsCancellationRequested || _loadedTrackKey != targetKey || _pipelineGeneration != gen) return;
                    StatusKind = LyricsStatusKind.Translating;
                    StatusMessage = "AI 翻译中…";
                    BadgeText = "AI 翻译中…";
                    NotifyChanged();
                });

                var translated = await LyricsTranslator.TranslateLinesAsync(
                    fetched.Lines,
                    track.Name,
                    track.Artist,
                    detectedLanguage,
                    priorityIdx,
                    config,
                    progress =>
                    {
                        if (token.IsCancellationRequested) return;
                        _ = _dispatcher.InvokeAsync(() =>
                        {
                            if (token.IsCancellationRequested || _loadedTrackKey != targetKey || _pipelineGeneration != gen) return;
                            StatusKind = LyricsStatusKind.Translating;
                            StatusMessage = progress;
                            BadgeText = progress;
                            NotifyChanged();
                        });
                    },
                    partialLines =>
                    {
                        if (token.IsCancellationRequested) return;
                        _ = _dispatcher.InvokeAsync(() =>
                        {
                            if (token.IsCancellationRequested || _loadedTrackKey != targetKey || _pipelineGeneration != gen) return;
                            SetLines(partialLines);
                            NotifyChanged();
                        });
                    },
                    token);

                if (token.IsCancellationRequested) return;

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

                await _dispatcher.InvokeAsync(() =>
                {
                    if (token.IsCancellationRequested || _loadedTrackKey != targetKey || _pipelineGeneration != gen) return;
                    SetLines(translated);
                    SetReadyBadge(fetched.Source, fetched.IsSynced, detectedLanguage, builtInTranslation: false);
                    UpdateActiveLineInternal(MediaMonitor.InterpolatedPosition);
                    NotifyChanged();
                });
            }
            catch (OperationCanceledException)
            {
                // Ignore
            }
            catch (Exception ex)
            {
                if (token.IsCancellationRequested) return;
                await _dispatcher.InvokeAsync(() =>
                {
                    if (token.IsCancellationRequested || _loadedTrackKey != targetKey || _pipelineGeneration != gen) return;
                    StatusKind = LyricsStatusKind.Error;
                    StatusMessage = ex.Message;
                    BadgeText = $"错误: {ex.Message}";
                    NotifyChanged();
                });
            }
        });
    }

    private void SetReadyBadge(LyricsSource source, bool isSynced, SongLanguage language, bool builtInTranslation)
    {
        StatusKind = LyricsStatusKind.Ready;
        bool hasWordTiming = Lines.Any(l => l.Words is { Count: > 0 });
        string syncTag = hasWordTiming ? "逐字" : (isSynced ? "同步" : "纯文本");
        string transTag = !language.NeedsTranslation()
            ? $"{language.ToDisplayName()}原文"
            : (builtInTranslation ? $"{language.ToDisplayName()}·自带译文" : $"{language.ToDisplayName()}·AI 翻译");
        string playerPrefix = string.IsNullOrEmpty(Track.PlayerName) ? "" : $"{Track.PlayerName} · ";
        BadgeText = $"{playerPrefix}{source.ToDisplayName()} · {syncTag} · {transTag}";
        StatusMessage = BadgeText;
    }

    public static double EstimatedLineSingingDuration(string text)
    {
        var trimmed = (text ?? "").Trim();
        if (LrcParser.IsCreditLine(trimmed)) return 1.6;
        int cjkCount = 0;
        int latinCount = 0;
        foreach (char ch in trimmed)
        {
            if ((ch >= '\u3040' && ch <= '\u30FF') || (ch >= '\u4E00' && ch <= '\u9FFF') || (ch >= '\uAC00' && ch <= '\uD7AF'))
            {
                cjkCount++;
            }
            else if (char.IsLetterOrDigit(ch))
            {
                latinCount++;
            }
        }
        double raw = cjkCount * 0.34 + latinCount * 0.11 + 0.8;
        return Math.Clamp(raw, 2.8, 8.5);
    }

    public static LyricInterlude? ComputeActiveInterlude(
        List<LyricLine> lines,
        bool isSynced,
        double effectiveTime,
        int matchedLineIndex)
    {
        if (!isSynced || lines.Count == 0) return null;

        double firstStart = lines[0].Time;
        if (firstStart >= 3.8 && effectiveTime < firstStart)
        {
            return new LyricInterlude(-1, 0.0, firstStart);
        }

        if (matchedLineIndex < 0 || matchedLineIndex + 1 >= lines.Count) return null;
        var cur = lines[matchedLineIndex];
        var next = lines[matchedLineIndex + 1];
        if (next.Time <= cur.Time) return null;

        double? explicitEnd = null;
        if (cur.Words is { Count: > 0 })
        {
            var lastW = cur.Words[^1];
            explicitEnd = Math.Max(cur.Time + 0.5, lastW.Start + lastW.Duration);
        }
        else if (cur.LineDuration.HasValue && cur.LineDuration.Value > 0.2)
        {
            explicitEnd = cur.Time + cur.LineDuration.Value;
        }

        if (explicitEnd.HasValue)
        {
            double clampedEnd = Math.Min(next.Time, explicitEnd.Value);
            double interludeStart = clampedEnd + 0.35;
            double gap = next.Time - interludeStart;
            if (gap >= 4.5 && effectiveTime >= interludeStart && effectiveTime < next.Time)
            {
                return new LyricInterlude(matchedLineIndex, interludeStart, next.Time);
            }
            return null;
        }

        double estSingDur = EstimatedLineSingingDuration(cur.Original);
        double estStart = cur.Time + estSingDur;
        double estGap = next.Time - estStart;
        if (estGap >= 5.0 && effectiveTime >= estStart && effectiveTime < next.Time)
        {
            return new LyricInterlude(matchedLineIndex, estStart, next.Time);
        }
        return null;
    }

    private void UpdateActiveLine(double position)
    {
        int oldIdx = ActiveLineIndex;
        var oldInterlude = ActiveInterlude;
        UpdateActiveLineInternal(position);
        if (oldIdx != ActiveLineIndex || oldInterlude != ActiveInterlude)
        {
            NotifyChanged();
        }
    }

    private void UpdateActiveLineInternal(double position)
    {
        if (Lines.Count == 0)
        {
            ActiveLineIndex = 0;
            ActiveInterlude = null;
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
            ActiveInterlude = null;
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
        ActiveInterlude = ComputeActiveInterlude(Lines, true, effectiveTime, matched);
    }

    private void NotifyChanged() => StateChanged?.Invoke();
}
