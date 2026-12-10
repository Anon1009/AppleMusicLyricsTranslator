import Foundation
import Combine

@MainActor
final class LyricsCoordinator: ObservableObject {
    @Published private(set) var track: TrackInfo = .idle
    @Published private(set) var lines: [LyricLine] = []
    @Published private(set) var activeLineIndex: Int = 0
    @Published private(set) var isSynced: Bool = false
    @Published private(set) var songLanguage: SongLanguage = .other
    @Published private(set) var status: LyricsStatus = .waitingForMusic
    @Published private(set) var hasManualOverride: Bool = false
    @Published var timeOffset: TimeInterval = 0.0

    var isJapaneseTrack: Bool { songLanguage.isJapanese }

    let musicMonitor: MusicMonitor
    let settings: AppSettings

    private var cancellables = Set<AnyCancellable>()
    private var activeLoadTask: Task<Void, Never>?
    private var loadedTrackKey: String = ""
    private var currentRawLyrics: String = ""
    private var currentTranslatedRawLyrics: String?
    private var currentRomajiRawLyrics: String?
    private var currentSource: LyricsSource = .lrclib
    private var currentTrackPrefs = TrackPreferences()

    init(musicMonitor: MusicMonitor, settings: AppSettings) {
        self.musicMonitor = musicMonitor
        self.settings = settings

        musicMonitor.$currentTrack
            .sink { [weak self] newTrack in
                self?.handleTrackUpdate(newTrack)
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
            let cleanLines = lines.map { LyricLine(id: $0.id, time: $0.time, original: $0.original) }
            let fetched = FetchedLyrics(
                rawText: currentRawLyrics,
                translatedRawText: currentTranslatedRawLyrics,
                romajiRawText: currentRomajiRawLyrics,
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
        source: LyricsSource = .manual
    ) {
        let parsed = LRCParser.parse(rawText)
        guard !parsed.lines.isEmpty else { return }
        let merged = LRCParser.mergeAnnotations(
            into: parsed.lines,
            translatedLRC: translatedRawText,
            romajiLRC: romajiRawText
        )
        let fetched = FetchedLyrics(
            rawText: rawText,
            translatedRawText: translatedRawText,
            romajiRawText: romajiRawText,
            source: source,
            isSynced: parsed.isSynced,
            hasBuiltInTranslation: merged.hasTranslation,
            lines: merged.lines
        )

        currentTrackPrefs.manualRawLyrics = rawText
        currentTrackPrefs.manualTranslatedLyrics = translatedRawText
        currentTrackPrefs.manualRomajiLyrics = romajiRawText
        currentTrackPrefs.manualSource = source
        hasManualOverride = true
        persistCurrentTrackPrefs()

        startTranslationPipeline(track: track, fetched: fetched, forceRetranslate: false)
    }

    func clearManualLyricsOverride() {
        guard !track.isEmpty else { return }
        currentTrackPrefs.manualRawLyrics = nil
        currentTrackPrefs.manualTranslatedLyrics = nil
        currentTrackPrefs.manualRomajiLyrics = nil
        currentTrackPrefs.manualSource = nil
        hasManualOverride = false
        persistCurrentTrackPrefs()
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
            activeLoadTask?.cancel()
            loadedTrackKey = ""
            lines = []
            currentRawLyrics = ""
            currentTranslatedRawLyrics = nil
            currentRomajiRawLyrics = nil
            hasManualOverride = false
            status = .waitingForMusic
            return
        }

        if newTrack.trackKey != loadedTrackKey {
            loadedTrackKey = newTrack.trackKey
            loadLyrics(for: newTrack, forceRetranslate: false)
        }
    }

    private func loadLyrics(for track: TrackInfo, forceRetranslate: Bool) {
        activeLoadTask?.cancel()
        lines = []
        activeLineIndex = 0
        currentRawLyrics = ""
        currentTranslatedRawLyrics = nil
        currentRomajiRawLyrics = nil
        hasManualOverride = false
        timeOffset = 0.0
        status = .fetchingLyrics

        let targetKey = track.trackKey
        let preferredSource = settings.preferredLyricsSource
        let providerConfig = LyricsTranslator.ProviderConfig(
            preset: settings.providerPreset,
            baseURL: settings.apiBaseURL,
            model: settings.modelName,
            apiKey: settings.apiKey
        )

        activeLoadTask = Task { [weak self] in
            guard let self else { return }
            let prefs = await LyricsCache.shared.loadTrackPreferences(trackKey: targetKey)
            if Task.isCancelled || self.loadedTrackKey != targetKey { return }

            self.currentTrackPrefs = prefs
            self.timeOffset = prefs.timeOffset

            // Use persisted manual lyrics if the user chose a custom version for this track
            if let manualRaw = prefs.manualRawLyrics, !manualRaw.isEmpty {
                let parsed = LRCParser.parse(manualRaw)
                if !parsed.lines.isEmpty {
                    let merged = LRCParser.mergeAnnotations(
                        into: parsed.lines,
                        translatedLRC: prefs.manualTranslatedLyrics,
                        romajiLRC: prefs.manualRomajiLyrics
                    )
                    let fetched = FetchedLyrics(
                        rawText: manualRaw,
                        translatedRawText: prefs.manualTranslatedLyrics,
                        romajiRawText: prefs.manualRomajiLyrics,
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

            guard let fetched = await LyricsFetcher.fetchBestLyrics(
                for: track,
                preferredSource: preferredSource,
                providerConfig: providerConfig
            ) else {
                if !Task.isCancelled && self.loadedTrackKey == targetKey {
                    self.status = .notFound("未找到匹配歌词（可点击菜单手动搜词/导入）")
                }
                return
            }
            if Task.isCancelled || self.loadedTrackKey != targetKey { return }
            self.startTranslationPipeline(track: track, fetched: fetched, forceRetranslate: forceRetranslate)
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
        let targetKey = track.trackKey
        let detectedLanguage = LRCParser.detectLanguage(lines: fetched.lines)
        let preparedLines = detectedLanguage == .japanese
            ? LRCParser.fillMissingJapaneseReadings(in: fetched.lines)
            : fetched.lines

        self.currentRawLyrics = fetched.rawText
        self.currentTranslatedRawLyrics = fetched.translatedRawText
        self.currentRomajiRawLyrics = fetched.romajiRawText
        self.currentSource = fetched.source
        self.isSynced = fetched.isSynced
        self.songLanguage = detectedLanguage
        self.lines = preparedLines
        self.updateActiveLine(position: musicMonitor.interpolatedPosition)

        // Use NetEase built-in Chinese translation immediately (0 latency, 0 token) if enabled
        if !forceRetranslate,
           settings.preferBuiltInTranslation,
           fetched.hasBuiltInTranslation,
           detectedLanguage.needsTranslation {
            self.status = .ready(
                source: fetched.source,
                isSynced: fetched.isSynced,
                language: detectedLanguage,
                builtInTranslation: true
            )
            return
        }

        guard shouldRunAITranslation(for: detectedLanguage, forceRetranslate: forceRetranslate) else {
            self.status = .ready(
                source: fetched.source,
                isSynced: fetched.isSynced,
                language: detectedLanguage,
                builtInTranslation: fetched.hasBuiltInTranslation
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
                if !Task.isCancelled && self.loadedTrackKey == targetKey {
                    self.lines = detectedLanguage == .japanese
                        ? LRCParser.fillMissingJapaneseReadings(in: cached.lines)
                        : cached.lines
                    self.status = .ready(
                        source: fetched.source,
                        isSynced: fetched.isSynced,
                        language: detectedLanguage,
                        builtInTranslation: false
                    )
                    self.updateActiveLine(position: self.musicMonitor.interpolatedPosition)
                }
                return
            }

            if Task.isCancelled || self.loadedTrackKey != targetKey { return }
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
                            guard let self, self.loadedTrackKey == targetKey else { return }
                            self.status = .translating(progress: progressText)
                        }
                    },
                    onPartialUpdate: { [weak self] partialLines in
                        Task { @MainActor in
                            guard let self, self.loadedTrackKey == targetKey else { return }
                            self.lines = partialLines
                        }
                    }
                )

                if Task.isCancelled || self.loadedTrackKey != targetKey { return }
                self.lines = translated
                self.status = .ready(
                    source: fetched.source,
                    isSynced: fetched.isSynced,
                    language: detectedLanguage,
                    builtInTranslation: false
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
                if !Task.isCancelled && self.loadedTrackKey == targetKey {
                    self.status = .error(error.localizedDescription)
                }
            }
        }
    }

    private func updateActiveLine(position: TimeInterval) {
        guard !lines.isEmpty else {
            if activeLineIndex != 0 {
                activeLineIndex = 0
            }
            return
        }
        let nextIndex: Int
        if !isSynced {
            if track.duration > 0 {
                let ratio = max(0, min(1, position / track.duration))
                nextIndex = min(lines.count - 1, Int(ratio * Double(lines.count)))
            } else {
                nextIndex = 0
            }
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
        }

        // Critical: only publish when the active line actually changed (prevents 10Hz SwiftUI redraws)
        if activeLineIndex != nextIndex {
            activeLineIndex = nextIndex
        }
    }
}
