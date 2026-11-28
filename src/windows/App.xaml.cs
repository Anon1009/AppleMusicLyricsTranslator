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

        _floatingWindow = new FloatingLyricsWindow(
            _coordinator,
            settings,
            OpenSettingsWindow,
            QuitApplication);

        _trayIcon = new TrayIconManager(
            settings,
            _coordinator,
            OpenSettingsWindow,
            QuitApplication);

        if (settings.ShowFloatingWindow)
        {
            _floatingWindow.Show();
        }

        await _mediaMonitor.StartAsync();
    }

    private void OpenSettingsWindow()
    {
        if (_coordinator is null) return;
        if (_settingsWindow is not null && _settingsWindow.IsLoaded)
        {
            _settingsWindow.LoadFromSettings();
            _settingsWindow.Activate();
            return;
        }

        _settingsWindow = new SettingsWindow(AppSettings.Shared, _coordinator);
        _settingsWindow.Closed += (_, _) => _settingsWindow = null;
        _settingsWindow.Show();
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
