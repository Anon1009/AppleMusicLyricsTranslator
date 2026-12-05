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

    private var settingsWindow: NSWindow?
    private var cancellables = Set<AnyCancellable>()
    private var didSetup = false

    private init() {
        self.coordinator = LyricsCoordinator(musicMonitor: musicMonitor, settings: settings)
    }

    func startAfterLaunch() {
        guard !didSetup else { return }
        didSetup = true

        NSApplication.shared.setActivationPolicy(.accessory)
        musicMonitor.start()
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
        hotkeys.setEnabled(settings.enableGlobalHotkeys)

        settings.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                DispatchQueue.main.async {
                    GlobalHotKeyManager.shared.setEnabled(self.settings.enableGlobalHotkeys)
                    self.panelController.syncAppearance(
                        settings: self.settings,
                        track: self.musicMonitor.currentTrack
                    )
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

        let view = SettingsView(settings: settings, coordinator: coordinator, vm: settingsVM)
        let hosting = NSHostingController(rootView: view)
        let window = NSWindow(contentViewController: hosting)
        window.title = settingsVM.currentPaneTitle
        // macOS Settings HIG: dim/disable minimize & maximize buttons
        window.styleMask = [.titled, .closable]
        window.isReleasedWhenClosed = false
        window.center()

        settingsVM.$selectedTab
            .receive(on: RunLoop.main)
            .sink { [weak window, weak settingsVM] _ in
                if let title = settingsVM?.currentPaneTitle {
                    window?.title = title
                }
            }
            .store(in: &cancellables)

        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        self.settingsWindow = window
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { @MainActor in
            AppContainer.shared.startAfterLaunch()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        Task { @MainActor in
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
                onOpenSettings: {
                    container.openSettingsWindow()
                }
            )
        } label: {
            MenuBarLabelView(coordinator: container.coordinator)
        }
        .menuBarExtraStyle(.window)
    }
}

private struct MenuBarLabelView: View {
    @ObservedObject var coordinator: LyricsCoordinator

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "music.note.tv")
            if !coordinator.track.isEmpty {
                Text(coordinator.track.name)
                    .lineLimit(1)
            }
        }
    }
}
