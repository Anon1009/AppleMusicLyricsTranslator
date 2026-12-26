import Foundation
import AppKit
import Combine

@MainActor
final class LyricsCoordinator: ObservableObject {
    @Published private(set) var track: TrackInfo = .idle
    @Published private(set) var lines: [LyricLine] = []
    @Published private(set) var activeLineIndex: Int = 0
    @Published private(set) var activeInterlude: LyricInterlude? = nil
    @Published private(set) var isSynced: Bool = false
    @Published private(set) var songLanguage: SongLanguage = .other
    @Published private(set) var status: LyricsStatus = .waitingForMusic
    @Published private(set) var hasManualOverride: Bool = false
    @Published var timeOffset: TimeInterval = 0.0

    var isJapaneseTrack: Bool { songLanguage.isJapanese }

    let musicMonitor: MusicMonitor
    let settings: AppSettings

    private var cancellables = Set<AnyCancellable>()
    private var activeFetchTask: Task<Void, Never>?
    private var activeLoadTask: Task<Void, Never>?
    private var amllUpgradeTask: Task<Void, Never>?
    private var prefetchTask: Task<Void, Never>?
    private var fetchGeneration: UInt64 = 0
    private var pipelineGeneration: UInt64 = 0
    private var lastReadingMode: ReadingMode
    private var loadedTrackKey: String = ""
    private var prefetchedBatchSignature: String = ""
    private var prefetchedLyricsMap: [String: FetchedLyrics] = [:]
    private var prefetchedLyricsOrder: [String] = []
    private var currentRawLyrics: String = ""
    private var currentTranslatedRawLyrics: String?
    private var currentRomajiRawLyrics: String?
    private var currentYrcRawLyrics: String?
    private var currentSource: LyricsSource = .lrclib
    private var currentTrackPrefs = TrackPreferences()

    init(musicMonitor: MusicMonitor, settings: AppSettings) {
        self.musicMonitor = musicMonitor
        self.settings = settings
        self.lastReadingMode = settings.readingMode

        musicMonitor.$currentTrack
            .sink { [weak self] newTrack in
                self?.handleTrackUpdate(newTrack)
            }
            .store(in: &cancellables)

        musicMonitor.$upcomingTracks
            .sink { [weak self] upcoming in
                guard let self, !upcoming.isEmpty else { return }
                self.prefetchUpcomingTracks(upcoming)
            }
            .store(in: &cancellables)

        musicMonitor.$permissionErrorMessage
            .sink { [weak self] msg in
                if let msg {
                    self?.status = .permissionDenied(msg)
                }
            }
            .store(in: &cancellables)

        musicMonitor.positionPublisher
            .sink { [weak self] pos in
                self?.updateActiveLine(position: pos)
            }
            .store(in: &cancellables)

        settings.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    let currentMode = self.settings.readingMode
                    guard currentMode != self.lastReadingMode else { return }
                    self.lastReadingMode = currentMode
                    if currentMode != .none, self.songLanguage == .japanese, !self.lines.isEmpty {
                        let filled = self.fillReadingsIfNeeded(self.lines, language: .japanese, mode: currentMode)
                        if filled != self.lines {
                            self.lines = filled
                        }
                    }
                }
            }
            .store(in: &cancellables)
    }

    private func fillReadingsIfNeeded(
        _ input: [LyricLine],
        language: SongLanguage,
        mode: ReadingMode? = nil
    ) -> [LyricLine] {
        guard language == .japanese else { return input }
        let activeMode = mode ?? settings.readingMode
        switch activeMode {
        case .none:
            return input
        case .kana:
            return LRCParser.fillMissingJapaneseReadings(in: input, includeKana: true, includeRomaji: false)
        case .romaji:
            return LRCParser.fillMissingJapaneseReadings(in: input, includeKana: false, includeRomaji: true)
        case .both:
            return LRCParser.fillMissingJapaneseReadings(in: input, includeKana: true, includeRomaji: true)
        }
    }

    func adjustOffset(by delta: TimeInterval) {
        timeOffset = max(-10.0, min(10.0, ((timeOffset + delta) * 10).rounded() / 10))
        updateActiveLine(position: musicMonitor.interpolatedPosition)
        persistCurrentTrackPrefs()
    }

    func resetOffset() {
        timeOffset = 0.0
        updateActiveLine(position: musicMonitor.interpolatedPosition)
        persistCurrentTrackPrefs()
    }

    func seekToLine(_ line: LyricLine) {
        guard isSynced else { return }
        // Compensate for current timeOffset so clicking a line lands right on that line
        let targetPos = max(0, line.time - timeOffset)
        musicMonitor.seek(to: targetPos)
        updateActiveLine(position: targetPos)
    }

    func retranslateCurrentTrack() {
        guard !track.isEmpty else { return }
        if !currentRawLyrics.isEmpty {
            activeFetchTask?.cancel()
            fetchGeneration &+= 1
            let cleanLines = lines.map {
                LyricLine(
                    id: $0.id,
                    time: $0.time,
                    lineDuration: $0.lineDuration,
                    original: $0.original,
                    words: $0.words
                )
            }
            let fetched = FetchedLyrics(
                rawText: currentRawLyrics,
                translatedRawText: currentTranslatedRawLyrics,
                romajiRawText: currentRomajiRawLyrics,
                yrcRawText: currentYrcRawLyrics,
                source: currentSource,
                isSynced: isSynced,
                hasBuiltInTranslation: false,
                lines: cleanLines
            )
            startTranslationPipeline(track: track, fetched: fetched, forceRetranslate: true)
        } else {
            loadedTrackKey = ""
            loadLyrics(for: track, forceRetranslate: true)
        }
    }

    func applyManualLyrics(
        rawText: String,
        translatedRawText: String? = nil,
        romajiRawText: String? = nil,
        yrcRawText: String? = nil,
        source: LyricsSource = .manual
    ) {
        let parsed = LRCParser.parse(rawText)
        guard !parsed.lines.isEmpty else { return }
        activeFetchTask?.cancel()
        fetchGeneration &+= 1
        let merged = LRCParser.mergeAnnotations(
            into: parsed.lines,
            translatedLRC: translatedRawText,
            romajiLRC: romajiRawText,
            yrcLRC: yrcRawText
        )
        let fetched = FetchedLyrics(
            rawText: rawText,
            translatedRawText: translatedRawText,
            romajiRawText: romajiRawText,
            yrcRawText: yrcRawText,
            source: source,
            isSynced: parsed.isSynced,
            hasBuiltInTranslation: merged.hasTranslation,
            lines: merged.lines
        )

        currentTrackPrefs.manualRawLyrics = rawText
        currentTrackPrefs.manualTranslatedLyrics = translatedRawText
        currentTrackPrefs.manualRomajiLyrics = romajiRawText
        currentTrackPrefs.manualYrcLyrics = yrcRawText
        currentTrackPrefs.manualSource = source
        hasManualOverride = true
        persistCurrentTrackPrefs()

        startTranslationPipeline(track: track, fetched: fetched, forceRetranslate: false)
    }

    func exportCurrentBilingualLRC() {
        guard !lines.isEmpty else { return }
        let content = LRCParser.exportBilingualLRC(
            lines: lines,
            track: track,
            timeOffset: timeOffset,
            readingMode: settings.readingMode,
            isJapaneseTrack: isJapaneseTrack,
            includeTranslation: settings.showTranslation
        )
        let panel = NSSavePanel()
        panel.title = "导出双语 LRC 歌词"
        let rawName = track.isEmpty ? "lyrics" : "\(track.name) - \(track.artist)"
        let safeName = rawName
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        panel.nameFieldStringValue = "\(safeName.isEmpty ? "lyrics" : safeName).lrc"
        panel.canCreateDirectories = true
        NSApp.activate(ignoringOtherApps: true)
        if panel.runModal() == .OK, let url = panel.url {
            try? content.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    func clearManualLyricsOverride() {
        guard !track.isEmpty else { return }
        currentTrackPrefs.manualRawLyrics = nil
        currentTrackPrefs.manualTranslatedLyrics = nil
        currentTrackPrefs.manualRomajiLyrics = nil
        currentTrackPrefs.manualYrcLyrics = nil
        currentTrackPrefs.manualSource = nil
        hasManualOverride = false
        persistCurrentTrackPrefs()
        loadLyrics(for: track, forceRetranslate: false)
    }

    func reloadCurrentTrackLyrics() {
        guard !track.isEmpty else { return }
        prefetchedLyricsMap.removeAll()
        prefetchedLyricsOrder.removeAll()
        prefetchedBatchSignature = ""
        loadLyrics(for: track, forceRetranslate: false)
    }

    private func persistCurrentTrackPrefs() {
        guard !track.isEmpty else { return }
        currentTrackPrefs.timeOffset = timeOffset
        let prefsToSave = currentTrackPrefs
        let key = track.trackKey
        Task {
            await LyricsCache.shared.saveTrackPreferences(prefsToSave, trackKey: key)
        }
    }

    private func handleTrackUpdate(_ newTrack: TrackInfo) {
        if track != newTrack {
            track = newTrack
        }
        if let permError = musicMonitor.permissionErrorMessage {
            status = .permissionDenied(permError)
            return
        }

        guard newTrack.isRunning, !newTrack.isEmpty else {
            activeFetchTask?.cancel()
            activeLoadTask?.cancel()
            amllUpgradeTask?.cancel()
            prefetchTask?.cancel()
            fetchGeneration &+= 1
            pipelineGeneration &+= 1
            loadedTrackKey = ""
            prefetchedBatchSignature = ""
            lines = []
            activeInterlude = nil
            currentRawLyrics = ""
            currentTranslatedRawLyrics = nil
            currentRomajiRawLyrics = nil
            currentYrcRawLyrics = nil
            hasManualOverride = false
            status = .waitingForMusic
            return
        }

        if newTrack.trackKey != loadedTrackKey {
            loadedTrackKey = newTrack.trackKey
            loadLyrics(for: newTrack, forceRetranslate: false)
        } else if !newTrack.embeddedLyrics.isEmpty,
                  currentRawLyrics.isEmpty,
                  case .notFound = status {
            // Local Apple Music file embedded lyrics arrived from AppleScript poll after instant playerInfo notification
            loadLyrics(for: newTrack, forceRetranslate: false)
        }
    }

    private func loadLyrics(for track: TrackInfo, forceRetranslate: Bool) {
        activeFetchTask?.cancel()
        activeLoadTask?.cancel()
        amllUpgradeTask?.cancel()
        fetchGeneration &+= 1
        pipelineGeneration &+= 1
        let currentFetchGen = fetchGeneration
        lines = []
        activeLineIndex = 0
        activeInterlude = nil
        currentRawLyrics = ""
        currentTranslatedRawLyrics = nil
        currentRomajiRawLyrics = nil
        currentYrcRawLyrics = nil
        hasManualOverride = false
        timeOffset = 0.0
        status = .fetchingLyrics

        let targetKey = track.trackKey
        let preferredSource = settings.preferredLyricsSource
        let preferBuiltIn = settings.preferBuiltInTranslation
        let appleMusicToken = settings.appleMusicMediaUserToken
        let hasAMToken = !appleMusicToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let providerConfig = LyricsTranslator.ProviderConfig(
            preset: settings.providerPreset,
            baseURL: settings.apiBaseURL,
            model: settings.modelName,
            apiKey: settings.apiKey
        )

        // 0ms synchronous fast path: render prefetched lyrics immediately on the same RunLoop turn
        // before even touching disk for TrackPreferences.
        let instantPreloaded = forceRetranslate ? nil : prefetchedLyricsMap[targetKey]
        if let instantPreloaded {
            self.startTranslationPipeline(track: track, fetched: instantPreloaded, forceRetranslate: false)
        }

        @MainActor
        final class StreamDisplayState {
            var rawText: String?
            var source: LyricsSource?
            var hasTrans = false
            var hasWords = false
        }
        let streamState = StreamDisplayState()

        activeFetchTask = Task { [weak self] in
            guard let self else { return }
            let prefs = await LyricsCache.shared.loadTrackPreferences(trackKey: targetKey)
            if Task.isCancelled || self.loadedTrackKey != targetKey || self.fetchGeneration != currentFetchGen { return }

            self.currentTrackPrefs = prefs
            if abs(self.timeOffset - prefs.timeOffset) > 0.001 {
                self.timeOffset = prefs.timeOffset
                self.updateActiveLine(position: self.musicMonitor.interpolatedPosition)
            }

            // Use persisted manual lyrics if the user chose a custom version for this track
            if let manualRaw = prefs.manualRawLyrics, !manualRaw.isEmpty {
                let parsed = LRCParser.parse(manualRaw)
                if !parsed.lines.isEmpty {
                    let merged = LRCParser.mergeAnnotations(
                        into: parsed.lines,
                        translatedLRC: prefs.manualTranslatedLyrics,
                        romajiLRC: prefs.manualRomajiLyrics,
                        yrcLRC: prefs.manualYrcLyrics
                    )
                    let fetched = FetchedLyrics(
                        rawText: manualRaw,
                        translatedRawText: prefs.manualTranslatedLyrics,
                        romajiRawText: prefs.manualRomajiLyrics,
                        yrcRawText: prefs.manualYrcLyrics,
                        source: prefs.manualSource ?? .manual,
                        isSynced: parsed.isSynced,
                        hasBuiltInTranslation: merged.hasTranslation,
                        lines: merged.lines
                    )
                    self.hasManualOverride = true
                    self.startTranslationPipeline(track: track, fetched: fetched, forceRetranslate: forceRetranslate)
                    return
                }
            }

            if instantPreloaded != nil {
                return
            }

            if !forceRetranslate,
               let diskCached = await LyricsCache.shared.loadFetched(
                   trackKey: targetKey,
                   preferredSource: preferredSource,
                   hasAppleMusicToken: hasAMToken
               ) {
                if Task.isCancelled || self.loadedTrackKey != targetKey || self.fetchGeneration != currentFetchGen { return }
                self.rememberPrefetched(diskCached, forKey: targetKey)
                self.startTranslationPipeline(track: track, fetched: diskCached, forceRetranslate: false)
                return
            }

            guard let fetched = await LyricsFetcher.fetchBestLyricsStreaming(
                for: track,
                preferredSource: preferredSource,
                providerConfig: providerConfig,
                appleMusicMediaUserToken: appleMusicToken,
                preferBuiltInTranslation: preferBuiltIn,
                onIntermediate: { [weak self] early in
                    Task { @MainActor in
                        guard let self,
                              self.loadedTrackKey == targetKey,
                              self.fetchGeneration == currentFetchGen,
                              !self.hasManualOverride else { return }
                        let earlyWords = early.lines.contains { !($0.words?.isEmpty ?? true) }
                        if streamState.rawText != nil && streamState.hasWords && !earlyWords { return }
                        streamState.rawText = early.rawText
                        streamState.source = early.source
                        streamState.hasTrans = early.hasBuiltInTranslation
                        streamState.hasWords = earlyWords
                        self.startTranslationPipeline(track: track, fetched: early, forceRetranslate: forceRetranslate)
                    }
                }
            ) else {
                if !Task.isCancelled
                    && self.loadedTrackKey == targetKey
                    && self.fetchGeneration == currentFetchGen
                    && streamState.rawText == nil {
                    self.status = .notFound("未找到匹配歌词（可点击菜单手动搜词/导入）")
                }
                return
            }
            if Task.isCancelled || self.loadedTrackKey != targetKey || self.fetchGeneration != currentFetchGen { return }
            self.rememberPrefetched(fetched, forKey: targetKey)
            await LyricsCache.shared.saveFetched(
                fetched,
                trackKey: targetKey,
                preferredSource: preferredSource,
                hasAppleMusicToken: hasAMToken
            )
            if Task.isCancelled || self.loadedTrackKey != targetKey || self.fetchGeneration != currentFetchGen { return }

            let finalWords = fetched.lines.contains { !($0.words?.isEmpty ?? true) }
            let alreadyDisplayedSame = streamState.rawText == fetched.rawText
                && streamState.source == fetched.source
                && streamState.hasTrans == fetched.hasBuiltInTranslation
                && streamState.hasWords == finalWords
            if !alreadyDisplayedSame {
                self.startTranslationPipeline(track: track, fetched: fetched, forceRetranslate: forceRetranslate)
            }
        }
    }

    private func rememberPrefetched(_ fetched: FetchedLyrics, forKey key: String) {
        if prefetchedLyricsMap[key] == nil {
            if prefetchedLyricsOrder.count >= 24 {
                let evicted = prefetchedLyricsOrder.removeFirst()
                prefetchedLyricsMap.removeValue(forKey: evicted)
            }
            prefetchedLyricsOrder.append(key)
        }
        prefetchedLyricsMap[key] = fetched
    }

    private func prefetchUpcomingTracks(_ upcomingList: [TrackInfo]) {
        let filtered = upcomingList.filter { !$0.trackKey.isEmpty && $0.trackKey != loadedTrackKey }
        guard !filtered.isEmpty else { return }
        let signature = filtered.map(\.trackKey).joined(separator: "||")
        guard signature != prefetchedBatchSignature else { return }
        prefetchedBatchSignature = signature
        prefetchTask?.cancel()

        let preferredSource = settings.preferredLyricsSource
        let preferBuiltIn = settings.preferBuiltInTranslation
        let appleMusicToken = settings.appleMusicMediaUserToken
        let hasAMToken = !appleMusicToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let providerConfig = LyricsTranslator.ProviderConfig(
            preset: settings.providerPreset,
            baseURL: settings.apiBaseURL,
            model: settings.modelName,
            apiKey: settings.apiKey
        )

        prefetchTask = Task(priority: .utility) { [weak self] in
            for upcoming in filtered {
                if Task.isCancelled { return }
                let targetKey = upcoming.trackKey
                guard let self else { return }
                if self.prefetchedLyricsMap[targetKey] != nil {
                    continue
                }

                // Warm memory from disk cache if already fetched previously
                if let diskHit = await LyricsCache.shared.loadFetched(
                    trackKey: targetKey,
                    preferredSource: preferredSource,
                    hasAppleMusicToken: hasAMToken
                ) {
                    if Task.isCancelled { return }
                    self.rememberPrefetched(diskHit, forKey: targetKey)
                    continue
                }

                guard var fetched = await LyricsFetcher.fetchBestLyrics(
                    for: upcoming,
                    preferredSource: preferredSource,
                    providerConfig: providerConfig,
                    appleMusicMediaUserToken: appleMusicToken,
                    preferBuiltInTranslation: preferBuiltIn
                ) else { continue }
                if Task.isCancelled { return }

                // During background prefetch, also complete community AMLL syllable upgrade proactively
                // so switching to this track lands immediately on word-level lyrics with zero swap flash.
                if !fetched.lines.contains(where: { !($0.words?.isEmpty ?? true) }),
                   fetched.amllTrackId != nil,
                   let upgraded = await LyricsFetcher.fetchAMLLSyllableUpgrade(for: fetched),
                   !Task.isCancelled {
                    fetched = upgraded
                }

                self.rememberPrefetched(fetched, forKey: targetKey)
                await LyricsCache.shared.saveFetched(
                    fetched,
                    trackKey: targetKey,
                    preferredSource: preferredSource,
                    hasAppleMusicToken: hasAMToken
                )

                let detectedLanguage = LRCParser.detectLanguage(lines: fetched.lines)
                if preferBuiltIn && fetched.hasBuiltInTranslation && detectedLanguage.needsTranslation {
                    continue
                }
                guard self.shouldRunAITranslation(for: detectedLanguage, forceRetranslate: false) else {
                    continue
                }

                let rawHash = await LyricsCache.shared.hashText("\(detectedLanguage.rawValue)|\(fetched.rawText)")
                if await LyricsCache.shared.load(trackKey: targetKey, rawHash: rawHash) != nil {
                    continue
                }

                // Wait for any active track AI translation to finish first so prefetch never competes for LLM rate limits
                if let activeTask = self.activeLoadTask {
                    await activeTask.value
                }
                if Task.isCancelled { return }

                let prepared = self.fillReadingsIfNeeded(fetched.lines, language: detectedLanguage)

                if let translated = try? await LyricsTranslator.translateLines(
                    prepared,
                    trackTitle: upcoming.name,
                    artist: upcoming.artist,
                    language: detectedLanguage,
                    priorityLineIndex: 0,
                    config: providerConfig,
                    onProgress: { _ in },
                    onPartialUpdate: { _ in }
                ), !Task.isCancelled {
                    let entry = CachedTrackLyrics(
                        trackKey: targetKey,
                        rawLyricsHash: rawHash,
                        source: fetched.source,
                        isSynced: fetched.isSynced,
                        language: detectedLanguage,
                        lines: translated,
                        updatedAt: Date()
                    )
                    await LyricsCache.shared.save(entry)
                }
            }
        }
    }

    private func shouldRunAITranslation(for language: SongLanguage, forceRetranslate: Bool) -> Bool {
        if forceRetranslate { return true }
        switch settings.translationScope {
        case .allForeign:
            return language.needsTranslation
        case .japaneseOnly:
            return language == .japanese
        case .manualOnly:
            return false
        }
    }

    private func startTranslationPipeline(track: TrackInfo, fetched: FetchedLyrics, forceRetranslate: Bool) {
        activeLoadTask?.cancel()
        amllUpgradeTask?.cancel()
        pipelineGeneration &+= 1
        let currentPipeGen = pipelineGeneration
        let targetKey = track.trackKey
        let detectedLanguage = LRCParser.detectLanguage(lines: fetched.lines)
        let preparedLines = fillReadingsIfNeeded(fetched.lines, language: detectedLanguage)
        let hasWordTiming = preparedLines.contains { !($0.words?.isEmpty ?? true) }

        self.currentRawLyrics = fetched.rawText
        self.currentTranslatedRawLyrics = fetched.translatedRawText
        self.currentRomajiRawLyrics = fetched.romajiRawText
        self.currentYrcRawLyrics = fetched.yrcRawText
        self.currentSource = fetched.source
        self.isSynced = fetched.isSynced
        self.songLanguage = detectedLanguage
        self.lines = preparedLines
        self.updateActiveLine(position: musicMonitor.interpolatedPosition)

        // Non-blocking background AMLL syllable upgrade: show lyrics immediately, then seamlessly
        // hot-swap in complete syllable-timed TTML if the community DB has this track.
        if !hasWordTiming, !hasManualOverride, fetched.amllTrackId != nil {
            let preferredSource = settings.preferredLyricsSource
            let hasAMToken = !settings.appleMusicMediaUserToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            amllUpgradeTask = Task { [weak self] in
                guard let upgraded = await LyricsFetcher.fetchAMLLSyllableUpgrade(for: fetched),
                      !Task.isCancelled,
                      let self,
                      self.loadedTrackKey == targetKey,
                      self.pipelineGeneration == currentPipeGen,
                      !self.hasManualOverride else {
                    return
                }
                self.rememberPrefetched(upgraded, forKey: targetKey)
                await LyricsCache.shared.saveFetched(
                    upgraded,
                    trackKey: targetKey,
                    preferredSource: preferredSource,
                    hasAppleMusicToken: hasAMToken
                )
                guard !Task.isCancelled,
                      self.loadedTrackKey == targetKey,
                      self.pipelineGeneration == currentPipeGen,
                      !self.hasManualOverride else {
                    return
                }
                self.startTranslationPipeline(track: track, fetched: upgraded, forceRetranslate: forceRetranslate)
            }
        }

        // Use built-in Chinese translation immediately (0 latency, 0 token) if enabled
        if !forceRetranslate,
           settings.preferBuiltInTranslation,
           fetched.hasBuiltInTranslation,
           detectedLanguage.needsTranslation {
            self.status = .ready(
                source: fetched.source,
                isSynced: fetched.isSynced,
                language: detectedLanguage,
                builtInTranslation: true,
                hasWordTiming: hasWordTiming
            )
            return
        }

        guard shouldRunAITranslation(for: detectedLanguage, forceRetranslate: forceRetranslate) else {
            self.status = .ready(
                source: fetched.source,
                isSynced: fetched.isSynced,
                language: detectedLanguage,
                builtInTranslation: fetched.hasBuiltInTranslation,
                hasWordTiming: hasWordTiming
            )
            return
        }

        let providerConfig = LyricsTranslator.ProviderConfig(
            preset: settings.providerPreset,
            baseURL: settings.apiBaseURL,
            model: settings.modelName,
            apiKey: settings.apiKey
        )
        let priorityIdx = self.activeLineIndex

        activeLoadTask = Task { [weak self] in
            guard let self else { return }
            let rawHash = await LyricsCache.shared.hashText("\(detectedLanguage.rawValue)|\(fetched.rawText)")

            if !forceRetranslate,
               let cached = await LyricsCache.shared.load(trackKey: targetKey, rawHash: rawHash),
               cached.lines.count == fetched.lines.count {
                if !Task.isCancelled && self.loadedTrackKey == targetKey && self.pipelineGeneration == currentPipeGen {
                    var restored = self.fillReadingsIfNeeded(cached.lines, language: detectedLanguage)
                    for i in restored.indices where i < preparedLines.count {
                        if restored[i].words == nil { restored[i].words = preparedLines[i].words }
                        if restored[i].lineDuration == nil { restored[i].lineDuration = preparedLines[i].lineDuration }
                    }
                    let restoredHasWords = restored.contains { !($0.words?.isEmpty ?? true) }
                    self.lines = restored
                    self.status = .ready(
                        source: fetched.source,
                        isSynced: fetched.isSynced,
                        language: detectedLanguage,
                        builtInTranslation: false,
                        hasWordTiming: restoredHasWords
                    )
                    self.updateActiveLine(position: self.musicMonitor.interpolatedPosition)
                }
                return
            }

            if Task.isCancelled || self.loadedTrackKey != targetKey || self.pipelineGeneration != currentPipeGen { return }
            self.status = .translating(progress: "AI 翻译中…")

            do {
                let translated = try await LyricsTranslator.translateLines(
                    preparedLines,
                    trackTitle: track.name,
                    artist: track.artist,
                    language: detectedLanguage,
                    priorityLineIndex: priorityIdx,
                    config: providerConfig,
                    onProgress: { [weak self] progressText in
                        Task { @MainActor in
                            guard let self,
                                  self.loadedTrackKey == targetKey,
                                  self.pipelineGeneration == currentPipeGen else { return }
                            self.status = .translating(progress: progressText)
                        }
                    },
                    onPartialUpdate: { [weak self] partialLines in
                        Task { @MainActor in
                            guard let self,
                                  self.loadedTrackKey == targetKey,
                                  self.pipelineGeneration == currentPipeGen else { return }
                            self.lines = partialLines
                        }
                    }
                )

                if Task.isCancelled || self.loadedTrackKey != targetKey || self.pipelineGeneration != currentPipeGen { return }
                let finalHasWords = translated.contains { !($0.words?.isEmpty ?? true) }
                self.lines = translated
                self.status = .ready(
                    source: fetched.source,
                    isSynced: fetched.isSynced,
                    language: detectedLanguage,
                    builtInTranslation: false,
                    hasWordTiming: finalHasWords
                )
                self.updateActiveLine(position: self.musicMonitor.interpolatedPosition)

                let entry = CachedTrackLyrics(
                    trackKey: targetKey,
                    rawLyricsHash: rawHash,
                    source: fetched.source,
                    isSynced: fetched.isSynced,
                    language: detectedLanguage,
                    lines: translated,
                    updatedAt: Date()
                )
                await LyricsCache.shared.save(entry)
            } catch is CancellationError {
                return
            } catch {
                if !Task.isCancelled && self.loadedTrackKey == targetKey && self.pipelineGeneration == currentPipeGen {
                    let safeDesc = LyricsTranslator.sanitizeErrorDescription(error.localizedDescription)
                    self.status = .error(safeDesc)
                }
            }
        }
    }

    static func estimatedLineSingingDuration(_ text: String) -> TimeInterval {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if LRCParser.isCreditLine(trimmed) {
            return 1.6
        }
        var cjkCount = 0
        var latinCount = 0
        for scalar in trimmed.unicodeScalars {
            let v = scalar.value
            if (0x3040...0x30FF).contains(v) || (0x4E00...0x9FFF).contains(v) || (0xAC00...0xD7AF).contains(v) {
                cjkCount += 1
            } else if CharacterSet.alphanumerics.contains(scalar) {
                latinCount += 1
            }
        }
        let raw = Double(cjkCount) * 0.34 + Double(latinCount) * 0.11 + 0.8
        return min(8.5, max(2.8, raw))
    }

    static func computeActiveInterlude(
        lines: [LyricLine],
        isSynced: Bool,
        effectiveTime: TimeInterval,
        matchedLineIndex: Int
    ) -> LyricInterlude? {
        guard isSynced, !lines.isEmpty else { return nil }

        // 1. Intro before line 0
        let firstStart = lines[0].time
        if firstStart >= 3.8 && effectiveTime < firstStart {
            return LyricInterlude(afterLineIndex: -1, startTime: 0.0, endTime: firstStart)
        }

        // 2. Instrumental interlude between current line and next line
        guard matchedLineIndex >= 0, matchedLineIndex + 1 < lines.count else { return nil }
        let cur = lines[matchedLineIndex]
        let next = lines[matchedLineIndex + 1]
        guard next.time > cur.time else { return nil }

        let explicitEnd: TimeInterval?
        if let lastWord = cur.words?.last {
            explicitEnd = max(cur.time + 0.5, lastWord.start + lastWord.duration)
        } else if let lineDur = cur.lineDuration, lineDur > 0.2 {
            explicitEnd = cur.time + lineDur
        } else {
            explicitEnd = nil
        }

        if let rawEnd = explicitEnd {
            let clampedEnd = min(next.time, rawEnd)
            let interludeStart = clampedEnd + 0.35
            let gap = next.time - interludeStart
            if gap >= 4.5 && effectiveTime >= interludeStart && effectiveTime < next.time {
                return LyricInterlude(afterLineIndex: matchedLineIndex, startTime: interludeStart, endTime: next.time)
            }
            return nil
        }

        let estSingDur = estimatedLineSingingDuration(cur.original)
        let interludeStart = cur.time + estSingDur
        let gap = next.time - interludeStart
        if gap >= 5.0 && effectiveTime >= interludeStart && effectiveTime < next.time {
            return LyricInterlude(afterLineIndex: matchedLineIndex, startTime: interludeStart, endTime: next.time)
        }
        return nil
    }

    private func updateActiveLine(position: TimeInterval) {
        guard !lines.isEmpty else {
            if activeLineIndex != 0 {
                activeLineIndex = 0
            }
            if activeInterlude != nil {
                activeInterlude = nil
            }
            return
        }
        let nextIndex: Int
        let nextInterlude: LyricInterlude?
        if !isSynced {
            if track.duration > 0 {
                let ratio = max(0, min(1, position / track.duration))
                nextIndex = min(lines.count - 1, Int(ratio * Double(lines.count)))
            } else {
                nextIndex = 0
            }
            nextInterlude = nil
        } else {
            let effectiveTime = position + timeOffset + 0.15
            var low = 0
            var high = lines.count - 1
            var matched = 0
            while low <= high {
                let mid = (low + high) / 2
                if lines[mid].time <= effectiveTime {
                    matched = mid
                    low = mid + 1
                } else {
                    high = mid - 1
                }
            }
            nextIndex = matched
            nextInterlude = Self.computeActiveInterlude(
                lines: lines,
                isSynced: true,
                effectiveTime: effectiveTime,
                matchedLineIndex: matched
            )
        }

        // Critical: only publish when the active line or interlude actually changed (prevents 10Hz SwiftUI redraws)
        if activeLineIndex != nextIndex {
            activeLineIndex = nextIndex
        }
        if activeInterlude != nextInterlude {
            activeInterlude = nextInterlude
        }
    }
}
