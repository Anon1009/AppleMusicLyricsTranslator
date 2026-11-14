import Foundation
import Combine

@MainActor
final class LyricsCoordinator: ObservableObject {
    @Published private(set) var track: TrackInfo = .idle
    @Published private(set) var lines: [LyricLine] = []
    @Published private(set) var activeLineIndex: Int = 0
    @Published private(set) var isSynced: Bool = false
    @Published private(set) var isJapaneseTrack: Bool = false
    @Published private(set) var status: LyricsStatus = .waitingForMusic
    @Published var timeOffset: TimeInterval = 0.0

    let musicMonitor: MusicMonitor
    let settings: AppSettings

    private var cancellables = Set<AnyCancellable>()
    private var activeLoadTask: Task<Void, Never>?
    private var loadedTrackKey: String = ""
    private var currentRawLyrics: String = ""
    private var currentSource: LyricsSource = .lrclib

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

        musicMonitor.$interpolatedPosition
            .sink { [weak self] pos in
                self?.updateActiveLine(position: pos)
            }
            .store(in: &cancellables)
    }

    func adjustOffset(by delta: TimeInterval) {
        timeOffset = max(-10.0, min(10.0, ((timeOffset + delta) * 10).rounded() / 10))
        updateActiveLine(position: musicMonitor.interpolatedPosition)
    }

    func resetOffset() {
        timeOffset = 0.0
        updateActiveLine(position: musicMonitor.interpolatedPosition)
    }

    func retranslateCurrentTrack() {
        guard !track.isEmpty else { return }
        if !currentRawLyrics.isEmpty {
            let fetched = FetchedLyrics(
                rawText: currentRawLyrics,
                source: currentSource,
                isSynced: isSynced,
                lines: lines.map { LyricLine(id: $0.id, time: $0.time, original: $0.original) }
            )
            startTranslationPipeline(track: track, fetched: fetched, forceRetranslate: true)
        } else {
            loadedTrackKey = ""
            loadLyrics(for: track, forceRetranslate: true)
        }
    }

    func applyManualLyrics(rawText: String, source: LyricsSource = .manual) {
        let parsed = LRCParser.parse(rawText)
        guard !parsed.lines.isEmpty else { return }
        let fetched = FetchedLyrics(rawText: rawText, source: source, isSynced: parsed.isSynced, lines: parsed.lines)
        startTranslationPipeline(track: track, fetched: fetched, forceRetranslate: false)
    }

    private func handleTrackUpdate(_ newTrack: TrackInfo) {
        track = newTrack
        if let permError = musicMonitor.permissionErrorMessage {
            status = .permissionDenied(permError)
            return
        }

        guard newTrack.isRunning, !newTrack.isEmpty else {
            activeLoadTask?.cancel()
            loadedTrackKey = ""
            lines = []
            currentRawLyrics = ""
            status = .waitingForMusic
            return
        }

        if newTrack.trackKey != loadedTrackKey {
            loadedTrackKey = newTrack.trackKey
            timeOffset = 0.0
            loadLyrics(for: newTrack, forceRetranslate: false)
        }
    }

    private func loadLyrics(for track: TrackInfo, forceRetranslate: Bool) {
        activeLoadTask?.cancel()
        lines = []
        activeLineIndex = 0
        currentRawLyrics = ""
        status = .fetchingLyrics

        let targetKey = track.trackKey
        activeLoadTask = Task { [weak self] in
            guard let self else { return }
            guard let fetched = await LyricsFetcher.fetchBestLyrics(for: track) else {
                if !Task.isCancelled && self.loadedTrackKey == targetKey {
                    self.status = .notFound("未找到匹配歌词（可点击菜单手动搜词/导入）")
                }
                return
            }
            if Task.isCancelled || self.loadedTrackKey != targetKey { return }
            self.startTranslationPipeline(track: track, fetched: fetched, forceRetranslate: forceRetranslate)
        }
    }

    private func startTranslationPipeline(track: TrackInfo, fetched: FetchedLyrics, forceRetranslate: Bool) {
        activeLoadTask?.cancel()
        let targetKey = track.trackKey
        self.currentRawLyrics = fetched.rawText
        self.currentSource = fetched.source
        self.isSynced = fetched.isSynced
        self.lines = fetched.lines
        self.isJapaneseTrack = LRCParser.isLikelyJapaneseSong(lines: fetched.lines)
        self.updateActiveLine(position: musicMonitor.interpolatedPosition)

        let shouldTranslate = !settings.onlyTranslateJapanese || isJapaneseTrack
        guard shouldTranslate else {
            self.status = .ready(source: fetched.source, isSynced: fetched.isSynced, isJapanese: false)
            return
        }

        let providerConfig = LyricsTranslator.ProviderConfig(
            preset: settings.providerPreset,
            baseURL: settings.apiBaseURL,
            model: settings.modelName,
            apiKey: settings.apiKey
        )

        activeLoadTask = Task { [weak self] in
            guard let self else { return }
            let rawHash = await LyricsCache.shared.hashText(fetched.rawText)

            if !forceRetranslate,
               let cached = await LyricsCache.shared.load(trackKey: targetKey, rawHash: rawHash),
               cached.lines.count == fetched.lines.count {
                if !Task.isCancelled && self.loadedTrackKey == targetKey {
                    self.lines = cached.lines
                    self.status = .ready(source: fetched.source, isSynced: fetched.isSynced, isJapanese: cached.isJapanese)
                    self.updateActiveLine(position: self.musicMonitor.interpolatedPosition)
                }
                return
            }

            if Task.isCancelled || self.loadedTrackKey != targetKey { return }
            self.status = .translating(progress: "AI 翻译中…")

            do {
                let translated = try await LyricsTranslator.translateLines(
                    fetched.lines,
                    trackTitle: track.name,
                    artist: track.artist,
                    config: providerConfig
                ) { [weak self] progressText in
                    Task { @MainActor in
                        guard let self, self.loadedTrackKey == targetKey else { return }
                        self.status = .translating(progress: progressText)
                    }
                }

                if Task.isCancelled || self.loadedTrackKey != targetKey { return }
                self.lines = translated
                self.status = .ready(source: fetched.source, isSynced: fetched.isSynced, isJapanese: self.isJapaneseTrack)
                self.updateActiveLine(position: self.musicMonitor.interpolatedPosition)

                let entry = CachedTrackLyrics(
                    trackKey: targetKey,
                    rawLyricsHash: rawHash,
                    source: fetched.source,
                    isSynced: fetched.isSynced,
                    isJapanese: self.isJapaneseTrack,
                    lines: translated,
                    updatedAt: Date()
                )
                await LyricsCache.shared.save(entry)
            } catch {
                if !Task.isCancelled && self.loadedTrackKey == targetKey {
                    self.status = .error(error.localizedDescription)
                }
            }
        }
    }

    private func updateActiveLine(position: TimeInterval) {
        guard !lines.isEmpty else {
            activeLineIndex = 0
            return
        }
        if !isSynced {
            // For unsynced lyrics, estimate scroll position proportionally by track duration
            if track.duration > 0 {
                let ratio = max(0, min(1, position / track.duration))
                activeLineIndex = min(lines.count - 1, Int(ratio * Double(lines.count)))
            } else {
                activeLineIndex = 0
            }
            return
        }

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
        activeLineIndex = matched
    }
}
