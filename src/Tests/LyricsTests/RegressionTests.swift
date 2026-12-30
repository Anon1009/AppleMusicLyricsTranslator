import XCTest
@testable import AppleMusicLyricsTranslator

final class RegressionTests: XCTestCase {
    func testVersionOrdering() {
        let mac = UpdateManifest.PlatformSection(targetSha256: "remote", iconSha256: nil,
            fullAsset: "full.zip", fullSha256: nil, fullSize: nil, deltas: nil)
        for version in ["1.4.1", "1.4.2", "1.4.10", "1.4.3-beta", "", "1..4"] {
            let plan = UpdatePlan.make(mac: mac, version: version, tag: nil, localVersion: "1.4.2",
                                       binaryHash: "local", iconHash: "")
            XCTAssertEqual(plan != nil, version == "1.4.10", version)
        }
    }

    func testRecordingIdentity() {
        func track(_ id: String, _ duration: Double) -> TrackInfo {
            TrackInfo(name: "Same", artist: "Artist", album: "Album", duration: duration, position: 0,
                      isPlaying: true, isRunning: true, embeddedLyrics: "", player: .appleMusic,
                      artworkURL: "", appleMusicTrackId: id)
        }
        XCTAssertNotEqual(track("100", 210).trackKey, track("200", 210).trackKey)
        XCTAssertNotEqual(track("", 210).trackKey, track("", 310).trackKey)
        XCTAssertEqual(track("100", 0).trackKey, track("100", 210).trackKey)
    }

    func testRoundTripAndUnmarkedDuet() {
        let input = [LyricLine(id: 0, time: 1, original: "A", kana: "K", romaji: "R", translation: "甲"),
                     LyricLine(id: 1, time: 1, original: "B", translation: "乙")]
        let raw = LRCParser.exportBilingualLRC(lines: input, track: .idle, timeOffset: 0.2,
            readingMode: .both, isJapaneseTrack: true, includeTranslation: true)
        let parsed = LRCParser.parse(raw).lines
        XCTAssertEqual(parsed.map(\.translation), ["甲", "乙"])
        XCTAssertEqual(parsed.first?.time, 0.8)
        XCTAssertEqual(parsed.first?.kana, "K")
        XCTAssertEqual(parsed.first?.romaji, "R")
        XCTAssertEqual(LRCParser.parse("[00:01]A\n[00:01]B").lines.count, 2)
    }

    func testMixedTimedTextAndForeignAnnotation() {
        let xml = #"<tt><body><p begin="1s">Lead <span begin="2s">Middle</span> Tail!<span role="x-translation" xml:lang="fr">Exemple</span></p></body></tt>"#
        let line = LRCParser.parse(xml).lines.first
        XCTAssertEqual(line?.original, "Lead Middle Tail!")
        XCTAssertNil(line?.translation)
    }

    func testPartialTranslationIsIncomplete() {
        let lines = (0..<8).map { LyricLine(id: $0, time: Double($0), original: "Test") }
        let result = LRCParser.mergeAnnotations(into: lines, translatedLRC: "[00:00]甲\n[00:01]乙\n[00:02]丙", romajiLRC: nil)
        XCTAssertFalse(result.hasTranslation)
        XCTAssertEqual(result.lines.filter(\.hasTranslation).count, 3)
    }
}

extension RegressionTests {
    func testPlayPauseIgnoresLateOppositeEventsUntilConfirmation() {
        let now = Date()
        let deadline = now.addingTimeInterval(0.9)
        for target in [false, true] {
            let pending = PlaybackTransition(target: target, deadline: deadline)
            XCTAssertFalse(pending.ignores(target, at: now))
            XCTAssertTrue(pending.ignores(!target, at: now.addingTimeInterval(0.2)))
            XCTAssertFalse(pending.ignores(!target, at: deadline))
        }
    }

    @MainActor
    func testPlayPauseUsesExplicitPlayAndPauseCommands() {
        XCTAssertEqual(MusicMonitor.playPauseCommand(nextPlaying: false, player: .appleMusic), "pause")
        XCTAssertEqual(MusicMonitor.playPauseCommand(nextPlaying: true, player: .appleMusic), "play")
        XCTAssertEqual(MusicMonitor.playPauseCommand(nextPlaying: false, player: .spotify), "pause")
        XCTAssertEqual(MusicMonitor.playPauseCommand(nextPlaying: true, player: .spotify), "play")
        XCTAssertEqual(MusicMonitor.playPauseCommand(nextPlaying: false, player: .qqMusic), "playpause")
    }
}
