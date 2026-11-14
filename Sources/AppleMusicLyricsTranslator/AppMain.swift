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
    private var settingsCancellable: AnyCancellable?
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

        settingsCancellable = settings.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self else { return }
                DispatchQueue.main.async {
                    self.panelController.syncAppearance(settings: self.settings)
                }
            }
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
        window.title = "Apple Music 日语歌词翻译 — 设置"
        window.styleMask = [.titled, .closable, .miniaturizable]
        window.isReleasedWhenClosed = false
        window.center()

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
