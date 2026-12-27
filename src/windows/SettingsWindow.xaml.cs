using System;
using System.Collections.Generic;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;

namespace AppleMusicLyricsTranslator;

public partial class SettingsWindow : Window
{
    private readonly AppSettings _settings;
    private readonly LyricsCoordinator _coordinator;
    private readonly AppUpdater _updater;
    private bool _isInitializing = true;
    private bool _isClosed;
    private CancellationTokenSource? _searchCts;

    private sealed record ComboOption<T>(T Value, string Label)
    {
        public override string ToString() => Label;
    }

    public SettingsWindow(AppSettings settings, LyricsCoordinator coordinator, AppUpdater updater)
    {
        _settings = settings;
        _coordinator = coordinator;
        _updater = updater;
        InitializeComponent();

        PopulateCombos();
        LoadFromSettings();
        _updater.StateChanged += OnUpdaterStateChanged;
        RefreshUpdaterUi();

        Loaded += (_, _) =>
        {
            RefreshCacheStats();
            RefreshManualOverrideState();
            RefreshUpdaterUi();
            if (string.IsNullOrWhiteSpace(SearchQueryBox.Text) && !_coordinator.Track.IsEmpty)
            {
                SearchQueryBox.Text = $"{_coordinator.Track.Name} {_coordinator.Track.Artist}".Trim();
            }
        };

        Closed += (_, _) =>
        {
            _isClosed = true;
            _updater.StateChanged -= OnUpdaterStateChanged;
            if (!_isInitializing)
            {
                _settings.ApiBaseUrl = BaseUrlBox.Text.Trim();
                _settings.ModelName = ModelNameBox.Text.Trim();
            }
            var prev = _searchCts;
            _searchCts = null;
            if (prev is not null)
            {
                try { prev.Cancel(); } catch { }
                prev.Dispose();
            }
        };
    }

    private void PopulateCombos()
    {
        ProviderCombo.ItemsSource = new[]
        {
            new ComboOption<LLMProviderPreset>(LLMProviderPreset.Gemini, "Gemini"),
            new ComboOption<LLMProviderPreset>(LLMProviderPreset.DeepSeek, "DeepSeek"),
            new ComboOption<LLMProviderPreset>(LLMProviderPreset.OpenAI, "OpenAI"),
            new ComboOption<LLMProviderPreset>(LLMProviderPreset.CustomOpenAI, "自定义 OpenAI 兼容"),
            new ComboOption<LLMProviderPreset>(LLMProviderPreset.Ollama, "本地 Ollama")
        };

        PlayerFilterCombo.ItemsSource = new[]
        {
            new ComboOption<PlayerFilterMode>(PlayerFilterMode.AppleMusicAndSpotify, "音乐客户端白名单（Apple Music / Spotify / 网易云 / QQ 音乐）"),
            new ComboOption<PlayerFilterMode>(PlayerFilterMode.AllSystemPlayers, "所有 Windows 系统媒体播放器")
        };

        PreferredSourceCombo.ItemsSource = new[]
        {
            new ComboOption<PreferredLyricsSource>(PreferredLyricsSource.NetEaseFirst, "网易云音乐优先（中日韩推荐）"),
            new ComboOption<PreferredLyricsSource>(PreferredLyricsSource.QQMusicFirst, "QQ 音乐优先（华语/日韩曲库）"),
            new ComboOption<PreferredLyricsSource>(PreferredLyricsSource.LrclibFirst, "LRCLIB 优先（欧美推荐）")
        };

        TranslationScopeCombo.ItemsSource = new[]
        {
            new ComboOption<TranslationLanguageScope>(TranslationLanguageScope.AllForeign, "所有外语歌曲（自动跳过中文）"),
            new ComboOption<TranslationLanguageScope>(TranslationLanguageScope.JapaneseOnly, "仅日语歌曲"),
            new ComboOption<TranslationLanguageScope>(TranslationLanguageScope.ManualOnly, "仅手动触发 AI 翻译")
        };

        ReadingModeCombo.ItemsSource = new[]
        {
            new ComboOption<ReadingMode>(ReadingMode.None, "关闭注音"),
            new ComboOption<ReadingMode>(ReadingMode.Kana, "假名注音"),
            new ComboOption<ReadingMode>(ReadingMode.Romaji, "罗马音"),
            new ComboOption<ReadingMode>(ReadingMode.Both, "假名 + 罗马音")
        };
    }

    public void LoadFromSettings()
    {
        _isInitializing = true;

        SelectCombo(ProviderCombo, _settings.ProviderPreset);
        BaseUrlBox.Text = _settings.ApiBaseUrl;
        ModelNameBox.Text = _settings.ModelName;
        ApiKeyBox.Password = _settings.ApiKey;
        AppleMusicTokenBox.Password = _settings.AppleMusicMediaUserToken;
        UpdateApiKeyVisibility();

        SelectCombo(PlayerFilterCombo, _settings.PlayerFilterMode);
        SelectCombo(PreferredSourceCombo, _settings.PreferredLyricsSource);
        SelectCombo(TranslationScopeCombo, _settings.TranslationScope);
        PreferBuiltInCheck.IsChecked = _settings.PreferBuiltInTranslation;

        ShowWindowCheck.IsChecked = _settings.ShowFloatingWindow;
        AutoHideCheck.IsChecked = _settings.AutoHideWhenPaused;
        ClickThroughCheck.IsChecked = _settings.ClickThroughLocked;
        GlobalHotkeysCheck.IsChecked = _settings.EnableGlobalHotkeys;
        ShowControlsCheck.IsChecked = _settings.ShowPlaybackControls;
        ShowTranslationCheck.IsChecked = _settings.ShowTranslation;
        SelectCombo(ReadingModeCombo, _settings.ReadingMode);

        FontSizeSlider.Value = _settings.FontSize;
        FontSizeLabel.Text = $"字体大小：{(int)_settings.FontSize} pt";
        OpacitySlider.Value = _settings.BackgroundOpacity;
        OpacityLabel.Text = $"背景不透明度：{(int)Math.Round(_settings.BackgroundOpacity * 100)}%";

        RefreshCacheStats();
        RefreshManualOverrideState();
        if (string.IsNullOrWhiteSpace(SearchQueryBox.Text) && !_coordinator.Track.IsEmpty)
        {
            SearchQueryBox.Text = $"{_coordinator.Track.Name} {_coordinator.Track.Artist}".Trim();
        }

        _isInitializing = false;
    }

    private static void SelectCombo<T>(ComboBox combo, T value)
    {
        if (combo.ItemsSource is IEnumerable<ComboOption<T>> list)
        {
            foreach (var item in list)
            {
                if (EqualityComparer<T>.Default.Equals(item.Value, value))
                {
                    combo.SelectedItem = item;
                    return;
                }
            }
        }
    }

    private void UpdateApiKeyVisibility()
    {
        var vis = _settings.ProviderPreset.RequiresApiKey() ? Visibility.Visible : Visibility.Collapsed;
        ApiKeyLabel.Visibility = vis;
        ApiKeyBox.Visibility = vis;
    }

    private void ProviderCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_isInitializing) return;
        if (ProviderCombo.SelectedItem is ComboOption<LLMProviderPreset> opt)
        {
            _settings.ApplyPreset(opt.Value);
            BaseUrlBox.Text = _settings.ApiBaseUrl;
            ModelNameBox.Text = _settings.ModelName;
            UpdateApiKeyVisibility();
        }
    }

    private void ApiField_LostFocus(object sender, RoutedEventArgs e)
    {
        if (_isInitializing) return;
        _settings.ApiBaseUrl = BaseUrlBox.Text.Trim();
        _settings.ModelName = ModelNameBox.Text.Trim();
    }

    private void ApiKeyBox_PasswordChanged(object sender, RoutedEventArgs e)
    {
        if (_isInitializing) return;
        _settings.ApiKey = ApiKeyBox.Password;
    }

    private void AppleMusicTokenBox_PasswordChanged(object sender, RoutedEventArgs e)
    {
        if (_isInitializing) return;
        _settings.AppleMusicMediaUserToken = AppleMusicTokenBox.Password;
    }

    private async void TestAppleMusicButton_Click(object sender, RoutedEventArgs e)
    {
        _settings.AppleMusicMediaUserToken = AppleMusicTokenBox.Password;
        TestAppleMusicButton.IsEnabled = false;
        AppleMusicTestStatusText.Foreground = Brushes.Gray;
        AppleMusicTestStatusText.Text = "正在验证 Apple Music Token…";

        try
        {
            var msg = await LyricsFetcher.TestAppleMusicTokenAsync(_settings.AppleMusicMediaUserToken);
            if (_isClosed) return;
            AppleMusicTestStatusText.Foreground = Brushes.ForestGreen;
            AppleMusicTestStatusText.Text = msg;
            _coordinator.ReloadCurrentTrackLyrics();
        }
        catch (Exception ex)
        {
            if (_isClosed) return;
            AppleMusicTestStatusText.Foreground = Brushes.Crimson;
            AppleMusicTestStatusText.Text = ex.Message;
        }
        finally
        {
            if (!_isClosed) TestAppleMusicButton.IsEnabled = true;
        }
    }

    private async void TestConnectionButton_Click(object sender, RoutedEventArgs e)
    {
        _settings.ApiBaseUrl = BaseUrlBox.Text.Trim();
        _settings.ModelName = ModelNameBox.Text.Trim();
        _settings.ApiKey = ApiKeyBox.Password;

        TestConnectionButton.IsEnabled = false;
        TestStatusText.Foreground = Brushes.Gray;
        TestStatusText.Text = "正在测试连接…";

        try
        {
            var config = new LyricsTranslator.ProviderConfig(
                _settings.ProviderPreset,
                _settings.ApiBaseUrl,
                _settings.ModelName,
                _settings.ApiKey);
            var msg = await LyricsTranslator.TestConnectionAsync(config);
            if (_isClosed) return;
            TestStatusText.Foreground = Brushes.ForestGreen;
            TestStatusText.Text = msg;
        }
        catch (Exception ex)
        {
            if (_isClosed) return;
            TestStatusText.Foreground = Brushes.Crimson;
            TestStatusText.Text = ex.Message;
        }
        finally
        {
            if (!_isClosed) TestConnectionButton.IsEnabled = true;
        }
    }

    private async void PlayerFilterCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_isInitializing) return;
        if (PlayerFilterCombo.SelectedItem is ComboOption<PlayerFilterMode> opt)
        {
            _settings.PlayerFilterMode = opt.Value;
            try
            {
                await _coordinator.MediaMonitor.RefreshAsync();
            }
            catch
            {
                // Ignore transient SMTC refresh failures
            }
        }
    }

    private void PreferredSourceCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_isInitializing) return;
        if (PreferredSourceCombo.SelectedItem is ComboOption<PreferredLyricsSource> opt)
        {
            _settings.PreferredLyricsSource = opt.Value;
        }
    }

    private void TranslationScopeCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_isInitializing) return;
        if (TranslationScopeCombo.SelectedItem is ComboOption<TranslationLanguageScope> opt)
        {
            _settings.TranslationScope = opt.Value;
        }
    }

    private void ReadingModeCombo_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_isInitializing) return;
        if (ReadingModeCombo.SelectedItem is ComboOption<ReadingMode> opt)
        {
            _settings.ReadingMode = opt.Value;
        }
    }

    private void CheckOption_Changed(object sender, RoutedEventArgs e)
    {
        if (_isInitializing) return;
        _settings.PreferBuiltInTranslation = PreferBuiltInCheck.IsChecked == true;
        _settings.ShowFloatingWindow = ShowWindowCheck.IsChecked == true;
        _settings.AutoHideWhenPaused = AutoHideCheck.IsChecked == true;
        _settings.ClickThroughLocked = ClickThroughCheck.IsChecked == true;
        _settings.EnableGlobalHotkeys = GlobalHotkeysCheck.IsChecked == true;
        _settings.ShowPlaybackControls = ShowControlsCheck.IsChecked == true;
        _settings.ShowTranslation = ShowTranslationCheck.IsChecked == true;
    }

    private void FontSizeSlider_ValueChanged(object sender, RoutedPropertyChangedEventArgs<double> e)
    {
        if (_isInitializing) return;
        _settings.FontSize = e.NewValue;
        FontSizeLabel.Text = $"字体大小：{(int)e.NewValue} pt";
    }

    private void OpacitySlider_ValueChanged(object sender, RoutedPropertyChangedEventArgs<double> e)
    {
        if (_isInitializing) return;
        _settings.BackgroundOpacity = e.NewValue;
        OpacityLabel.Text = $"背景不透明度：{(int)Math.Round(e.NewValue * 100)}%";
    }

    private void ClearCacheButton_Click(object sender, RoutedEventArgs e)
    {
        LyricsCache.Shared.ClearAll();
        RefreshCacheStats();
    }

    private void RefreshCacheStats()
    {
        var (count, bytes) = LyricsCache.Shared.GetStats();
        CacheSummaryText.Text = $"本地歌词缓存：{count} 首 ({bytes / 1024.0:F1} KB)";
    }

    private void RefreshManualOverrideState()
    {
        RestoreAutoButton.Visibility = _coordinator.HasManualOverride ? Visibility.Visible : Visibility.Collapsed;
    }

    private async void SearchButton_Click(object sender, RoutedEventArgs e)
    {
        await RunSearchAsync();
    }

    private async void SearchQueryBox_KeyDown(object sender, KeyEventArgs e)
    {
        if (e.Key == Key.Enter)
        {
            await RunSearchAsync();
        }
    }

    private async Task RunSearchAsync()
    {
        var q = SearchQueryBox.Text.Trim();
        if (string.IsNullOrEmpty(q)) return;

        var prevCts = _searchCts;
        var cts = new CancellationTokenSource();
        _searchCts = cts;
        var token = cts.Token;
        if (prevCts is not null)
        {
            try { prevCts.Cancel(); } catch { }
            prevCts.Dispose();
        }

        SearchButton.IsEnabled = false;
        SearchButton.Content = "搜索中…";
        EmptySearchHintText.Visibility = Visibility.Collapsed;
        try
        {
            var results = await LyricsFetcher.SearchCandidatesAsync(q, token);
            if (_isClosed || token.IsCancellationRequested) return;
            SearchResultsList.ItemsSource = results;
            EmptySearchHintText.Text = "未找到匹配的歌词，请尝试简化歌名或使用外语原名重试。";
            EmptySearchHintText.Visibility = results.Count == 0 ? Visibility.Visible : Visibility.Collapsed;
        }
        catch (OperationCanceledException)
        {
            // Superseded by newer search or window close
        }
        catch (Exception ex)
        {
            if (_isClosed || token.IsCancellationRequested) return;
            SearchResultsList.ItemsSource = null;
            EmptySearchHintText.Text = $"搜索失败：{ex.Message}";
            EmptySearchHintText.Visibility = Visibility.Visible;
        }
        finally
        {
            if (!_isClosed && !token.IsCancellationRequested)
            {
                SearchButton.IsEnabled = true;
                SearchButton.Content = "搜索";
            }
        }
    }

    private void UseCandidateButton_Click(object sender, RoutedEventArgs e)
    {
        if (sender is Button { Tag: LyricSearchCandidate item })
        {
            _coordinator.ApplyManualLyrics(item.RawText, item.TranslatedRawText, item.RomajiRawText, item.Source, item.YrcRawText);
            RefreshManualOverrideState();
        }
    }

    private void ExportLrcButton_Click(object sender, RoutedEventArgs e)
    {
        _coordinator.ExportCurrentBilingualLrc();
    }

    private void ApplyPastedLrcButton_Click(object sender, RoutedEventArgs e)
    {
        var raw = PastedLrcBox.Text.Trim();
        if (string.IsNullOrEmpty(raw)) return;
        _coordinator.ApplyManualLyrics(raw, source: LyricsSource.Manual);
        RefreshManualOverrideState();
    }

    public void TriggerUpdateCheck()
    {
        if (_isClosed) return;
        _ = _updater.CheckForUpdatesAsync();
    }

    private void OnUpdaterStateChanged()
    {
        if (_isClosed) return;
        Dispatcher.BeginInvoke(RefreshUpdaterUi);
    }

    private void RefreshUpdaterUi()
    {
        if (_isClosed) return;
        UpdateVersionText.Text = $"当前版本：v{_updater.CurrentVersion}";
        UpdateStatusText.Text = _updater.StatusText;
        UpdateStatusText.Foreground = _updater.Phase switch
        {
            UpdaterPhase.UpToDate => Brushes.DarkGreen,
            UpdaterPhase.Available => Brushes.DodgerBlue,
            UpdaterPhase.Error => Brushes.Crimson,
            _ => Brushes.DimGray
        };
        UpdateActionButton.IsEnabled = !_updater.IsBusy;
        UpdateActionButton.Content = _updater.Phase switch
        {
            UpdaterPhase.Checking => "检查中…",
            UpdaterPhase.Working => "更新中…",
            UpdaterPhase.Available => "立即增量更新",
            _ => "检查更新"
        };
    }

    private async void UpdateActionButton_Click(object sender, RoutedEventArgs e)
    {
        try
        {
            if (_updater.Phase == UpdaterPhase.Available && _updater.AvailablePlan is not null)
            {
                await _updater.InstallAvailableUpdateAsync();
            }
            else
            {
                await _updater.CheckForUpdatesAsync();
            }
        }
        catch
        {
            // Errors are surfaced via _updater.StateChanged
        }
    }

    private void RestoreAutoButton_Click(object sender, RoutedEventArgs e)
    {
        _coordinator.ClearManualLyricsOverride();
        RefreshManualOverrideState();
    }
}
