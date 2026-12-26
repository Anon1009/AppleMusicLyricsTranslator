import SwiftUI

struct MenuBarView: View {
    @ObservedObject var coordinator: LyricsCoordinator
    @ObservedObject var settings: AppSettings
    let onOpenSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Current Track Header
            VStack(alignment: .leading, spacing: 3) {
                if coordinator.track.isEmpty {
                    Text("Apple Music / Spotify 未播放")
                        .font(.headline)
                    Text("播放外语歌曲时将自动匹配并翻译歌词")
                        .font(.caption)
                        .foregroundColor(.secondary)
                } else {
                    Text(coordinator.track.name)
                        .font(.headline)
                        .lineLimit(1)
                    let playerTag = coordinator.track.player == .none ? "" : "[\(coordinator.track.player.rawValue)] "
                    Text("\(playerTag)\(coordinator.track.artist) · \(coordinator.track.album)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Text(coordinator.status.badgeText)
                    .font(.caption2)
                    .foregroundColor(.accentColor)
                    .lineLimit(2)
            }

            Divider()

            // Quick Toggles
            Toggle("显示桌面悬浮歌词 (⌘⇧L)", isOn: $settings.showFloatingWindow)
            Toggle("菜单栏显示实时歌词", isOn: $settings.showMenuBarLyrics)
            Toggle("锁定浮窗穿透 (⌘⇧K)", isOn: $settings.clickThroughLocked)
            Toggle("显示中文翻译", isOn: $settings.showTranslation)

            HStack {
                Text("注音")
                    .font(.subheadline)
                Spacer()
                Picker("", selection: Binding(
                    get: { settings.readingMode },
                    set: { settings.readingMode = $0 }
                )) {
                    ForEach(ReadingMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
                .labelsHidden()
                .frame(width: 145)
            }

            // Time offset controls (persisted per track)
            HStack(spacing: 6) {
                Text("时间轴偏移")
                    .font(.subheadline)
                Spacer()
                Button("-0.2s") { coordinator.adjustOffset(by: -0.2) }
                    .controlSize(.small)
                    .disabled(coordinator.lines.isEmpty)
                    .help("歌词延后 0.2 秒 (⌃⌥[)")
                Button(String(format: "%+.1fs", coordinator.timeOffset)) {
                    coordinator.resetOffset()
                }
                .controlSize(.small)
                .disabled(coordinator.lines.isEmpty || coordinator.timeOffset == 0)
                .help("点击重置为 0.0s (⌃⌥0，按歌曲自动记住)")
                Button("+0.2s") { coordinator.adjustOffset(by: 0.2) }
                    .controlSize(.small)
                    .disabled(coordinator.lines.isEmpty)
                    .help("歌词提前 0.2 秒 (⌃⌥])")
            }

            if coordinator.hasManualOverride {
                Button("恢复自动匹配歌词") {
                    coordinator.clearManualLyricsOverride()
                }
                .controlSize(.small)
            }

            Divider()

            // Actions
            HStack {
                Button("AI 重译") {
                    coordinator.retranslateCurrentTrack()
                }
                .disabled(coordinator.track.isEmpty)

                Button("导出 LRC") {
                    coordinator.exportCurrentBilingualLRC()
                }
                .disabled(coordinator.lines.isEmpty)

                Spacer()

                Button("设置 / 搜词…") {
                    onOpenSettings()
                }
                .keyboardShortcut(",", modifiers: .command)

                Button("退出") {
                    NSApplication.shared.terminate(nil)
                }
            }
        }
        .padding(14)
        .frame(width: 310)
    }
}
