import Foundation
import AppKit
import Combine
import CryptoKit

@MainActor
final class LyricsCoordinator: ObservableObject {
    @Published private(set) var track: TrackInfo = .idle
    @Published private(set) var lines: [LyricLine] = []
    @Published private(set) var activeLineIndex: Int = 0
    @Published private(set) var activeInterlude: LyricInterlude? = nil
    @Published private(set) var isSynced: Bool = false
    @Published private(set) var songLanguage: SongLanguage = .other
    @Published private var lyricsStatus: LyricsStatus = .waitingForMusic
    @Published private var permissionMessage: String?
    var status: LyricsStatus {
        get { permissionMessage.map(LyricsStatus.permissionDenied) ?? lyricsStatus }
        set { lyricsStatus = newValue }
    }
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
                guard let self else { return }
                if upcoming.isEmpty {
                    self.prefetchTask?.cancel()
                    self.prefetchedBatchSignature = ""
                    return
                }
                self.prefetchUpcomingTracks(upcoming)
            }
            .store(in: &cancellables)

        musicMonitor.$permissionErrorMessage
            .sink { [weak self] msg in
                self?.permissionMessage = msg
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
                    self.scheduleReadings()
                }
            }
            .store(in: &cancellables)
    }

    private var readingTask: Task<Void, Never>?

    private func scheduleReadings() {
        readingTask?.cancel()
        let mode = settings.readingMode
        guard songLanguage == .japanese, mode != .none, !lines.isEmpty else { return }
        let generation = pipelineGeneration
        let snapshot = lines
        readingTask = Task { [weak self] in
            let filled = await Self.readings(snapshot, mode: mode)
            guard let self, !Task.isCancelled, generation == self.pipelineGeneration,
                  self.lines.count == filled.count else { return }
            var updated = self.lines
            for i in updated.indices {
                if updated[i].kana == nil { updated[i].kana = filled[i].kana }
                if updated[i].romaji == nil { updated[i].romaji = filled[i].romaji }
            }
            if updated != self.lines { self.lines = updated }
        }
    }

    nonisolated private static func readings(_ lines: [LyricLine], mode: ReadingMode) async -> [LyricLine] {
        LRCParser.fillMissingJapaneseReadings(in: lines, includeKana: mode != .romaji, includeRomaji: mode != .kana)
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
            loadLyrics(for: track, forceRetranslate: false, refresh: true)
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

    func clearCaches() async {
        prefetchTask?.cancel()
        amllUpgradeTask?.cancel()
        activeFetchTask?.cancel()
        activeLoadTask?.cancel()
        fetchGeneration &+= 1
        pipelineGeneration &+= 1
        prefetchedLyricsMap.removeAll()
        prefetchedLyricsOrder.removeAll()
        prefetchedBatchSignature = ""
        if lines.isEmpty {
            if !track.isEmpty { status = .notFound("缓存已清空，请重新搜词") }
        } else if case .translating = lyricsStatus {
            status = .ready(source: currentSource, isSynced: isSynced, language: songLanguage, builtInTranslation: false)
        }
        await LyricsCache.shared.clearAll()
    }

    func reloadCurrentTrackLyrics() {
        guard !track.isEmpty else { return }
        prefetchedLyricsMap.removeAll()
        prefetchedLyricsOrder.removeAll()
        prefetchedBatchSignature = ""
        prefetchTask?.cancel()
        loadLyrics(for: track, forceRetranslate: false, refresh: true)
    }

    private func persistCurrentTrackPrefs() {
        guard !track.isEmpty else { return }
        currentTrackPrefs.timeOffset = timeOffset
        let prefsToSave = currentTrackPrefs
        let key = track.trackKey
        let legacy = track.legacyKey
        Task {
            await LyricsCache.shared.saveTrackPreferences(prefsToSave, trackKey: key, legacyKey: legacy)
        }
    }

    private func handleTrackUpdate(_ newTrack: TrackInfo) {
        let previousEmbedded = track.embeddedLyrics
        if track != newTrack {
            track = newTrack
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
            loadLyrics(for: newTrack, forceRetranslate: false)
        } else if previousEmbedded != newTrack.embeddedLyrics, !newTrack.embeddedLyrics.isEmpty, !hasManualOverride,
                  newTrack.embeddedLyrics != currentRawLyrics,
                  (currentRawLyrics.isEmpty || LRCParser.parse(newTrack.embeddedLyrics).isSynced) {
            loadLyrics(for: newTrack, forceRetranslate: false, refresh: true)
        }
    }

    private func cacheKey(_ key: String) -> String {
        [key, settings.preferredLyricsSource.rawValue, String(settings.preferBuiltInTranslation),
         Data(SHA256.hash(data: Data(settings.appleMusicMediaUserToken.utf8))).base64EncodedString()].joined(separator: "|")
    }

    private func loadLyrics(for track: TrackInfo, forceRetranslate: Bool, refresh: Bool = false) {
        loadedTrackKey = track.trackKey
        currentTrackPrefs = TrackPreferences()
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
        let memoryKey = cacheKey(targetKey)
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

        // Check manual overrides before starting any work on prefetched lyrics.
        let bypass = refresh || forceRetranslate || !track.embeddedLyrics.isEmpty
        let instantPreloaded = bypass ? nil : prefetchedLyricsMap[memoryKey]

        @MainActor
        final class StreamDisplayState {
            var rawText: String?
            var source: LyricsSource?
            var hasTrans = false
            var hasWords = false
            var finished = false
        }
        let streamState = StreamDisplayState()

        activeFetchTask = Task { [weak self] in
            guard let self else { return }
            let prefs = await LyricsCache.shared.loadTrackPreferences(trackKey: targetKey, legacyKey: track.legacyKey)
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

            if let instantPreloaded {
                self.startTranslationPipeline(track: track, fetched: instantPreloaded, forceRetranslate: false)
                return
            }

            if !bypass,
               let diskCached = await LyricsCache.shared.loadFetched(
                   trackKey: memoryKey,
                   preferredSource: preferredSource,
                   hasAppleMusicToken: hasAMToken
               ) {
                if Task.isCancelled || self.loadedTrackKey != targetKey || self.fetchGeneration != currentFetchGen { return }
                self.rememberPrefetched(diskCached, forKey: memoryKey)
                self.startTranslationPipeline(track: track, fetched: diskCached, forceRetranslate: false)
                return
            }

            guard let fetched = await LyricsFetcher.fetchBestLyricsStreaming(
                for: track,
                preferredSource: preferredSource,
                providerConfig: self.settings.translationScope == .manualOnly ? nil : providerConfig,
                appleMusicMediaUserToken: appleMusicToken,
                preferBuiltInTranslation: preferBuiltIn,
                onIntermediate: { [weak self] early in
                    Task { @MainActor in
                        guard let self,
                              self.loadedTrackKey == targetKey,
                              self.fetchGeneration == currentFetchGen,
                              !streamState.finished, !self.hasManualOverride else { return }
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
            self.rememberPrefetched(fetched, forKey: memoryKey)
            await LyricsCache.shared.saveFetched(
                fetched,
                trackKey: memoryKey,
                preferredSource: preferredSource,
                hasAppleMusicToken: hasAMToken
            )
            if Task.isCancelled || self.loadedTrackKey != targetKey || self.fetchGeneration != currentFetchGen { return }

            streamState.finished = true
            let finalWords = fetched.lines.contains { !($0.words?.isEmpty ?? true) }
            let alreadyDisplayedSame = self.currentTranslatedRawLyrics == fetched.translatedRawText
                && self.currentRomajiRawLyrics == fetched.romajiRawText
                && streamState.rawText == fetched.rawText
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
        let signature = cacheKey(filtered.map(\.trackKey).joined(separator: "||"))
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

        let memoryKeys = filtered.map { cacheKey($0.trackKey) }
        prefetchTask = Task(priority: .utility) { [weak self] in
            for (upcoming, memoryKey) in zip(filtered, memoryKeys) {
                if Task.isCancelled { return }
                let targetKey = upcoming.trackKey
                guard let self else { return }
                guard memoryKey == self.cacheKey(targetKey) else { return }
                if self.prefetchedLyricsMap[memoryKey] != nil {
                    continue
                }

                // Warm memory from disk cache if already fetched previously
                if let diskHit = await LyricsCache.shared.loadFetched(
                    trackKey: memoryKey,
                    preferredSource: preferredSource,
                    hasAppleMusicToken: hasAMToken
                ) {
                    if Task.isCancelled { return }
                    self.rememberPrefetched(diskHit, forKey: memoryKey)
                    continue
                }

                guard var fetched = await LyricsFetcher.fetchBestLyrics(
                    for: upcoming,
                    preferredSource: preferredSource,
                    providerConfig: self.settings.translationScope == .manualOnly ? nil : providerConfig,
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

                guard !Task.isCancelled else { return }
                self.rememberPrefetched(fetched, forKey: memoryKey)
                await LyricsCache.shared.saveFetched(
                    fetched,
                    trackKey: memoryKey,
                    preferredSource: preferredSource,
                    hasAppleMusicToken: hasAMToken
                )

                let detectedLanguage = LRCParser.detectLanguage(lines: fetched.lines)
                if preferBuiltIn && fetched.lines.allSatisfy({ $0.hasTranslation }) && detectedLanguage.needsTranslation {
                    continue
                }
                guard self.shouldRunAITranslation(for: detectedLanguage, forceRetranslate: false) else {
                    continue
                }

                let rawHash = await LyricsCache.shared.hashText("\(detectedLanguage.rawValue)|\(fetched.rawText)|\(fetched.translatedRawText ?? "")|\(providerConfig.model)|\(providerConfig.baseURL)|\(self.settings.preferBuiltInTranslation)")
                let legacyRawHash = await LyricsCache.shared.hashText("\(detectedLanguage.rawValue)|\(fetched.rawText)")
                if await LyricsCache.shared.load(
                    trackKey: targetKey,
                    rawHash: rawHash,
                    legacyTrackKey: upcoming.legacyKey,
                    legacyRawHash: legacyRawHash
                ) != nil {
                    continue
                }

                // Skip background prefetch LLM calls if API key is missing for providers that require one.
                if providerConfig.preset.requiresAPIKey &&
                    providerConfig.apiKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    continue
                }

                // Wait for any active track fetch/AI translation to finish first so prefetch never competes for LLM rate limits
                if let activeFetch = self.activeFetchTask {
                    await activeFetch.value
                }
                if let activeTask = self.activeLoadTask {
                    await activeTask.value
                }
                guard !Task.isCancelled, self.shouldRunAITranslation(for: detectedLanguage, forceRetranslate: false) else { return }

                let contentKey = LyricsTranslator.contentCacheKey(trackKey: targetKey, language: detectedLanguage, config: providerConfig)
                var prepared = fetched.lines
                if let cachedMap = await LyricsCache.shared.loadContentTranslations(forContentKey: contentKey) {
                    prepared = LyricsTranslator.applyReusableTranslations(cachedMap, to: prepared).lines
                }
                if prepared.allSatisfy({ $0.hasTranslation }) {
                    let entry = CachedTrackLyrics(
                        trackKey: targetKey,
                        rawLyricsHash: rawHash,
                        source: fetched.source,
                        isSynced: fetched.isSynced,
                        language: detectedLanguage,
                        lines: prepared,
                        updatedAt: Date()
                    )
                    await LyricsCache.shared.save(entry, contentKey: contentKey)
                    continue
                }

                if let translated = try? await LyricsTranslator.translateLines(
                    prepared,
                    trackTitle: upcoming.name,
                    artist: upcoming.artist,
                    language: detectedLanguage,
                    priorityLineIndex: 0,
                    preserveExisting: true,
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
                    await LyricsCache.shared.save(entry, contentKey: contentKey)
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
        let carriedTranslations: [String: String] = (!forceRetranslate && self.loadedTrackKey == track.trackKey)
            ? LyricsTranslator.extractReusableTranslations(from: self.lines)
            : [:]

        activeLoadTask?.cancel()
        amllUpgradeTask?.cancel()
        pipelineGeneration &+= 1
        let currentPipeGen = pipelineGeneration
        let targetKey = track.trackKey
        let memoryKey = cacheKey(targetKey)
        let detectedLanguage = LRCParser.detectLanguage(lines: fetched.lines)
        let carryResult = LyricsTranslator.applyReusableTranslations(carriedTranslations, to: fetched.lines)
        let preparedLines = carryResult.lines
        let carriedAnyTranslation = carryResult.filledCount > 0
        let hasWordTiming = preparedLines.contains { !($0.words?.isEmpty ?? true) }

        self.currentRawLyrics = fetched.rawText
        self.currentTranslatedRawLyrics = fetched.translatedRawText
        self.currentRomajiRawLyrics = fetched.romajiRawText
        self.currentYrcRawLyrics = fetched.yrcRawText
        self.currentSource = fetched.source
        self.isSynced = fetched.isSynced
        self.songLanguage = detectedLanguage
        self.lines = preparedLines
        scheduleReadings()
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
                self.rememberPrefetched(upgraded, forKey: memoryKey)
                await LyricsCache.shared.saveFetched(
                    upgraded,
                    trackKey: memoryKey,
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
        let allNonCreditTranslated = preparedLines
            .filter { !LRCParser.isCreditLine($0.original) }
            .allSatisfy { $0.hasTranslation }
        let anyTranslated = preparedLines.contains { $0.hasTranslation }
        if !forceRetranslate,
           settings.preferBuiltInTranslation,
           !carriedAnyTranslation,
           allNonCreditTranslated,
           anyTranslated,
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

        // If all lines already have carried-over translations from a prior plain-LRC / TTML pass
        // on the same track, finish immediately with 0 additional AI calls.
        if !forceRetranslate,
           carriedAnyTranslation,
           allNonCreditTranslated,
           anyTranslated,
           detectedLanguage.needsTranslation {
            self.status = .ready(
                source: fetched.source,
                isSynced: fetched.isSynced,
                language: detectedLanguage,
                builtInTranslation: fetched.hasBuiltInTranslation,
                ai: !fetched.hasBuiltInTranslation,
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
            let rawHash = await LyricsCache.shared.hashText("\(detectedLanguage.rawValue)|\(fetched.rawText)|\(fetched.translatedRawText ?? "")|\(providerConfig.model)|\(providerConfig.baseURL)|\(self.settings.preferBuiltInTranslation)")
            let legacyRawHash = await LyricsCache.shared.hashText("\(detectedLanguage.rawValue)|\(fetched.rawText)")
            let contentKey = LyricsTranslator.contentCacheKey(trackKey: targetKey, language: detectedLanguage, config: providerConfig)

            if !forceRetranslate,
               let cached = await LyricsCache.shared.load(
                   trackKey: targetKey,
                   rawHash: rawHash,
                   legacyTrackKey: track.legacyKey,
                   legacyRawHash: legacyRawHash
               ),
               cached.lines.count == fetched.lines.count {
                if !Task.isCancelled && self.loadedTrackKey == targetKey && self.pipelineGeneration == currentPipeGen {
                    var restored = preparedLines
                    for i in restored.indices where i < preparedLines.count {
                        restored[i].translation = cached.lines[i].translation
                        restored[i].kana = cached.lines[i].kana ?? restored[i].kana
                        restored[i].romaji = cached.lines[i].romaji ?? restored[i].romaji
                    }
                    let restoredHasWords = restored.contains { !($0.words?.isEmpty ?? true) }
                    self.lines = restored
                    self.scheduleReadings()
                    self.status = .ready(
                        source: fetched.source,
                        isSynced: fetched.isSynced,
                        language: detectedLanguage,
                        builtInTranslation: false, ai: true,
                        hasWordTiming: restoredHasWords
                    )
                    self.updateActiveLine(position: self.musicMonitor.interpolatedPosition)
                }
                return
            }

            // Secondary content-normalized cache lookup: reuses AI translations across LRC -> TTML / AMLL
            // upgrades on the same track even when timestamps or XML markup changed.
            var linesForTranslation = preparedLines
            var reusedFromContentCache = false
            if !forceRetranslate,
               let contentMap = await LyricsCache.shared.loadContentTranslations(forContentKey: contentKey) {
                let merged = LyricsTranslator.applyReusableTranslations(contentMap, to: linesForTranslation)
                if merged.filledCount > 0 {
                    linesForTranslation = merged.lines
                    reusedFromContentCache = true
                    if !Task.isCancelled && self.loadedTrackKey == targetKey && self.pipelineGeneration == currentPipeGen {
                        self.lines = linesForTranslation
                        self.scheduleReadings()
                    }
                }
                let nonCreditDone = linesForTranslation
                    .filter { !LRCParser.isCreditLine($0.original) }
                    .allSatisfy { $0.hasTranslation }
                if nonCreditDone && linesForTranslation.contains(where: { $0.hasTranslation }) {
                    if !Task.isCancelled && self.loadedTrackKey == targetKey && self.pipelineGeneration == currentPipeGen {
                        let restoredHasWords = linesForTranslation.contains { !($0.words?.isEmpty ?? true) }
                        self.status = .ready(
                            source: fetched.source,
                            isSynced: fetched.isSynced,
                            language: detectedLanguage,
                            builtInTranslation: false, ai: true,
                            hasWordTiming: restoredHasWords
                        )
                        self.updateActiveLine(position: self.musicMonitor.interpolatedPosition)
                    }
                    let entry = CachedTrackLyrics(
                        trackKey: targetKey,
                        rawLyricsHash: rawHash,
                        source: fetched.source,
                        isSynced: fetched.isSynced,
                        language: detectedLanguage,
                        lines: linesForTranslation,
                        updatedAt: Date()
                    )
                    await LyricsCache.shared.save(entry, contentKey: contentKey)
                    return
                }
            }

            if Task.isCancelled || self.loadedTrackKey != targetKey || self.pipelineGeneration != currentPipeGen { return }
            self.status = .translating(progress: "AI 翻译中…")

            do {
                if !forceRetranslate {
                    try await Task.sleep(nanoseconds: 200_000_000)
                    guard self.shouldRunAITranslation(for: detectedLanguage, forceRetranslate: false) else {
                        self.status = .ready(source: fetched.source, isSynced: fetched.isSynced, language: detectedLanguage,
                                             builtInTranslation: fetched.hasBuiltInTranslation, hasWordTiming: hasWordTiming)
                        return
                    }
                }
                let preserveExisting = !forceRetranslate && (self.settings.preferBuiltInTranslation || carriedAnyTranslation || reusedFromContentCache)
                let translated = try await LyricsTranslator.translateLines(
                    linesForTranslation,
                    trackTitle: track.name,
                    artist: track.artist,
                    language: detectedLanguage,
                    priorityLineIndex: priorityIdx,
                    preserveExisting: preserveExisting,
                    bypassDedupe: forceRetranslate,
                    config: providerConfig,
                    onProgress: { [weak self] progressText in
                        Task { @MainActor in
                            guard let self,
                                  self.loadedTrackKey == targetKey,
                                  self.pipelineGeneration == currentPipeGen else { return }
                            guard case .translating = self.lyricsStatus else { return }
                            self.status = .translating(progress: progressText)
                        }
                    },
                    onPartialUpdate: { [weak self] partialLines in
                        Task { @MainActor in
                            guard let self,
                                  self.loadedTrackKey == targetKey,
                                  self.pipelineGeneration == currentPipeGen else { return }
                            if case .ready = self.lyricsStatus { return }
                            var merged = partialLines
                            if self.lines.count == merged.count {
                                for i in merged.indices {
                                    merged[i].kana = merged[i].kana ?? self.lines[i].kana
                                    merged[i].romaji = merged[i].romaji ?? self.lines[i].romaji
                                }
                            }
                            self.lines = merged
                        }
                    }
                )

                if Task.isCancelled || self.loadedTrackKey != targetKey || self.pipelineGeneration != currentPipeGen { return }
                let finalHasWords = translated.contains { !($0.words?.isEmpty ?? true) }
                self.lines = translated
                self.scheduleReadings()
                self.status = .ready(
                    source: fetched.source,
                    isSynced: fetched.isSynced,
                    language: detectedLanguage,
                    builtInTranslation: false, ai: true,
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
                await LyricsCache.shared.save(entry, contentKey: contentKey)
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
