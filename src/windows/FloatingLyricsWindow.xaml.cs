using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Documents;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Media.Effects;
using System.Windows.Media.Imaging;
using System.Windows.Threading;
using Ellipse = System.Windows.Shapes.Ellipse;

namespace AppleMusicLyricsTranslator;

public partial class FloatingLyricsWindow : Window
{
    private readonly LyricsCoordinator _coordinator;
    private readonly AppSettings _settings;
    private readonly Action _onOpenSettings;
    private readonly Action _onQuit;

    private HwndSource? _hwndSource;
    private bool _hotkeysRegistered;
    private bool _isAutoHidden;
    private CancellationTokenSource? _autoHideCts;

    private bool _isPointerDown;
    private Point _pointerDownScreenPos;
    private bool _didStartDrag;
    private bool _isHovering;
    private bool _isNearTopRightCorner;
    private bool _isLyricsHidden;
    private bool _isClosed;
    private bool? _lastIsPlayingIcon;
    private bool _isUserScrolling;
    private string _lastTrackKey = "";
    private CancellationTokenSource? _scrollResetCts;
    private readonly List<StackPanel> _renderedRows = new();
    private readonly List<(double Opacity, double Scale)> _rowAnimTargets = new();
    private string _renderedRowsSignature = "";
    private int _activeKaraokeRowIndex = -1;
    private readonly List<(Run Run, double Start, double Duration, double LastProgress)> _activeKaraokeRuns = new();
    private StackPanel? _interludePanel;
    private int _interludeAfterLineIndex = int.MinValue;
    private readonly List<(Ellipse Dot, ScaleTransform Scale)> _interludeDots = new();
    private ScaleTransform? _interludePanelScale;
    private double _smoothScrollTargetOffset;
    private bool _isSmoothScrolling;
    private bool _isRenderLoopAttached;
    private long _lastRenderTick;
    private double _lastProgressRenderedSeconds = -1;
    private double _currentArtSize = 84;
    private double _ambientLuminance = 0.25;
    private bool _isScrubbingProgress;

    private readonly Action _onCoordinatorStateChanged;
    private readonly Action<MediaMonitor.PreparedArtwork> _onArtworkUpdated;
    private readonly Action<TrackInfo> _onTrackUpdated;
    private readonly Action<double> _onPositionUpdated;

    private static readonly Brush WarmGoldBrush = CreateFrozenBrush(255, 255, 237, 173);
    private static readonly Brush KanaCyanBrush = CreateFrozenBrush(230, 110, 235, 255);
    private static readonly Brush RomajiSoftBrush = CreateFrozenBrush(204, 255, 255, 255);
    private static readonly Brush PillActiveBgBrush = CreateFrozenBrush(235, 255, 255, 255);
    private static readonly Brush PillActiveFgBrush = CreateFrozenBrush(215, 0, 0, 0);
    private static readonly Brush PillInactiveFgBrush = CreateFrozenBrush(215, 255, 255, 255);
    private static readonly Brush ProgressEngagedBrush = CreateFrozenBrush(240, 255, 255, 255);
    private static readonly Brush ProgressNormalBrush = CreateFrozenBrush(200, 255, 255, 255);
    private static readonly Brush WaitingTextBrush = CreateFrozenBrush(168, 255, 255, 255);
    private static readonly Brush FetchingTextBrush = CreateFrozenBrush(215, 255, 255, 255);
    private static readonly Brush NotFoundTitleBrush = CreateFrozenBrush(235, 255, 255, 255);
    private static readonly Brush EmptyLyricsBrush = CreateFrozenBrush(160, 255, 255, 255);
    private static readonly Brush TranslatingStatusBrush = CreateFrozenBrush(170, 255, 255, 255);
    private static readonly DropShadowEffect ActiveTextShadow = new() { Color = Colors.Black, BlurRadius = 3.5, ShadowDepth = 1, Opacity = 0.32 };
    private static readonly CubicEase SharedCubicEaseOut = new() { EasingMode = EasingMode.EaseOut };
    private static readonly BackEase SharedBackEaseOut = new() { EasingMode = EasingMode.EaseOut, Amplitude = 0.24 };
    private static readonly Brush KaraokeDimBrush = CreateFrozenBrush(98, 255, 255, 255);
    private static readonly Brush KaraokeLitBrush = CreateFrozenBrush(240, 255, 255, 255);
    private static readonly Color KaraokeDimColor = Color.FromArgb(98, 255, 255, 255);
    private static readonly Color KaraokeLitColor = Color.FromArgb(240, 255, 255, 255);

    private static SolidColorBrush CreateFrozenBrush(byte a, byte r, byte g, byte b)
    {
        var brush = new SolidColorBrush(Color.FromArgb(a, r, g, b));
        brush.Freeze();
        return brush;
    }

    static FloatingLyricsWindow()
    {
        ActiveTextShadow.Freeze();
        SharedCubicEaseOut.Freeze();
        SharedBackEaseOut.Freeze();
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

    public FloatingLyricsWindow(
        LyricsCoordinator coordinator,
        AppSettings settings,
        Action onOpenSettings,
        Action onQuit)
    {
        _coordinator = coordinator;
        _settings = settings;
        _onOpenSettings = onOpenSettings;
        _onQuit = onQuit;

        InitializeComponent();
        RestoreSavedBounds();
        BuildContextMenu();

        SourceInitialized += OnSourceInitialized;
        SizeChanged += OnWindowSizeChanged;
        LocationChanged += OnWindowLocationChanged;
        Closed += OnWindowClosed;

        _onCoordinatorStateChanged = () => Dispatcher.InvokeAsync(() =>
        {
            if (_isClosed) return;
            RenderLyrics();
        });
        _onArtworkUpdated = prepared => Dispatcher.InvokeAsync(() =>
        {
            if (_isClosed) return;
            ApplyArtwork(prepared);
        });
        _onTrackUpdated = track => Dispatcher.InvokeAsync(() =>
        {
            if (_isClosed) return;
            if (track.TrackKey != _lastTrackKey)
            {
                _lastTrackKey = track.TrackKey;
                ClearManualScroll(render: false);
            }
            UpdateAutoHideState(track);
            UpdatePlayPauseIcon(track);
            UpdateClipAndArtworkSize();
            UpdateProgressBar(_coordinator.MediaMonitor.GetLivePosition(), force: true);
            UpdateRenderLoopState();
        });
        _onPositionUpdated = pos => Dispatcher.InvokeAsync(() =>
        {
            if (_isClosed || !IsVisible) return;
            UpdateProgressBar(pos, force: false);
            if (!_isRenderLoopAttached && !_isLyricsHidden)
            {
                UpdateActiveKaraokeRuns(pos);
                UpdateActiveInterludeDots(pos);
            }
        });

        _coordinator.StateChanged += _onCoordinatorStateChanged;
        _coordinator.MediaMonitor.ArtworkUpdated += _onArtworkUpdated;
        _coordinator.MediaMonitor.TrackUpdated += _onTrackUpdated;
        _coordinator.MediaMonitor.PositionUpdated += _onPositionUpdated;
        _settings.PropertyChanged += OnSettingsPropertyChanged;

        ApplyVisualSettings();
        RenderLyrics();
    }

    private void OnSourceInitialized(object? sender, EventArgs e)
    {
        var handle = new WindowInteropHelper(this).Handle;
        _hwndSource = HwndSource.FromHwnd(handle);
        _hwndSource?.AddHook(WndProc);

        // Hide from Alt+Tab and apply initial click-through state
        ApplyExtendedWindowStyles();
        UpdateGlobalHotkeys();
    }

    private void OnWindowClosed(object? sender, EventArgs e)
    {
        _isClosed = true;
        _settings.FlushPendingSave();
        UnregisterGlobalHotkeys();
        _hwndSource?.RemoveHook(WndProc);
        _coordinator.StateChanged -= _onCoordinatorStateChanged;
        _coordinator.MediaMonitor.ArtworkUpdated -= _onArtworkUpdated;
        _coordinator.MediaMonitor.TrackUpdated -= _onTrackUpdated;
        _coordinator.MediaMonitor.PositionUpdated -= _onPositionUpdated;
        _settings.PropertyChanged -= OnSettingsPropertyChanged;
        CancelAndDispose(ref _autoHideCts);
        CancelAndDispose(ref _scrollResetCts);
        StopSmoothScroll();
        DetachRenderLoop();
    }

    private IntPtr WndProc(IntPtr hwnd, int msg, IntPtr wParam, IntPtr lParam, ref bool handled)
    {
        if (msg == NativeMethods.WM_HOTKEY)
        {
            int id = wParam.ToInt32();
            if (id == NativeMethods.HOTKEY_TOGGLE_WINDOW)
            {
                _settings.ShowFloatingWindow = !_settings.ShowFloatingWindow;
                handled = true;
            }
            else if (id == NativeMethods.HOTKEY_TOGGLE_CLICKTHROUGH)
            {
                _settings.ClickThroughLocked = !_settings.ClickThroughLocked;
                handled = true;
            }
            else if (id == NativeMethods.HOTKEY_OFFSET_EARLIER)
            {
                _coordinator.AdjustOffset(-0.2);
                handled = true;
            }
            else if (id == NativeMethods.HOTKEY_OFFSET_LATER)
            {
                _coordinator.AdjustOffset(0.2);
                handled = true;
            }
            else if (id == NativeMethods.HOTKEY_OFFSET_RESET)
            {
                _coordinator.ResetOffset();
                handled = true;
            }
            return IntPtr.Zero;
        }

        if (msg == NativeMethods.WM_NCHITTEST && !_settings.ClickThroughLocked)
        {
            int x = unchecked((short)(lParam.ToInt64() & 0xFFFF));
            int y = unchecked((short)((lParam.ToInt64() >> 16) & 0xFFFF));
            Point pt;
            try
            {
                pt = PointFromScreen(new Point(x, y));
            }
            catch
            {
                return IntPtr.Zero;
            }

            double w = ActualWidth;
            double h = ActualHeight;

            // Keep top-right toolbar buttons clickable
            if (pt.Y <= 34 && pt.X >= w - 140 && pt.X <= w - 8)
            {
                return IntPtr.Zero;
            }

            const double edge = 10.0;
            bool left = pt.X <= edge;
            bool right = pt.X >= w - edge;
            bool top = pt.Y <= edge && (pt.X < w - 140 || pt.X > w - 8);
            bool bottom = pt.Y >= h - edge;

            int ht = 0;
            if (top && left) ht = NativeMethods.HTTOPLEFT;
            else if (top && right) ht = NativeMethods.HTTOPRIGHT;
            else if (bottom && left) ht = NativeMethods.HTBOTTOMLEFT;
            else if (bottom && right) ht = NativeMethods.HTBOTTOMRIGHT;
            else if (left) ht = NativeMethods.HTLEFT;
            else if (right) ht = NativeMethods.HTRIGHT;
            else if (top) ht = NativeMethods.HTTOP;
            else if (bottom) ht = NativeMethods.HTBOTTOM;

            if (ht != 0)
            {
                handled = true;
                return new IntPtr(ht);
            }
        }

        return IntPtr.Zero;
    }

    private void ApplyExtendedWindowStyles()
    {
        var handle = new WindowInteropHelper(this).Handle;
        if (handle == IntPtr.Zero) return;

        int exStyle = NativeMethods.GetWindowLong(handle, NativeMethods.GWL_EXSTYLE);
        exStyle |= NativeMethods.WS_EX_TOOLWINDOW;
        if (_settings.ClickThroughLocked)
            exStyle |= NativeMethods.WS_EX_TRANSPARENT;
        else
            exStyle &= ~NativeMethods.WS_EX_TRANSPARENT;

        NativeMethods.SetWindowLong(handle, NativeMethods.GWL_EXSTYLE, exStyle);
    }

    private void UpdateGlobalHotkeys()
    {
        if (_settings.EnableGlobalHotkeys)
        {
            if (_hotkeysRegistered) return;
            var handle = new WindowInteropHelper(this).Handle;
            if (handle == IntPtr.Zero) return;

            uint mods = NativeMethods.MOD_CONTROL | NativeMethods.MOD_SHIFT | NativeMethods.MOD_NOREPEAT;
            NativeMethods.RegisterHotKey(handle, NativeMethods.HOTKEY_TOGGLE_WINDOW, mods, NativeMethods.VK_L);
            NativeMethods.RegisterHotKey(handle, NativeMethods.HOTKEY_TOGGLE_CLICKTHROUGH, mods, NativeMethods.VK_K);

            uint offsetMods = NativeMethods.MOD_CONTROL | NativeMethods.MOD_ALT | NativeMethods.MOD_NOREPEAT;
            NativeMethods.RegisterHotKey(handle, NativeMethods.HOTKEY_OFFSET_EARLIER, offsetMods, NativeMethods.VK_OEM_4);
            NativeMethods.RegisterHotKey(handle, NativeMethods.HOTKEY_OFFSET_LATER, offsetMods, NativeMethods.VK_OEM_6);
            NativeMethods.RegisterHotKey(handle, NativeMethods.HOTKEY_OFFSET_RESET, offsetMods, NativeMethods.VK_0);
            _hotkeysRegistered = true;
        }
        else
        {
            UnregisterGlobalHotkeys();
        }
    }

    private void UnregisterGlobalHotkeys()
    {
        if (!_hotkeysRegistered) return;
        var handle = new WindowInteropHelper(this).Handle;
        if (handle != IntPtr.Zero)
        {
            NativeMethods.UnregisterHotKey(handle, NativeMethods.HOTKEY_TOGGLE_WINDOW);
            NativeMethods.UnregisterHotKey(handle, NativeMethods.HOTKEY_TOGGLE_CLICKTHROUGH);
            NativeMethods.UnregisterHotKey(handle, NativeMethods.HOTKEY_OFFSET_EARLIER);
            NativeMethods.UnregisterHotKey(handle, NativeMethods.HOTKEY_OFFSET_LATER);
            NativeMethods.UnregisterHotKey(handle, NativeMethods.HOTKEY_OFFSET_RESET);
        }
        _hotkeysRegistered = false;
    }

    private void OnSettingsPropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        Dispatcher.InvokeAsync(() =>
        {
            if (_isClosed) return;
            switch (e.PropertyName)
            {
                case nameof(AppSettings.ClickThroughLocked):
                    ApplyExtendedWindowStyles();
                    break;
                case nameof(AppSettings.ShowFloatingWindow):
                    SyncVisibility(revealOnShow: true);
                    break;
                case nameof(AppSettings.AutoHideWhenPaused):
                    SyncVisibility(revealOnShow: false);
                    break;
                case nameof(AppSettings.EnableGlobalHotkeys):
                    UpdateGlobalHotkeys();
                    break;
                case nameof(AppSettings.BackgroundOpacity):
                    ApplyVisualSettings();
                    break;
                case nameof(AppSettings.ShowPlaybackControls):
                    UpdateClipAndArtworkSize();
                    break;
                case nameof(AppSettings.FontSize):
                case nameof(AppSettings.ShowTranslation):
                case nameof(AppSettings.ReadingMode):
                    RenderLyrics();
                    break;
            }
        });
    }

    public void SyncVisibility(bool revealOnShow = false)
    {
        if (!_settings.ShowFloatingWindow)
        {
            CancelAndDispose(ref _autoHideCts);
            _isAutoHidden = false;
            StopSmoothScroll();
            Hide();
            UpdateRenderLoopState();
            return;
        }

        if (revealOnShow)
        {
            CancelAndDispose(ref _autoHideCts);
            _isAutoHidden = false;
            ShowAnimated();
        }

        UpdateAutoHideState(_coordinator.MediaMonitor.CurrentTrack);
    }

    private void UpdateAutoHideState(TrackInfo track)
    {
        if (!_settings.ShowFloatingWindow)
        {
            CancelAndDispose(ref _autoHideCts);
            _isAutoHidden = false;
            StopSmoothScroll();
            Hide();
            UpdateRenderLoopState();
            return;
        }

        if (!_settings.AutoHideWhenPaused || (track.IsRunning && track.IsPlaying))
        {
            CancelAndDispose(ref _autoHideCts);
            _isAutoHidden = false;
            ShowAnimated();
            return;
        }

        if (_isAutoHidden || _autoHideCts is not null) return;

        var cts = new CancellationTokenSource();
        _autoHideCts = cts;
        var token = cts.Token;
        _ = Task.Run(async () =>
        {
            try
            {
                await Task.Delay(5000, token);
                await Dispatcher.InvokeAsync(() =>
                {
                    if (_isClosed || token.IsCancellationRequested || !_settings.AutoHideWhenPaused) return;
                    CancelAndDispose(ref _autoHideCts);
                    _isAutoHidden = true;
                    var fadeOut = new DoubleAnimation(0.0, TimeSpan.FromMilliseconds(320));
                    fadeOut.Completed += (_, _) =>
                    {
                        if (_isAutoHidden && !_isClosed)
                        {
                            StopSmoothScroll();
                            Hide();
                            UpdateRenderLoopState();
                        }
                    };
                    BeginAnimation(OpacityProperty, fadeOut);
                });
            }
            catch (OperationCanceledException)
            {
                // Ignored
            }
        });
    }

    private void ShowAnimated()
    {
        bool wasHidden = !IsVisible;
        if (wasHidden)
        {
            Opacity = 0.0;
            Show();
            BeginAnimation(OpacityProperty, new DoubleAnimation(1.0, TimeSpan.FromMilliseconds(220)));
            RenderLyrics();
            UpdateProgressBar(_coordinator.MediaMonitor.GetLivePosition(), force: true);
        }
        else if (Opacity < 0.99)
        {
            BeginAnimation(OpacityProperty, new DoubleAnimation(1.0, TimeSpan.FromMilliseconds(180)));
        }
        UpdateRenderLoopState();
    }

    private void RestoreSavedBounds()
    {
        Width = Math.Clamp(_settings.WindowWidth, MinWidth, MaxWidth);
        Height = Math.Clamp(_settings.WindowHeight, MinHeight, MaxHeight);

        double vsLeft = SystemParameters.VirtualScreenLeft;
        double vsTop = SystemParameters.VirtualScreenTop;
        double vsWidth = SystemParameters.VirtualScreenWidth;
        double vsHeight = SystemParameters.VirtualScreenHeight;

        bool validPos = !double.IsNaN(_settings.WindowLeft) && !double.IsNaN(_settings.WindowTop)
            && _settings.WindowLeft + Width > vsLeft + 40
            && _settings.WindowLeft < vsLeft + vsWidth - 40
            && _settings.WindowTop + Height > vsTop + 40
            && _settings.WindowTop < vsTop + vsHeight - 40;

        if (validPos)
        {
            Left = _settings.WindowLeft;
            Top = _settings.WindowTop;
        }
        else
        {
            var workArea = SystemParameters.WorkArea;
            Left = workArea.Left + (workArea.Width - Width) / 2.0;
            Top = workArea.Bottom - Height - 70;
        }

        UpdateClipAndArtworkSize();
    }

    private void OnWindowSizeChanged(object sender, SizeChangedEventArgs e)
    {
        UpdateClipAndArtworkSize();
        _settings.WindowWidth = ActualWidth;
        _settings.WindowHeight = ActualHeight;
        RenderLyrics();
    }

    private void OnWindowLocationChanged(object? sender, EventArgs e)
    {
        if (IsLoaded && IsVisible)
        {
            _settings.WindowLeft = Left;
            _settings.WindowTop = Top;
        }
    }

    private void UpdateClipAndArtworkSize()
    {
        double w = ActualWidth > 0 ? ActualWidth : Width;
        double h = ActualHeight > 0 ? ActualHeight : Height;
        CardClipGeometry.Rect = new Rect(0, 0, w, h);

        bool isPortrait = h > w * 1.12 && h >= 260;
        bool isCoverOnly = _isLyricsHidden;

        double outerPadH = isPortrait ? Math.Min(28, Math.Max(18, w * 0.072)) : Math.Min(38, Math.Max(16, w * 0.044));
        double outerPadV = isPortrait ? Math.Min(24, Math.Max(14, h * 0.036)) : Math.Min(28, Math.Max(13, h * 0.062));
        double colSpacing = Math.Min(40, Math.Max(16, w * 0.046));
        MainContentGrid.Margin = new Thickness(outerPadH, outerPadV, outerPadH, outerPadV);

        if (isCoverOnly)
        {
            LeftColumnDef.Width = new GridLength(1, GridUnitType.Star);
            ColumnGap.Width = new GridLength(0);
            RightColumnDef.Width = new GridLength(0);
            TopRowDef.Height = new GridLength(1, GridUnitType.Star);
            RowGap.Height = new GridLength(0);
            BottomRowDef.Height = new GridLength(0);

            Grid.SetColumn(LeftColumnPanel, 0);
            Grid.SetColumnSpan(LeftColumnPanel, 3);
            Grid.SetRow(LeftColumnPanel, 0);
            Grid.SetRowSpan(LeftColumnPanel, 3);
            LeftColumnPanel.HorizontalAlignment = HorizontalAlignment.Center;
            LeftColumnPanel.VerticalAlignment = VerticalAlignment.Center;
            LyricsViewport.Visibility = Visibility.Collapsed;
        }
        else if (isPortrait)
        {
            LeftColumnDef.Width = new GridLength(1, GridUnitType.Star);
            ColumnGap.Width = new GridLength(0);
            RightColumnDef.Width = new GridLength(0);
            TopRowDef.Height = GridLength.Auto;
            RowGap.Height = new GridLength(12);
            BottomRowDef.Height = new GridLength(1, GridUnitType.Star);

            Grid.SetColumn(LeftColumnPanel, 0);
            Grid.SetColumnSpan(LeftColumnPanel, 3);
            Grid.SetRow(LeftColumnPanel, 0);
            Grid.SetRowSpan(LeftColumnPanel, 1);
            LeftColumnPanel.HorizontalAlignment = HorizontalAlignment.Center;
            LeftColumnPanel.VerticalAlignment = VerticalAlignment.Top;

            Grid.SetColumn(LyricsViewport, 0);
            Grid.SetColumnSpan(LyricsViewport, 3);
            Grid.SetRow(LyricsViewport, 2);
            Grid.SetRowSpan(LyricsViewport, 1);
            LyricsViewport.Visibility = Visibility.Visible;
        }
        else
        {
            LeftColumnDef.Width = GridLength.Auto;
            ColumnGap.Width = new GridLength(colSpacing);
            RightColumnDef.Width = new GridLength(1, GridUnitType.Star);
            TopRowDef.Height = GridLength.Auto;
            RowGap.Height = new GridLength(0);
            BottomRowDef.Height = new GridLength(1, GridUnitType.Star);

            Grid.SetColumn(LeftColumnPanel, 0);
            Grid.SetColumnSpan(LeftColumnPanel, 1);
            Grid.SetRow(LeftColumnPanel, 0);
            Grid.SetRowSpan(LeftColumnPanel, 3);
            LeftColumnPanel.HorizontalAlignment = HorizontalAlignment.Center;
            LeftColumnPanel.VerticalAlignment = VerticalAlignment.Center;

            Grid.SetColumn(LyricsViewport, 2);
            Grid.SetColumnSpan(LyricsViewport, 1);
            Grid.SetRow(LyricsViewport, 0);
            Grid.SetRowSpan(LyricsViewport, 3);
            LyricsViewport.Visibility = Visibility.Visible;
        }

        var track = _coordinator.MediaMonitor.CurrentTrack;
        bool hasTrack = !track.IsEmpty;

        bool wantControls = _settings.ShowPlaybackControls && h >= 118 && w >= 220;
        bool wantMeta = hasTrack && (isCoverOnly || isPortrait ? (h >= 210 && w >= 220) : (h >= 245 && w >= 380));
        bool wantProgress = hasTrack && track.Duration > 1 && (isCoverOnly ? (h >= 250 && w >= 240) : (isPortrait ? (h >= 420 && w >= 240) : (h >= 290 && w >= 420)));

        double controlsH = wantControls ? Math.Min(34, Math.Max(22, h * 0.092)) : 0;
        double metaH = wantMeta ? (h >= 340 ? 38 : 33) : 0;
        double progressH = wantProgress ? 26 : 0;

        double metaGap = wantMeta ? Math.Min(16, Math.Max(9, h * 0.03)) : 0;
        double progressGap = wantProgress ? Math.Min(18, Math.Max(8, h * 0.03)) : 0;
        double controlsGap = wantControls ? (wantProgress ? Math.Min(20, Math.Max(10, h * 0.03)) : Math.Min(14, Math.Max(7, h * 0.035))) : 0;

        double contentW = Math.Max(120, w - outerPadH * 2);
        double maxArtW = isCoverOnly
            ? Math.Max(48, contentW)
            : (isPortrait ? Math.Min(contentW * 0.56, 150) : Math.Max(48, w * (wantMeta ? 0.37 : 0.31)));
        double extraFullH = (wantMeta ? metaH + metaGap : 0)
            + (wantProgress ? progressH + progressGap : 0)
            + (wantControls ? controlsH + controlsGap : 0);
        double candFull = Math.Min(310, Math.Min(maxArtW, h - outerPadV * 2 - extraFullH));

        bool showProgress = wantProgress && candFull >= 122;
        double extraAfterProg = (wantMeta ? metaH + metaGap : 0)
            + (showProgress ? progressH + progressGap : 0)
            + (wantControls ? controlsH + controlsGap : 0);
        double candMeta = Math.Min(310, Math.Min(maxArtW, h - outerPadV * 2 - extraAfterProg));

        bool showMeta = wantMeta && candMeta >= 106;
        double extraAfterMeta = (showMeta ? metaH + metaGap : 0)
            + (showProgress ? progressH + progressGap : 0)
            + (wantControls ? controlsH + controlsGap : 0);
        double candCtrl = Math.Min(310, Math.Min(maxArtW, h - outerPadV * 2 - extraAfterMeta));

        bool showControls = wantControls && candCtrl >= 74;
        double finalExtraH = (showMeta ? metaH + metaGap : 0)
            + (showProgress ? progressH + progressGap : 0)
            + (showControls ? controlsH + controlsGap : 0);
        double availH = isPortrait && !isCoverOnly
            ? Math.Max(48, h * 0.30)
            : Math.Max(48, h - outerPadV * 2 - finalExtraH);
        double artSize = Math.Min(340, Math.Max(48, Math.Min(availH, maxArtW)));
        double corner = Math.Min(16, Math.Max(8, artSize * 0.075));
        _currentArtSize = artSize;

        ArtworkFrame.Width = artSize;
        ArtworkFrame.Height = artSize;
        ArtworkFrame.CornerRadius = new CornerRadius(corner);
        ArtworkClipGeometry.Rect = new Rect(0, 0, artSize, artSize);
        ArtworkClipGeometry.RadiusX = corner;
        ArtworkClipGeometry.RadiusY = corner;
        ArtworkPlaceholderIcon.FontSize = Math.Max(18, artSize * 0.32);

        TrackMetaPanel.Visibility = showMeta ? Visibility.Visible : Visibility.Collapsed;
        if (showMeta)
        {
            TrackMetaPanel.Width = artSize;
            TrackMetaPanel.Margin = new Thickness(0, metaGap, 0, 0);
            TrackTitleText.FontSize = Math.Min(15.5, Math.Max(12.5, artSize * 0.064));
            TrackSubtitleText.FontSize = Math.Min(12.5, Math.Max(10.5, artSize * 0.052));
            TrackTitleText.Text = track.Name;
            string subtitle = (artSize >= 175 && !string.IsNullOrWhiteSpace(track.Album) && track.Album != track.Name)
                ? $"{track.Artist} — {track.Album}"
                : track.Artist;
            TrackSubtitleText.Text = subtitle;
            TrackSubtitleText.Visibility = string.IsNullOrWhiteSpace(subtitle) ? Visibility.Collapsed : Visibility.Visible;
        }

        ProgressBarPanel.Visibility = showProgress ? Visibility.Visible : Visibility.Collapsed;
        if (showProgress)
        {
            ProgressBarPanel.Width = artSize;
            ProgressBarPanel.Margin = new Thickness(0, progressGap, 0, 0);
            UpdateProgressBar(_coordinator.MediaMonitor.InterpolatedPosition, force: true);
        }

        PlaybackControlsBar.Visibility = showControls ? Visibility.Visible : Visibility.Collapsed;
        if (showControls)
        {
            PlaybackControlsBar.Width = artSize;
            PlaybackControlsBar.Height = controlsH;
            PlaybackControlsBar.Margin = new Thickness(0, controlsGap, 0, 0);
            double sideSlot = Math.Max(20, Math.Min(controlsH, Math.Floor(artSize * 0.27)));
            double playSlot = Math.Max(24, Math.Min(controlsH + 4, Math.Floor(artSize * 0.32)));
            double sideSize = Math.Min(17, Math.Max(11, sideSlot * 0.56));
            double playSize = Math.Min(22, Math.Max(13, playSlot * 0.66));
            PrevTrackButton.FontSize = sideSize;
            NextTrackButton.FontSize = sideSize;
            PlayPauseButton.FontSize = playSize;
        }
    }

    private void UpdateProgressBar(double position, bool force)
    {
        if (ProgressBarPanel.Visibility != Visibility.Visible) return;
        if (_isScrubbingProgress && !force) return;
        double dur = Math.Max(1.0, _coordinator.MediaMonitor.CurrentTrack.Duration);
        double pos = Math.Clamp(position, 0, dur);
        if (!force && Math.Abs(pos - _lastProgressRenderedSeconds) < 0.25 && (int)pos == (int)_lastProgressRenderedSeconds)
        {
            return;
        }
        _lastProgressRenderedSeconds = pos;

        double ratio = pos / dur;
        double h = ProgressBarTrack.Height;
        ProgressBarFill.Width = Math.Max(h, _currentArtSize * ratio);
        ElapsedTimeText.Text = FormatTime(pos);
        RemainingTimeText.Text = $"-{FormatTime(Math.Max(0, dur - pos))}";
    }

    private static string FormatTime(double seconds)
    {
        int total = Math.Max(0, (int)Math.Floor(seconds));
        return $"{total / 60}:{total % 60:00}";
    }

    private void ProgressBarHitArea_MouseEnter(object sender, MouseEventArgs e)
    {
        SetProgressBarEngaged(true);
    }

    private void ProgressBarHitArea_MouseLeave(object sender, MouseEventArgs e)
    {
        if (!_isScrubbingProgress) SetProgressBarEngaged(false);
    }

    private void ProgressBarHitArea_MouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        double dur = _coordinator.MediaMonitor.CurrentTrack.Duration;
        if (dur <= 1) return;
        _isScrubbingProgress = true;
        ProgressBarHitArea.CaptureMouse();
        SetProgressBarEngaged(true);
        double target = CalculateScrubTarget(e.GetPosition(ProgressBarHitArea).X, dur);
        UpdateProgressBar(target, force: true);
        e.Handled = true;
    }

    private void ProgressBarHitArea_MouseMove(object sender, MouseEventArgs e)
    {
        if (!_isScrubbingProgress) return;
        double dur = _coordinator.MediaMonitor.CurrentTrack.Duration;
        if (dur <= 1) return;
        double target = CalculateScrubTarget(e.GetPosition(ProgressBarHitArea).X, dur);
        UpdateProgressBar(target, force: true);
    }

    private async void ProgressBarHitArea_MouseLeftButtonUp(object sender, MouseButtonEventArgs e)
    {
        if (!_isScrubbingProgress && _didStartDrag) return;
        bool wasScrubbing = _isScrubbingProgress;
        _isScrubbingProgress = false;
        if (wasScrubbing) ProgressBarHitArea.ReleaseMouseCapture();
        if (!ProgressBarHitArea.IsMouseOver) SetProgressBarEngaged(false);

        double dur = _coordinator.MediaMonitor.CurrentTrack.Duration;
        if (dur <= 1) return;
        double target = CalculateScrubTarget(e.GetPosition(ProgressBarHitArea).X, dur);
        e.Handled = true;
        UpdateProgressBar(target, force: true);
        try
        {
            await _coordinator.MediaMonitor.SeekAsync(target);
        }
        catch
        {
            // Ignore seek failures
        }
    }

    private double CalculateScrubTarget(double x, double duration)
    {
        double width = ProgressBarHitArea.ActualWidth > 0 ? ProgressBarHitArea.ActualWidth : _currentArtSize;
        if (width <= 1) return 0;
        return Math.Clamp(x / width, 0, 1) * duration;
    }

    private void SetProgressBarEngaged(bool engaged)
    {
        double h = engaged ? 6.5 : 4.5;
        var radius = new CornerRadius(h / 2.0);
        ProgressBarTrack.Height = h;
        ProgressBarTrack.CornerRadius = radius;
        ProgressBarFill.Height = h;
        ProgressBarFill.CornerRadius = radius;
        ProgressBarFill.Background = engaged ? ProgressEngagedBrush : ProgressNormalBrush;
    }

    private void UpdatePlayPauseIcon(TrackInfo track)
    {
        bool isPlaying = track.IsPlaying;
        bool shouldExpandArtwork = track.IsEmpty || isPlaying;
        if (_lastIsPlayingIcon == isPlaying)
        {
            UpdateArtworkPlayScale(shouldExpandArtwork, animate: false);
            return;
        }
        bool animate = _lastIsPlayingIcon.HasValue;
        _lastIsPlayingIcon = isPlaying;

        PlayPauseButton.Content = isPlaying ? "⏸" : "▶";
        PlayPauseButton.ToolTip = isPlaying ? "暂停" : "播放";

        if (animate)
        {
            AnimateControlTransition(PlayPauseButton, 0.72);
        }
        UpdateArtworkPlayScale(shouldExpandArtwork, animate: animate);
    }

    private void UpdateArtworkPlayScale(bool expanded, bool animate)
    {
        double target = expanded ? 1.0 : 0.86;
        ArtworkFrame.RenderTransformOrigin = new Point(0.5, 0.5);
        if (ArtworkFrame.RenderTransform is not ScaleTransform scale)
        {
            scale = new ScaleTransform(target, target);
            ArtworkFrame.RenderTransform = scale;
            return;
        }

        if (animate && SystemParameters.ClientAreaAnimation)
        {
            var dur = TimeSpan.FromMilliseconds(expanded ? 380 : 300);
            IEasingFunction ease = expanded ? SharedBackEaseOut : SharedCubicEaseOut;
            scale.BeginAnimation(ScaleTransform.ScaleXProperty, new DoubleAnimation(target, dur) { EasingFunction = ease });
            scale.BeginAnimation(ScaleTransform.ScaleYProperty, new DoubleAnimation(target, dur) { EasingFunction = ease });
        }
        else
        {
            scale.BeginAnimation(ScaleTransform.ScaleXProperty, null);
            scale.BeginAnimation(ScaleTransform.ScaleYProperty, null);
            scale.ScaleX = target;
            scale.ScaleY = target;
        }
    }

    private static void AnimateControlTransition(UIElement element, double fromScale)
    {
        var scale = new ScaleTransform(fromScale, fromScale);
        element.RenderTransformOrigin = new Point(0.5, 0.5);
        element.RenderTransform = scale;

        var dur = TimeSpan.FromMilliseconds(220);
        scale.BeginAnimation(ScaleTransform.ScaleXProperty, new DoubleAnimation(fromScale, 1.0, dur) { EasingFunction = SharedCubicEaseOut });
        scale.BeginAnimation(ScaleTransform.ScaleYProperty, new DoubleAnimation(fromScale, 1.0, dur) { EasingFunction = SharedCubicEaseOut });
        element.BeginAnimation(OpacityProperty, new DoubleAnimation(0.35, 1.0, dur) { EasingFunction = SharedCubicEaseOut });
    }

    private void ApplyVisualSettings()
    {
        double brightBoost = Math.Min(0.24, Math.Max(0.0, (_ambientLuminance - 0.42) * 0.52));
        double contrastBoost = SystemParameters.HighContrast ? 0.25 : 0.0;
        DarkOverlayRect.Opacity = Math.Min(0.84, Math.Max(0.20, _settings.BackgroundOpacity * 0.50) + brightBoost + contrastBoost);
    }

    private void ApplyArtwork(MediaMonitor.PreparedArtwork prepared)
    {
        var bmp = prepared.Display;
        var ambientBmp = prepared.Ambient;
        _ambientLuminance = bmp is not null ? prepared.Luminance : 0.25;
        ApplyVisualSettings();

        AlbumArtworkImage.Source = bmp;
        AmbientArtworkImage.Source = ambientBmp;
        ArtworkPlaceholderIcon.Visibility = bmp is null ? Visibility.Visible : Visibility.Collapsed;

        double targetAmbientOpacity = SystemParameters.HighContrast ? 0.25 : 0.86;
        if (bmp is not null && SystemParameters.ClientAreaAnimation)
        {
            var fadeIn = new DoubleAnimation(0.0, 1.0, TimeSpan.FromMilliseconds(380));
            var ambientFade = new DoubleAnimation(0.0, targetAmbientOpacity, TimeSpan.FromMilliseconds(420));
            AlbumArtworkImage.BeginAnimation(OpacityProperty, fadeIn);
            AmbientArtworkImage.BeginAnimation(OpacityProperty, ambientFade);
        }
        else
        {
            AlbumArtworkImage.BeginAnimation(OpacityProperty, null);
            AmbientArtworkImage.BeginAnimation(OpacityProperty, null);
            AlbumArtworkImage.Opacity = 1.0;
            AmbientArtworkImage.Opacity = targetAmbientOpacity;
        }
    }

    /// <summary>
    /// Pre-renders a lush, vibrancy-boosted 160x160 ambient backdrop with edge-clamped 3-pass Gaussian blur
    /// ONCE per track off the UI thread (0% live GPU blur cost, zero WPF BlurEffect edge-seam artifacts).
    /// </summary>
    internal static (BitmapSource? Ambient, double Luminance) PrepareAmbientArtwork(BitmapSource source)
    {
        try
        {
            const int size = 160;
            double sx = (double)size / Math.Max(1, source.PixelWidth);
            double sy = (double)size / Math.Max(1, source.PixelHeight);
            var scaled = new TransformedBitmap(source, new ScaleTransform(sx, sy));
            var converted = new FormatConvertedBitmap(scaled, PixelFormats.Bgra32, null, 0);

            int w = converted.PixelWidth;
            int h = converted.PixelHeight;
            if (w <= 0 || h <= 0) return (null, 0.25);

            int stride = w * 4;
            byte[] src = new byte[stride * h];
            converted.CopyPixels(src, stride, 0);

            double lumSum = 0;
            int totalPixels = w * h;
            byte[] boosted = new byte[src.Length];

            // Boost saturation (1.38x) & slight contrast (1.06x) matching macOS Apple Music vibrancy
            for (int i = 0; i < src.Length; i += 4)
            {
                double b = src[i] / 255.0;
                double g = src[i + 1] / 255.0;
                double r = src[i + 2] / 255.0;
                double lum = 0.2126 * r + 0.7152 * g + 0.0722 * b;
                lumSum += lum;

                r = lum + (r - lum) * 1.38;
                g = lum + (g - lum) * 1.38;
                b = lum + (b - lum) * 1.38;

                r = (r - 0.5) * 1.06 + 0.52;
                g = (g - 0.5) * 1.06 + 0.52;
                b = (b - 0.5) * 1.06 + 0.52;

                boosted[i] = (byte)Math.Clamp((int)(b * 255.0), 0, 255);
                boosted[i + 1] = (byte)Math.Clamp((int)(g * 255.0), 0, 255);
                boosted[i + 2] = (byte)Math.Clamp((int)(r * 255.0), 0, 255);
                boosted[i + 3] = 255;
            }

            double avgLum = totalPixels > 0 ? lumSum / totalPixels : 0.25;

            // 3-pass separable edge-clamped box blur approximates a true smooth Gaussian with zero edge bleed
            byte[] temp = new byte[boosted.Length];
            int[] radii = { 18, 16, 14 };
            foreach (int radius in radii)
            {
                BoxBlurHorizontal(boosted, temp, w, h, radius);
                BoxBlurVertical(temp, boosted, w, h, radius);
            }

            var wb = new WriteableBitmap(w, h, 96, 96, PixelFormats.Bgra32, null);
            wb.WritePixels(new Int32Rect(0, 0, w, h), boosted, stride, 0);
            wb.Freeze();
            return (wb, avgLum);
        }
        catch
        {
            return (null, 0.25);
        }
    }

    private static void BoxBlurHorizontal(byte[] src, byte[] dst, int w, int h, int radius)
    {
        int window = radius * 2 + 1;
        for (int y = 0; y < h; y++)
        {
            int row = y * w * 4;
            int sumB = 0, sumG = 0, sumR = 0;
            for (int k = -radius; k <= radius; k++)
            {
                int cx = Math.Clamp(k, 0, w - 1);
                int p = row + cx * 4;
                sumB += src[p];
                sumG += src[p + 1];
                sumR += src[p + 2];
            }
            for (int x = 0; x < w; x++)
            {
                int dp = row + x * 4;
                dst[dp] = (byte)(sumB / window);
                dst[dp + 1] = (byte)(sumG / window);
                dst[dp + 2] = (byte)(sumR / window);
                dst[dp + 3] = 255;

                int outX = Math.Clamp(x - radius, 0, w - 1);
                int inX = Math.Clamp(x + radius + 1, 0, w - 1);
                int pOut = row + outX * 4;
                int pIn = row + inX * 4;
                sumB += src[pIn] - src[pOut];
                sumG += src[pIn + 1] - src[pOut + 1];
                sumR += src[pIn + 2] - src[pOut + 2];
            }
        }
    }

    private static void BoxBlurVertical(byte[] src, byte[] dst, int w, int h, int radius)
    {
        int window = radius * 2 + 1;
        int stride = w * 4;
        for (int x = 0; x < w; x++)
        {
            int col = x * 4;
            int sumB = 0, sumG = 0, sumR = 0;
            for (int k = -radius; k <= radius; k++)
            {
                int cy = Math.Clamp(k, 0, h - 1);
                int p = cy * stride + col;
                sumB += src[p];
                sumG += src[p + 1];
                sumR += src[p + 2];
            }
            for (int y = 0; y < h; y++)
            {
                int dp = y * stride + col;
                dst[dp] = (byte)(sumB / window);
                dst[dp + 1] = (byte)(sumG / window);
                dst[dp + 2] = (byte)(sumR / window);
                dst[dp + 3] = 255;

                int outY = Math.Clamp(y - radius, 0, h - 1);
                int inY = Math.Clamp(y + radius + 1, 0, h - 1);
                int pOut = outY * stride + col;
                int pIn = inY * stride + col;
                sumB += src[pIn] - src[pOut];
                sumG += src[pIn + 1] - src[pOut + 1];
                sumR += src[pIn + 2] - src[pOut + 2];
            }
        }
    }

    private void ResetRenderedRows()
    {
        _renderedRowsSignature = "";
        _activeKaraokeRowIndex = -1;
        _activeKaraokeRuns.Clear();
        _interludePanel = null;
        _interludePanelScale = null;
        _interludeDots.Clear();
        _interludeAfterLineIndex = int.MinValue;
        _renderedRows.Clear();
        _rowAnimTargets.Clear();
        LyricsStackPanel.Children.Clear();
        LyricsViewport.OpacityMask = null;
        UpdateRenderLoopState();
    }

    private void RenderLyrics()
    {
        switch (_coordinator.StatusKind)
        {
            case LyricsStatusKind.WaitingForMusic:
                ResetRenderedRows();
                LyricsStackPanel.Children.Add(new TextBlock
                {
                    Text = "等待 Apple Music / Spotify / 网易云 / QQ 音乐播放…",
                    FontSize = _settings.FontSize,
                    FontWeight = FontWeights.SemiBold,
                    Foreground = WaitingTextBrush,
                    TextWrapping = TextWrapping.Wrap
                });
                return;

            case LyricsStatusKind.FetchingLyrics:
                ResetRenderedRows();
                LyricsStackPanel.Children.Add(new TextBlock
                {
                    Text = _coordinator.StatusMessage,
                    FontSize = Math.Max(13, _settings.FontSize * 0.85),
                    FontWeight = FontWeights.Medium,
                    Foreground = FetchingTextBrush,
                    TextWrapping = TextWrapping.Wrap
                });
                return;

            case LyricsStatusKind.NotFound:
                ResetRenderedRows();
                LyricsStackPanel.Children.Add(new TextBlock
                {
                    Text = $"{_coordinator.Track.Name} — {_coordinator.Track.Artist}",
                    FontSize = Math.Max(14, _settings.FontSize * 0.9),
                    FontWeight = FontWeights.Bold,
                    Foreground = NotFoundTitleBrush,
                    TextTrimming = TextTrimming.CharacterEllipsis
                });
                LyricsStackPanel.Children.Add(new TextBlock
                {
                    Text = _coordinator.StatusMessage,
                    FontSize = 12,
                    Margin = new Thickness(0, 4, 0, 0),
                    Foreground = WaitingTextBrush,
                    TextWrapping = TextWrapping.Wrap
                });
                return;
        }

        var lines = _coordinator.Lines;
        if (lines.Count == 0)
        {
            ResetRenderedRows();
            LyricsStackPanel.Children.Add(new TextBlock
            {
                Text = _coordinator.StatusKind == LyricsStatusKind.Error ? _coordinator.StatusMessage : "暂无歌词",
                FontSize = 14,
                Foreground = _coordinator.StatusKind == LyricsStatusKind.Error
                    ? Brushes.Salmon
                    : EmptyLyricsBrush,
                TextWrapping = TextWrapping.Wrap
            });
            return;
        }

        double baseFont = _settings.FontSize;
        double h = ActualHeight > 0 ? ActualHeight : Height;
        bool isTiny = h < 130;
        double anchorRatio = isTiny ? 0.12 : (h < 185 ? 0.28 : (h < 250 ? 0.34 : 0.36));
        double topFadeEnd = isTiny ? 0.0 : (h < 250 ? 0.08 : (h < 340 ? 0.13 : 0.18));
        double bottomFadeStart = isTiny ? 0.84 : (h < 250 ? 0.87 : 0.82);
        double topPad = isTiny ? 4 : (h < 250 ? Math.Max(18, h * 0.22) : Math.Max(26, h * 0.34));
        double bottomPad = Math.Max(56, h * 0.64);
        double rowGap = h >= 250 ? 20.0 : (h >= 175 ? 15.0 : 10.0);

        int activeIdx = Math.Clamp(_coordinator.ActiveLineIndex, 0, lines.Count - 1);
        BackToCurrentButton.Visibility = _isUserScrolling ? Visibility.Visible : Visibility.Collapsed;
        UpdateBottomLyricsControls();

        // Only rebuild WPF visual tree when lyrics content or layout settings change;
        // on lyric line transitions, update existing rows in-place for high-FPS smoothness.
        string sig = $"{_coordinator.Track.TrackKey}|{_coordinator.LyricsVersion}|{lines.Count}|{baseFont:F1}|{_settings.ReadingMode}|{_settings.ShowTranslation}|{_coordinator.SongLanguage}|{(int)Math.Round(h)}|{_coordinator.StatusKind}|{_coordinator.StatusMessage}";
        bool needRebuild = sig != _renderedRowsSignature || _renderedRows.Count != lines.Count;

        if (needRebuild)
        {
            _renderedRowsSignature = sig;
            _activeKaraokeRowIndex = -1;
            _activeKaraokeRuns.Clear();
            _interludePanel = null;
            _interludePanelScale = null;
            _interludeDots.Clear();
            _interludeAfterLineIndex = int.MinValue;
            _renderedRows.Clear();
            _rowAnimTargets.Clear();
            LyricsStackPanel.Children.Clear();

            var opacityMask = new LinearGradientBrush(
                isTiny
                    ? new GradientStopCollection
                    {
                        new(Colors.Black, 0.0),
                        new(Colors.Black, bottomFadeStart),
                        new(Colors.Transparent, 1.0)
                    }
                    : new GradientStopCollection
                    {
                        new(Colors.Transparent, 0.0),
                        new(Color.FromArgb(140, 0, 0, 0), topFadeEnd * 0.52),
                        new(Colors.Black, topFadeEnd),
                        new(Colors.Black, bottomFadeStart),
                        new(Colors.Transparent, 1.0)
                    },
                new Point(0, 0),
                new Point(0, 1));
            opacityMask.Freeze();
            LyricsViewport.OpacityMask = opacityMask;

            LyricsStackPanel.Children.Add(new Border { Height = topPad });

            for (int i = 0; i < lines.Count; i++)
            {
                var row = CreateLyricRow(lines[i], baseFont, rowGap);
                _renderedRows.Add(row);
                _rowAnimTargets.Add((double.NaN, double.NaN));
                LyricsStackPanel.Children.Add(row);
            }

            if (_coordinator.StatusKind == LyricsStatusKind.Translating)
            {
                LyricsStackPanel.Children.Add(new TextBlock
                {
                    Text = _coordinator.StatusMessage,
                    FontSize = 11,
                    Margin = new Thickness(0, 4, 0, 0),
                    Foreground = TranslatingStatusBrush
                });
            }
            else if (_coordinator.StatusKind == LyricsStatusKind.Error)
            {
                LyricsStackPanel.Children.Add(new TextBlock
                {
                    Text = _coordinator.StatusMessage,
                    FontSize = 11,
                    Margin = new Thickness(0, 4, 0, 0),
                    Foreground = Brushes.Salmon,
                    TextTrimming = TextTrimming.CharacterEllipsis
                });
            }

            LyricsStackPanel.Children.Add(new Border { Height = bottomPad });
        }

        var activeInterlude = _coordinator.ActiveInterlude;
        bool interludeChanged = SyncInterludeRow(activeInterlude, baseFont, rowGap);
        UpdateLyricRowVisuals(activeIdx, activeInterlude, h);
        SyncActiveKaraokeRow(activeInterlude is null ? activeIdx : -1);
        UpdateActiveInterludeDots(_coordinator.MediaMonitor.GetLivePosition());
        UpdateRenderLoopState();

        if (!_isUserScrolling)
        {
            if (needRebuild)
            {
                Dispatcher.InvokeAsync(() =>
                {
                    if (!_isClosed) ScrollActiveRowIntoView(activeIdx, anchorRatio, topFadeEnd, animate: false, forceLayout: true);
                }, DispatcherPriority.Loaded);
            }
            else
            {
                ScrollActiveRowIntoView(activeIdx, anchorRatio, topFadeEnd, animate: true, forceLayout: interludeChanged);
            }
        }
    }

    private bool SyncInterludeRow(LyricInterlude? interlude, double baseFont, double rowGap)
    {
        int targetAfter = interlude?.AfterLineIndex ?? int.MinValue;
        if (_interludeAfterLineIndex == targetAfter) return false;

        if (_interludePanel is not null)
        {
            LyricsStackPanel.Children.Remove(_interludePanel);
            _interludePanel = null;
            _interludePanelScale = null;
            _interludeDots.Clear();
        }
        _interludeAfterLineIndex = targetAfter;

        if (interlude is null) return true;

        double dotSize = Math.Clamp(baseFont * 0.58, 8.5, 13.5);
        double dotSpacing = Math.Max(7.0, dotSize * 0.78);
        double vPad = Math.Max(4.0, baseFont * 0.24);

        var groupScale = new ScaleTransform(1.0, 1.0);
        var panel = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Margin = new Thickness(0, vPad, 0, rowGap + vPad),
            HorizontalAlignment = HorizontalAlignment.Left,
            RenderTransform = groupScale,
            RenderTransformOrigin = new Point(0, 0.5),
            IsHitTestVisible = false
        };

        for (int i = 0; i < 3; i++)
        {
            var dotScale = new ScaleTransform(0.88, 0.88);
            var dot = new Ellipse
            {
                Width = dotSize,
                Height = dotSize,
                Fill = KaraokeLitBrush,
                Opacity = 0.26,
                Margin = new Thickness(0, 0, i < 2 ? dotSpacing : 0, 0),
                RenderTransform = dotScale,
                RenderTransformOrigin = new Point(0.5, 0.5)
            };
            panel.Children.Add(dot);
            _interludeDots.Add((dot, dotScale));
        }

        // Index 0 in LyricsStackPanel is the top padding Border, followed by _renderedRows[0..n-1]
        int insertIndex = Math.Clamp(targetAfter + 2, 1, LyricsStackPanel.Children.Count);
        LyricsStackPanel.Children.Insert(insertIndex, panel);
        _interludePanel = panel;
        _interludePanelScale = groupScale;
        return true;
    }

    private void UpdateActiveInterludeDots(double position)
    {
        var interlude = _coordinator.ActiveInterlude;
        if (interlude is null || _interludePanel is null || _interludeDots.Count != 3) return;

        double currentTime = position + _coordinator.TimeOffset + 0.10;
        double span = Math.Max(0.5, interlude.EndTime - interlude.StartTime);
        double elapsed = Math.Max(0.0, currentTime - interlude.StartTime);
        double remaining = Math.Max(0.0, interlude.EndTime - currentTime);
        double overall = Math.Clamp(elapsed / span, 0.0, 1.0);

        double exitFactor = remaining < 0.50 ? Math.Max(0.0, remaining / 0.50) : 1.0;
        double exitScale = 0.76 + 0.24 * exitFactor;
        double breathe = 1.0 + 0.028 * Math.Sin(elapsed * 2.2);

        _interludePanel.Opacity = exitFactor;
        if (_interludePanelScale is not null)
        {
            _interludePanelScale.ScaleX = exitScale;
            _interludePanelScale.ScaleY = exitScale;
        }

        for (int i = 0; i < 3; i++)
        {
            double segStart = i / 3.0 * 0.90;
            double segSpan = 0.90 / 3.0;
            double rawDot = Math.Clamp((overall - segStart) / segSpan, 0.0, 1.0);
            double easedDot = rawDot * rawDot * (3.0 - 2.0 * rawDot);
            double dotOpacity = 0.26 + 0.69 * easedDot;
            double dotScale = (0.88 + 0.16 * easedDot) * breathe;

            var (dot, scale) = _interludeDots[i];
            dot.Opacity = dotOpacity;
            scale.ScaleX = dotScale;
            scale.ScaleY = dotScale;
        }
    }

    private void UpdateLyricRowVisuals(int activeIdx, LyricInterlude? activeInterlude, double viewportHeight)
    {
        int maxBlurDist = Math.Max(4, (int)Math.Ceiling(viewportHeight / 55.0));
        var animDur = TimeSpan.FromMilliseconds(260);
        var ease = SharedCubicEaseOut;

        for (int i = 0; i < _renderedRows.Count; i++)
        {
            var row = _renderedRows[i];
            bool isCurrent = activeInterlude is null && i == activeIdx;
            bool isBeforeFocus = activeInterlude is not null ? i <= activeInterlude.AfterLineIndex : i < activeIdx;
            int dist = activeInterlude is not null
                ? (i <= activeInterlude.AfterLineIndex ? (activeInterlude.AfterLineIndex - i) + 1 : i - activeInterlude.AfterLineIndex)
                : Math.Abs(i - activeIdx);
            bool nearViewport = dist <= maxBlurDist;

            double targetOpacity = isCurrent
                ? 1.0
                : (_isUserScrolling
                    ? 0.80
                    : (isBeforeFocus
                        ? (dist == 1 ? 0.26 : Math.Max(0.10, 0.20 - (dist - 1) * 0.06))
                        : (dist == 1 ? 0.64 : Math.Max(0.24, 0.50 - (dist - 2) * 0.12))));

            double rawBlur = (isCurrent || _isUserScrolling || !nearViewport)
                ? 0.0
                : (isBeforeFocus
                    ? (dist == 1 ? 3.2 : Math.Min(5.0, 3.2 + (dist - 1) * 1.1))
                    : (dist == 1 ? 0.85 : Math.Min(4.0, 1.9 + (dist - 2) * 1.05)));
            double effectiveBlur = (_isHovering && !_isUserScrolling) ? rawBlur * 0.20 : rawBlur;
            double targetScale = isCurrent ? 1.0 : (dist == 1 && !isBeforeFocus ? 0.97 : 0.95);

            if (row.Children.Count > 0 && row.Children[0] is TextBlock origTb)
            {
                Effect? desiredEffect = isCurrent ? ActiveTextShadow : null;
                if (!ReferenceEquals(origTb.Effect, desiredEffect))
                {
                    origTb.Effect = desiredEffect;
                }
            }

            (double Opacity, double Scale) prevTarget = i < _rowAnimTargets.Count ? _rowAnimTargets[i] : (double.NaN, double.NaN);
            bool opacityChanged = double.IsNaN(prevTarget.Opacity) || Math.Abs(prevTarget.Opacity - targetOpacity) > 0.005;
            bool scaleChanged = double.IsNaN(prevTarget.Scale) || Math.Abs(prevTarget.Scale - targetScale) > 0.001;

            if (nearViewport)
            {
                if (opacityChanged)
                {
                    row.BeginAnimation(OpacityProperty, new DoubleAnimation(targetOpacity, animDur) { EasingFunction = ease });
                }
                if (scaleChanged && row.RenderTransform is ScaleTransform scale)
                {
                    scale.BeginAnimation(ScaleTransform.ScaleXProperty, new DoubleAnimation(targetScale, animDur) { EasingFunction = ease });
                    scale.BeginAnimation(ScaleTransform.ScaleYProperty, new DoubleAnimation(targetScale, animDur) { EasingFunction = ease });
                }
            }
            else
            {
                if (opacityChanged || Math.Abs(row.Opacity - targetOpacity) > 0.005)
                {
                    row.BeginAnimation(OpacityProperty, null);
                    row.Opacity = targetOpacity;
                }
                if (row.RenderTransform is ScaleTransform scale &&
                    (scaleChanged || Math.Abs(scale.ScaleX - targetScale) > 0.001 || Math.Abs(scale.ScaleY - targetScale) > 0.001))
                {
                    scale.BeginAnimation(ScaleTransform.ScaleXProperty, null);
                    scale.BeginAnimation(ScaleTransform.ScaleYProperty, null);
                    scale.ScaleX = targetScale;
                    scale.ScaleY = targetScale;
                }
            }
            if (i < _rowAnimTargets.Count)
            {
                _rowAnimTargets[i] = (targetOpacity, targetScale);
            }

            if (effectiveBlur > 0.2)
            {
                if (row.Effect is BlurEffect existingBlur)
                {
                    if (Math.Abs(existingBlur.Radius - effectiveBlur) > 0.15)
                    {
                        existingBlur.BeginAnimation(
                            BlurEffect.RadiusProperty,
                            new DoubleAnimation(effectiveBlur, animDur) { EasingFunction = ease });
                    }
                }
                else
                {
                    row.Effect = new BlurEffect
                    {
                        Radius = effectiveBlur,
                        KernelType = KernelType.Gaussian,
                        RenderingBias = RenderingBias.Quality
                    };
                }
            }
            else if (row.Effect is not null)
            {
                row.Effect = null;
            }
        }
    }

    private void SyncActiveKaraokeRow(int activeIdx)
    {
        if (_activeKaraokeRowIndex != activeIdx)
        {
            if (_activeKaraokeRowIndex >= 0 &&
                _activeKaraokeRowIndex < _renderedRows.Count &&
                _renderedRows[_activeKaraokeRowIndex].Children.Count > 0 &&
                _renderedRows[_activeKaraokeRowIndex].Children[0] is TextBlock prevTb &&
                _renderedRows[_activeKaraokeRowIndex].Tag is LyricLine prevLine)
            {
                prevTb.Inlines.Clear();
                prevTb.Text = prevLine.Original;
                prevTb.Foreground = Brushes.White;
                prevTb.Effect = null;
            }

            _activeKaraokeRuns.Clear();
            _activeKaraokeRowIndex = -1;

            if (activeIdx >= 0 &&
                activeIdx < _renderedRows.Count &&
                _renderedRows[activeIdx].Tag is LyricLine curLine &&
                curLine.Words is { Count: > 0 } &&
                _renderedRows[activeIdx].Children.Count > 0 &&
                _renderedRows[activeIdx].Children[0] is TextBlock curTb)
            {
                _activeKaraokeRowIndex = activeIdx;
                curTb.Text = string.Empty;
                curTb.Inlines.Clear();
                curTb.Effect = ActiveTextShadow;
                foreach (var w in curLine.Words)
                {
                    double wDur = Math.Max(0.06, w.Duration);
                    var run = new Run(w.Text) { Foreground = KaraokeDimBrush };
                    curTb.Inlines.Add(run);
                    _activeKaraokeRuns.Add((run, w.Start, wDur, -1.0));
                }
            }
        }

        UpdateActiveKaraokeRuns(_coordinator.MediaMonitor.GetLivePosition());
    }

    private void UpdateActiveKaraokeRuns(double position)
    {
        if (_activeKaraokeRowIndex < 0 ||
            _activeKaraokeRowIndex >= _renderedRows.Count ||
            _activeKaraokeRuns.Count == 0)
        {
            return;
        }

        const double halfFeather = 0.18;
        const double pad = halfFeather * 2.0;
        const double totalSpan = 1.0 + pad * 2.0;

        double currentTime = position + _coordinator.TimeOffset + 0.10;
        for (int i = 0; i < _activeKaraokeRuns.Count; i++)
        {
            var seg = _activeKaraokeRuns[i];
            double raw = (currentTime - seg.Start) / seg.Duration;
            if (raw <= 0.0)
            {
                if (!ReferenceEquals(seg.Run.Foreground, KaraokeDimBrush))
                {
                    seg.Run.Foreground = KaraokeDimBrush;
                }
                if (seg.LastProgress != 0.0)
                {
                    _activeKaraokeRuns[i] = (seg.Run, seg.Start, seg.Duration, 0.0);
                }
            }
            else if (raw >= 1.0)
            {
                if (!ReferenceEquals(seg.Run.Foreground, KaraokeLitBrush))
                {
                    seg.Run.Foreground = KaraokeLitBrush;
                }
                if (seg.LastProgress != 1.0)
                {
                    _activeKaraokeRuns[i] = (seg.Run, seg.Start, seg.Duration, 1.0);
                }
            }
            else
            {
                double progress = Math.Clamp(raw, 0.0, 1.0);
                if (seg.LastProgress > 0.0 && seg.LastProgress < 1.0 && Math.Abs(progress - seg.LastProgress) < 0.008)
                {
                    continue;
                }
                _activeKaraokeRuns[i] = (seg.Run, seg.Start, seg.Duration, progress);

                double stopStart = Math.Clamp(progress * (1.0 + pad) / totalSpan, 0.0, 1.0);
                double stopEnd = Math.Clamp((progress * (1.0 + pad) + pad) / totalSpan, stopStart + 0.001, 1.0);
                var sweep = new LinearGradientBrush
                {
                    StartPoint = new Point(-pad, 0.5),
                    EndPoint = new Point(1.0 + pad, 0.5)
                };
                sweep.GradientStops.Add(new GradientStop(KaraokeLitColor, 0.0));
                sweep.GradientStops.Add(new GradientStop(KaraokeLitColor, stopStart));
                sweep.GradientStops.Add(new GradientStop(KaraokeDimColor, stopEnd));
                sweep.GradientStops.Add(new GradientStop(KaraokeDimColor, 1.0));
                sweep.Freeze();
                seg.Run.Foreground = sweep;
            }
        }
    }

    private void ScrollActiveRowIntoView(int activeIdx, double anchorRatio, double safeTopRatio, bool animate, bool forceLayout = false)
    {
        FrameworkElement? row = _interludePanel is not null
            ? _interludePanel
            : (activeIdx >= 0 && activeIdx < _renderedRows.Count ? _renderedRows[activeIdx] : null);
        if (row is null) return;
        try
        {
            if (!animate || forceLayout)
            {
                LyricsScrollViewer.UpdateLayout();
            }
            var pos = row.TranslatePoint(new Point(0, 0), LyricsStackPanel);
            double viewportH = LyricsScrollViewer.ViewportHeight > 0 ? LyricsScrollViewer.ViewportHeight : LyricsViewport.ActualHeight;
            double rowH = row.ActualHeight;
            double safeTop = safeTopRatio > 0 ? (viewportH * safeTopRatio + 4.0) : 0.0;
            double desiredTop = viewportH * anchorRatio - rowH * anchorRatio;
            double maxTop = viewportH - rowH - 8.0;
            if (maxTop >= safeTop)
            {
                desiredTop = Math.Min(Math.Max(desiredTop, safeTop), maxTop);
            }
            else
            {
                desiredTop = Math.Max(0, Math.Min(safeTop, viewportH - rowH));
            }
            double target = Math.Max(0, Math.Min(LyricsScrollViewer.ScrollableHeight, pos.Y - desiredTop));

            if (!animate || Math.Abs(target - LyricsScrollViewer.VerticalOffset) < 1.0)
            {
                StopSmoothScroll();
                LyricsScrollViewer.ScrollToVerticalOffset(target);
            }
            else
            {
                StartSmoothScrollTo(target);
            }
        }
        catch { }
    }

    private void StartSmoothScrollTo(double targetOffset)
    {
        _smoothScrollTargetOffset = targetOffset;
        _isSmoothScrolling = true;
        _lastRenderTick = Stopwatch.GetTimestamp();
        UpdateRenderLoopState();
    }

    private void StopSmoothScroll()
    {
        if (_isSmoothScrolling)
        {
            _isSmoothScrolling = false;
            UpdateRenderLoopState();
        }
    }

    private void UpdateRenderLoopState()
    {
        bool canRender = !_isClosed && IsVisible && !_isLyricsHidden;
        bool needScroll = canRender && _isSmoothScrolling && !_isUserScrolling;
        bool needLiveLyrics = canRender
            && _coordinator.MediaMonitor.CurrentTrack.IsPlaying
            && (_activeKaraokeRuns.Count > 0 || _interludePanel is not null);
        bool shouldAttach = needScroll || needLiveLyrics;

        if (shouldAttach && !_isRenderLoopAttached)
        {
            _isRenderLoopAttached = true;
            _lastRenderTick = Stopwatch.GetTimestamp();
            CompositionTarget.Rendering += OnAnimationFrame;
        }
        else if (!shouldAttach && _isRenderLoopAttached)
        {
            DetachRenderLoop();
        }
    }

    private void DetachRenderLoop()
    {
        if (_isRenderLoopAttached)
        {
            _isRenderLoopAttached = false;
            CompositionTarget.Rendering -= OnAnimationFrame;
        }
    }

    private void OnAnimationFrame(object? sender, EventArgs e)
    {
        if (_isClosed || !IsVisible || _isLyricsHidden)
        {
            _isSmoothScrolling = false;
            DetachRenderLoop();
            return;
        }

        if (_isSmoothScrolling)
        {
            if (_isUserScrolling)
            {
                _isSmoothScrolling = false;
            }
            else
            {
                long now = Stopwatch.GetTimestamp();
                double dt = Math.Clamp((now - _lastRenderTick) / (double)Stopwatch.Frequency, 0.001, 0.05);
                _lastRenderTick = now;

                double cur = LyricsScrollViewer.VerticalOffset;
                double clampedTarget = Math.Clamp(_smoothScrollTargetOffset, 0.0, LyricsScrollViewer.ScrollableHeight);
                double diff = clampedTarget - cur;
                if (Math.Abs(diff) < 0.6)
                {
                    LyricsScrollViewer.ScrollToVerticalOffset(clampedTarget);
                    _isSmoothScrolling = false;
                }
                else
                {
                    // Frame-rate-independent exponential ease-out synchronized to display VSync (60/120/144Hz)
                    double factor = 1.0 - Math.Exp(-10.5 * dt);
                    LyricsScrollViewer.ScrollToVerticalOffset(cur + diff * factor);
                }
            }
        }

        if (_coordinator.MediaMonitor.CurrentTrack.IsPlaying && (_activeKaraokeRuns.Count > 0 || _interludePanel is not null))
        {
            double livePos = _coordinator.MediaMonitor.GetLivePosition();
            UpdateActiveKaraokeRuns(livePos);
            UpdateActiveInterludeDots(livePos);
        }

        UpdateRenderLoopState();
    }

    private StackPanel CreateLyricRow(LyricLine line, double baseFont, double rowGap)
    {
        var row = new StackPanel
        {
            Margin = new Thickness(0, 0, 0, rowGap),
            Background = Brushes.Transparent,
            Cursor = _coordinator.IsSynced ? Cursors.Hand : Cursors.Arrow,
            RenderTransform = new ScaleTransform(0.95, 0.95),
            RenderTransformOrigin = new Point(0, 0.5),
            Tag = line
        };

        // 1. Original lyric on top (constant Bold weight prevents WPF text re-layout on line switch)
        double origLineH = baseFont * 1.32;
        var origBlock = new TextBlock
        {
            Text = line.Original,
            FontSize = baseFont,
            LineHeight = origLineH,
            MaxHeight = origLineH * 3 + 2,
            FontWeight = FontWeights.Bold,
            Foreground = Brushes.White,
            TextWrapping = TextWrapping.Wrap,
            TextTrimming = TextTrimming.CharacterEllipsis
        };
        row.Children.Add(origBlock);

        // 2. Reading guides (Kana / Romaji) placed directly below the original lyric
        bool isJapanese = _coordinator.SongLanguage == SongLanguage.Japanese;
        if ((_settings.ReadingMode == ReadingMode.Kana || _settings.ReadingMode == ReadingMode.Both)
            && isJapanese && !string.IsNullOrWhiteSpace(line.Kana))
        {
            double kanaFont = Math.Max(11, baseFont * 0.64);
            row.Children.Add(new TextBlock
            {
                Text = line.Kana,
                FontSize = kanaFont,
                FontWeight = FontWeights.Medium,
                LineHeight = kanaFont * 1.3,
                MaxHeight = kanaFont * 1.3 * 2 + 2,
                Margin = new Thickness(0, 2, 0, 0),
                Foreground = KanaCyanBrush,
                TextWrapping = TextWrapping.Wrap,
                TextTrimming = TextTrimming.CharacterEllipsis
            });
        }

        if ((_settings.ReadingMode == ReadingMode.Romaji || _settings.ReadingMode == ReadingMode.Both)
            && !string.IsNullOrWhiteSpace(line.Romaji))
        {
            double romaFont = Math.Max(11, baseFont * (_settings.ReadingMode == ReadingMode.Both ? 0.58 : 0.62));
            row.Children.Add(new TextBlock
            {
                Text = line.Romaji,
                FontSize = romaFont,
                FontWeight = FontWeights.Medium,
                LineHeight = romaFont * 1.3,
                MaxHeight = romaFont * 1.3 * 2 + 2,
                Margin = new Thickness(0, 2, 0, 0),
                Foreground = RomajiSoftBrush,
                TextWrapping = TextWrapping.Wrap,
                TextTrimming = TextTrimming.CharacterEllipsis
            });
        }

        // 3. Simplified Chinese translation directly below
        if (_settings.ShowTranslation && !string.IsNullOrWhiteSpace(line.Translation))
        {
            double transFont = Math.Max(12, baseFont * 0.82);
            double transLineH = transFont * 1.32;
            var transBlock = new TextBlock
            {
                Text = line.Translation,
                FontSize = transFont,
                LineHeight = transLineH,
                MaxHeight = transLineH * 3 + 2,
                FontWeight = FontWeights.Medium,
                Foreground = WarmGoldBrush,
                Opacity = 0.96,
                Margin = new Thickness(0, 2, 0, 0),
                TextWrapping = TextWrapping.Wrap,
                TextTrimming = TextTrimming.CharacterEllipsis
            };
            row.Children.Add(transBlock);
        }

        row.MouseLeftButtonUp += async (_, e) =>
        {
            if (_didStartDrag || !_coordinator.IsSynced) return;
            e.Handled = true;
            ClearManualScroll(render: false);
            try
            {
                await _coordinator.SeekToLineAsync(line);
            }
            catch
            {
                // Ignore seek failures
            }
        };

        return row;
    }

    private void BuildContextMenu()
    {
        var menu = new ContextMenu();

        var hideItem = new MenuItem { Header = "隐藏悬浮窗 (Ctrl+Shift+L)" };
        hideItem.Click += (_, _) => _settings.ShowFloatingWindow = false;
        menu.Items.Add(hideItem);

        var lockItem = new MenuItem { Header = "锁定鼠标穿透 (Ctrl+Shift+K)" };
        lockItem.Click += (_, _) => _settings.ClickThroughLocked = true;
        menu.Items.Add(lockItem);

        var settingsItem = new MenuItem { Header = "打开设置 / 搜词…" };
        settingsItem.Click += (_, _) => _onOpenSettings();
        menu.Items.Add(settingsItem);

        menu.Items.Add(new Separator());

        var offsetEarlierItem = new MenuItem { Header = "时间轴延后 -0.2s (Ctrl+Alt+[)" };
        offsetEarlierItem.Click += (_, _) => _coordinator.AdjustOffset(-0.2);
        menu.Items.Add(offsetEarlierItem);

        var offsetLaterItem = new MenuItem { Header = "时间轴提前 +0.2s (Ctrl+Alt+])" };
        offsetLaterItem.Click += (_, _) => _coordinator.AdjustOffset(0.2);
        menu.Items.Add(offsetLaterItem);

        var offsetResetItem = new MenuItem { Header = "重置时间轴偏移 (Ctrl+Alt+0)" };
        offsetResetItem.Click += (_, _) => _coordinator.ResetOffset();
        menu.Items.Add(offsetResetItem);

        var exportItem = new MenuItem { Header = "导出双语 LRC 歌词…" };
        exportItem.Click += (_, _) => _coordinator.ExportCurrentBilingualLrc();
        menu.Items.Add(exportItem);

        menu.Items.Add(new Separator());

        var retranslateItem = new MenuItem { Header = "AI 重新翻译当前歌曲" };
        retranslateItem.Click += (_, _) => _coordinator.RetranslateCurrentTrack();
        menu.Items.Add(retranslateItem);

        menu.Items.Add(new Separator());

        var quitItem = new MenuItem { Header = "退出软件" };
        quitItem.Click += (_, _) => _onQuit();
        menu.Items.Add(quitItem);

        CardRoot.ContextMenu = menu;
    }

    private void CardRoot_MouseEnter(object sender, MouseEventArgs e)
    {
        if (_settings.ClickThroughLocked) return;
        _isHovering = true;
        UpdateTopRightProximity(e.GetPosition(this));
        UpdateBottomLyricsControls();
        PlaybackControlsBar.Opacity = 0.96;
        if (_renderedRows.Count > 0 && _renderedRows.Count == _coordinator.Lines.Count)
        {
            double h = ActualHeight > 0 ? ActualHeight : Height;
            UpdateLyricRowVisuals(Math.Clamp(_coordinator.ActiveLineIndex, 0, _renderedRows.Count - 1), _coordinator.ActiveInterlude, h);
        }
    }

    private void CardRoot_MouseLeave(object sender, MouseEventArgs e)
    {
        _isHovering = false;
        _isNearTopRightCorner = false;
        HoverToolbarPill.Visibility = Visibility.Collapsed;
        UpdateBottomLyricsControls();
        PlaybackControlsBar.Opacity = 0.80;
        if (_renderedRows.Count > 0 && _renderedRows.Count == _coordinator.Lines.Count)
        {
            double h = ActualHeight > 0 ? ActualHeight : Height;
            UpdateLyricRowVisuals(Math.Clamp(_coordinator.ActiveLineIndex, 0, _renderedRows.Count - 1), _coordinator.ActiveInterlude, h);
        }
    }

    private void UpdateTopRightProximity(Point pos)
    {
        double w = ActualWidth > 0 ? ActualWidth : Width;
        bool near = !_settings.ClickThroughLocked && pos.X >= (w - 148) && pos.Y <= 72;
        if (_isNearTopRightCorner != near)
        {
            _isNearTopRightCorner = near;
        }
        HoverToolbarPill.Visibility = _isNearTopRightCorner ? Visibility.Visible : Visibility.Collapsed;
    }

    private void ArtworkFrame_MouseLeftButtonUp(object sender, MouseButtonEventArgs e)
    {
        if (_didStartDrag) return;
        e.Handled = true;
        _isLyricsHidden = !_isLyricsHidden;
        UpdateClipAndArtworkSize();
        UpdateBottomLyricsControls();
        if (!_isLyricsHidden && SystemParameters.ClientAreaAnimation)
        {
            LyricsViewport.Opacity = 0.0;
            LyricsViewport.BeginAnimation(OpacityProperty, new DoubleAnimation(1.0, TimeSpan.FromMilliseconds(240)));
        }
        else
        {
            LyricsViewport.BeginAnimation(OpacityProperty, null);
            LyricsViewport.Opacity = 1.0;
        }
        if (!_isLyricsHidden)
        {
            RenderLyrics();
        }
        else
        {
            StopSmoothScroll();
            UpdateRenderLoopState();
        }
    }

    private void UpdateBottomLyricsControls()
    {
        double h = ActualHeight > 0 ? ActualHeight : Height;
        bool canShowQuickToggles = !_settings.ClickThroughLocked
            && !_isLyricsHidden
            && _isHovering
            && !_isUserScrolling
            && _coordinator.Lines.Count > 0
            && h >= 125;

        BottomLyricsControlsPill.Visibility = canShowQuickToggles ? Visibility.Visible : Visibility.Collapsed;
        ResizeHintText.Visibility = (!_settings.ClickThroughLocked && _isHovering && !_isUserScrolling && !canShowQuickToggles)
            ? Visibility.Visible
            : Visibility.Collapsed;

        bool transOn = _settings.ShowTranslation;
        ToggleTranslationButton.Background = transOn ? PillActiveBgBrush : Brushes.Transparent;
        ToggleTranslationButton.Foreground = transOn ? PillActiveFgBrush : PillInactiveFgBrush;
        ToggleTranslationButton.ToolTip = transOn ? "隐藏中文译文" : "显示中文译文";

        bool isJapanese = _coordinator.SongLanguage == SongLanguage.Japanese;
        CycleReadingModeButton.Visibility = isJapanese ? Visibility.Visible : Visibility.Collapsed;
        if (isJapanese)
        {
            bool readingOn = _settings.ReadingMode != ReadingMode.None;
            CycleReadingModeButton.Content = _settings.ReadingMode switch
            {
                ReadingMode.Romaji => "R",
                ReadingMode.Both => "あR",
                _ => "あ"
            };
            CycleReadingModeButton.Background = readingOn ? PillActiveBgBrush : Brushes.Transparent;
            CycleReadingModeButton.Foreground = readingOn ? PillActiveFgBrush : PillInactiveFgBrush;
            CycleReadingModeButton.ToolTip = _settings.ReadingMode switch
            {
                ReadingMode.None => "开启日语注音（点击切换罗马音）",
                ReadingMode.Romaji => "注音：罗马音（点击切换假名）",
                ReadingMode.Kana => "注音：假名（点击关闭）",
                ReadingMode.Both => "注音：假名 + 罗马音（点击关闭）",
                _ => "切换注音模式"
            };
        }
    }

    private void ToggleTranslationButton_Click(object sender, RoutedEventArgs e)
    {
        e.Handled = true;
        _settings.ShowTranslation = !_settings.ShowTranslation;
        UpdateBottomLyricsControls();
    }

    private void CycleReadingModeButton_Click(object sender, RoutedEventArgs e)
    {
        e.Handled = true;
        _settings.ReadingMode = _settings.ReadingMode switch
        {
            ReadingMode.None => ReadingMode.Romaji,
            ReadingMode.Romaji => ReadingMode.Kana,
            _ => ReadingMode.None
        };
        UpdateBottomLyricsControls();
    }

    private void CardRoot_PreviewMouseWheel(object sender, MouseWheelEventArgs e)
    {
        if (_settings.ClickThroughLocked || _coordinator.Lines.Count <= 1) return;
        bool enteredScroll = !_isUserScrolling;
        _isUserScrolling = true;
        StopSmoothScroll();

        double target = Math.Clamp(
            LyricsScrollViewer.VerticalOffset - e.Delta * 0.55,
            0,
            LyricsScrollViewer.ScrollableHeight);
        LyricsScrollViewer.ScrollToVerticalOffset(target);
        e.Handled = true;

        ScheduleManualScrollReset();
        if (enteredScroll)
        {
            RenderLyrics();
        }
    }

    private void ScheduleManualScrollReset()
    {
        CancelAndDispose(ref _scrollResetCts);
        var cts = new CancellationTokenSource();
        _scrollResetCts = cts;
        var token = cts.Token;
        _ = Task.Run(async () =>
        {
            try
            {
                await Task.Delay(3500, token);
                await Dispatcher.InvokeAsync(() =>
                {
                    if (!_isClosed && !token.IsCancellationRequested)
                    {
                        ClearManualScroll(render: true);
                    }
                });
            }
            catch (OperationCanceledException) { }
        });
    }

    private void ClearManualScroll(bool render)
    {
        CancelAndDispose(ref _scrollResetCts);
        if (_isUserScrolling)
        {
            _isUserScrolling = false;
            if (render) RenderLyrics();
        }
        else if (BackToCurrentButton is not null)
        {
            BackToCurrentButton.Visibility = Visibility.Collapsed;
        }
    }

    private void BackToCurrentButton_Click(object sender, RoutedEventArgs e) => ClearManualScroll(render: true);

    private void CardRoot_PreviewMouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        _didStartDrag = false;
        if (IsInsideInteractiveControl(e.OriginalSource as DependencyObject)) return;
        _isPointerDown = true;
        _pointerDownScreenPos = PointToScreen(e.GetPosition(this));
    }

    private void CardRoot_PreviewMouseMove(object sender, MouseEventArgs e)
    {
        if (_isHovering && !_settings.ClickThroughLocked)
        {
            UpdateTopRightProximity(e.GetPosition(this));
        }
        if (!_isPointerDown || e.LeftButton != MouseButtonState.Pressed) return;
        var current = PointToScreen(e.GetPosition(this));
        double dx = current.X - _pointerDownScreenPos.X;
        double dy = current.Y - _pointerDownScreenPos.Y;
        if (Math.Sqrt(dx * dx + dy * dy) >= 4.0)
        {
            _isPointerDown = false;
            _didStartDrag = true;
            try
            {
                DragMove();
            }
            catch
            {
                // Ignore if mouse button was already released
            }
        }
    }

    private void CardRoot_PreviewMouseLeftButtonUp(object sender, MouseButtonEventArgs e)
    {
        _isPointerDown = false;
    }

    private static bool IsInsideInteractiveControl(DependencyObject? source)
    {
        while (source is not null)
        {
            if (source is Button) return true;
            if (source is FrameworkElement fe && fe.Name == "ProgressBarHitArea") return true;
            source = source is Visual
                ? VisualTreeHelper.GetParent(source)
                : LogicalTreeHelper.GetParent(source);
        }
        return false;
    }

    private void LockButton_Click(object sender, RoutedEventArgs e) => _settings.ClickThroughLocked = true;
    private void SettingsButton_Click(object sender, RoutedEventArgs e) => _onOpenSettings();
    private void HideButton_Click(object sender, RoutedEventArgs e) => _settings.ShowFloatingWindow = false;
    private async void PrevTrackButton_Click(object sender, RoutedEventArgs e)
    {
        AnimateControlTransition(PrevTrackButton, 0.8);
        try
        {
            await _coordinator.MediaMonitor.PreviousTrackAsync();
        }
        catch { }
    }

    private async void PlayPauseButton_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            await _coordinator.MediaMonitor.TogglePlayPauseAsync();
        }
        catch { }
    }

    private async void NextTrackButton_Click(object sender, RoutedEventArgs e)
    {
        AnimateControlTransition(NextTrackButton, 0.8);
        try
        {
            await _coordinator.MediaMonitor.NextTrackAsync();
        }
        catch { }
    }
}
