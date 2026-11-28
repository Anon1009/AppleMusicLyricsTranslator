import Foundation
import AppKit

@MainActor
final class MusicMonitor: ObservableObject {
    @Published private(set) var currentTrack: TrackInfo = .idle
    @Published private(set) var interpolatedPosition: TimeInterval = 0
    @Published private(set) var permissionErrorMessage: String?
    @Published private(set) var artworkImage: NSImage?

    private let scriptQueue = DispatchQueue(label: "com.applemusic.lyrics.applescript", qos: .userInitiated)
    private var pollTimer: Timer?
    private var currentPollInterval: TimeInterval = 0
    private var interpolationTimer: Timer?
    private var distributedObserver: NSObjectProtocol?
    private var lastSyncDate: Date = Date()
    private var lastSyncedPosition: TimeInterval = 0
    private var isQueryInFlight = false
    private var artworkTask: Task<Void, Never>?
    private var loadedArtworkTrackKey: String = ""

    private nonisolated static let appleScriptSource = """
    if application "Music" is running then
        tell application "Music"
            set pState to (player state as string)
            if pState is "stopped" then
                return {"stopped", "", "", "", 0, 0, ""}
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
            return {pState, tName, tArtist, tAlbum, tDur, tPos, tLyrics}
        end tell
    else
        return {"not_running", "", "", "", 0, 0, ""}
    end if
    """

    func start() {
        stop()

        distributedObserver = DistributedNotificationCenter.default().addObserver(
            forName: Notification.Name("com.apple.Music.playerInfo"),
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.refreshNow()
            }
        }

        schedulePollTimer(interval: 1.0)

        interpolationTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.tickInterpolation()
            }
        }

        refreshNow()
    }

    func stop() {
        if let observer = distributedObserver {
            DistributedNotificationCenter.default().removeObserver(observer)
            distributedObserver = nil
        }
        pollTimer?.invalidate()
        pollTimer = nil
        currentPollInterval = 0
        interpolationTimer?.invalidate()
        interpolationTimer = nil
    }

    private func schedulePollTimer(interval: TimeInterval) {
        guard abs(interval - currentPollInterval) > 0.05 else { return }
        pollTimer?.invalidate()
        currentPollInterval = interval
        pollTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                self?.refreshNow()
            }
        }
    }

    func refreshNow() {
        guard !isQueryInFlight else { return }
        isQueryInFlight = true

        scriptQueue.async { [weak self] in
            let result = Self.executeMusicQuery()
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
        // Optimistic immediate UI update
        lastSyncedPosition = clamped
        lastSyncDate = Date()
        interpolatedPosition = clamped

        let formatted = String(format: "%.2f", clamped)
        let source = """
        if application "Music" is running then
            tell application "Music"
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
        runControlCommand("playpause")
    }

    func previousTrack() {
        runControlCommand("previous track")
    }

    func nextTrack() {
        runControlCommand("next track")
    }

    private func runControlCommand(_ command: String) {
        let source = """
        if application "Music" is running then
            tell application "Music" to \(command)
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

    private func tickInterpolation() {
        guard currentTrack.isPlaying else { return }
        let elapsed = Date().timeIntervalSince(lastSyncDate)
        let candidate = lastSyncedPosition + elapsed
        if currentTrack.duration > 0 {
            interpolatedPosition = min(candidate, currentTrack.duration)
        } else {
            interpolatedPosition = candidate
        }
    }

    private func handleQueryResult(_ result: Result<TrackInfo, MusicScriptError>) {
        switch result {
        case .success(let track):
            permissionErrorMessage = nil
            let trackChanged = track.trackKey != currentTrack.trackKey
            let stateChanged = track.isPlaying != currentTrack.isPlaying || track.isRunning != currentTrack.isRunning

            if trackChanged || stateChanged || track != currentTrack {
                currentTrack = track
            }

            // Dynamic power-saving polling frequency
            if track.isPlaying {
                schedulePollTimer(interval: 0.8)
            } else if track.isRunning {
                schedulePollTimer(interval: 3.0)
            } else {
                schedulePollTimer(interval: 4.5)
            }

            let now = Date()
            let drift = abs(track.position - interpolatedPosition)
            if trackChanged || !track.isPlaying || drift > 0.35 {
                lastSyncedPosition = track.position
                lastSyncDate = now
                interpolatedPosition = track.position
            }

            if trackChanged || (loadedArtworkTrackKey != track.trackKey && !track.isEmpty) {
                if track.isEmpty {
                    loadedArtworkTrackKey = ""
                    artworkTask?.cancel()
                    artworkImage = nil
                } else {
                    loadedArtworkTrackKey = track.trackKey
                    loadArtwork(for: track)
                }
            }
        case .failure(let error):
            switch error {
            case .permissionDenied(let msg):
                permissionErrorMessage = msg
                schedulePollTimer(interval: 4.0)
            case .scriptError:
                break
            }
        }
    }

    private enum MusicScriptError: Error {
        case permissionDenied(String)
        case scriptError(String)
    }

    private nonisolated static func executeMusicQuery() -> Result<TrackInfo, MusicScriptError> {
        var errorDict: NSDictionary?
        guard let script = NSAppleScript(source: appleScriptSource) else {
            return .failure(.scriptError("无法创建 AppleScript"))
        }
        let descriptor = script.executeAndReturnError(&errorDict)
        if let errorDict {
            let code = errorDict[NSAppleScript.errorNumber] as? Int ?? 0
            let message = errorDict[NSAppleScript.errorMessage] as? String ?? "AppleScript 错误"
            if code == -1743 {
                return .failure(.permissionDenied("请在「系统设置 → 隐私与安全性 → 自动化」中允许本应用控制「音乐」"))
            }
            return .failure(.scriptError("\(code): \(message)"))
        }

        // AppleScript lists are 1-indexed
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
                embeddedLyrics: ""
            ))
        }

        let name = descriptor.atIndex(2)?.stringValue ?? ""
        let artist = descriptor.atIndex(3)?.stringValue ?? ""
        let album = descriptor.atIndex(4)?.stringValue ?? ""
        let duration = descriptor.atIndex(5)?.doubleValue ?? 0
        let position = descriptor.atIndex(6)?.doubleValue ?? 0
        let embedded = descriptor.atIndex(7)?.stringValue ?? ""

        return .success(TrackInfo(
            name: name,
            artist: artist,
            album: album,
            duration: duration,
            position: position,
            isPlaying: state == "playing",
            isRunning: true,
            embeddedLyrics: embedded
        ))
    }

    private func loadArtwork(for track: TrackInfo) {
        artworkTask?.cancel()
        let targetKey = track.trackKey

        artworkTask = Task { [weak self] in
            // 1. Try local Apple Music artwork raw data via AppleScript
            let embeddedImage: NSImage? = await withCheckedContinuation { continuation in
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
                    var img: NSImage?
                    if let script = NSAppleScript(source: source) {
                        let desc = script.executeAndReturnError(&errorDict)
                        if errorDict == nil {
                            let data = desc.data
                            if !data.isEmpty {
                                img = NSImage(data: data)
                            }
                        }
                    }
                    continuation.resume(returning: img)
                }
            }

            if Task.isCancelled { return }
            if let embeddedImage {
                if self?.loadedArtworkTrackKey == targetKey {
                    self?.artworkImage = embeddedImage
                }
                return
            }

            // 2. Fallback to iTunes Search API
            let query = "\(LRCParser.normalizeQuery(track.name)) \(LRCParser.normalizeQuery(track.artist))"
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !query.isEmpty,
                  var comps = URLComponents(string: "https://itunes.apple.com/search") else {
                if self?.loadedArtworkTrackKey == targetKey {
                    self?.artworkImage = nil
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
                        if !Task.isCancelled,
                           self?.loadedArtworkTrackKey == targetKey,
                           let img = NSImage(data: imgData) {
                            self?.artworkImage = img
                            return
                        }
                    }
                }
                if !Task.isCancelled, self?.loadedArtworkTrackKey == targetKey {
                    self?.artworkImage = nil
                }
            } catch {
                if !Task.isCancelled, self?.loadedArtworkTrackKey == targetKey {
                    self?.artworkImage = nil
                }
            }
        }
    }
}
