import Foundation

struct FetchedLyrics {
    let rawText: String
    let translatedRawText: String?
    let romajiRawText: String?
    let source: LyricsSource
    let isSynced: Bool
    let hasBuiltInTranslation: Bool
    let lines: [LyricLine]
}

struct LyricSearchCandidate: Identifiable {
    let id: String
    let title: String
    let artist: String
    let album: String
    let duration: TimeInterval?
    let source: LyricsSource
    let isSynced: Bool
    let hasBuiltInTranslation: Bool
    let rawText: String
    let translatedRawText: String?
    let romajiRawText: String?
}

enum LyricsFetcher {
    private static let maxDurationTolerance: TimeInterval = 18.0

    private static let session: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 20
        return URLSession(configuration: config)
    }()

    static func fetchBestLyrics(
        for track: TrackInfo,
        preferredSource: PreferredLyricsSource = .neteaseFirst
    ) async -> FetchedLyrics? {
        // 1. Check embedded lyrics in Apple Music if synced
        let embedded = track.embeddedLyrics.trimmingCharacters(in: .whitespacesAndNewlines)
        if !embedded.isEmpty {
            let parsed = LRCParser.parse(embedded)
            if parsed.isSynced && !parsed.lines.isEmpty {
                return FetchedLyrics(
                    rawText: embedded,
                    translatedRawText: nil,
                    romajiRawText: nil,
                    source: .embedded,
                    isSynced: true,
                    hasBuiltInTranslation: false,
                    lines: parsed.lines
                )
            }
        }

        // 2. Online sources ordered by user preference
        switch preferredSource {
        case .neteaseFirst:
            if let netease = await fetchFromNetEase(track: track) {
                return netease
            }
            if let lrclib = await fetchFromLRCLIB(track: track) {
                return lrclib
            }
        case .lrclibFirst:
            if let lrclib = await fetchFromLRCLIB(track: track) {
                return lrclib
            }
            if let netease = await fetchFromNetEase(track: track) {
                return netease
            }
        }

        // 3. Plain embedded lyrics fallback
        if !embedded.isEmpty {
            let parsed = LRCParser.parse(embedded)
            if !parsed.lines.isEmpty {
                return FetchedLyrics(
                    rawText: embedded,
                    translatedRawText: nil,
                    romajiRawText: nil,
                    source: .embedded,
                    isSynced: parsed.isSynced,
                    hasBuiltInTranslation: false,
                    lines: parsed.lines
                )
            }
        }

        return nil
    }

    static func searchCandidates(query: String) async -> [LyricSearchCandidate] {
        var results: [LyricSearchCandidate] = []
        async let neteaseResults = searchNetEaseCandidates(query: query)
        async let lrcResults = searchLRCLIB(trackName: query, artistName: nil, genericQuery: query)

        let (ne, lrc) = await (neteaseResults, lrcResults)
        results.append(contentsOf: ne)
        for item in lrc {
            let raw = item.syncedLyrics ?? item.plainLyrics ?? ""
            guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            results.append(LyricSearchCandidate(
                id: "lrclib-\(item.id)",
                title: item.trackName ?? item.name ?? query,
                artist: item.artistName ?? "",
                album: item.albumName ?? "",
                duration: item.duration,
                source: .lrclib,
                isSynced: !(item.syncedLyrics ?? "").isEmpty,
                hasBuiltInTranslation: false,
                rawText: raw,
                translatedRawText: nil,
                romajiRawText: nil
            ))
        }
        return results
    }

    // MARK: - LRCLIB

    private struct LRCLIBRecord: Decodable {
        let id: Int
        let name: String?
        let trackName: String?
        let artistName: String?
        let albumName: String?
        let duration: Double?
        let instrumental: Bool?
        let plainLyrics: String?
        let syncedLyrics: String?
    }

    private static func fetchFromLRCLIB(track: TrackInfo) async -> FetchedLyrics? {
        let cleanTitle = LRCParser.normalizeQuery(track.name)
        let cleanArtist = LRCParser.normalizeQuery(track.artist)
        let cleanAlbum = LRCParser.normalizeQuery(track.album)

        // Try /api/get first when duration is valid
        if track.duration > 10, !cleanTitle.isEmpty, !cleanArtist.isEmpty {
            var comps = URLComponents(string: "https://lrclib.net/api/get")!
            comps.queryItems = [
                URLQueryItem(name: "track_name", value: cleanTitle),
                URLQueryItem(name: "artist_name", value: cleanArtist),
                URLQueryItem(name: "album_name", value: cleanAlbum),
                URLQueryItem(name: "duration", value: String(Int(round(track.duration))))
            ]
            if let url = comps.url, let record = await fetchJSON(LRCLIBRecord.self, url: url) {
                if let fetched = convertLRCLIBRecord(record) {
                    return fetched
                }
            }
        }

        // Fallback to /api/search
        let candidates = await searchLRCLIB(trackName: cleanTitle, artistName: cleanArtist, genericQuery: nil)
        if let best = pickBestLRCLIBRecord(candidates, targetDuration: track.duration),
           let fetched = convertLRCLIBRecord(best) {
            return fetched
        }

        // Broader search using q=title artist
        let broad = await searchLRCLIB(trackName: nil, artistName: nil, genericQuery: "\(cleanTitle) \(cleanArtist)")
        if let bestBroad = pickBestLRCLIBRecord(broad, targetDuration: track.duration),
           let fetched = convertLRCLIBRecord(bestBroad) {
            return fetched
        }
        return nil
    }

    private static func searchLRCLIB(trackName: String?, artistName: String?, genericQuery: String?) async -> [LRCLIBRecord] {
        var comps = URLComponents(string: "https://lrclib.net/api/search")!
        var items: [URLQueryItem] = []
        if let q = genericQuery, !q.trimmingCharacters(in: .whitespaces).isEmpty {
            items.append(URLQueryItem(name: "q", value: q))
        } else {
            if let t = trackName, !t.isEmpty { items.append(URLQueryItem(name: "track_name", value: t)) }
            if let a = artistName, !a.isEmpty { items.append(URLQueryItem(name: "artist_name", value: a)) }
        }
        guard !items.isEmpty else { return [] }
        comps.queryItems = items
        guard let url = comps.url else { return [] }
        return await fetchJSON([LRCLIBRecord].self, url: url) ?? []
    }

    private static func pickBestLRCLIBRecord(_ records: [LRCLIBRecord], targetDuration: TimeInterval) -> LRCLIBRecord? {
        let nonEmpty = records.filter {
            !($0.syncedLyrics ?? "").isEmpty || !($0.plainLyrics ?? "").isEmpty
        }
        guard !nonEmpty.isEmpty else { return nil }

        let pool: [LRCLIBRecord]
        if targetDuration > 10 {
            let withinTolerance = nonEmpty.filter { record in
                guard let dur = record.duration, dur > 0 else { return true }
                return abs(dur - targetDuration) <= maxDurationTolerance
            }
            // Reject obviously mismatched Live/Remix versions when duration metadata is present
            guard !withinTolerance.isEmpty else { return nil }
            pool = withinTolerance
        } else {
            pool = nonEmpty
        }

        return pool.min { lhs, rhs in
            let lSynced = !(lhs.syncedLyrics ?? "").isEmpty
            let rSynced = !(rhs.syncedLyrics ?? "").isEmpty
            if lSynced != rSynced { return lSynced }
            let lDiff = abs((lhs.duration ?? targetDuration) - targetDuration)
            let rDiff = abs((rhs.duration ?? targetDuration) - targetDuration)
            return lDiff < rDiff
        }
    }

    private static func convertLRCLIBRecord(_ record: LRCLIBRecord) -> FetchedLyrics? {
        if let synced = record.syncedLyrics, !synced.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let parsed = LRCParser.parse(synced)
            if !parsed.lines.isEmpty {
                return FetchedLyrics(
                    rawText: synced,
                    translatedRawText: nil,
                    romajiRawText: nil,
                    source: .lrclib,
                    isSynced: parsed.isSynced,
                    hasBuiltInTranslation: false,
                    lines: parsed.lines
                )
            }
        }
        if let plain = record.plainLyrics, !plain.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let parsed = LRCParser.parse(plain)
            if !parsed.lines.isEmpty {
                return FetchedLyrics(
                    rawText: plain,
                    translatedRawText: nil,
                    romajiRawText: nil,
                    source: .lrclib,
                    isSynced: false,
                    hasBuiltInTranslation: false,
                    lines: parsed.lines
                )
            }
        }
        return nil
    }

    // MARK: - NetEase Cloud Music

    private struct NetEaseSearchResponse: Decodable {
        struct Result: Decodable {
            struct Song: Decodable {
                struct Artist: Decodable { let name: String? }
                struct Album: Decodable { let name: String? }
                let id: Int
                let name: String
                let duration: Int?
                let artists: [Artist]?
                let album: Album?
            }
            let songs: [Song]?
        }
        let result: Result?
    }

    private struct NetEaseLyricResponse: Decodable {
        struct LyricBlock: Decodable {
            let lyric: String?
        }
        let lrc: LyricBlock?
        let tlyric: LyricBlock?
        let romalrc: LyricBlock?
    }

    private struct NetEaseLyricBundle {
        let rawLRC: String
        let translatedLRC: String?
        let romajiLRC: String?
    }

    private static func fetchFromNetEase(track: TrackInfo) async -> FetchedLyrics? {
        let query = "\(LRCParser.normalizeQuery(track.name)) \(LRCParser.normalizeQuery(track.artist))"
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return nil }

        let candidates = await searchNetEaseSongs(query: query, limit: 8)
        guard !candidates.isEmpty else { return nil }

        let filtered: [NetEaseSearchResponse.Result.Song]
        if track.duration > 10 {
            let within = candidates.filter { song in
                guard let ms = song.duration, ms > 0 else { return true }
                return abs(Double(ms) / 1000.0 - track.duration) <= maxDurationTolerance
            }
            guard !within.isEmpty else { return nil }
            filtered = within
        } else {
            filtered = candidates
        }

        let sorted = filtered.sorted { lhs, rhs in
            let lDur = Double(lhs.duration ?? 0) / 1000.0
            let rDur = Double(rhs.duration ?? 0) / 1000.0
            return abs(lDur - track.duration) < abs(rDur - track.duration)
        }

        for song in sorted.prefix(3) {
            if let bundle = await fetchNetEaseLyricBundle(songId: song.id) {
                let parsed = LRCParser.parse(bundle.rawLRC)
                if !parsed.lines.isEmpty {
                    let merged = LRCParser.mergeAnnotations(
                        into: parsed.lines,
                        translatedLRC: bundle.translatedLRC,
                        romajiLRC: bundle.romajiLRC
                    )
                    return FetchedLyrics(
                        rawText: bundle.rawLRC,
                        translatedRawText: bundle.translatedLRC,
                        romajiRawText: bundle.romajiLRC,
                        source: .netease,
                        isSynced: parsed.isSynced,
                        hasBuiltInTranslation: merged.hasTranslation,
                        lines: merged.lines
                    )
                }
            }
        }
        return nil
    }

    private static func searchNetEaseCandidates(query: String) async -> [LyricSearchCandidate] {
        let songs = await searchNetEaseSongs(query: query, limit: 6)
        var output: [LyricSearchCandidate] = []
        for song in songs {
            if let bundle = await fetchNetEaseLyricBundle(songId: song.id) {
                let parsed = LRCParser.parse(bundle.rawLRC)
                guard !parsed.lines.isEmpty else { continue }
                let merged = LRCParser.mergeAnnotations(
                    into: parsed.lines,
                    translatedLRC: bundle.translatedLRC,
                    romajiLRC: bundle.romajiLRC
                )
                output.append(LyricSearchCandidate(
                    id: "netease-\(song.id)",
                    title: song.name,
                    artist: song.artists?.compactMap(\.name).joined(separator: ", ") ?? "",
                    album: song.album?.name ?? "",
                    duration: song.duration.map { Double($0) / 1000.0 },
                    source: .netease,
                    isSynced: parsed.isSynced,
                    hasBuiltInTranslation: merged.hasTranslation,
                    rawText: bundle.rawLRC,
                    translatedRawText: bundle.translatedLRC,
                    romajiRawText: bundle.romajiLRC
                ))
            }
        }
        return output
    }

    private static func searchNetEaseSongs(query: String, limit: Int) async -> [NetEaseSearchResponse.Result.Song] {
        var comps = URLComponents(string: "https://music.163.com/api/search/get")!
        comps.queryItems = [
            URLQueryItem(name: "s", value: query),
            URLQueryItem(name: "type", value: "1"),
            URLQueryItem(name: "limit", value: "\(limit)")
        ]
        guard let url = comps.url else { return [] }
        let res = await fetchJSON(NetEaseSearchResponse.self, url: url, headers: ["User-Agent": "Mozilla/5.0"])
        return res?.result?.songs ?? []
    }

    private static func fetchNetEaseLyricBundle(songId: Int) async -> NetEaseLyricBundle? {
        var comps = URLComponents(string: "https://music.163.com/api/song/lyric")!
        comps.queryItems = [
            URLQueryItem(name: "id", value: "\(songId)"),
            URLQueryItem(name: "lv", value: "1"),
            URLQueryItem(name: "tv", value: "1"),
            URLQueryItem(name: "rv", value: "1")
        ]
        guard let url = comps.url else { return nil }
        let res = await fetchJSON(NetEaseLyricResponse.self, url: url, headers: ["User-Agent": "Mozilla/5.0"])
        let raw = res?.lrc?.lyric?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !raw.isEmpty else { return nil }

        let trans = res?.tlyric?.lyric?.trimmingCharacters(in: .whitespacesAndNewlines)
        let roma = res?.romalrc?.lyric?.trimmingCharacters(in: .whitespacesAndNewlines)
        return NetEaseLyricBundle(
            rawLRC: raw,
            translatedLRC: (trans?.isEmpty == false) ? trans : nil,
            romajiLRC: (roma?.isEmpty == false) ? roma : nil
        )
    }

    private static func fetchJSON<T: Decodable>(_ type: T.Type, url: URL, headers: [String: String] = [:]) async -> T? {
        var request = URLRequest(url: url)
        request.setValue("AppleMusicLyricsTranslator/1.1", forHTTPHeaderField: "User-Agent")
        for (k, v) in headers {
            request.setValue(v, forHTTPHeaderField: k)
        }
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                return nil
            }
            return try JSONDecoder().decode(T.self, from: data)
        } catch {
            return nil
        }
    }
}
