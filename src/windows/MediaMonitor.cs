using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Threading;
using System.Threading.Tasks;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using Windows.Media.Control;

namespace AppleMusicLyricsTranslator;

/// <summary>
/// Monitors Apple Music & Spotify (and optionally all SMTC media players) on Windows 10/11
/// using WinRT GlobalSystemMediaTransportControls (SMTC) with smooth local interpolation.
/// </summary>
public sealed class MediaMonitor : IDisposable
{
    private GlobalSystemMediaTransportControlsSessionManager? _sessionManager;
    private GlobalSystemMediaTransportControlsSession? _activeSession;
    private readonly Dispatcher _dispatcher;
    private readonly DispatcherTimer _interpTimer;
    private readonly DispatcherTimer _pollTimer;
    private readonly Stopwatch _fallbackStopwatch = new();

    private DateTimeOffset _lastSyncUtc = DateTimeOffset.UtcNow;
    private double _lastSyncedPosition;
    private bool _hasValidSmtcTimeline;
    private double _fallbackOffsetSeconds;
    private bool? _optimisticPlayState;
    private DateTimeOffset _optimisticPlayUntil = DateTimeOffset.MinValue;
    private string _loadedArtworkKey = "";
    private CancellationTokenSource? _artworkCts;
    private bool _isRefreshing;
    private bool _refreshRequested;
    private bool _disposed;
    private string _lastSmtcTrackKey = "";
    private double _lastSmtcRawPosition = -1;
    private DateTimeOffset _lastSmtcUpdatedUtc = DateTimeOffset.MinValue;

    public Dispatcher Dispatcher => _dispatcher;
    public TrackInfo CurrentTrack { get; private set; } = TrackInfo.Idle;
    public double InterpolatedPosition { get; private set; }
    public BitmapImage? ArtworkImage { get; private set; }

    public readonly record struct PreparedArtwork(BitmapImage? Display, BitmapSource? Ambient, double Luminance);

    public event Action<TrackInfo>? TrackUpdated;
    public event Action<double>? PositionUpdated;
    public event Action<PreparedArtwork>? ArtworkUpdated;

    public MediaMonitor(Dispatcher dispatcher)
    {
        _dispatcher = dispatcher;
        _interpTimer = new DispatcherTimer(DispatcherPriority.Render, dispatcher)
        {
            Interval = TimeSpan.FromMilliseconds(100)
        };
        _interpTimer.Tick += (_, _) => TickInterpolation();

        _pollTimer = new DispatcherTimer(DispatcherPriority.Background, dispatcher)
        {
            Interval = TimeSpan.FromMilliseconds(1200)
        };
        _pollTimer.Tick += async (_, _) => await RefreshAsync();
    }

    public async Task StartAsync()
    {
        try
        {
            _sessionManager = await GlobalSystemMediaTransportControlsSessionManager.RequestAsync();
            _sessionManager.SessionsChanged += OnSessionsChanged;
            _sessionManager.CurrentSessionChanged += OnSessionsChanged;
        }
        catch
        {
            // SMTC unavailable
        }

        _interpTimer.Start();
        _pollTimer.Start();
        await RefreshAsync();
    }

    public async Task SeekAsync(double positionSeconds)
    {
        double clamped = Math.Max(0, CurrentTrack.Duration > 0 ? Math.Min(positionSeconds, CurrentTrack.Duration) : positionSeconds);

        // Optimistic immediate UI jump
        _lastSyncedPosition = clamped;
        _lastSyncUtc = DateTimeOffset.UtcNow;
        InterpolatedPosition = clamped;
        if (!_hasValidSmtcTimeline)
        {
            _fallbackOffsetSeconds = clamped;
            if (CurrentTrack.IsPlaying) _fallbackStopwatch.Restart();
            else _fallbackStopwatch.Reset();
        }
        PositionUpdated?.Invoke(clamped);

        var session = _activeSession;
        if (session is not null)
        {
            try
            {
                await session.TryChangePlaybackPositionAsync(TimeSpan.FromSeconds(clamped).Ticks);
            }
            catch
            {
                // Some players ignore SMTC seek; local offset stays synced
            }
        }
    }

    public async Task TogglePlayPauseAsync()
    {
        var session = _activeSession;
        if (session is null) return;

        // Optimistic zero-latency UI update + freeze/resume local position immediately
        bool nextPlaying = !CurrentTrack.IsPlaying;
        double livePos = GetLivePosition();
        _optimisticPlayState = nextPlaying;
        _optimisticPlayUntil = DateTimeOffset.UtcNow.AddMilliseconds(900);
        _lastSyncedPosition = livePos;
        _lastSyncUtc = DateTimeOffset.UtcNow;
        InterpolatedPosition = livePos;
        if (!_hasValidSmtcTimeline)
        {
            if (nextPlaying)
            {
                _fallbackOffsetSeconds = livePos;
                _fallbackStopwatch.Restart();
            }
            else
            {
                _fallbackOffsetSeconds = livePos;
                _fallbackStopwatch.Reset();
            }
        }
        if (nextPlaying && !_interpTimer.IsEnabled)
        {
            _interpTimer.Start();
        }
        else if (!nextPlaying && _interpTimer.IsEnabled)
        {
            _interpTimer.Stop();
        }
        CurrentTrack = CurrentTrack with { IsPlaying = nextPlaying, Position = livePos };
        TrackUpdated?.Invoke(CurrentTrack);

        try
        {
            await session.TryTogglePlayPauseAsync();
            await RefreshAsync();
        }
        catch { }
    }

    public async Task PreviousTrackAsync()
    {
        _optimisticPlayState = null;
        var session = _activeSession;
        if (session is null) return;
        try
        {
            await session.TrySkipPreviousAsync();
            await RefreshAsync();
        }
        catch { }
    }

    public async Task NextTrackAsync()
    {
        _optimisticPlayState = null;
        var session = _activeSession;
        if (session is null) return;
        try
        {
            await session.TrySkipNextAsync();
            await RefreshAsync();
        }
        catch { }
    }

    private void OnSessionsChanged(GlobalSystemMediaTransportControlsSessionManager sender, object args)
    {
        if (_disposed) return;
        _ = _dispatcher.InvokeAsync(async () => await RefreshAsync());
    }

    private void OnSessionPropertyChanged(GlobalSystemMediaTransportControlsSession sender, object args)
    {
        if (_disposed) return;
        _ = _dispatcher.InvokeAsync(async () => await RefreshAsync());
    }

    public async Task RefreshAsync()
    {
        if (_disposed || _sessionManager is null) return;
        if (_isRefreshing)
        {
            _refreshRequested = true;
            return;
        }
        _isRefreshing = true;

        try
        {
            var session = PickBestSession(_sessionManager);
            AttachSessionEvents(session);

            if (session is null)
            {
                ApplyTrackUpdate(TrackInfo.Idle, null, false, -1, DateTimeOffset.MinValue);
                return;
            }

            var mediaProps = await session.TryGetMediaPropertiesAsync();
            if (_disposed) return;
            var playback = session.GetPlaybackInfo();
            var timeline = session.GetTimelineProperties();

            var title = mediaProps?.Title?.Trim() ?? "";
            string sourceId = session.SourceAppUserModelId ?? "";
            var artist = CleanArtist(mediaProps?.Artist ?? "", sourceId);
            var album = mediaProps?.AlbumTitle?.Trim() ?? "";
            bool isPlaying = playback?.PlaybackStatus == GlobalSystemMediaTransportControlsSessionPlaybackStatus.Playing;
            string playerName = FriendlyPlayerName(sourceId);

            double duration = timeline is not null && timeline.EndTime > TimeSpan.Zero
                ? timeline.EndTime.TotalSeconds
                : 0;

            bool smtcHasTimeline = timeline is not null &&
                                   timeline.EndTime > TimeSpan.Zero &&
                                   (timeline.Position > TimeSpan.Zero || timeline.LastUpdatedTime > DateTimeOffset.MinValue.AddDays(1));

            double rawTimelinePos = smtcHasTimeline && timeline is not null ? timeline.Position.TotalSeconds : -1;
            DateTimeOffset timelineUpdatedUtc = smtcHasTimeline && timeline is not null ? timeline.LastUpdatedTime : DateTimeOffset.MinValue;

            double position = 0;
            if (smtcHasTimeline && timeline is not null)
            {
                double basePos = rawTimelinePos;
                if (isPlaying && timeline.LastUpdatedTime > DateTimeOffset.MinValue.AddDays(1))
                {
                    var age = (DateTimeOffset.UtcNow - timeline.LastUpdatedTime).TotalSeconds;
                    if (age >= 0 && age < 600)
                    {
                        basePos += age;
                    }
                }
                position = duration > 0 ? Math.Clamp(basePos, 0, duration) : Math.Max(0, basePos);
            }

            var info = new TrackInfo(
                Name: title,
                Artist: artist,
                Album: album,
                Duration: duration,
                Position: position,
                IsPlaying: isPlaying,
                IsRunning: true,
                PlayerName: playerName,
                SourceAppId: sourceId
            );

            ApplyTrackUpdate(info, mediaProps?.Thumbnail, smtcHasTimeline, rawTimelinePos, timelineUpdatedUtc);
        }
        catch
        {
            // Transient SMTC COM exceptions can occur during app switch
        }
        finally
        {
            _isRefreshing = false;
            if (_refreshRequested && !_disposed)
            {
                _refreshRequested = false;
                _ = _dispatcher.InvokeAsync(async () => await RefreshAsync());
            }
        }
    }

    private void ApplyTrackUpdate(
        TrackInfo track,
        Windows.Storage.Streams.IRandomAccessStreamReference? thumbnail,
        bool smtcHasTimeline,
        double rawTimelinePos,
        DateTimeOffset timelineUpdatedUtc)
    {
        if (_optimisticPlayState.HasValue)
        {
            if (track.IsPlaying == _optimisticPlayState.Value || DateTimeOffset.UtcNow >= _optimisticPlayUntil)
            {
                _optimisticPlayState = null;
            }
            else if (track.TrackKey == CurrentTrack.TrackKey)
            {
                track = track with { IsPlaying = _optimisticPlayState.Value, Position = InterpolatedPosition };
            }
        }

        bool trackChanged = track.TrackKey != CurrentTrack.TrackKey || track.SourceAppId != CurrentTrack.SourceAppId;
        bool stateChanged = track.IsPlaying != CurrentTrack.IsPlaying || track.IsRunning != CurrentTrack.IsRunning;
        bool metadataChanged = track.Name != CurrentTrack.Name
            || track.Artist != CurrentTrack.Artist
            || track.Album != CurrentTrack.Album
            || Math.Abs(track.Duration - CurrentTrack.Duration) > 0.5
            || track.PlayerName != CurrentTrack.PlayerName;

        bool hadValidSmtcTimeline = _hasValidSmtcTimeline;
        _hasValidSmtcTimeline = smtcHasTimeline;
        bool positionChanged = false;

        if (trackChanged)
        {
            _lastSmtcTrackKey = track.TrackKey;
            _lastSmtcRawPosition = smtcHasTimeline ? rawTimelinePos : -1;
            _lastSmtcUpdatedUtc = smtcHasTimeline ? timelineUpdatedUtc : DateTimeOffset.MinValue;

            _fallbackOffsetSeconds = track.Position;
            if (track.IsPlaying) _fallbackStopwatch.Restart();
            else _fallbackStopwatch.Reset();

            _lastSyncedPosition = track.Position;
            _lastSyncUtc = DateTimeOffset.UtcNow;
            InterpolatedPosition = track.Position;
            positionChanged = true;
        }
        else if (smtcHasTimeline)
        {
            double liveBeforePause = CurrentTrack.IsPlaying ? GetLivePosition() : InterpolatedPosition;
            bool isSameSmtcTrack = _lastSmtcTrackKey == track.TrackKey && _lastSmtcRawPosition >= 0;
            bool staleSmtcOnPause = !track.IsPlaying
                && isSameSmtcTrack
                && Math.Abs(rawTimelinePos - _lastSmtcRawPosition) < 0.05
                && timelineUpdatedUtc == _lastSmtcUpdatedUtc
                && liveBeforePause - track.Position > 1.0;
            bool bogusZeroOnPause = !track.IsPlaying
                && track.Position < 0.05
                && liveBeforePause > 2.0;

            if (staleSmtcOnPause || bogusZeroOnPause)
            {
                // Preserve accurate frozen position on pause instead of snapping back to 0:00 or stale SMTC timestamp
                _lastSyncedPosition = liveBeforePause;
                _lastSyncUtc = DateTimeOffset.UtcNow;
                if (Math.Abs(InterpolatedPosition - liveBeforePause) > 0.01)
                {
                    InterpolatedPosition = liveBeforePause;
                    positionChanged = true;
                }
                track = track with { Position = liveBeforePause };
            }
            else
            {
                _lastSmtcTrackKey = track.TrackKey;
                _lastSmtcRawPosition = rawTimelinePos;
                _lastSmtcUpdatedUtc = timelineUpdatedUtc;

                double drift = Math.Abs(track.Position - InterpolatedPosition);
                if ((!track.IsPlaying && drift > 0.05) || drift > 0.45)
                {
                    _lastSyncedPosition = track.Position;
                    _lastSyncUtc = DateTimeOffset.UtcNow;
                    InterpolatedPosition = track.Position;
                    positionChanged = true;
                }
            }
        }
        else
        {
            // Fallback stopwatch for players (e.g. older Windows Apple Music builds) whose SMTC timeline stays at 0
            if (hadValidSmtcTimeline)
            {
                _fallbackOffsetSeconds = InterpolatedPosition;
                _fallbackStopwatch.Reset();
            }
            if (track.IsPlaying && !_fallbackStopwatch.IsRunning)
            {
                _fallbackStopwatch.Start();
            }
            else if (!track.IsPlaying && _fallbackStopwatch.IsRunning)
            {
                _fallbackOffsetSeconds += _fallbackStopwatch.Elapsed.TotalSeconds;
                _fallbackStopwatch.Reset();
                InterpolatedPosition = _fallbackOffsetSeconds;
                positionChanged = true;
            }
            track = track with { Position = InterpolatedPosition };
        }

        // Dynamic polling interval & stop 10Hz interpolation timer when paused/idle to save CPU/battery
        _pollTimer.Interval = track.IsPlaying
            ? TimeSpan.FromMilliseconds(1200)
            : (track.IsRunning ? TimeSpan.FromMilliseconds(3000) : TimeSpan.FromMilliseconds(4500));

        if (track.IsPlaying && !_interpTimer.IsEnabled)
        {
            _interpTimer.Start();
        }
        else if (!track.IsPlaying && _interpTimer.IsEnabled)
        {
            _interpTimer.Stop();
        }

        CurrentTrack = track;
        if (trackChanged || stateChanged || metadataChanged)
        {
            TrackUpdated?.Invoke(track);
        }

        if (positionChanged)
        {
            PositionUpdated?.Invoke(InterpolatedPosition);
        }

        if (trackChanged || (_loadedArtworkKey != track.TrackKey && !track.IsEmpty))
        {
            if (track.IsEmpty)
            {
                _loadedArtworkKey = "";
                CancelAndDisposeArtworkCts();
                ArtworkImage = null;
                ArtworkUpdated?.Invoke(new PreparedArtwork(null, null, 0.25));
            }
            else
            {
                _loadedArtworkKey = track.TrackKey;
                _ = LoadArtworkAsync(track, thumbnail);
            }
        }
    }

    public double GetLivePosition()
    {
        if (!CurrentTrack.IsPlaying || CurrentTrack.IsEmpty)
        {
            return InterpolatedPosition;
        }

        double candidate;
        if (_hasValidSmtcTimeline)
        {
            double elapsed = (DateTimeOffset.UtcNow - _lastSyncUtc).TotalSeconds;
            candidate = _lastSyncedPosition + Math.Max(0, elapsed);
        }
        else
        {
            candidate = _fallbackOffsetSeconds + _fallbackStopwatch.Elapsed.TotalSeconds;
        }

        if (CurrentTrack.Duration > 0)
        {
            candidate = Math.Min(candidate, CurrentTrack.Duration);
        }

        return Math.Max(0, candidate);
    }

    private void TickInterpolation()
    {
        if (!CurrentTrack.IsPlaying || CurrentTrack.IsEmpty) return;

        double candidate = GetLivePosition();
        InterpolatedPosition = candidate;
        PositionUpdated?.Invoke(candidate);
    }

    private void CancelAndDisposeArtworkCts()
    {
        var prev = _artworkCts;
        _artworkCts = null;
        if (prev is not null)
        {
            try { prev.Cancel(); } catch { }
            prev.Dispose();
        }
    }

    private async Task LoadArtworkAsync(TrackInfo track, Windows.Storage.Streams.IRandomAccessStreamReference? thumbnail)
    {
        CancelAndDisposeArtworkCts();
        var cts = new CancellationTokenSource();
        _artworkCts = cts;
        var token = cts.Token;
        var targetKey = track.TrackKey;

        try
        {
            byte[]? bytes = null;
            if (thumbnail is not null)
            {
                try
                {
                    using var stream = await thumbnail.OpenReadAsync();
                    using var netStream = stream.AsStreamForRead();
                    using var ms = new MemoryStream();
                    await netStream.CopyToAsync(ms, token);
                    if (ms.Length > 0) bytes = ms.ToArray();
                }
                catch
                {
                    // Fallback to iTunes Search API below
                }
            }

            if (bytes is null || bytes.Length == 0)
            {
                bytes = await LyricsFetcher.FetchFallbackArtworkAsync(track, token);
            }

            if (token.IsCancellationRequested || _disposed || _loadedArtworkKey != targetKey) return;

            PreparedArtwork prepared = new(null, null, 0.25);
            if (bytes is not null && bytes.Length > 0)
            {
                var rawBytes = bytes;
                prepared = await Task.Run(() =>
                {
                    var bmp = CreateFrozenBitmap(rawBytes);
                    if (bmp is null) return new PreparedArtwork(null, null, 0.25);
                    var amb = FloatingLyricsWindow.PrepareAmbientArtwork(bmp);
                    return new PreparedArtwork(bmp, amb.Ambient, amb.Luminance);
                }, token);
            }

            if (token.IsCancellationRequested || _disposed) return;

            await _dispatcher.InvokeAsync(() =>
            {
                if (token.IsCancellationRequested || _disposed || _loadedArtworkKey != targetKey) return;
                ArtworkImage = prepared.Display;
                ArtworkUpdated?.Invoke(prepared);
            });
        }
        catch
        {
            // Ignore artwork failures
        }
    }

    private static BitmapImage? CreateFrozenBitmap(byte[] bytes)
    {
        try
        {
            using var ms = new MemoryStream(bytes);
            var bmp = new BitmapImage();
            bmp.BeginInit();
            bmp.CacheOption = BitmapCacheOption.OnLoad;
            bmp.DecodePixelWidth = 360;
            bmp.StreamSource = ms;
            bmp.EndInit();
            bmp.Freeze();
            return bmp;
        }
        catch
        {
            return null;
        }
    }

    private void AttachSessionEvents(GlobalSystemMediaTransportControlsSession? session)
    {
        if (ReferenceEquals(_activeSession, session)) return;

        if (_activeSession is not null)
        {
            try
            {
                _activeSession.MediaPropertiesChanged -= OnSessionPropertyChanged;
                _activeSession.PlaybackInfoChanged -= OnSessionPropertyChanged;
                _activeSession.TimelinePropertiesChanged -= OnSessionPropertyChanged;
            }
            catch { }
        }

        _activeSession = session;

        if (_activeSession is not null)
        {
            try
            {
                _activeSession.MediaPropertiesChanged += OnSessionPropertyChanged;
                _activeSession.PlaybackInfoChanged += OnSessionPropertyChanged;
                _activeSession.TimelinePropertiesChanged += OnSessionPropertyChanged;
            }
            catch { }
        }
    }

    private static GlobalSystemMediaTransportControlsSession? PickBestSession(
        GlobalSystemMediaTransportControlsSessionManager manager)
    {
        var sessions = manager.GetSessions();
        if (sessions is null || sessions.Count == 0) return null;

        var filter = AppSettings.Shared.PlayerFilterMode;
        var list = new List<GlobalSystemMediaTransportControlsSession>();
        foreach (var s in sessions)
        {
            if (filter == PlayerFilterMode.AllSystemPlayers || IsSupportedMusicPlayer(s.SourceAppUserModelId))
            {
                list.Add(s);
            }
        }
        if (list.Count == 0) return null;

        // 1. Prefer actively playing session (whitelisted music players prioritized first)
        var playing = list
            .Where(s => s.GetPlaybackInfo()?.PlaybackStatus == GlobalSystemMediaTransportControlsSessionPlaybackStatus.Playing)
            .OrderByDescending(s => IsSupportedMusicPlayer(s.SourceAppUserModelId))
            .FirstOrDefault();
        if (playing is not null) return playing;

        // 2. Otherwise prefer Windows current session if it passes filter, else first matching session
        var current = manager.GetCurrentSession();
        if (current is not null && list.Any(s => s.SourceAppUserModelId == current.SourceAppUserModelId))
        {
            return current;
        }
        return list[0];
    }

    private static bool IsSupportedMusicPlayer(string? appId)
    {
        if (string.IsNullOrWhiteSpace(appId)) return false;
        return appId.Contains("AppleMusic", StringComparison.OrdinalIgnoreCase)
            || appId.Contains("iTunes", StringComparison.OrdinalIgnoreCase)
            || appId.Contains("Spotify", StringComparison.OrdinalIgnoreCase)
            || appId.Contains("cloudmusic", StringComparison.OrdinalIgnoreCase)
            || appId.Contains("NetEase", StringComparison.OrdinalIgnoreCase)
            || appId.Contains("1F8B0F94.122165AE053F", StringComparison.OrdinalIgnoreCase)
            || appId.Contains("QQMusic", StringComparison.OrdinalIgnoreCase);
    }

    private static string FriendlyPlayerName(string appId)
    {
        if (appId.Contains("AppleMusic", StringComparison.OrdinalIgnoreCase)) return "Apple Music";
        if (appId.Contains("iTunes", StringComparison.OrdinalIgnoreCase)) return "iTunes";
        if (appId.Contains("Spotify", StringComparison.OrdinalIgnoreCase)) return "Spotify";
        if (appId.Contains("cloudmusic", StringComparison.OrdinalIgnoreCase)
            || appId.Contains("NetEase", StringComparison.OrdinalIgnoreCase)
            || appId.Contains("1F8B0F94.122165AE053F", StringComparison.OrdinalIgnoreCase))
            return "网易云音乐";
        if (appId.Contains("QQMusic", StringComparison.OrdinalIgnoreCase)) return "QQ 音乐";
        if (string.IsNullOrWhiteSpace(appId)) return "媒体播放器";
        var idx = appId.IndexOf('!');
        return idx > 0 ? appId[..idx] : appId;
    }

    private static string CleanArtist(string rawArtist, string sourceAppId)
    {
        var trimmed = rawArtist.Trim();
        // Windows Apple Music UWP SMTC often formats Artist as "Artist — Album"
        if (sourceAppId.Contains("AppleMusic", StringComparison.OrdinalIgnoreCase))
        {
            int sepIdx = trimmed.IndexOf(" — ", StringComparison.Ordinal);
            if (sepIdx > 0) return trimmed[..sepIdx].Trim();
            sepIdx = trimmed.IndexOf(" - ", StringComparison.Ordinal);
            if (sepIdx > 0 && trimmed.Length > sepIdx + 3)
            {
                return trimmed[..sepIdx].Trim();
            }
        }
        return trimmed;
    }

    public void Dispose()
    {
        _disposed = true;
        _interpTimer.Stop();
        _pollTimer.Stop();
        CancelAndDisposeArtworkCts();
        AttachSessionEvents(null);
        if (_sessionManager is not null)
        {
            try
            {
                _sessionManager.SessionsChanged -= OnSessionsChanged;
                _sessionManager.CurrentSessionChanged -= OnSessionsChanged;
            }
            catch { }
        }
    }
}
