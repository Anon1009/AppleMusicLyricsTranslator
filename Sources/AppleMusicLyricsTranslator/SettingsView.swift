import SwiftUI

@MainActor
final class SettingsViewModel: ObservableObject {
    @Published var selectedTab = 0
    @Published var testStatus: String = ""
    @Published var isTesting = false
    @Published var cacheSummary: String = "计算中…"

    @Published var searchQuery: String = ""
    @Published var searchResults: [LyricSearchCandidate] = []
    @Published var isSearching = false
    @Published var pastedLRC: String = ""
}

struct SettingsView: View {
    @ObservedObject var settings: AppSettings
    @ObservedObject var coordinator: LyricsCoordinator
    @ObservedObject var vm: SettingsViewModel

    var body: some View {
        TabView(selection: $vm.selectedTab) {
            translationTab
                .tabItem { Label("翻译引擎", systemImage: "sparkles") }
                .tag(0)

            displayTab
                .tabItem { Label("浮窗外观", systemImage: "text.bubble") }
                .tag(1)

            manualLyricsTab
                .tabItem { Label("搜词 / 导入", systemImage: "magnifyingglass") }
                .tag(2)
        }
        .padding(18)
        .frame(width: 560, height: 470)
        .onAppear {
            refreshCacheStats()
            if vm.searchQuery.isEmpty && !coordinator.track.isEmpty {
                vm.searchQuery = "\(coordinator.track.name) \(coordinator.track.artist)"
            }
        }
    }

    private var translationTab: some View {
        Form {
            Section("模型提供方") {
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
                    SecureField("API Key（仅当前用户可读本地保存）", text: $settings.apiKey)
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

                Toggle("优先使用网易云自带译文（缺失时再调用 AI）", isOn: $settings.preferBuiltInTranslation)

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
                            await LyricsCache.shared.clearAll()
                            refreshCacheStats()
                        }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private var displayTab: some View {
        Form {
            Section("显示与交互") {
                Toggle("显示桌面悬浮歌词", isOn: $settings.showFloatingWindow)
                Toggle("暂停或退出音乐 5 秒后自动隐藏", isOn: $settings.autoHideWhenPaused)
                Toggle("锁定浮窗（鼠标点击穿透）", isOn: $settings.clickThroughLocked)
                Toggle("启用全局快捷键（⌘⇧L 显隐 / ⌘⇧K 切换穿透）", isOn: $settings.enableGlobalHotkeys)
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
        }
        .formStyle(.grouped)
    }

    private var manualLyricsTab: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                TextField("输入歌名或歌手搜索 LRC 歌词", text: $vm.searchQuery)
                    .textFieldStyle(.roundedBorder)
                Button("搜索") {
                    performManualSearch()
                }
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
                                source: item.source
                            )
                        }
                        .controlSize(.small)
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
                Spacer()
                Button("应用粘贴歌词") {
                    coordinator.applyManualLyrics(rawText: vm.pastedLRC, source: .manual)
                }
                .disabled(vm.pastedLRC.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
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
                vm.testStatus = error.localizedDescription
            }
            vm.isTesting = false
        }
    }

    private func performManualSearch() {
        vm.isSearching = true
        let q = vm.searchQuery
        Task {
            vm.searchResults = await LyricsFetcher.searchCandidates(query: q)
            vm.isSearching = false
        }
    }

    private func refreshCacheStats() {
        Task {
            let stats = await LyricsCache.shared.stats()
            let kb = Double(stats.bytes) / 1024.0
            vm.cacheSummary = String(format: "%d 首 (%.1f KB)", stats.count, kb)
        }
    }
}
