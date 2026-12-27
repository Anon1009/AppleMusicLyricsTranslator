import SwiftUI
import AppKit
import Combine

@MainActor
final class AppContainer: ObservableObject {
    static let shared = AppContainer()

    let settings = AppSettings.shared
    let musicMonitor = MusicMonitor()
    let coordinator: LyricsCoordinator
    let panelController = FloatingLyricsPanelController()
    let settingsVM = SettingsViewModel()
    let updater = AppUpdater()

    private var settingsWindow: NSWindow?
    private var settingsTabCancellable: AnyCancellable?
    private var settingsCloseObserver: NSObjectProtocol?
    private var cancellables = Set<AnyCancellable>()
    private var didSetup = false
    private var lastHotkeysEnabled: Bool?
    private var lastClickThroughLocked: Bool?
    private var lastShowFloatingWindow: Bool?
    private var lastAutoHideWhenPaused: Bool?

    private init() {
        self.coordinator = LyricsCoordinator(musicMonitor: musicMonitor, settings: settings)
    }

    func startAfterLaunch() {
        guard !didSetup else { return }
        didSetup = true

        NSApplication.shared.setActivationPolicy(.accessory)
        musicMonitor.start()
        if !settings.appleMusicMediaUserToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let token = settings.appleMusicMediaUserToken
            Task.detached(priority: .utility) {
                await LyricsFetcher.warmUpAppleMusicAuthIfNeeded(mediaUserToken: token)
            }
        }
        panelController.setup(coordinator: coordinator, settings: settings) { [weak self] in
            self?.openSettingsWindow()
        }

        // Configure global shortcuts (⌘⇧L toggle window, ⌘⇧K toggle click-through)
        let hotkeys = GlobalHotKeyManager.shared
        hotkeys.onToggleFloatingWindow = { [weak self] in
            guard let self else { return }
            self.settings.showFloatingWindow.toggle()
        }
        hotkeys.onToggleClickThrough = { [weak self] in
            guard let self else { return }
            self.settings.clickThroughLocked.toggle()
        }
        hotkeys.onAdjustOffset = { [weak self] delta in
            guard let self, !self.coordinator.lines.isEmpty else { return }
            self.coordinator.adjustOffset(by: delta)
        }
        hotkeys.onResetOffset = { [weak self] in
            guard let self, !self.coordinator.lines.isEmpty else { return }
            self.coordinator.resetOffset()
        }
        lastHotkeysEnabled = settings.enableGlobalHotkeys
        lastClickThroughLocked = settings.clickThroughLocked
        lastShowFloatingWindow = settings.showFloatingWindow
        lastAutoHideWhenPaused = settings.autoHideWhenPaused
        hotkeys.setEnabled(settings.enableGlobalHotkeys)

        settings.objectWillChange
            .sink { [weak self] _ in
                DispatchQueue.main.async {
                    guard let self else { return }
                    if self.lastHotkeysEnabled != self.settings.enableGlobalHotkeys {
                        self.lastHotkeysEnabled = self.settings.enableGlobalHotkeys
                        GlobalHotKeyManager.shared.setEnabled(self.settings.enableGlobalHotkeys)
                    }
                    let visibilityJustEnabled = (self.lastShowFloatingWindow == false) && self.settings.showFloatingWindow
                    let appearanceChanged = self.lastClickThroughLocked != self.settings.clickThroughLocked
                        || self.lastShowFloatingWindow != self.settings.showFloatingWindow
                        || self.lastAutoHideWhenPaused != self.settings.autoHideWhenPaused
                    if appearanceChanged {
                        self.lastClickThroughLocked = self.settings.clickThroughLocked
                        self.lastShowFloatingWindow = self.settings.showFloatingWindow
                        self.lastAutoHideWhenPaused = self.settings.autoHideWhenPaused
                        self.panelController.syncAppearance(
                            settings: self.settings,
                            track: self.musicMonitor.currentTrack,
                            visibilityJustEnabled: visibilityJustEnabled
                        )
                    }
                }
            }
            .store(in: &cancellables)

        musicMonitor.$currentTrack
            .receive(on: RunLoop.main)
            .sink { [weak self] track in
                guard let self else { return }
                self.panelController.updateAutoHideState(track: track, settings: self.settings)
            }
            .store(in: &cancellables)
    }

    func openSettingsWindow() {
        if let settingsWindow {
            NSApp.activate(ignoringOtherApps: true)
            settingsWindow.makeKeyAndOrderFront(nil)
            return
        }

        let view = SettingsView(settings: settings, coordinator: coordinator, vm: settingsVM, updater: updater)
        let hosting = NSHostingController(rootView: view)
        let window = NSWindow(contentViewController: hosting)
        window.title = settingsVM.currentPaneTitle
        // macOS Settings HIG: dim/disable minimize & maximize buttons
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.center()

        settingsTabCancellable?.cancel()
        settingsTabCancellable = settingsVM.$selectedTab
            .receive(on: RunLoop.main)
            .sink { [weak window, weak settingsVM] _ in
                if let title = settingsVM?.currentPaneTitle {
                    window?.title = title
                }
            }

        if let oldObs = settingsCloseObserver {
            NotificationCenter.default.removeObserver(oldObs)
        }
        settingsCloseObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification,
            object: window,
            queue: .main
        ) { [weak self, weak window] _ in
            DispatchQueue.main.async {
                self?.handleSettingsWindowClosed(window)
            }
        }

        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        self.settingsWindow = window
    }

    private func handleSettingsWindowClosed(_ closingWindow: NSWindow?) {
        guard settingsWindow != nil, settingsWindow === closingWindow else { return }
        settingsTabCancellable?.cancel()
        settingsTabCancellable = nil
        if let obs = settingsCloseObserver {
            NotificationCenter.default.removeObserver(obs)
            settingsCloseObserver = nil
        }
        settingsWindow = nil
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { @MainActor in
            AppContainer.shared.startAfterLaunch()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated {
            GlobalHotKeyManager.shared.unregister()
        }
    }
}

@main
struct AppleMusicLyricsTranslatorApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @ObservedObject private var container = AppContainer.shared

    var body: some Scene {
        MenuBarExtra {
            MenuBarView(
                coordinator: container.coordinator,
                settings: container.settings,
                updater: container.updater,
                onOpenSettings: {
                    container.openSettingsWindow()
                }
            )
        } label: {
            MenuBarLabelView(coordinator: container.coordinator, settings: container.settings)
        }
        .menuBarExtraStyle(.window)
    }
}

private struct MenuBarLabelView: View {
    @ObservedObject var coordinator: LyricsCoordinator
    @ObservedObject var settings: AppSettings

    private var displayLabel: String? {
        guard !coordinator.track.isEmpty else { return nil }
        guard settings.showMenuBarLyrics,
              !coordinator.lines.isEmpty,
              coordinator.activeInterlude == nil,
              coordinator.activeLineIndex >= 0,
              coordinator.activeLineIndex < coordinator.lines.count else {
            return Self.truncate(coordinator.track.name, maxChars: 22)
        }
        let line = coordinator.lines[coordinator.activeLineIndex]
        let orig = line.original.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !orig.isEmpty else {
            return Self.truncate(coordinator.track.name, maxChars: 22)
        }
        if settings.showTranslation,
           let zh = line.translation?.trimmingCharacters(in: .whitespacesAndNewlines),
           !zh.isEmpty, zh != orig {
            return Self.truncate("\(orig) · \(zh)", maxChars: 30)
        }
        return Self.truncate(orig, maxChars: 26)
    }

    private static func truncate(_ text: String, maxChars: Int) -> String {
        guard text.count > maxChars else { return text }
        return String(text.prefix(maxChars - 1)) + "…"
    }

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "music.note.tv")
            if let label = displayLabel {
                Text(label)
                    .lineLimit(1)
            }
        }
    }
}
