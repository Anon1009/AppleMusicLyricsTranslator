import SwiftUI

@MainActor
final class SettingsViewModel: ObservableObject {
    @Published var selectedTab: Int {
        didSet {
            UserDefaults.standard.set(selectedTab, forKey: "settingsSelectedTab")
        }
    }
    @Published var testStatus: String = ""
    @Published var isTesting = false
    @Published var appleMusicTestStatus: String = ""
    @Published var isTestingAppleMusic = false
    @Published var cacheSummary: String = "计算中…"

    @Published var searchQuery: String = ""
    @Published var searchResults: [LyricSearchCandidate] = []
    @Published var isSearching = false
    @Published var hasSearched = false
    @Published var pastedLRC: String = ""

    init() {
        let saved = UserDefaults.standard.integer(forKey: "settingsSelectedTab")
        self.selectedTab = (0...2).contains(saved) ? saved : 0
    }

    var currentPaneTitle: String {
        switch selectedTab {
        case 0: return "翻译引擎"
        case 1: return "浮窗外观"
        case 2: return "搜词 / 导入"
        default: return "设置"
        }
    }
}

struct SettingsView: View {
    @ObservedObject var settings: AppSettings
    let coordinator: LyricsCoordinator
    @ObservedObject var vm: SettingsViewModel
    @ObservedObject var updater: AppUpdater

    var body: some View {
        TabView(selection: $vm.selectedTab) {
            translationTab
                .tabItem { Label("翻译引擎", systemImage: "sparkles") }
                .tag(0)

            displayTab
                .tabItem { Label("浮窗外观", systemImage: "text.bubble") }
                .tag(1)

            ManualLyricsTabView(coordinator: coordinator, vm: vm)
                .tabItem { Label("搜词 / 导入", systemImage: "magnifyingglass") }
                .tag(2)
        }
        .padding(18)
        .frame(width: 560, height: 540)
        .onAppear {
            refreshCacheStats()
            if vm.searchQuery.isEmpty && !coordinator.track.isEmpty {
                vm.searchQuery = "\(coordinator.track.name) \(coordinator.track.artist)"
            }
        }
    }

    private var translationTab: some View {
        Form {
            Section {
                Picker("预设服务", selection: Binding(
                    get: { settings.providerPreset },
                    set: { settings.applyPreset($0) }
                )) {
                    ForEach(LLMProviderPreset.allCases) { preset in
                        Text(preset.rawValue).tag(preset)
                    }
                }

                TextField("Base URL", text: $settings.apiBaseURL)
                TextField("Model 名称", text: $settings.modelName)

                if settings.providerPreset.requiresAPIKey {
                    SecureField("API Key", text: $settings.apiKey)
                }

                HStack {
                    Button {
                        runConnectionTest()
                    } label: {
                        if vm.isTesting {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("测试连接")
                        }
                    }
                    .disabled(vm.isTesting)

                    if !vm.testStatus.isEmpty {
                        Text(vm.testStatus)
                            .font(.caption)
                            .foregroundColor(vm.testStatus.contains("成功") ? .green : .red)
                            .lineLimit(2)
                    }
                }
            } header: {
                Text("模型提供方")
            } footer: {
                if settings.providerPreset.requiresAPIKey {
                    Text("密钥按服务和地址分开保存，仅用于对应接口。自定义接口需重新填写密钥。")
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
            }

            Section("歌词源与翻译策略") {
                Picker("首选歌词源", selection: Binding(
                    get: { settings.preferredLyricsSource },
                    set: { settings.preferredLyricsSource = $0 }
                )) {
                    ForEach(PreferredLyricsSource.allCases) { source in
                        Text(source.rawValue).tag(source)
                    }
                }

                Toggle("优先使用网易云 / QQ 音乐自带译文（缺失时再调用 AI）", isOn: $settings.preferBuiltInTranslation)

                Picker("自动翻译范围", selection: Binding(
                    get: { settings.translationScope },
                    set: { settings.translationScope = $0 }
                )) {
                    ForEach(TranslationLanguageScope.allCases) { scope in
                        Text(scope.rawValue).tag(scope)
                    }
                }

                HStack {
                    Text("本地歌词缓存：\(vm.cacheSummary)")
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                    Button("清空缓存") {
                        Task {
                            await coordinator.clearCaches()
                            refreshCacheStats()
                        }
                    }
                }
            }

            Section {
                SecureField("Media-User-Token（可选）", text: $settings.appleMusicMediaUserToken)
                HStack {
                    Button {
                        runAppleMusicTokenTest()
                    } label: {
                        if vm.isTestingAppleMusic {
                            ProgressView().controlSize(.small)
                        } else {
                            Text("测试并刷新当前歌词")
                        }
                    }
                    .disabled(vm.isTestingAppleMusic || settings.appleMusicMediaUserToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                    if !vm.appleMusicTestStatus.isEmpty {
                        Text(vm.appleMusicTestStatus)
                            .font(.caption)
                            .foregroundColor(vm.appleMusicTestStatus.contains("成功") ? .green : .red)
                            .lineLimit(2)
                    }
                }
            } header: {
                Text("Apple Music 官方逐字歌词")
            } footer: {
                Text("在浏览器登录 music.apple.com 后，从开发者工具 Cookies 中复制 media-user-token 粘贴到此处，即可优先获取官方 TTML 逐字流光；仅以 0600 权限保存在本机。")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    private var displayTab: some View {
        Form {
            Section("显示与交互") {
                Toggle("显示桌面悬浮歌词", isOn: $settings.showFloatingWindow)
                Toggle("在顶部菜单栏显示实时迷你歌词", isOn: $settings.showMenuBarLyrics)
                Toggle("暂停或退出音乐 5 秒后自动隐藏", isOn: $settings.autoHideWhenPaused)
                Toggle("锁定浮窗（鼠标点击穿透）", isOn: $settings.clickThroughLocked)
                Toggle("启用全局快捷键（⌘⇧L 显隐 / ⌘⇧K 穿透 / ⌃⌥[ ] 微调时间轴）", isOn: $settings.enableGlobalHotkeys)
                Toggle("封面下方显示播放控制按钮（上一首 / 播放暂停 / 下一首）", isOn: $settings.showPlaybackControls)
                Toggle("显示中文翻译", isOn: $settings.showTranslation)

                Picker("注音模式", selection: Binding(
                    get: { settings.readingMode },
                    set: { settings.readingMode = $0 }
                )) {
                    ForEach(ReadingMode.allCases) { mode in
                        Text(mode.rawValue).tag(mode)
                    }
                }
            }

            Section("字体与背景") {
                HStack {
                    Text("字体大小：\(Int(settings.fontSize)) pt")
                    Slider(value: $settings.fontSize, in: 13...30, step: 1)
                }
                HStack {
                    Text("背景不透明度：\(Int(settings.backgroundOpacity * 100))%")
                    Slider(value: $settings.backgroundOpacity, in: 0.2...0.95, step: 0.05)
                }
                Text("提示：直接拖拽浮窗任意位置可移动，拖拽四边或四角可自由调整尺寸并自动适配歌词行数；点击某句歌词可直接跳转播放进度。")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }

            Section("软件更新") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("当前版本：v\(updater.currentVersion)")
                        switch updater.state {
                        case .idle:
                            Text("支持从 GitHub Releases 自动拉取增量补丁并原地替换重启")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        case .checking:
                            Text("正在检查 GitHub 最新版本…")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        case .upToDate(let ver):
                            Text("已是最新版本 v\(ver)")
                                .font(.caption)
                                .foregroundColor(.green)
                        case .available(let plan):
                            Text("发现新版本 v\(plan.remoteVersion)（\(plan.summaryBadge)）")
                                .font(.caption)
                                .foregroundColor(.accentColor)
                        case .working(let msg):
                            Text(msg)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        case .error(let msg):
                            Text(msg)
                                .font(.caption)
                                .foregroundColor(.red)
                        }
                    }
                    Spacer()
                    if case .available = updater.state {
                        Button("立即增量更新") {
                            updater.installAvailableUpdate()
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(updater.isBusy)
                    } else {
                        Button(updater.isBusy ? "处理中…" : "检查更新") {
                            updater.checkForUpdates()
                        }
                        .disabled(updater.isBusy)
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func runConnectionTest() {
        vm.isTesting = true
        vm.testStatus = ""
        let config = LyricsTranslator.ProviderConfig(
            preset: settings.providerPreset,
            baseURL: settings.apiBaseURL,
            model: settings.modelName,
            apiKey: settings.apiKey
        )
        Task {
            do {
                let msg = try await LyricsTranslator.testConnection(config: config)
                vm.testStatus = msg
            } catch {
                vm.testStatus = LyricsTranslator.sanitizeErrorDescription(error.localizedDescription)
            }
            vm.isTesting = false
        }
    }

    private func runAppleMusicTokenTest() {
        vm.isTestingAppleMusic = true
        vm.appleMusicTestStatus = ""
        let token = settings.appleMusicMediaUserToken
        Task {
            do {
                let msg = try await LyricsFetcher.testAppleMusicToken(token)
                vm.appleMusicTestStatus = msg
                coordinator.reloadCurrentTrackLyrics()
            } catch {
                vm.appleMusicTestStatus = error.localizedDescription
            }
            vm.isTestingAppleMusic = false
        }
    }

    private func refreshCacheStats() {
        Task {
            let stats = await LyricsCache.shared.stats()
            let kb = Double(stats.bytes) / 1024.0
            vm.cacheSummary = String(format: "%d 个条目 (%.1f KB)", stats.count, kb)
        }
    }
}

/// Isolated subview for Tab 2 so playback lyric ticks (`coordinator.activeLineIndex`)
/// NEVER invalidate Tabs 0 & 1 while editing settings or dragging sliders.
private struct ManualLyricsTabView: View {
    @ObservedObject var coordinator: LyricsCoordinator
    @ObservedObject var vm: SettingsViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                TextField("输入歌名或歌手搜索 LRC 歌词", text: $vm.searchQuery)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit {
                        if !vm.isSearching && !vm.searchQuery.trimmingCharacters(in: .whitespaces).isEmpty {
                            performManualSearch()
                        }
                    }
                Button("搜索") {
                    performManualSearch()
                }
                .buttonStyle(.borderedProminent)
                .disabled(vm.isSearching || vm.searchQuery.trimmingCharacters(in: .whitespaces).isEmpty)

                if coordinator.hasManualOverride {
                    Button("恢复自动匹配") {
                        coordinator.clearManualLyricsOverride()
                    }
                    .controlSize(.small)
                }
            }

            if vm.isSearching {
                ProgressView("正在检索网易云音乐与 LRCLIB 歌词…")
                    .controlSize(.small)
            } else if vm.hasSearched && vm.searchResults.isEmpty {
                Text("未找到匹配的歌词，请尝试简化歌名或使用外语原名重试。")
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .padding(.vertical, 6)
            }

            if !vm.searchResults.isEmpty {
                List(vm.searchResults) { item in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(item.title) — \(item.artist)")
                                .font(.system(size: 12, weight: .semibold))
                            let transBadge = item.hasBuiltInTranslation ? " · 自带译文" : ""
                            Text("\(item.source.rawValue) · \(item.isSynced ? "时间轴" : "纯文本")\(transBadge) · \(item.album)")
                                .font(.system(size: 11))
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Button("使用此歌词") {
                            coordinator.applyManualLyrics(
                                rawText: item.rawText,
                                translatedRawText: item.translatedRawText,
                                romajiRawText: item.romajiRawText,
                                yrcRawText: item.yrcRawText,
                                source: item.source
                            )
                        }
                        .controlSize(.small)
                        .disabled(coordinator.track.isEmpty)
                    }
                }
                .frame(height: 165)
                .clipShape(RoundedRectangle(cornerRadius: 8))
            }

            Text("或直接粘贴 LRC / 文本歌词到下方并应用到当前曲目（会自动记住该曲目的自定义歌词）：")
                .font(.caption)
                .foregroundColor(.secondary)

            TextEditor(text: $vm.pastedLRC)
                .font(.system(.caption, design: .monospaced))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25)))

            HStack {
                Button("导出当前双语 LRC…") {
                    coordinator.exportCurrentBilingualLRC()
                }
                .disabled(coordinator.lines.isEmpty)

                Spacer()
                Button("应用粘贴歌词") {
                    coordinator.applyManualLyrics(rawText: vm.pastedLRC, source: .manual)
                }
                .buttonStyle(.borderedProminent)
                .disabled(coordinator.track.isEmpty || vm.pastedLRC.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private func performManualSearch() {
        vm.isSearching = true
        vm.hasSearched = true
        let q = vm.searchQuery
        Task {
            vm.searchResults = await LyricsFetcher.searchCandidates(query: q)
            vm.isSearching = false
        }
    }
}
