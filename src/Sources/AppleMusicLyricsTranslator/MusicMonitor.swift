import Foundation
import AppKit
import ApplicationServices
import Combine
import CoreImage

@MainActor
final class MusicMonitor: ObservableObject {
    @Published private(set) var currentTrack: TrackInfo = .idle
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
    private var lastPolledTrackKey: String = ""
    private var lastPolledDate: Date = .distantPast
    private var wasPolledPositionStale: Bool = false
    private var optimisticPlayState: Bool?
    private var optimisticPlayStateUntil: Date = .distantPast
    private var isQueryInFlight = false
    private var artworkTask: Task<Void, Never>?
    private var loadedArtworkTrackKey: String = ""

    /// Lazily compiles and caches control scripts strictly on `controlQueue` and ONLY for the active player,
    /// so macOS never prompts "Where is Spotify?" on Macs without Spotify installed.
    private final class ControlScriptRunner: @unchecked Sendable {
        private var cache: [String: NSAppleScript] = [:]

        func run(targetAppName: String, command: String) {
            let key = "\(targetAppName):\(command)"
            var errorDict: NSDictionary?
            if let cached = cache[key] {
                _ = cached.executeAndReturnError(&errorDict)
                return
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

    /// Lazily compiles and caches poll scripts strictly on `scriptQueue` and ONLY for running players,
    /// avoiding 1Hz AppleScript recompilation overhead and never prompting for uninstalled players.
    private final class PollScriptCache: @unchecked Sendable {
        private var cache: [MediaPlayerSource: NSAppleScript] = [:]

        func script(for player: MediaPlayerSource, source: String) -> NSAppleScript? {
            if let existing = cache[player] {
                return existing
            }
            guard let created = NSAppleScript(source: source) else { return nil }
            var err: NSDictionary?
            created.compileAndReturnError(&err)
            if err == nil {
                cache[player] = created
            }
            return created
        }
    }

    private let controlRunner = ControlScriptRunner()
    private let pollScriptCache = PollScriptCache()

    private nonisolated static let appleMusicScriptSource = """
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
            set tPos to 0
            set tLyrics to ""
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
                set tLyrics to (lyrics of current track as string)
            end try
            return {pState, tName, tArtist, tAlbum, tDur, tPos, tLyrics, ""}
        end tell
    else
        return {"not_running", "", "", "", 0, 0, "", ""}
    end if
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
            set tPos to 0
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

        let notificationNames = [
            Notification.Name("com.apple.Music.playerInfo"),
            Notification.Name("com.spotify.client.PlaybackStateChanged")
        ]
        for name in notificationNames {
            let obs = DistributedNotificationCenter.default().addObserver(
                forName: name,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.refreshNow()
                }
            }
            distributedObservers.append(obs)
        }

        schedulePollTimer(interval: 1.5)
        refreshNow()
    }

    func stop() {
        for observer in distributedObservers {
            DistributedNotificationCenter.default().removeObserver(observer)
        }
        distributedObservers.removeAll()
        pollTimer?.invalidate()
        pollTimer = nil
        currentPollInterval = 0
        stopInterpolationTimer()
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
        guard !isQueryInFlight else { return }
        isQueryInFlight = true

        let preferredPlayer = currentTrack.player
        let pollCache = self.pollScriptCache
        scriptQueue.async { [weak self] in
            let result = Self.executeCombinedMediaQuery(preferredPlayer: preferredPlayer, pollCache: pollCache)
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.isQueryInFlight = false
                self.handleQueryResult(result)
            }
        }
    }

    func openAutomationSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Automation") {
            NSWorkspace.shared.open(url)
        }
    }

    func seek(to position: TimeInterval) {
        let clamped = max(0, currentTrack.duration > 0 ? min(position, currentTrack.duration) : position)
        lastSyncedPosition = clamped
        lastSyncDate = Date()
        lastPolledPosition = -1
        wasPolledPositionStale = false
        updateInterpolatedPosition(clamped)

        // QQ Music on macOS has no AppleScript seek API; clicking a lyric or progress bar aligns the local clock.
        if currentTrack.player == .qqMusic {
            return
        }

        let targetAppName: String
        switch currentTrack.player {
        case .spotify:
            targetAppName = "Spotify"
        case .appleMusic, .none, .qqMusic:
            targetAppName = "Music"
        }

        let formatted = String(format: "%.2f", clamped)
        let source = """
        if application "\(targetAppName)" is running then
            tell application "\(targetAppName)"
                set player position to \(formatted)
            end tell
        end if
        """
        scriptQueue.async { [weak self] in
            var errorDict: NSDictionary?
            if let script = NSAppleScript(source: source) {
                _ = script.executeAndReturnError(&errorDict)
            }
            Task { @MainActor [weak self] in
                self?.refreshNow()
            }
        }
    }

    func togglePlayPause() {
        // Optimistic zero-latency UI update + freeze/resume local position immediately
        let nextPlaying = !currentTrack.isPlaying
        optimisticPlayState = nextPlaying
        optimisticPlayStateUntil = Date().addingTimeInterval(0.9)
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
            artworkURL: currentTrack.artworkURL
        )
        setInterpolationTimerActive(nextPlaying)

        runControlCommand("playpause")
    }

    func previousTrack() {
        optimisticPlayState = nil
        optimisticPlayStateUntil = .distantPast
        runControlCommand("previous track")
    }

    func nextTrack() {
        optimisticPlayState = nil
        optimisticPlayStateUntil = .distantPast
        runControlCommand("next track")
    }

    private func runControlCommand(_ command: String) {
        if currentTrack.player == .qqMusic {
            controlQueue.async { [weak self] in
                Self.performQQMusicControl(command: command)
                Task { @MainActor [weak self] in
                    self?.refreshNow()
                }
            }
            return
        }

        let targetAppName = currentTrack.player == .spotify ? "Spotify" : "Music"
        let runner = self.controlRunner
        controlQueue.async { [weak self] in
            runner.run(targetAppName: targetAppName, command: command)
            Task { @MainActor [weak self] in
                self?.refreshNow()
            }
        }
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
    }

    private func handleQueryResult(_ result: Result<TrackInfo, MusicScriptError>) {
        switch result {
        case .success(var track):
            if permissionErrorMessage != nil {
                permissionErrorMessage = nil
            }
            let now = Date()

            // Respect optimistic play/pause toggle briefly so an in-flight poll doesn't flicker the icon back
            if let expectedPlaying = optimisticPlayState {
                if track.isPlaying == expectedPlaying || now >= optimisticPlayStateUntil {
                    optimisticPlayState = nil
                    optimisticPlayStateUntil = .distantPast
                } else if track.trackKey == currentTrack.trackKey {
                    track = TrackInfo(
                        name: track.name,
                        artist: track.artist,
                        album: track.album,
                        duration: track.duration,
                        position: interpolatedPosition,
                        isPlaying: expectedPlaying,
                        isRunning: track.isRunning,
                        embeddedLyrics: track.embeddedLyrics,
                        player: track.player,
                        artworkURL: track.artworkURL
                    )
                }
            }

            let trackChanged = track.trackKey != currentTrack.trackKey || track.player != currentTrack.player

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
            let isStaleOnPause = !track.isPlaying && stateChanged && polledUnchanged && wasPolledPositionStale

            if trackChanged {
                wasPolledPositionStale = false
            } else if isStaleWhilePlaying {
                wasPolledPositionStale = true
            } else if !polledUnchanged {
                wasPolledPositionStale = false
            }

            lastPolledPosition = track.position
            lastPolledTrackKey = track.trackKey
            lastPolledDate = now

            if track.position < 0 {
                // Player does not expose live playback timestamp (e.g. macOS QQ Music): drive via local clock
                if trackChanged {
                    lastSyncedPosition = 0
                    lastSyncDate = now
                    lastPolledPosition = -1
                    wasPolledPositionStale = false
                    updateInterpolatedPosition(0)
                } else if stateChanged {
                    lastSyncedPosition = interpolatedPosition
                    lastSyncDate = now
                } else if track.isPlaying {
                    tickInterpolation()
                }
            } else if isStaleWhilePlaying {
                // Apple Music's AppleScript `player position` occasionally freezes on HLS/Lossless streams.
                // Keep our local clock advancing instead of rewinding to the stale position every 1.5s.
                tickInterpolation()
            } else if isStaleOnPause {
                // Keep the frozen accurate interpolated position on pause rather than snapping back to stale AppleScript time.
                lastSyncedPosition = interpolatedPosition
                lastSyncDate = now
            } else {
                let drift = abs(track.position - interpolatedPosition)
                if trackChanged || !track.isPlaying || drift > 0.35 {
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
        pollCache: PollScriptCache
    ) -> Result<TrackInfo, MusicScriptError> {
        // Check running state cheaply via NSRunningApplication first so we never prompt for closed apps
        let runningApps = NSWorkspace.shared.runningApplications
        let musicRunning = runningApps.contains { $0.bundleIdentifier == "com.apple.Music" }
        let spotifyRunning = runningApps.contains { $0.bundleIdentifier == "com.spotify.client" }
        let qqApp = runningApps.first { $0.bundleIdentifier == "com.tencent.QQMusicMac" }

        var candidates: [TrackInfo] = []
        var permError: String?

        if musicRunning {
            switch querySingleApp(source: appleMusicScriptSource, player: .appleMusic, pollCache: pollCache) {
            case .success(let info):
                candidates.append(info)
            case .failure(.permissionDenied(let msg)):
                permError = msg
            case .failure(.scriptError):
                break
            }
        }

        if spotifyRunning {
            switch querySingleApp(source: spotifyScriptSource, player: .spotify, pollCache: pollCache) {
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

    private nonisolated static func querySingleApp(
        source: String,
        player: MediaPlayerSource,
        pollCache: PollScriptCache
    ) -> Result<TrackInfo, MusicScriptError> {
        var errorDict: NSDictionary?
        guard let script = pollCache.script(for: player, source: source) else {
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

        let axApp = AXUIElementCreateApplication(pid)
        guard let windows = axAttr(axApp, kAXWindowsAttribute) as? [AXUIElement], !windows.isEmpty else {
            return .success(TrackInfo(
                name: "", artist: "", album: "", duration: 0, position: -1,
                isPlaying: false, isRunning: true, embeddedLyrics: "", player: .qqMusic, artworkURL: ""
            ))
        }

        var controlBar: AXUIElement?
        for w in windows {
            if let bar = findQQMusicControlBar(in: w) {
                controlBar = bar
                break
            }
        }

        guard let controlBar, let children = axAttr(controlBar, kAXChildrenAttribute) as? [AXUIElement] else {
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
              let qqApp = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == "com.tencent.QQMusicMac" }) else {
            return
        }
        let axApp = AXUIElementCreateApplication(qqApp.processIdentifier)
        guard let windows = axAttr(axApp, kAXWindowsAttribute) as? [AXUIElement] else { return }
        for w in windows {
            guard let bar = findQQMusicControlBar(in: w),
                  let children = axAttr(bar, kAXChildrenAttribute) as? [AXUIElement] else { continue }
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
    }

    private nonisolated static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    /// Pre-scales cover artwork (max 600px), pre-renders a vibrant 256px Apple Music-style ambient backdrop,
    /// and computes average perceptual luminance ONCE per song off the main thread (0% per-frame GPU cost).
    private nonisolated static func prepareArtworkImages(from data: Data) -> (display: CGImage, ambient: CGImage?, luminance: Double)? {
        guard let ciImage = CIImage(data: data) else { return nil }
        let extent = ciImage.extent
        guard extent.width > 0 && extent.height > 0 else { return nil }

        let maxDim = max(extent.width, extent.height)
        let displayCI: CIImage
        if maxDim > 600 {
            let scale = 600.0 / maxDim
            displayCI = ciImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        } else {
            displayCI = ciImage
        }
        guard let displayCG = ciContext.createCGImage(displayCI, from: displayCI.extent) else { return nil }

        // Render high-resolution 256px ambient mesh with boosted vibrancy so blurred backdrop stays lush & luminous
        let ambientScale = 256.0 / maxDim
        var ambientCI = ciImage.transformed(by: CGAffineTransform(scaleX: ambientScale, y: ambientScale))
        let ambientExtent = ambientCI.extent

        if let colorFilter = CIFilter(name: "CIColorControls") {
            colorFilter.setValue(ambientCI, forKey: kCIInputImageKey)
            colorFilter.setValue(1.38, forKey: kCIInputSaturationKey)
            colorFilter.setValue(1.06, forKey: kCIInputContrastKey)
            colorFilter.setValue(0.02, forKey: kCIInputBrightnessKey)
            if let boosted = colorFilter.outputImage {
                ambientCI = boosted
            }
        }

        // Compute average Rec.709 luminance once via CIAreaAverage so bright covers get extra legibility scrim
        var avgLuminance = 0.25
        if let avgFilter = CIFilter(name: "CIAreaAverage") {
            avgFilter.setValue(ambientCI, forKey: kCIInputImageKey)
            avgFilter.setValue(CIVector(cgRect: ambientExtent), forKey: kCIInputExtentKey)
            if let avgOut = avgFilter.outputImage {
                var pixel = [UInt8](repeating: 0, count: 4)
                ciContext.render(
                    avgOut,
                    toBitmap: &pixel,
                    rowBytes: 4,
                    bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                    format: .RGBA8,
                    colorSpace: CGColorSpaceCreateDeviceRGB()
                )
                let r = Double(pixel[0]) / 255.0
                let g = Double(pixel[1]) / 255.0
                let b = Double(pixel[2]) / 255.0
                avgLuminance = 0.2126 * r + 0.7152 * g + 0.0722 * b
            }
        }

        let clamped = ambientCI.clampedToExtent()
        let ambientCG: CGImage?
        if let blurFilter = CIFilter(name: "CIGaussianBlur") {
            blurFilter.setValue(clamped, forKey: kCIInputImageKey)
            blurFilter.setValue(34.0, forKey: kCIInputRadiusKey)
            if let blurred = blurFilter.outputImage?.cropped(to: ambientExtent) {
                ambientCG = ciContext.createCGImage(blurred, from: ambientExtent)
            } else {
                ambientCG = nil
            }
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
                if let (data, _) = try? await URLSession.shared.data(from: directURL),
                   !data.isEmpty,
                   !Task.isCancelled,
                   self?.loadedArtworkTrackKey == targetKey {
                    await self?.applyArtworkData(data, targetKey: targetKey)
                    return
                }
            }

            // 2. Local Apple Music artwork raw data via AppleScript
            if track.player == .appleMusic {
                let embeddedData: Data? = await withCheckedContinuation { continuation in
                    self?.scriptQueue.async {
                        let source = """
                        if application "Music" is running then
                            tell application "Music"
                                if (count of artworks of current track) > 0 then
                                    return raw data of artwork 1 of current track
                                end if
                            end tell
                        end if
                        """
                        var errorDict: NSDictionary?
                        var rawData: Data?
                        if let script = NSAppleScript(source: source) {
                            let desc = script.executeAndReturnError(&errorDict)
                            if errorDict == nil {
                                let data = desc.data
                                if !data.isEmpty {
                                    rawData = data
                                }
                            }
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
                        if let (data, _) = try? await URLSession.shared.data(for: req),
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
                               let (imgData, _) = try? await URLSession.shared.data(from: imgURL),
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
                let (data, _) = try await URLSession.shared.data(from: url)
                if Task.isCancelled { return }
                let res = try JSONDecoder().decode(ITunesSearchResponse.self, from: data)
                if let rawUrl = res.results?.first?.artworkUrl100 {
                    let highRes = rawUrl.replacingOccurrences(of: "100x100bb", with: "600x600bb")
                    if let imgUrl = URL(string: highRes) {
                        let (imgData, _) = try await URLSession.shared.data(from: imgUrl)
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
