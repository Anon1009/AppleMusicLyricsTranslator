import Foundation
import AppKit
import ApplicationServices
import Combine
import ImageIO
import Accelerate

// A matching response can arrive before an older, contradictory player event.
struct PlaybackTransition {
    let target: Bool
    let deadline: Date

    func ignores(_ reported: Bool, at now: Date) -> Bool {
        now < deadline && reported != target
    }
}

@MainActor
final class MusicMonitor: ObservableObject {
    @Published private(set) var currentTrack: TrackInfo = .idle
    @Published private(set) var upcomingTracks: [TrackInfo] = []
    @Published private(set) var permissionErrorMessage: String?
    @Published private(set) var artworkImage: NSImage?
    @Published private(set) var ambientArtworkImage: NSImage?
    @Published private(set) var ambientLuminance: Double = 0.25

    /// Plain non-@Published playback position + dedicated publisher so 10Hz ticks NEVER trigger SwiftUI redraws.
    private(set) var interpolatedPosition: TimeInterval = 0
    let positionPublisher = PassthroughSubject<TimeInterval, Never>()

    private let scriptQueue = DispatchQueue(label: "com.applemusic.lyrics.applescript", qos: .userInitiated)
    private let controlQueue = DispatchQueue(label: "com.applemusic.lyrics.control", qos: .userInteractive)
    private var pollTimer: Timer?
    private var currentPollInterval: TimeInterval = 0
    private var interpolationTimer: Timer?
    private var distributedObservers: [NSObjectProtocol] = []
    private var lastSyncDate: Date = Date()
    private var lastSyncedPosition: TimeInterval = 0
    private var lastPolledPosition: TimeInterval = -1
    private var embeddedCheckedKey: String?
    private var lastPolledTrackKey: String = ""
    private var lastPolledDate: Date = .distantPast
    private var wasPolledPositionStale: Bool = false
    private var transition: PlaybackTransition?
    private var confirmationTask: Task<Void, Never>?
    private var isQueryInFlight = false
    private var pendingRefresh = false
    private var stateEpoch: UInt64 = 0
    private var artworkTask: Task<Void, Never>?
    private var loadedArtworkTrackKey: String = ""
    private var earlyPrefetchTask: Task<Void, Never>?
    private var scheduledEarlyPrefetchTrackKey: String = ""
    private var prefetchedEarlyForTrackKey: String = ""
    private var prefetchedLateForTrackKey: String = ""

    /// Dedicated non-caching URLSession for artwork/metadata downloads so URLCache.shared never bloats RAM/disk.
    private nonisolated static let artworkSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpShouldSetCookies = false
        config.httpCookieStorage = nil
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 20
        return URLSession(configuration: config)
    }()

    /// Lazily compiles and caches control scripts strictly on `controlQueue` and ONLY for the active player,
    /// so macOS never prompts "Where is Spotify?" on Macs without Spotify installed.
    private final class ControlScriptRunner: @unchecked Sendable {
        private var cache: [String: NSAppleScript] = [:]

        func run(targetAppName: String, command: String) {
            let key = "\(targetAppName):\(command)"
            var errorDict: NSDictionary?
            if let cached = cache[key] {
                _ = cached.executeAndReturnError(&errorDict)
                if errorDict == nil {
                    return
                }
                cache.removeValue(forKey: key)
                errorDict = nil
            }
            let source = "tell application \"\(targetAppName)\" to \(command)"
            if let script = NSAppleScript(source: source) {
                script.compileAndReturnError(&errorDict)
                if errorDict == nil {
                    cache[key] = script
                    _ = script.executeAndReturnError(&errorDict)
                }
            }
        }
    }

    /// Lazily compiles and caches poll/helper scripts strictly on `scriptQueue` and ONLY for running players,
    /// avoiding AppleScript recompilation overhead and never prompting for uninstalled players.
    private final class PollScriptCache: @unchecked Sendable {
        private var cache: [String: NSAppleScript] = [:]

        func script(key: String, source: String) -> NSAppleScript? {
            if let existing = cache[key] {
                return existing
            }
            guard let created = NSAppleScript(source: source) else { return nil }
            var err: NSDictionary?
            created.compileAndReturnError(&err)
            if err == nil {
                cache[key] = created
            }
            return created
        }
    }

    private let controlRunner = ControlScriptRunner()
    private let pollScriptCache = PollScriptCache()

    /// Lightweight 1.5s Apple Music poll: omits multi-KB `lyrics of current track` Mach IPC payload.
    private nonisolated static let appleMusicFastScriptSource = """
    if application "Music" is running then
        tell application "Music"
            set pState to (player state as string)
            if pState is "stopped" then
                return {"stopped", "", "", "", 0, 0, "", ""}
            end if
            set tName to ""
            set tArtist to ""
            set tAlbum to ""
            set tDur to 0
            set tPos to -1
            set tClass to ""
            try
                set tName to (name of current track as string)
            end try
            try
                set tArtist to (artist of current track as string)
            end try
            try
                set tAlbum to (album of current track as string)
            end try
            try
                set tDur to (duration of current track as real)
            end try
            try
                set tPos to (player position as real)
            end try
            try
                set tClass to (class of current track as string)
            end try
            return {pState, tName, tArtist, tAlbum, tDur, tPos, tClass, ""}
        end tell
    else
        return {"not_running", "", "", "", 0, 0, "", ""}
    end if
    """

    /// Executed strictly ONCE when the Apple Music track changes.
    private nonisolated static let appleMusicLyricsScriptSource = """
    if application "Music" is running then
        tell application "Music"
            try
                return (lyrics of current track as string)
            end try
        end tell
    end if
    return ""
    """

    private nonisolated static let appleMusicArtworkScriptSource = """
    if application "Music" is running then
        tell application "Music"
            if (count of artworks of current track) > 0 then
                return raw data of artwork 1 of current track
            end if
        end tell
    end if
    """

    private nonisolated static let appleMusicNearbyTracksScriptSource = """
    if application "Music" is running then
        tell application "Music"
            try
                -- Skip sequential playlist prefetch when Shuffle is ON so we never waste bandwidth
                -- or compete with live track switches for songs that won't play next.
                if shuffle enabled then
                    return {}
                end if
                set p to current playlist
                set totalCnt to count of tracks of p
                set idx to index of current track
                set outList to {}
                if idx < totalCnt then
                    set t1 to track (idx + 1) of p
                    set outList to outList & {name of t1 as string, artist of t1 as string, album of t1 as string, duration of t1 as real}
                end if
                if (idx + 1) < totalCnt then
                    set t2 to track (idx + 2) of p
                    set outList to outList & {name of t2 as string, artist of t2 as string, album of t2 as string, duration of t2 as real}
                end if
                if idx > 1 then
                    set tPrev to track (idx - 1) of p
                    set outList to outList & {name of tPrev as string, artist of tPrev as string, album of tPrev as string, duration of tPrev as real}
                end if
                return outList
            end try
        end tell
    end if
    return {}
    """

    private nonisolated static let spotifyScriptSource = """
    if application "Spotify" is running then
        tell application "Spotify"
            set pState to (player state as string)
            if pState is "stopped" then
                return {"stopped", "", "", "", 0, 0, "", ""}
            end if
            set tName to ""
            set tArtist to ""
            set tAlbum to ""
            set tDur to 0
            set tPos to -1
            set tArtURL to ""
            try
                set tName to (name of current track as string)
            end try
            try
                set tArtist to (artist of current track as string)
            end try
            try
                set tAlbum to (album of current track as string)
            end try
            try
                set tDur to ((duration of current track as real) / 1000.0)
            end try
            try
                set tPos to (player position as real)
            end try
            try
                set tArtURL to (artwork url of current track as string)
            end try
            return {pState, tName, tArtist, tAlbum, tDur, tPos, "", tArtURL}
        end tell
    else
        return {"not_running", "", "", "", 0, 0, "", ""}
    end if
    """

    func start() {
        stop()

        let musicObs = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.Music.playerInfo"),
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let info = notification.userInfo
            let strings = ["Player State", "Name", "Artist", "Album", "Store URL"].reduce(into: [String: String]()) {
                $0[$1] = info?[$1] as? String
            }
            let milliseconds = (info?["Total Time"] as? NSNumber)?.doubleValue ?? 0
            Task { @MainActor in
                var snapshot: [AnyHashable: Any] = strings
                snapshot["Total Time"] = milliseconds
                self?.handleAppleMusicNotification(userInfo: snapshot)
            }
        }
        distributedObservers.append(musicObs)

        let spotifyObs = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.spotify.client.PlaybackStateChanged"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refreshNow()
            }
        }
        distributedObservers.append(spotifyObs)

        schedulePollTimer(interval: 1.5)
        refreshNow()
    }

    private static let storeURLItemRegex = try! NSRegularExpression(pattern: #"[?&]i=(\d{5,15})"#)
    private static let storeURLPathIdRegex = try! NSRegularExpression(pattern: #"/(\d{6,15})(?:\?|$)"#)

    private static func extractAppleMusicTrackId(from storeURL: String?) -> String {
        guard let raw = storeURL?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return ""
        }
        let range = NSRange(raw.startIndex..<raw.endIndex, in: raw)
        if let m = storeURLItemRegex.firstMatch(in: raw, range: range),
           let r = Range(m.range(at: 1), in: raw) {
            return String(raw[r])
        }
        if let m = storeURLPathIdRegex.firstMatch(in: raw, range: range),
           let r = Range(m.range(at: 1), in: raw) {
            return String(raw[r])
        }
        return ""
    }

    /// Consumes `com.apple.Music.playerInfo` payload directly on the main thread (0ms IPC latency!)
    /// so track switches trigger lyric fetching immediately without waiting ~350ms for AppleScript.
    private func handleAppleMusicNotification(userInfo: [AnyHashable: Any]?) {
        defer { refreshNow() }
        guard let info = userInfo else { return }

        let stateStr = (info["Player State"] as? String)?.lowercased() ?? ""
        guard stateStr != "stopped" else { return }

        let name = (info["Name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !name.isEmpty else { return }
        let artist = (info["Artist"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let album = (info["Album"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let totalTimeMs: Double
        if let num = info["Total Time"] as? NSNumber {
            totalTimeMs = num.doubleValue
        } else if let dbl = info["Total Time"] as? Double {
            totalTimeMs = dbl
        } else {
            totalTimeMs = 0
        }
        let duration = totalTimeMs > 0 ? totalTimeMs / 1000.0 : 0
        let isPlaying = stateStr == "playing"
        let storeURL = info["Store URL"] as? String
        let adamId = Self.extractAppleMusicTrackId(from: storeURL)

        let instantTrack = TrackInfo(
            name: name,
            artist: artist,
            album: album,
            duration: duration,
            position: 0,
            isPlaying: isPlaying,
            isRunning: true,
            embeddedLyrics: "",
            player: .appleMusic,
            artworkURL: "",
            appleMusicTrackId: adamId
        )

        let sameMetadata = currentTrack.legacyKey == instantTrack.legacyKey
            && (album.isEmpty || currentTrack.album.isEmpty || album == currentTrack.album)
            && (duration == 0 || currentTrack.duration == 0 || abs(duration - currentTrack.duration) < 2)
        let isNewTrack = currentTrack.player != .appleMusic || !sameMetadata ||
            (!adamId.isEmpty && !currentTrack.appleMusicTrackId.isEmpty && adamId != currentTrack.appleMusicTrackId)
        if !isNewTrack, transition?.ignores(isPlaying, at: Date()) == true { return }
        if isNewTrack {
            transition = nil
            let now = Date()
            stateEpoch &+= 1
            earlyPrefetchTask?.cancel()
            scheduledEarlyPrefetchTrackKey = ""
            prefetchedEarlyForTrackKey = ""
            prefetchedLateForTrackKey = ""
            if !upcomingTracks.isEmpty {
                upcomingTracks = []
            }
            wasPolledPositionStale = false
            lastSyncedPosition = 0
            lastSyncDate = now
            lastPolledPosition = -1
            lastPolledTrackKey = instantTrack.trackKey
            lastPolledDate = now
            embeddedCheckedKey = nil
            currentTrack = instantTrack
            updateInterpolatedPosition(0)
            setInterpolationTimerActive(isPlaying)
            loadedArtworkTrackKey = instantTrack.trackKey
            loadArtwork(for: instantTrack)
            scheduleEarlyAppleMusicQueueProbe(forActiveKey: instantTrack.trackKey)
        } else {
            let stateFlipped = isPlaying != currentTrack.isPlaying
            let adamUpdated = !adamId.isEmpty && currentTrack.appleMusicTrackId != adamId
            if stateFlipped || adamUpdated {
                if stateFlipped {
                    stateEpoch &+= 1
                }
                let frozenPos = livePosition(at: Date())
                lastSyncedPosition = frozenPos
                lastSyncDate = Date()
                updateInterpolatedPosition(frozenPos)
                currentTrack = TrackInfo(
                    name: currentTrack.name,
                    artist: currentTrack.artist,
                    album: currentTrack.album,
                    duration: currentTrack.duration > 0 ? currentTrack.duration : duration,
                    position: frozenPos,
                    isPlaying: isPlaying,
                    isRunning: true,
                    embeddedLyrics: currentTrack.embeddedLyrics,
                    player: .appleMusic,
                    artworkURL: currentTrack.artworkURL,
                    appleMusicTrackId: adamUpdated ? adamId : currentTrack.appleMusicTrackId
                )
                if stateFlipped {
                    setInterpolationTimerActive(isPlaying)
                }
            }
        }
    }

    func stop() {
        confirmationTask?.cancel()
        transition = nil
        stateEpoch &+= 1
        pendingRefresh = false
        for observer in distributedObservers {
            DistributedNotificationCenter.default().removeObserver(observer)
        }
        distributedObservers.removeAll()
        pollTimer?.invalidate()
        pollTimer = nil
        currentPollInterval = 0
        stopInterpolationTimer()
        artworkTask?.cancel()
        artworkTask = nil
        earlyPrefetchTask?.cancel()
        earlyPrefetchTask = nil
        scheduledEarlyPrefetchTrackKey = ""
    }

    private func setInterpolationTimerActive(_ active: Bool) {
        if active {
            guard interpolationTimer == nil else { return }
            let timer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    self?.tickInterpolation()
                }
            }
            timer.tolerance = 0.03
            interpolationTimer = timer
        } else {
            stopInterpolationTimer()
        }
    }

    private func stopInterpolationTimer() {
        interpolationTimer?.invalidate()
        interpolationTimer = nil
    }

    private func schedulePollTimer(interval: TimeInterval) {
        guard abs(interval - currentPollInterval) > 0.05 else { return }
        pollTimer?.invalidate()
        currentPollInterval = interval
        let timer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshNow()
            }
        }
        // Coalesce background wakeups with OS timer windows to save battery
        timer.tolerance = interval * 0.25
        pollTimer = timer
    }

    func refreshNow() {
        if isQueryInFlight {
            pendingRefresh = true
            return
        }
        isQueryInFlight = true
        pendingRefresh = false

        let queryEpoch = stateEpoch
        let preferredPlayer = currentTrack.player
        let knownAMKey = currentTrack.player == .appleMusic ? (embeddedCheckedKey ?? "") : ""
        let knownAMLyrics = currentTrack.player == .appleMusic ? currentTrack.embeddedLyrics : ""
        let pollCache = self.pollScriptCache
        scriptQueue.async { [weak self] in
            let result = autoreleasepool {
                Self.executeCombinedMediaQuery(
                    preferredPlayer: preferredPlayer,
                    knownAppleMusicTrackKey: knownAMKey,
                    knownAppleMusicLyrics: knownAMLyrics,
                    pollCache: pollCache
                )
            }
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isQueryInFlight = false
                if queryEpoch != self.stateEpoch {
                    // Discard stale poll captured before a track switch, seek, or play/pause flip
                    self.pendingRefresh = false
                    self.refreshNow()
                    return
                }
                self.handleQueryResult(result)
                if self.pendingRefresh {
                    self.pendingRefresh = false
                    self.refreshNow()
                }
            }
        }
    }

    func openAutomationSettings() {
        let pane = permissionErrorMessage?.contains("辅助功能") == true ? "Accessibility" : "Automation"
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_" + pane) {
            NSWorkspace.shared.open(url)
        }
    }

    func seek(to position: TimeInterval) {
        guard position.isFinite else { return }
        let clamped = max(0, currentTrack.duration > 0 ? min(position, currentTrack.duration) : position)
        stateEpoch &+= 1
        lastSyncedPosition = clamped
        lastSyncDate = Date()
        lastPolledPosition = -1
        wasPolledPositionStale = false
        updateInterpolatedPosition(clamped)

        // QQ Music on macOS has no AppleScript seek API; clicking a lyric or progress bar aligns the local clock.
        guard currentTrack.isRunning, currentTrack.player != .qqMusic, currentTrack.player != .none else {
            return
        }

        let targetAppName = currentTrack.player == .spotify ? "Spotify" : "Music"
        let formatted = String(format: "%.2f", clamped)
        let source = """
        if application "\(targetAppName)" is running then
            tell application "\(targetAppName)"
                set player position to \(formatted)
            end tell
        end if
        """
        controlQueue.async { [weak self] in
            autoreleasepool {
                var errorDict: NSDictionary?
                if let script = NSAppleScript(source: source) {
                    _ = script.executeAndReturnError(&errorDict)
                }
            }
            Task { @MainActor [weak self] in
                self?.refreshNow()
            }
        }
    }

    static func playPauseCommand(nextPlaying: Bool, player: MediaPlayerSource) -> String {
        switch player {
        case .appleMusic, .spotify:
            return nextPlaying ? "play" : "pause"
        case .qqMusic, .none:
            return "playpause"
        }
    }

    func togglePlayPause() {
        guard currentTrack.isRunning, currentTrack.player != .none else { return }
        // Optimistic zero-latency UI update + freeze/resume local position immediately
        let nextPlaying = !currentTrack.isPlaying
        stateEpoch &+= 1
        transition = PlaybackTransition(target: nextPlaying, deadline: Date().addingTimeInterval(0.9))
        confirmationTask?.cancel()
        confirmationTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 900_000_000)
            guard !Task.isCancelled, let self, self.transition != nil else { return }
            self.transition = nil
            self.stateEpoch &+= 1
            self.refreshNow()
        }
        lastSyncedPosition = interpolatedPosition
        lastSyncDate = Date()

        currentTrack = TrackInfo(
            name: currentTrack.name,
            artist: currentTrack.artist,
            album: currentTrack.album,
            duration: currentTrack.duration,
            position: interpolatedPosition,
            isPlaying: nextPlaying,
            isRunning: currentTrack.isRunning,
            embeddedLyrics: currentTrack.embeddedLyrics,
            player: currentTrack.player,
            artworkURL: currentTrack.artworkURL,
            appleMusicTrackId: currentTrack.appleMusicTrackId
        )
        setInterpolationTimerActive(nextPlaying)

        runControlCommand(Self.playPauseCommand(nextPlaying: nextPlaying, player: currentTrack.player))
    }

    func previousTrack() {
        stateEpoch &+= 1
        transition = nil
        runControlCommand("previous track")
    }

    func nextTrack() {
        stateEpoch &+= 1
        transition = nil
        runControlCommand("next track")
    }

    private func runControlCommand(_ command: String) {
        if currentTrack.player == .qqMusic {
            controlQueue.async { [weak self] in
                autoreleasepool {
                    Self.performQQMusicControl(command: command)
                }
                Task { @MainActor [weak self] in
                    self?.refreshNow()
                }
            }
            return
        }

        let targetAppName = currentTrack.player == .spotify ? "Spotify" : "Music"
        let runner = self.controlRunner
        controlQueue.async { [weak self] in
            autoreleasepool {
                runner.run(targetAppName: targetAppName, command: command)
            }
            Task { @MainActor [weak self] in
                self?.refreshNow()
            }
        }
    }

    func livePosition(at date: Date = Date()) -> TimeInterval {
        guard currentTrack.isPlaying else { return interpolatedPosition }
        let elapsed = max(0, date.timeIntervalSince(lastSyncDate))
        let candidate = lastSyncedPosition + elapsed
        return currentTrack.duration > 0 ? min(candidate, currentTrack.duration) : candidate
    }

    private func updateInterpolatedPosition(_ value: TimeInterval) {
        guard abs(value - interpolatedPosition) >= 0.015 else { return }
        interpolatedPosition = value
        positionPublisher.send(value)
    }

    private func tickInterpolation() {
        guard currentTrack.isPlaying else { return }
        let elapsed = Date().timeIntervalSince(lastSyncDate)
        let candidate = lastSyncedPosition + elapsed
        let next = currentTrack.duration > 0 ? min(candidate, currentTrack.duration) : candidate
        updateInterpolatedPosition(next)
        maybeProbeUpcomingAppleMusicTrack(at: next)
    }

    private func maybeProbeUpcomingAppleMusicTrack(at position: TimeInterval) {
        guard currentTrack.player == .appleMusic,
              currentTrack.isPlaying,
              !currentTrack.isEmpty,
              currentTrack.duration > 20 else { return }
        let remaining = currentTrack.duration - position
        guard remaining <= 18.0 && remaining > 0.4 else { return }
        let activeKey = currentTrack.trackKey
        guard prefetchedLateForTrackKey != activeKey else { return }
        prefetchedLateForTrackKey = activeKey
        probeNearbyAppleMusicTracks(forActiveKey: activeKey)
    }

    private func scheduleEarlyAppleMusicQueueProbe(forActiveKey activeKey: String) {
        guard !activeKey.isEmpty,
              prefetchedEarlyForTrackKey != activeKey,
              scheduledEarlyPrefetchTrackKey != activeKey else { return }
        earlyPrefetchTask?.cancel()
        scheduledEarlyPrefetchTrackKey = activeKey
        earlyPrefetchTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            guard !Task.isCancelled,
                  let self,
                  self.currentTrack.player == .appleMusic,
                  self.currentTrack.trackKey == activeKey,
                  !self.currentTrack.isEmpty else { return }
            self.prefetchedEarlyForTrackKey = activeKey
            self.probeNearbyAppleMusicTracks(forActiveKey: activeKey)
        }
    }

    private func probeNearbyAppleMusicTracks(forActiveKey activeKey: String) {
        let pollCache = self.pollScriptCache
        scriptQueue.async { [weak self] in
            let results: [TrackInfo] = autoreleasepool {
                var err: NSDictionary?
                guard let script = pollCache.script(key: "appleMusicNearbyTracks", source: Self.appleMusicNearbyTracksScriptSource) else {
                    return []
                }
                let desc = script.executeAndReturnError(&err)
                guard err == nil else { return [] }
                let totalItems = desc.numberOfItems
                guard totalItems >= 4 else { return [] }

                var parsed: [TrackInfo] = []
                var seenKeys = Set<String>([activeKey])
                var idx = 1
                while idx + 3 <= totalItems {
                    let tName = (desc.atIndex(idx)?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    let tArtist = desc.atIndex(idx + 1)?.stringValue ?? ""
                    let tAlbum = desc.atIndex(idx + 2)?.stringValue ?? ""
                    let tDur = desc.atIndex(idx + 3)?.doubleValue ?? 0
                    idx += 4
                    guard !tName.isEmpty else { continue }
                    let info = TrackInfo(
                        name: tName,
                        artist: tArtist,
                        album: tAlbum,
                        duration: tDur,
                        position: 0,
                        isPlaying: false,
                        isRunning: true,
                        embeddedLyrics: "",
                        player: .appleMusic,
                        artworkURL: ""
                    )
                    if seenKeys.insert(info.trackKey).inserted {
                        parsed.append(info)
                    }
                }
                return parsed
            }

            guard !results.isEmpty else { return }
            Task { @MainActor [weak self] in
                guard let self, self.currentTrack.trackKey == activeKey else { return }
                let newKeys = results.map(\.trackKey)
                let oldKeys = self.upcomingTracks.map(\.trackKey)
                if newKeys != oldKeys {
                    self.upcomingTracks = results
                }
            }
        }
    }

    private func handleQueryResult(_ result: Result<TrackInfo, MusicScriptError>) {
        switch result {
        case .success(var track):
            if permissionErrorMessage != nil {
                permissionErrorMessage = nil
            }
            let now = Date()

            let sameRecording = track.legacyKey == currentTrack.legacyKey
                && (currentTrack.album.isEmpty || track.album == currentTrack.album)
                && (currentTrack.duration == 0 || abs(track.duration - currentTrack.duration) < 2)
            let preserveID = sameRecording && currentTrack.player == .appleMusic && track.player == .appleMusic
                && track.appleMusicTrackId.isEmpty && !currentTrack.appleMusicTrackId.isEmpty
            let trackChanged = !preserveID && (track.trackKey != currentTrack.trackKey || track.player != currentTrack.player)
            // Resolve the missing Apple Music ID before comparing a poll with the notification.
            if !trackChanged, transition?.ignores(track.isPlaying, at: now) == true { return }
            embeddedCheckedKey = track.player == .appleMusic && !track.isEmpty ? track.trackKey : nil
            if trackChanged {
                transition = nil
                earlyPrefetchTask?.cancel()
                scheduledEarlyPrefetchTrackKey = ""
                prefetchedEarlyForTrackKey = ""
                prefetchedLateForTrackKey = ""
                if !upcomingTracks.isEmpty {
                    upcomingTracks = []
                }
            }

            // Preserve appleMusicTrackId captured from com.apple.Music.playerInfo Store URL
            if preserveID {
                track = TrackInfo(
                    name: track.name,
                    artist: track.artist,
                    album: track.album,
                    duration: track.duration,
                    position: track.position,
                    isPlaying: track.isPlaying,
                    isRunning: track.isRunning,
                    embeddedLyrics: track.embeddedLyrics,
                    player: track.player,
                    artworkURL: track.artworkURL,
                    appleMusicTrackId: currentTrack.appleMusicTrackId
                )
            }

            // Preserve enriched QQ Music metadata (album & duration) fetched asynchronously across AX polls
            if track.player == .qqMusic && !trackChanged {
                let mergedAlbum = track.album.isEmpty ? currentTrack.album : track.album
                let mergedDuration = track.duration > 0 ? track.duration : currentTrack.duration
                let mergedArt = track.artworkURL.isEmpty ? currentTrack.artworkURL : track.artworkURL
                track = TrackInfo(
                    name: track.name,
                    artist: track.artist,
                    album: mergedAlbum,
                    duration: mergedDuration,
                    position: track.position,
                    isPlaying: track.isPlaying,
                    isRunning: track.isRunning,
                    embeddedLyrics: track.embeddedLyrics,
                    player: track.player,
                    artworkURL: mergedArt
                )
            }

            let stateChanged = track.isPlaying != currentTrack.isPlaying || track.isRunning != currentTrack.isRunning
            let metaChanged = trackChanged || stateChanged
                || track.album != currentTrack.album
                || abs(track.duration - currentTrack.duration) > 0.5
                || track.artworkURL != currentTrack.artworkURL
                || track.embeddedLyrics != currentTrack.embeddedLyrics

            // Never publish currentTrack solely for 0.8s position ticks (prevents continuous SwiftUI re-diffs)
            if metaChanged {
                currentTrack = track
            }

            if track.isPlaying {
                schedulePollTimer(interval: 1.5)
                setInterpolationTimerActive(true)
            } else if track.isRunning {
                schedulePollTimer(interval: 3.0)
                setInterpolationTimerActive(false)
            } else {
                schedulePollTimer(interval: 4.5)
                setInterpolationTimerActive(false)
            }

            let isSameTrack = !trackChanged && lastPolledTrackKey == track.trackKey && lastPolledPosition >= 0
            let polledUnchanged = isSameTrack && abs(track.position - lastPolledPosition) < 0.005
            let elapsedSinceLastPoll = now.timeIntervalSince(lastPolledDate)
            let isStaleWhilePlaying = track.isPlaying && !stateChanged && polledUnchanged && elapsedSinceLastPoll >= 0.8
            // Keep protecting against frozen AppleScript positions both on the pause transition
            // (even when optimistic togglePlayPause or playerInfo already set isPlaying = false)
            // AND on every subsequent 3s poll while paused.
            let isStaleOnPause = !track.isPlaying && isSameTrack && polledUnchanged && wasPolledPositionStale
            let isBogusZeroOnPause = !track.isPlaying && !trackChanged && track.position >= 0 && track.position < 0.05 && interpolatedPosition > 2.0

            if trackChanged {
                wasPolledPositionStale = false
            } else if isStaleWhilePlaying {
                wasPolledPositionStale = true
            } else if !polledUnchanged && track.position >= 0 && !isBogusZeroOnPause {
                wasPolledPositionStale = false
            }

            if track.position >= 0 && !isBogusZeroOnPause {
                lastPolledPosition = track.position
                lastPolledTrackKey = track.trackKey
                lastPolledDate = now
            }

            if track.position < 0 {
                // Player does not expose live playback timestamp (e.g. macOS QQ Music, or transient AppleScript error)
                if trackChanged {
                    lastSyncedPosition = 0
                    lastSyncDate = now
                    lastPolledPosition = -1
                    wasPolledPositionStale = false
                    updateInterpolatedPosition(0)
                } else if stateChanged || !track.isPlaying {
                    lastSyncedPosition = interpolatedPosition
                    lastSyncDate = now
                } else if track.isPlaying {
                    tickInterpolation()
                }
            } else if isStaleWhilePlaying {
                // Apple Music's AppleScript `player position` occasionally freezes on HLS/Lossless streams.
                // Keep our local clock advancing instead of rewinding to the stale position every 1.5s.
                tickInterpolation()
            } else if isStaleOnPause || isBogusZeroOnPause {
                // Keep the frozen accurate interpolated position on pause rather than snapping back to 0:00 or stale AppleScript time.
                lastSyncedPosition = interpolatedPosition
                lastSyncDate = now
            } else {
                let drift = abs(track.position - interpolatedPosition)
                if trackChanged || stateChanged || !track.isPlaying || drift > 0.35 {
                    lastSyncedPosition = track.position
                    lastSyncDate = now
                    updateInterpolatedPosition(track.position)
                }
            }

            if trackChanged || (loadedArtworkTrackKey != track.trackKey && !track.isEmpty) {
                if track.isEmpty {
                    loadedArtworkTrackKey = ""
                    artworkTask?.cancel()
                    artworkImage = nil
                    ambientArtworkImage = nil
                    ambientLuminance = 0.25
                } else {
                    loadedArtworkTrackKey = track.trackKey
                    loadArtwork(for: track)
                }
            }

            if track.player == .appleMusic && !track.isEmpty
                && (trackChanged || (prefetchedEarlyForTrackKey != track.trackKey && scheduledEarlyPrefetchTrackKey != track.trackKey)) {
                scheduleEarlyAppleMusicQueueProbe(forActiveKey: track.trackKey)
            }
        case .failure(let error):
            switch error {
            case .permissionDenied(let msg):
                if permissionErrorMessage != msg {
                    permissionErrorMessage = msg
                }
                schedulePollTimer(interval: 4.0)
                setInterpolationTimerActive(false)
            case .scriptError:
                break
            }
        }
    }

    private enum MusicScriptError: Error {
        case permissionDenied(String)
        case scriptError(String)
    }

    private nonisolated static func executeCombinedMediaQuery(
        preferredPlayer: MediaPlayerSource,
        knownAppleMusicTrackKey: String,
        knownAppleMusicLyrics: String,
        pollCache: PollScriptCache
    ) -> Result<TrackInfo, MusicScriptError> {
        // Query each bundle identifier directly instead of bridging all ~150 running apps every poll tick
        let musicRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.Music").isEmpty
        let spotifyRunning = !NSRunningApplication.runningApplications(withBundleIdentifier: "com.spotify.client").isEmpty
        let qqApp = NSRunningApplication.runningApplications(withBundleIdentifier: "com.tencent.QQMusicMac").first

        var candidates: [TrackInfo] = []
        var permError: String?

        if musicRunning {
            switch querySingleApp(
                cacheKey: "appleMusicFast",
                source: appleMusicFastScriptSource,
                player: .appleMusic,
                pollCache: pollCache
            ) {
            case .success(let info):
                if !info.isEmpty {
                    let embedded: String
                    if info.trackKey == knownAppleMusicTrackKey {
                        embedded = knownAppleMusicLyrics
                    } else if info.embeddedLyrics.lowercased().contains("file") {
                        // Only local file tracks carry embedded AppleScript lyrics; skip slow 134ms IPC for streaming tracks
                        embedded = queryAppleMusicEmbeddedLyrics(pollCache: pollCache)
                    } else {
                        embedded = ""
                    }
                    candidates.append(TrackInfo(
                        name: info.name,
                        artist: info.artist,
                        album: info.album,
                        duration: info.duration,
                        position: info.position,
                        isPlaying: info.isPlaying,
                        isRunning: info.isRunning,
                        embeddedLyrics: embedded,
                        player: info.player,
                        artworkURL: info.artworkURL,
                        appleMusicTrackId: info.appleMusicTrackId
                    ))
                } else {
                    candidates.append(info)
                }
            case .failure(.permissionDenied(let msg)):
                permError = msg
            case .failure(.scriptError):
                break
            }
        }

        if spotifyRunning {
            switch querySingleApp(
                cacheKey: "spotify",
                source: spotifyScriptSource,
                player: .spotify,
                pollCache: pollCache
            ) {
            case .success(let info):
                candidates.append(info)
            case .failure(.permissionDenied(let msg)):
                if permError == nil { permError = msg }
            case .failure(.scriptError):
                break
            }
        }

        if let qqApp {
            switch queryQQMusicViaAccessibility(pid: qqApp.processIdentifier) {
            case .success(let info):
                candidates.append(info)
            case .failure(.permissionDenied(let msg)):
                if permError == nil && !musicRunning && !spotifyRunning { permError = msg }
            case .failure(.scriptError):
                break
            }
        }

        // Pick actively playing track first; prefer current player if both are playing
        let playing = candidates.filter { $0.isPlaying && !$0.isEmpty }
        if let active = playing.first(where: { $0.player == preferredPlayer }) ?? playing.first {
            return .success(active)
        }

        // Otherwise pick paused track with valid metadata
        let nonEmpty = candidates.filter { !$0.isEmpty }
        if let paused = nonEmpty.first(where: { $0.player == preferredPlayer }) ?? nonEmpty.first {
            return .success(paused)
        }

        if let permError {
            return .failure(.permissionDenied(permError))
        }

        if let runningIdle = candidates.first(where: { $0.isRunning }) {
            return .success(runningIdle)
        }

        return .success(.idle)
    }

    private nonisolated static func queryAppleMusicEmbeddedLyrics(pollCache: PollScriptCache) -> String {
        guard let script = pollCache.script(key: "appleMusicLyrics", source: appleMusicLyricsScriptSource) else {
            return ""
        }
        var errorDict: NSDictionary?
        let descriptor = script.executeAndReturnError(&errorDict)
        if errorDict != nil { return "" }
        return descriptor.stringValue ?? ""
    }

    private nonisolated static func querySingleApp(
        cacheKey: String,
        source: String,
        player: MediaPlayerSource,
        pollCache: PollScriptCache
    ) -> Result<TrackInfo, MusicScriptError> {
        var errorDict: NSDictionary?
        guard let script = pollCache.script(key: cacheKey, source: source) else {
            return .failure(.scriptError("无法创建 AppleScript"))
        }
        let descriptor = script.executeAndReturnError(&errorDict)
        if let errorDict {
            let code = errorDict[NSAppleScript.errorNumber] as? Int ?? 0
            let message = errorDict[NSAppleScript.errorMessage] as? String ?? "AppleScript 错误"
            if code == -1743 {
                return .failure(.permissionDenied("请在「系统设置 → 隐私与安全性 → 自动化」中允许本应用控制「\(player.rawValue)」"))
            }
            return .failure(.scriptError("\(code): \(message)"))
        }

        let state = descriptor.atIndex(1)?.stringValue ?? "not_running"
        if state == "not_running" {
            return .success(.idle)
        }
        if state == "stopped" {
            return .success(TrackInfo(
                name: "",
                artist: "",
                album: "",
                duration: 0,
                position: 0,
                isPlaying: false,
                isRunning: true,
                embeddedLyrics: "",
                player: player,
                artworkURL: ""
            ))
        }

        let name = descriptor.atIndex(2)?.stringValue ?? ""
        let artist = descriptor.atIndex(3)?.stringValue ?? ""
        let album = descriptor.atIndex(4)?.stringValue ?? ""
        let duration = descriptor.atIndex(5)?.doubleValue ?? 0
        let position = descriptor.atIndex(6)?.doubleValue ?? 0
        let embedded = descriptor.atIndex(7)?.stringValue ?? ""
        let artURL = descriptor.atIndex(8)?.stringValue ?? ""

        return .success(TrackInfo(
            name: name,
            artist: artist,
            album: album,
            duration: duration,
            position: position,
            isPlaying: state == "playing",
            isRunning: true,
            embeddedLyrics: embedded,
            player: player,
            artworkURL: artURL
        ))
    }

    // MARK: - QQ Music (macOS Accessibility Adapter)

    /// Caches the discovered `播放控制栏` AXUIElement per QQMusic PID so 1.5s polling performs 4 IPC reads
    /// instead of traversing the entire 8-level window hierarchy (~60 IPC reads) on every tick.
    private final class QQMusicAXCache: @unchecked Sendable {
        private let lock = NSLock()
        private var cachedPid: pid_t = 0
        private var cachedBar: AXUIElement?

        func resolveControlBarChildren(pid: pid_t) -> [AXUIElement]? {
            lock.lock()
            let existing = (cachedPid == pid) ? cachedBar : nil
            lock.unlock()

            if let existing,
               let children = MusicMonitor.axAttr(existing, kAXChildrenAttribute) as? [AXUIElement],
               !children.isEmpty {
                return children
            }

            let axApp = AXUIElementCreateApplication(pid)
            guard let windows = MusicMonitor.axAttr(axApp, kAXWindowsAttribute) as? [AXUIElement], !windows.isEmpty else {
                lock.lock()
                if cachedPid == pid {
                    cachedBar = nil
                    cachedPid = 0
                }
                lock.unlock()
                return nil
            }
            for w in windows {
                if let bar = MusicMonitor.findQQMusicControlBar(in: w),
                   let children = MusicMonitor.axAttr(bar, kAXChildrenAttribute) as? [AXUIElement],
                   !children.isEmpty {
                    lock.lock()
                    cachedPid = pid
                    cachedBar = bar
                    lock.unlock()
                    return children
                }
            }
            lock.lock()
            if cachedPid == pid {
                cachedBar = nil
                cachedPid = 0
            }
            lock.unlock()
            return nil
        }
    }

    private nonisolated static let qqAXCache = QQMusicAXCache()

    private nonisolated static func axAttr(_ el: AXUIElement, _ key: String) -> AnyObject? {
        var val: AnyObject?
        AXUIElementCopyAttributeValue(el, key as CFString, &val)
        return val
    }

    private nonisolated static func findQQMusicControlBar(in root: AXUIElement, depth: Int = 0) -> AXUIElement? {
        if depth > 8 { return nil }
        if (axAttr(root, kAXDescriptionAttribute) as? String) == "播放控制栏" {
            return root
        }
        guard let children = axAttr(root, kAXChildrenAttribute) as? [AXUIElement] else { return nil }
        for child in children {
            if let found = findQQMusicControlBar(in: child, depth: depth + 1) {
                return found
            }
        }
        return nil
    }

    private nonisolated static func queryQQMusicViaAccessibility(pid: pid_t) -> Result<TrackInfo, MusicScriptError> {
        guard AXIsProcessTrusted() else {
            return .failure(.permissionDenied("请在「系统设置 → 隐私与安全性 → 辅助功能」中勾选本应用以读取 QQ 音乐"))
        }

        guard let children = qqAXCache.resolveControlBarChildren(pid: pid) else {
            return .success(TrackInfo(
                name: "", artist: "", album: "", duration: 0, position: -1,
                isPlaying: false, isRunning: true, embeddedLyrics: "", player: .qqMusic, artworkURL: ""
            ))
        }

        var isPlaying = false
        var trackName = ""
        var artistName = ""

        for child in children {
            let desc = (axAttr(child, kAXDescriptionAttribute) as? String) ?? ""
            if desc == "暂停播放" || desc == "暂停" {
                isPlaying = true
            } else if desc.hasPrefix("歌曲名：") || desc.hasPrefix("歌曲名:") {
                let cleaned = desc
                    .replacingOccurrences(of: "歌曲名：", with: "")
                    .replacingOccurrences(of: "歌曲名:", with: "")
                if let sepRange = cleaned.range(of: " - 歌手名：") ?? cleaned.range(of: " - 歌手名:") {
                    trackName = String(cleaned[..<sepRange.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                    artistName = String(cleaned[sepRange.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    trackName = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }

        return .success(TrackInfo(
            name: trackName,
            artist: artistName,
            album: "",
            duration: 0,
            position: -1,
            isPlaying: isPlaying,
            isRunning: true,
            embeddedLyrics: "",
            player: .qqMusic,
            artworkURL: ""
        ))
    }

    private nonisolated static func performQQMusicControl(command: String) {
        guard AXIsProcessTrusted(),
              let qqApp = NSRunningApplication.runningApplications(withBundleIdentifier: "com.tencent.QQMusicMac").first,
              let children = qqAXCache.resolveControlBarChildren(pid: qqApp.processIdentifier) else {
            return
        }
        for child in children {
            let desc = (axAttr(child, kAXDescriptionAttribute) as? String) ?? ""
            let matched: Bool = {
                switch command {
                case "playpause": return desc == "暂停播放" || desc == "开始播放" || desc == "暂停" || desc == "播放"
                case "previous track": return desc == "上一首"
                case "next track": return desc == "下一首"
                default: return false
                }
            }()
            if matched {
                AXUIElementPerformAction(child, kAXPressAction as CFString)
                return
            }
        }
    }

    private nonisolated static let rgbColorSpace = CGColorSpaceCreateDeviceRGB()

    /// Subsamples artwork directly during decode via ImageIO (never allocating a full 3000×3000 RGBA bitmap),
    /// then renders a vibrant 256px blurred ambient backdrop + average luminance via Accelerate vImage
    /// with zero CoreImage / Metal shader / IOSurface memory overhead.
    private nonisolated static func prepareArtworkImages(from data: Data) -> (display: CGImage, ambient: CGImage?, luminance: Double)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }

        let displayOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 600,
            kCGImageSourceShouldCacheImmediately: false,
            kCGImageSourceShouldCache: false
        ]
        guard let displayCG = CGImageSourceCreateThumbnailAtIndex(source, 0, displayOpts as CFDictionary) else {
            return nil
        }

        let ambientOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 256,
            kCGImageSourceShouldCacheImmediately: false,
            kCGImageSourceShouldCache: false
        ]
        let thumbCG = CGImageSourceCreateThumbnailAtIndex(source, 0, ambientOpts as CFDictionary) ?? displayCG
        let aw = thumbCG.width
        let ah = thumbCG.height
        guard aw > 0 && ah > 0 else {
            return (displayCG, nil, 0.25)
        }

        let bytesPerRow = aw * 4
        var bufA = [UInt8](repeating: 0, count: bytesPerRow * ah)
        let bitmapInfo = CGImageAlphaInfo.noneSkipLast.rawValue
        let drew = bufA.withUnsafeMutableBytes { ptr -> Bool in
            guard let base = ptr.baseAddress,
                  let ctx = CGContext(
                    data: base,
                    width: aw,
                    height: ah,
                    bitsPerComponent: 8,
                    bytesPerRow: bytesPerRow,
                    space: rgbColorSpace,
                    bitmapInfo: bitmapInfo
                  ) else {
                return false
            }
            ctx.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
            ctx.fill(CGRect(x: 0, y: 0, width: aw, height: ah))
            ctx.draw(thumbCG, in: CGRect(x: 0, y: 0, width: aw, height: ah))
            return true
        }
        guard drew else {
            return (displayCG, nil, 0.25)
        }

        // Single-pass vibrancy boost (saturation 1.38, contrast 1.06, brightness +0.02) + Rec.709 average luminance
        var lumSum = 0.0
        let pixelCount = aw * ah
        for i in stride(from: 0, to: bufA.count, by: 4) {
            var r = Double(bufA[i]) / 255.0
            var g = Double(bufA[i + 1]) / 255.0
            var b = Double(bufA[i + 2]) / 255.0
            let luma = 0.2126 * r + 0.7152 * g + 0.0722 * b
            r = luma + (r - luma) * 1.38
            g = luma + (g - luma) * 1.38
            b = luma + (b - luma) * 1.38
            r = min(1.0, max(0.0, (r - 0.5) * 1.06 + 0.5 + 0.02))
            g = min(1.0, max(0.0, (g - 0.5) * 1.06 + 0.5 + 0.02))
            b = min(1.0, max(0.0, (b - 0.5) * 1.06 + 0.5 + 0.02))
            lumSum += 0.2126 * r + 0.7152 * g + 0.0722 * b
            bufA[i] = UInt8((r * 255.0).rounded())
            bufA[i + 1] = UInt8((g * 255.0).rounded())
            bufA[i + 2] = UInt8((b * 255.0).rounded())
            bufA[i + 3] = 255
        }
        let avgLuminance = lumSum / Double(max(1, pixelCount))

        // 3-pass box blur approximates Gaussian sigma≈34 at 256px (k ≈ 2*sigma = 67), scaled proportionally for smaller inputs
        let scaledK = Int((Double(max(aw, ah)) * (67.0 / 256.0)).rounded())
        let kernel = UInt32(max(3, min(99, scaledK | 1)))
        var bufB = [UInt8](repeating: 0, count: bytesPerRow * ah)
        let blurOK: Bool = bufA.withUnsafeMutableBytes { pA in
            bufB.withUnsafeMutableBytes { pB in
                guard let addrA = pA.baseAddress, let addrB = pB.baseAddress else { return false }
                var vA = vImage_Buffer(data: addrA, height: vImagePixelCount(ah), width: vImagePixelCount(aw), rowBytes: bytesPerRow)
                var vB = vImage_Buffer(data: addrB, height: vImagePixelCount(ah), width: vImagePixelCount(aw), rowBytes: bytesPerRow)
                let flags = vImage_Flags(kvImageEdgeExtend)
                let tempSize = vImageBoxConvolve_ARGB8888(&vA, &vB, nil, 0, 0, kernel, kernel, nil, flags | vImage_Flags(kvImageGetTempBufferSize))
                guard tempSize >= 0 else { return false }
                let tempPtr = tempSize > 0 ? UnsafeMutableRawPointer.allocate(byteCount: tempSize, alignment: 16) : nil
                defer { tempPtr?.deallocate() }
                let e1 = vImageBoxConvolve_ARGB8888(&vA, &vB, tempPtr, 0, 0, kernel, kernel, nil, flags)
                let e2 = vImageBoxConvolve_ARGB8888(&vB, &vA, tempPtr, 0, 0, kernel, kernel, nil, flags)
                let e3 = vImageBoxConvolve_ARGB8888(&vA, &vB, tempPtr, 0, 0, kernel, kernel, nil, flags)
                return e1 == kvImageNoError && e2 == kvImageNoError && e3 == kvImageNoError
            }
        }

        let ambientCG: CGImage?
        if blurOK, let provider = CGDataProvider(data: Data(bufB) as CFData) {
            ambientCG = CGImage(
                width: aw,
                height: ah,
                bitsPerComponent: 8,
                bitsPerPixel: 32,
                bytesPerRow: bytesPerRow,
                space: rgbColorSpace,
                bitmapInfo: CGBitmapInfo(rawValue: bitmapInfo),
                provider: provider,
                decode: nil,
                shouldInterpolate: true,
                intent: .defaultIntent
            )
        } else {
            ambientCG = nil
        }

        return (displayCG, ambientCG, avgLuminance)
    }

    private func applyArtworkData(_ data: Data, targetKey: String) async {
        let prepared = await Task.detached(priority: .utility) {
            Self.prepareArtworkImages(from: data)
        }.value

        guard !Task.isCancelled, loadedArtworkTrackKey == targetKey else { return }
        if let prepared {
            self.artworkImage = NSImage(
                cgImage: prepared.display,
                size: NSSize(width: prepared.display.width, height: prepared.display.height)
            )
            self.ambientLuminance = prepared.luminance
            if let amb = prepared.ambient {
                self.ambientArtworkImage = NSImage(
                    cgImage: amb,
                    size: NSSize(width: amb.width, height: amb.height)
                )
            } else {
                self.ambientArtworkImage = self.artworkImage
            }
        } else if let fallback = NSImage(data: data) {
            self.artworkImage = fallback
            self.ambientArtworkImage = fallback
            self.ambientLuminance = 0.25
        }
    }

    private func loadArtwork(for track: TrackInfo) {
        artworkTask?.cancel()
        let targetKey = track.trackKey

        artworkTask = Task { [weak self] in
            // 1. Direct artwork URL (Spotify provides HTTPS artwork URL directly)
            if !track.artworkURL.isEmpty, let directURL = URL(string: track.artworkURL) {
                if let (data, _) = try? await Self.artworkSession.data(from: directURL),
                   !data.isEmpty,
                   !Task.isCancelled,
                   self?.loadedArtworkTrackKey == targetKey {
                    await self?.applyArtworkData(data, targetKey: targetKey)
                    return
                }
            }

            // 2. Local Apple Music artwork raw data via cached compiled AppleScript
            if track.player == .appleMusic {
                let pollCache = self?.pollScriptCache
                let embeddedData: Data? = await withCheckedContinuation { continuation in
                    guard let self, let pollCache else {
                        continuation.resume(returning: nil)
                        return
                    }
                    self.scriptQueue.async {
                        let rawData: Data? = autoreleasepool {
                            var errorDict: NSDictionary?
                            if let script = pollCache.script(key: "appleMusicArtwork", source: Self.appleMusicArtworkScriptSource) {
                                let desc = script.executeAndReturnError(&errorDict)
                                if errorDict == nil {
                                    let data = desc.data
                                    if !data.isEmpty {
                                        return data
                                    }
                                }
                            }
                            return nil
                        }
                        continuation.resume(returning: rawData)
                    }
                }

                if Task.isCancelled { return }
                if let embeddedData {
                    await self?.applyArtworkData(embeddedData, targetKey: targetKey)
                    return
                }
            }

            // 2.5 QQ Music public metadata & high-res album artwork
            if track.player == .qqMusic {
                let q = "\(LRCParser.normalizeQuery(track.name)) \(LRCParser.normalizeQuery(track.artist))"
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !q.isEmpty, var comps = URLComponents(string: "https://c.y.qq.com/soso/fcgi-bin/client_search_cp") {
                    comps.queryItems = [
                        URLQueryItem(name: "p", value: "1"),
                        URLQueryItem(name: "n", value: "3"),
                        URLQueryItem(name: "w", value: q),
                        URLQueryItem(name: "format", value: "json")
                    ]
                    if let url = comps.url {
                        var req = URLRequest(url: url)
                        req.setValue("Mozilla/5.0", forHTTPHeaderField: "User-Agent")
                        req.setValue("https://y.qq.com/", forHTTPHeaderField: "Referer")
                        struct QQMetaResp: Decodable {
                            struct DataB: Decodable {
                                struct SongB: Decodable {
                                    struct Song: Decodable {
                                        let albummid: String?
                                        let albumname: String?
                                        let interval: Int?
                                    }
                                    let list: [Song]?
                                }
                                let song: SongB?
                            }
                            let data: DataB?
                        }
                        if let (data, _) = try? await Self.artworkSession.data(for: req),
                           let parsed = try? JSONDecoder().decode(QQMetaResp.self, from: data),
                           let first = parsed.data?.song?.list?.first {
                            if !Task.isCancelled, let self, self.loadedArtworkTrackKey == targetKey {
                                let dur = first.interval.map { Double($0) } ?? self.currentTrack.duration
                                let alb = (first.albumname?.isEmpty == false) ? first.albumname! : self.currentTrack.album
                                if dur != self.currentTrack.duration || alb != self.currentTrack.album {
                                    self.currentTrack = TrackInfo(
                                        name: self.currentTrack.name,
                                        artist: self.currentTrack.artist,
                                        album: alb,
                                        duration: dur,
                                        position: self.interpolatedPosition,
                                        isPlaying: self.currentTrack.isPlaying,
                                        isRunning: self.currentTrack.isRunning,
                                        embeddedLyrics: self.currentTrack.embeddedLyrics,
                                        player: self.currentTrack.player,
                                        artworkURL: self.currentTrack.artworkURL
                                    )
                                }
                            }
                            if let albumMid = first.albummid, !albumMid.isEmpty,
                               let imgURL = URL(string: "https://y.gtimg.cn/music/photo_new/T002R500x500M000\(albumMid).jpg"),
                               let (imgData, _) = try? await Self.artworkSession.data(from: imgURL),
                               !imgData.isEmpty,
                               !Task.isCancelled,
                               self?.loadedArtworkTrackKey == targetKey {
                                await self?.applyArtworkData(imgData, targetKey: targetKey)
                                return
                            }
                        }
                    }
                }
            }

            // 3. Fallback to iTunes Search API
            let query = "\(LRCParser.normalizeQuery(track.name)) \(LRCParser.normalizeQuery(track.artist))"
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty,
                  var comps = URLComponents(string: "https://itunes.apple.com/search") else {
                if self?.loadedArtworkTrackKey == targetKey {
                    self?.artworkImage = nil
                    self?.ambientArtworkImage = nil
                }
                return
            }
            comps.queryItems = [
                URLQueryItem(name: "term", value: query),
                URLQueryItem(name: "entity", value: "song"),
                URLQueryItem(name: "limit", value: "1")
            ]
            guard let url = comps.url else { return }

            struct ITunesSearchResponse: Decodable {
                struct Item: Decodable {
                    let artworkUrl100: String?
                }
                let results: [Item]?
            }

            do {
                let (data, _) = try await Self.artworkSession.data(from: url)
                if Task.isCancelled { return }
                let res = try JSONDecoder().decode(ITunesSearchResponse.self, from: data)
                if let rawUrl = res.results?.first?.artworkUrl100 {
                    let highRes = rawUrl.replacingOccurrences(of: "100x100bb", with: "600x600bb")
                    if let imgUrl = URL(string: highRes) {
                        let (imgData, _) = try await Self.artworkSession.data(from: imgUrl)
                        if !imgData.isEmpty, !Task.isCancelled, self?.loadedArtworkTrackKey == targetKey {
                            await self?.applyArtworkData(imgData, targetKey: targetKey)
                            return
                        }
                    }
                }
                if !Task.isCancelled, self?.loadedArtworkTrackKey == targetKey {
                    self?.artworkImage = nil
                    self?.ambientArtworkImage = nil
                }
            } catch {
                if !Task.isCancelled, self?.loadedArtworkTrackKey == targetKey {
                    self?.artworkImage = nil
                    self?.ambientArtworkImage = nil
                }
            }
        }
    }
}
