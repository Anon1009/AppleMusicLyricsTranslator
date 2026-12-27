using System;
using System.Drawing;
using System.IO;
using System.Windows;
using Forms = System.Windows.Forms;

namespace AppleMusicLyricsTranslator;

public sealed class TrayIconManager : IDisposable
{
    private readonly Forms.NotifyIcon _notifyIcon;
    private readonly Forms.ContextMenuStrip _menu;
    private readonly Icon? _ownedIcon;
    private readonly AppSettings _settings;
    private readonly LyricsCoordinator _coordinator;
    private readonly Action _onOpenSettings;
    private readonly Action _onCheckUpdates;
    private readonly Action _onQuit;

    public TrayIconManager(
        AppSettings settings,
        LyricsCoordinator coordinator,
        Action onOpenSettings,
        Action onCheckUpdates,
        Action onQuit)
    {
        _settings = settings;
        _coordinator = coordinator;
        _onOpenSettings = onOpenSettings;
        _onCheckUpdates = onCheckUpdates;
        _onQuit = onQuit;

        var (icon, owned) = LoadTrayIcon();
        _ownedIcon = owned ? icon : null;

        _notifyIcon = new Forms.NotifyIcon
        {
            Icon = icon,
            Text = "Apple Music & Spotify 歌词翻译",
            Visible = true
        };

        _menu = new Forms.ContextMenuStrip();
        _menu.Opening += (_, _) => RebuildMenu(_menu);
        _notifyIcon.ContextMenuStrip = _menu;
        _notifyIcon.DoubleClick += (_, _) => InvokeOnUi(_onOpenSettings);
    }

    private static void InvokeOnUi(Action action)
    {
        Application.Current?.Dispatcher.Invoke(action);
    }

    private static void DisposeToolStripItems(Forms.ToolStripItemCollection items)
    {
        while (items.Count > 0)
        {
            var item = items[items.Count - 1];
            items.RemoveAt(items.Count - 1);
            if (item is Forms.ToolStripDropDownItem dd && dd.HasDropDownItems)
            {
                DisposeToolStripItems(dd.DropDownItems);
            }
            item.Dispose();
        }
    }

    private void RebuildMenu(Forms.ContextMenuStrip menu)
    {
        DisposeToolStripItems(menu.Items);

        string headerText = _coordinator.Track.IsEmpty
            ? "未在播放（支持 Apple Music / Spotify / 网易云 / QQ 音乐）"
            : $"{_coordinator.Track.Name} — {_coordinator.Track.Artist}";
        if (headerText.Length > 48) headerText = headerText[..48] + "…";

        var trackItem = new Forms.ToolStripMenuItem(headerText) { Enabled = false };
        menu.Items.Add(trackItem);

        var statusItem = new Forms.ToolStripMenuItem(_coordinator.BadgeText) { Enabled = false };
        menu.Items.Add(statusItem);
        menu.Items.Add(new Forms.ToolStripSeparator());

        var showItem = new Forms.ToolStripMenuItem("显示桌面悬浮歌词 (Ctrl+Shift+L)")
        {
            Checked = _settings.ShowFloatingWindow
        };
        showItem.Click += (_, _) => InvokeOnUi(() => _settings.ShowFloatingWindow = !_settings.ShowFloatingWindow);
        menu.Items.Add(showItem);

        var lockItem = new Forms.ToolStripMenuItem("锁定鼠标穿透 (Ctrl+Shift+K)")
        {
            Checked = _settings.ClickThroughLocked
        };
        lockItem.Click += (_, _) => InvokeOnUi(() => _settings.ClickThroughLocked = !_settings.ClickThroughLocked);
        menu.Items.Add(lockItem);

        var transItem = new Forms.ToolStripMenuItem("显示中文翻译")
        {
            Checked = _settings.ShowTranslation
        };
        transItem.Click += (_, _) => InvokeOnUi(() => _settings.ShowTranslation = !_settings.ShowTranslation);
        menu.Items.Add(transItem);

        var readingMenu = new Forms.ToolStripMenuItem("注音模式");
        AddReadingOption(readingMenu, "关闭注音", ReadingMode.None);
        AddReadingOption(readingMenu, "假名注音", ReadingMode.Kana);
        AddReadingOption(readingMenu, "罗马音", ReadingMode.Romaji);
        AddReadingOption(readingMenu, "假名 + 罗马音", ReadingMode.Both);
        menu.Items.Add(readingMenu);

        var offsetMenu = new Forms.ToolStripMenuItem($"时间轴偏移 ({_coordinator.TimeOffset:+0.0;-0.0;0.0}s)");
        var minusItem = new Forms.ToolStripMenuItem("-0.2s（延后 / Ctrl+Alt+[）");
        minusItem.Click += (_, _) => InvokeOnUi(() => _coordinator.AdjustOffset(-0.2));
        var resetItem = new Forms.ToolStripMenuItem("重置为 0.0s (Ctrl+Alt+0)");
        resetItem.Click += (_, _) => InvokeOnUi(() => _coordinator.ResetOffset());
        var plusItem = new Forms.ToolStripMenuItem("+0.2s（提前 / Ctrl+Alt+]）");
        plusItem.Click += (_, _) => InvokeOnUi(() => _coordinator.AdjustOffset(0.2));
        offsetMenu.DropDownItems.Add(minusItem);
        offsetMenu.DropDownItems.Add(resetItem);
        offsetMenu.DropDownItems.Add(plusItem);
        menu.Items.Add(offsetMenu);

        if (_coordinator.HasManualOverride)
        {
            var restoreItem = new Forms.ToolStripMenuItem("恢复自动匹配歌词");
            restoreItem.Click += (_, _) => InvokeOnUi(() => _coordinator.ClearManualLyricsOverride());
            menu.Items.Add(restoreItem);
        }

        menu.Items.Add(new Forms.ToolStripSeparator());

        var exportItem = new Forms.ToolStripMenuItem("导出双语 LRC 歌词…")
        {
            Enabled = _coordinator.Lines.Count > 0
        };
        exportItem.Click += (_, _) => InvokeOnUi(() => _coordinator.ExportCurrentBilingualLrc());
        menu.Items.Add(exportItem);

        var retranslateItem = new Forms.ToolStripMenuItem("AI 重新翻译当前歌曲")
        {
            Enabled = !_coordinator.Track.IsEmpty
        };
        retranslateItem.Click += (_, _) => InvokeOnUi(() => _coordinator.RetranslateCurrentTrack());
        menu.Items.Add(retranslateItem);

        var settingsItem = new Forms.ToolStripMenuItem("设置 / 搜词…");
        settingsItem.Click += (_, _) => InvokeOnUi(_onOpenSettings);
        menu.Items.Add(settingsItem);

        var updateItem = new Forms.ToolStripMenuItem("检查增量更新…");
        updateItem.Click += (_, _) => InvokeOnUi(_onCheckUpdates);
        menu.Items.Add(updateItem);

        var quitItem = new Forms.ToolStripMenuItem("退出");
        quitItem.Click += (_, _) => InvokeOnUi(_onQuit);
        menu.Items.Add(quitItem);
    }

    private void AddReadingOption(Forms.ToolStripMenuItem parent, string label, ReadingMode mode)
    {
        var item = new Forms.ToolStripMenuItem(label) { Checked = _settings.ReadingMode == mode };
        item.Click += (_, _) => InvokeOnUi(() => _settings.ReadingMode = mode);
        parent.DropDownItems.Add(item);
    }

    private static (Icon Icon, bool Owned) LoadTrayIcon()
    {
        try
        {
            var iconPath = Path.Combine(AppContext.BaseDirectory, "Resources", "AppIcon.ico");
            if (File.Exists(iconPath))
            {
                return (new Icon(iconPath), true);
            }
            var streamInfo = Application.GetResourceStream(new Uri("pack://application:,,,/Resources/AppIcon.ico"));
            if (streamInfo?.Stream is not null)
            {
                using var stream = streamInfo.Stream;
                return (new Icon(stream), true);
            }
        }
        catch
        {
            // Fallback to default icon
        }
        return (SystemIcons.Application, false);
    }

    public void Dispose()
    {
        _notifyIcon.Visible = false;
        _notifyIcon.ContextMenuStrip = null;
        DisposeToolStripItems(_menu.Items);
        _menu.Dispose();
        _notifyIcon.Dispose();
        _ownedIcon?.Dispose();
    }
}
