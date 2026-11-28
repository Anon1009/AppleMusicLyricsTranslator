using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Interop;
using System.Windows.Media;
using System.Windows.Media.Animation;
using System.Windows.Media.Effects;
using System.Windows.Media.Imaging;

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
    private int _lastRenderedActiveIndex = -1;

    private static readonly Brush WarmGoldBrush = new SolidColorBrush(Color.FromRgb(255, 237, 173));
    private static readonly Brush KanaCyanBrush = new SolidColorBrush(Color.FromArgb(230, 110, 235, 255));
    private static readonly Brush RomajiSoftBrush = new SolidColorBrush(Color.FromArgb(175, 255, 255, 255));
    private static readonly DropShadowEffect ActiveTextShadow = new() { Color = Colors.Black, BlurRadius = 4, ShadowDepth = 1, Opacity = 0.45 };
    private static readonly DropShadowEffect InactiveTextShadow = new() { Color = Colors.Black, BlurRadius = 3, ShadowDepth = 1, Opacity = 0.2 };

    static FloatingLyricsWindow()
    {
        WarmGoldBrush.Freeze();
        KanaCyanBrush.Freeze();
        RomajiSoftBrush.Freeze();
        ActiveTextShadow.Freeze();
        InactiveTextShadow.Freeze();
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

        _coordinator.StateChanged += () => Dispatcher.InvokeAsync(RenderLyrics);
        _coordinator.MediaMonitor.ArtworkUpdated += bmp => Dispatcher.InvokeAsync(() => ApplyArtwork(bmp));
        _coordinator.MediaMonitor.TrackUpdated += track => Dispatcher.InvokeAsync(() => UpdateAutoHideState(track));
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
        UnregisterGlobalHotkeys();
        _hwndSource?.RemoveHook(WndProc);
        _settings.PropertyChanged -= OnSettingsPropertyChanged;
        _autoHideCts?.Cancel();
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
        }
        _hotkeysRegistered = false;
    }

    private void OnSettingsPropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        Dispatcher.InvokeAsync(() =>
        {
            switch (e.PropertyName)
            {
                case nameof(AppSettings.ClickThroughLocked):
                    ApplyExtendedWindowStyles();
                    break;
                case nameof(AppSettings.ShowFloatingWindow):
                case nameof(AppSettings.AutoHideWhenPaused):
                    SyncVisibility();
                    break;
                case nameof(AppSettings.EnableGlobalHotkeys):
                    UpdateGlobalHotkeys();
                    break;
                case nameof(AppSettings.BackgroundOpacity):
                    ApplyVisualSettings();
                    break;
                case nameof(AppSettings.FontSize):
                case nameof(AppSettings.ShowTranslation):
                case nameof(AppSettings.ReadingMode):
                    RenderLyrics();
                    break;
            }
        });
    }

    public void SyncVisibility()
    {
        if (!_settings.ShowFloatingWindow)
        {
            _autoHideCts?.Cancel();
            _isAutoHidden = false;
            Hide();
            return;
        }

        UpdateAutoHideState(_coordinator.MediaMonitor.CurrentTrack);
    }

    private void UpdateAutoHideState(TrackInfo track)
    {
        if (!_settings.ShowFloatingWindow)
        {
            _autoHideCts?.Cancel();
            _isAutoHidden = false;
            Hide();
            return;
        }

        if (!_settings.AutoHideWhenPaused || (track.IsRunning && track.IsPlaying))
        {
            _autoHideCts?.Cancel();
            _autoHideCts = null;
            _isAutoHidden = false;
            ShowAnimated();
            return;
        }

        if (_isAutoHidden || _autoHideCts is not null) return;

        var cts = new CancellationTokenSource();
        _autoHideCts = cts;
        _ = Task.Run(async () =>
        {
            try
            {
                await Task.Delay(5000, cts.Token);
                await Dispatcher.InvokeAsync(() =>
                {
                    if (cts.IsCancellationRequested || !_settings.AutoHideWhenPaused) return;
                    _autoHideCts = null;
                    _isAutoHidden = true;
                    var fadeOut = new DoubleAnimation(0.0, TimeSpan.FromMilliseconds(320));
                    fadeOut.Completed += (_, _) =>
                    {
                        if (_isAutoHidden) Hide();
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
        if (!IsVisible)
        {
            Opacity = 0.0;
            Show();
            BeginAnimation(OpacityProperty, new DoubleAnimation(1.0, TimeSpan.FromMilliseconds(220)));
        }
        else if (Opacity < 0.99)
        {
            BeginAnimation(OpacityProperty, new DoubleAnimation(1.0, TimeSpan.FromMilliseconds(180)));
        }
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

        double artSize = Math.Min(140, Math.Max(52, h - 28));
        ArtworkFrame.Width = artSize;
        ArtworkFrame.Height = artSize;
        ArtworkPlaceholderIcon.FontSize = Math.Max(18, artSize * 0.34);
    }

    private void ApplyVisualSettings()
    {
        DarkOverlayRect.Opacity = Math.Max(0.22, _settings.BackgroundOpacity * 0.55);
    }

    private void ApplyArtwork(BitmapImage? bmp)
    {
        var fadeIn = new DoubleAnimation(0.0, 1.0, TimeSpan.FromMilliseconds(380));
        var ambientFade = new DoubleAnimation(0.0, 0.72, TimeSpan.FromMilliseconds(420));

        AlbumArtworkImage.Source = bmp;
        AmbientArtworkImage.Source = bmp;
        ArtworkPlaceholderIcon.Visibility = bmp is null ? Visibility.Visible : Visibility.Collapsed;

        if (bmp is not null)
        {
            AlbumArtworkImage.BeginAnimation(OpacityProperty, fadeIn);
            AmbientArtworkImage.BeginAnimation(OpacityProperty, ambientFade);
        }
    }

    private void RenderLyrics()
    {
        StatusBadgeText.Text = _coordinator.BadgeText;
        LyricsStackPanel.Children.Clear();

        switch (_coordinator.StatusKind)
        {
            case LyricsStatusKind.WaitingForMusic:
                LyricsViewport.OpacityMask = null;
                LyricsStackPanel.Children.Add(new TextBlock
                {
                    Text = "等待 Apple Music / Spotify / 网易云 / QQ 音乐播放…",
                    FontSize = _settings.FontSize,
                    FontWeight = FontWeights.SemiBold,
                    Foreground = new SolidColorBrush(Color.FromArgb(168, 255, 255, 255)),
                    TextWrapping = TextWrapping.Wrap
                });
                return;

            case LyricsStatusKind.FetchingLyrics:
                LyricsViewport.OpacityMask = null;
                LyricsStackPanel.Children.Add(new TextBlock
                {
                    Text = _coordinator.StatusMessage,
                    FontSize = Math.Max(13, _settings.FontSize * 0.85),
                    FontWeight = FontWeights.Medium,
                    Foreground = new SolidColorBrush(Color.FromArgb(215, 255, 255, 255)),
                    TextWrapping = TextWrapping.Wrap
                });
                return;

            case LyricsStatusKind.NotFound:
                LyricsViewport.OpacityMask = null;
                LyricsStackPanel.Children.Add(new TextBlock
                {
                    Text = $"{_coordinator.Track.Name} — {_coordinator.Track.Artist}",
                    FontSize = Math.Max(14, _settings.FontSize * 0.9),
                    FontWeight = FontWeights.Bold,
                    Foreground = new SolidColorBrush(Color.FromArgb(235, 255, 255, 255)),
                    TextTrimming = TextTrimming.CharacterEllipsis
                });
                LyricsStackPanel.Children.Add(new TextBlock
                {
                    Text = _coordinator.StatusMessage,
                    FontSize = 12,
                    Margin = new Thickness(0, 4, 0, 0),
                    Foreground = new SolidColorBrush(Color.FromArgb(168, 255, 255, 255)),
                    TextWrapping = TextWrapping.Wrap
                });
                return;
        }

        var lines = _coordinator.Lines;
        if (lines.Count == 0)
        {
            LyricsViewport.OpacityMask = null;
            LyricsStackPanel.Children.Add(new TextBlock
            {
                Text = _coordinator.StatusKind == LyricsStatusKind.Error ? _coordinator.StatusMessage : "暂无歌词",
                FontSize = 14,
                Foreground = _coordinator.StatusKind == LyricsStatusKind.Error
                    ? Brushes.Salmon
                    : new SolidColorBrush(Color.FromArgb(160, 255, 255, 255)),
                TextWrapping = TextWrapping.Wrap
            });
            return;
        }

        double baseFont = _settings.FontSize;
        double rowH = baseFont * (_settings.ShowTranslation ? 2.15 : 1.35) + 8.0;
        double availH = Math.Max(50, (ActualHeight > 0 ? ActualHeight : Height) - 20);
        int maxLines = Math.Clamp((int)Math.Floor(availH / rowH), 1, 7);

        int idx = Math.Clamp(_coordinator.ActiveLineIndex, 0, lines.Count - 1);
        var visible = BuildVisibleItems(lines, idx, maxLines);

        // Apply subtle vertical edge fade mask when showing 3+ lines (like Apple Music)
        if (maxLines >= 3)
        {
            LyricsViewport.OpacityMask = new LinearGradientBrush(
                new GradientStopCollection
                {
                    new(Colors.Transparent, 0.0),
                    new(Colors.Black, 0.09),
                    new(Colors.Black, 0.91),
                    new(Colors.Transparent, 1.0)
                },
                new Point(0, 0),
                new Point(0, 1));
        }
        else
        {
            LyricsViewport.OpacityMask = null;
        }

        foreach (var item in visible)
        {
            LyricsStackPanel.Children.Add(CreateLyricRow(item.Line, item.IsCurrent, item.Opacity, baseFont));
        }

        if (_coordinator.StatusKind == LyricsStatusKind.Translating)
        {
            LyricsStackPanel.Children.Add(new TextBlock
            {
                Text = _coordinator.StatusMessage,
                FontSize = 11,
                Margin = new Thickness(0, 4, 0, 0),
                Foreground = new SolidColorBrush(Color.FromArgb(170, 255, 255, 255))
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

        // Smooth scroll-in animation when active lyric line advances
        if (_lastRenderedActiveIndex != idx)
        {
            _lastRenderedActiveIndex = idx;
            var translate = new TranslateTransform(0, 10);
            LyricsStackPanel.RenderTransform = translate;
            translate.BeginAnimation(TranslateTransform.YProperty, new DoubleAnimation(10, 0, TimeSpan.FromMilliseconds(260))
            {
                EasingFunction = new CubicEase { EasingMode = EasingMode.EaseOut }
            });
        }
    }

    private static List<(LyricLine Line, bool IsCurrent, double Opacity)> BuildVisibleItems(
        List<LyricLine> lines,
        int idx,
        int maxLines)
    {
        var items = new List<(LyricLine, bool, double)>();
        if (maxLines == 1)
        {
            items.Add((lines[idx], true, 1.0));
            return items;
        }
        if (maxLines == 2)
        {
            items.Add((lines[idx], true, 1.0));
            if (idx + 1 < lines.Count) items.Add((lines[idx + 1], false, 0.52));
            return items;
        }

        int prevCount = Math.Max(1, (maxLines - 1) / 3);
        int nextCount = maxLines - 1 - prevCount;

        int startPrev = Math.Max(0, idx - prevCount);
        for (int i = startPrev; i < idx; i++)
        {
            int dist = idx - i;
            double fade = Math.Max(0.28, 0.56 - (dist - 1) * 0.1);
            items.Add((lines[i], false, fade));
        }

        items.Add((lines[idx], true, 1.0));

        int endNext = Math.Min(lines.Count - 1, idx + nextCount);
        for (int i = idx + 1; i <= endNext; i++)
        {
            int dist = i - idx;
            double fade = Math.Max(0.28, 0.56 - (dist - 1) * 0.1);
            items.Add((lines[i], false, fade));
        }

        return items;
    }

    private UIElement CreateLyricRow(LyricLine line, bool isCurrent, double opacity, double baseFont)
    {
        var row = new StackPanel
        {
            Margin = new Thickness(0, 2.5, 0, 2.5),
            Background = Brushes.Transparent,
            Cursor = _coordinator.IsSynced ? Cursors.Hand : Cursors.Arrow,
            Tag = line
        };

        if (!isCurrent)
        {
            row.RenderTransform = new ScaleTransform(0.93, 0.93);
            row.RenderTransformOrigin = new Point(0, 0.5);
        }

        if (isCurrent)
        {
            bool isJapanese = _coordinator.SongLanguage == SongLanguage.Japanese;
            if ((_settings.ReadingMode == ReadingMode.Kana || _settings.ReadingMode == ReadingMode.Both)
                && isJapanese && !string.IsNullOrWhiteSpace(line.Kana))
            {
                row.Children.Add(new TextBlock
                {
                    Text = line.Kana,
                    FontSize = Math.Max(11, baseFont * 0.65),
                    Foreground = KanaCyanBrush,
                    TextWrapping = TextWrapping.Wrap
                });
            }

            if ((_settings.ReadingMode == ReadingMode.Romaji || _settings.ReadingMode == ReadingMode.Both)
                && !string.IsNullOrWhiteSpace(line.Romaji))
            {
                row.Children.Add(new TextBlock
                {
                    Text = line.Romaji,
                    FontSize = Math.Max(10, baseFont * (_settings.ReadingMode == ReadingMode.Both ? 0.58 : 0.64)),
                    Foreground = _settings.ReadingMode == ReadingMode.Both ? RomajiSoftBrush : KanaCyanBrush,
                    TextWrapping = TextWrapping.Wrap
                });
            }
        }

        var origBlock = new TextBlock
        {
            Text = line.Original,
            FontSize = baseFont,
            FontWeight = isCurrent ? FontWeights.Bold : FontWeights.SemiBold,
            Foreground = new SolidColorBrush(Color.FromArgb((byte)(Math.Clamp(isCurrent ? 1.0 : opacity, 0, 1) * 255), 255, 255, 255)),
            TextWrapping = isCurrent ? TextWrapping.Wrap : TextWrapping.NoWrap,
            TextTrimming = isCurrent ? TextTrimming.None : TextTrimming.CharacterEllipsis,
            Effect = isCurrent ? ActiveTextShadow : InactiveTextShadow
        };
        row.Children.Add(origBlock);

        if (_settings.ShowTranslation && !string.IsNullOrWhiteSpace(line.Translation))
        {
            var transBlock = new TextBlock
            {
                Text = line.Translation,
                FontSize = Math.Max(12, baseFont * 0.85),
                FontWeight = isCurrent ? FontWeights.Medium : FontWeights.Normal,
                Foreground = WarmGoldBrush,
                Opacity = isCurrent ? 0.98 : opacity * 0.9,
                Margin = new Thickness(0, 1, 0, 0),
                TextWrapping = isCurrent ? TextWrapping.Wrap : TextWrapping.NoWrap,
                TextTrimming = isCurrent ? TextTrimming.None : TextTrimming.CharacterEllipsis,
                Effect = isCurrent ? ActiveTextShadow : InactiveTextShadow
            };
            row.Children.Add(transBlock);
        }

        row.MouseLeftButtonUp += async (_, e) =>
        {
            if (_didStartDrag || !_coordinator.IsSynced) return;
            e.Handled = true;
            await _coordinator.SeekToLineAsync(line);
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
        StatusBadgeText.Visibility = Visibility.Visible;
        HoverButtonsPanel.Visibility = Visibility.Visible;
        ResizeHintText.Visibility = Visibility.Visible;
        HideButton.Opacity = 0.88;
    }

    private void CardRoot_MouseLeave(object sender, MouseEventArgs e)
    {
        StatusBadgeText.Visibility = Visibility.Collapsed;
        HoverButtonsPanel.Visibility = Visibility.Collapsed;
        ResizeHintText.Visibility = Visibility.Collapsed;
        HideButton.Opacity = 0.4;
    }

    private void CardRoot_PreviewMouseLeftButtonDown(object sender, MouseButtonEventArgs e)
    {
        if (IsInsideButton(e.OriginalSource as DependencyObject)) return;
        _isPointerDown = true;
        _didStartDrag = false;
        _pointerDownScreenPos = PointToScreen(e.GetPosition(this));
    }

    private void CardRoot_PreviewMouseMove(object sender, MouseEventArgs e)
    {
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

    private static bool IsInsideButton(DependencyObject? source)
    {
        while (source is not null)
        {
            if (source is Button) return true;
            source = VisualTreeHelper.GetParent(source);
        }
        return false;
    }

    private void LockButton_Click(object sender, RoutedEventArgs e) => _settings.ClickThroughLocked = true;
    private void SettingsButton_Click(object sender, RoutedEventArgs e) => _onOpenSettings();
    private void HideButton_Click(object sender, RoutedEventArgs e) => _settings.ShowFloatingWindow = false;
    private void QuitButton_Click(object sender, RoutedEventArgs e) => _onQuit();
}
