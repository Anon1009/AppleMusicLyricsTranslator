using System;
using System.Threading;
using System.Windows;

namespace AppleMusicLyricsTranslator;

public partial class App : Application
{
    private Mutex? _singleInstanceMutex;
    private MediaMonitor? _mediaMonitor;
    private LyricsCoordinator? _coordinator;
    private FloatingLyricsWindow? _floatingWindow;
    private TrayIconManager? _trayIcon;
    private SettingsWindow? _settingsWindow;
    private AppUpdater? _updater;

    protected override async void OnStartup(StartupEventArgs e)
    {
        base.OnStartup(e);

        _singleInstanceMutex = new Mutex(true, "AppleMusicLyricsTranslator_SingleInstance_Win", out bool createdNew);
        if (!createdNew)
        {
            Shutdown();
            return;
        }

        var settings = AppSettings.Shared;
        _mediaMonitor = new MediaMonitor(Dispatcher);
        _coordinator = new LyricsCoordinator(_mediaMonitor, settings);
        _updater = new AppUpdater(() => Dispatcher.Invoke(QuitApplication));

        _floatingWindow = new FloatingLyricsWindow(
            _coordinator,
            settings,
            () => OpenSettingsWindow(),
            QuitApplication);

        _trayIcon = new TrayIconManager(
            settings,
            _coordinator,
            () => OpenSettingsWindow(),
            () => OpenSettingsWindow(autoCheckUpdate: true),
            QuitApplication);

        if (settings.ShowFloatingWindow)
        {
            _floatingWindow.Show();
        }

        await _mediaMonitor.StartAsync();
    }

    private void OpenSettingsWindow(bool autoCheckUpdate = false)
    {
        if (_coordinator is null || _updater is null) return;
        if (_settingsWindow is not null && _settingsWindow.IsLoaded)
        {
            _settingsWindow.LoadFromSettings();
            if (autoCheckUpdate) _settingsWindow.TriggerUpdateCheck();
            _settingsWindow.Activate();
            return;
        }

        _settingsWindow = new SettingsWindow(AppSettings.Shared, _coordinator, _updater);
        _settingsWindow.Closed += (_, _) => _settingsWindow = null;
        _settingsWindow.Show();
        if (autoCheckUpdate) _settingsWindow.TriggerUpdateCheck();
        _settingsWindow.Activate();
    }

    private void QuitApplication()
    {
        _settingsWindow?.Close();
        _floatingWindow?.Close();
        _trayIcon?.Dispose();
        _mediaMonitor?.Dispose();
        _singleInstanceMutex?.ReleaseMutex();
        _singleInstanceMutex?.Dispose();
        Shutdown();
    }
}
