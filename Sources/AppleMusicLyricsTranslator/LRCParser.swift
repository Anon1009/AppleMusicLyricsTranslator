import Foundation

enum LRCParser {
    struct ParsedResult {
        let lines: [LyricLine]
        let isSynced: Bool
    }

    private static let timestampRegex = try! NSRegularExpression(
        pattern: #"\[(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?\]"#
    )
    private static let metadataTagRegex = try! NSRegularExpression(
        pattern: #"^\[(ti|ar|al|au|by|offset|re|ve|length):.*\]$"#,
        options: [.caseInsensitive]
    )

    static func parse(_ rawText: String) -> ParsedResult {
        let normalized = rawText
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let rawLines = normalized.components(separatedBy: "\n")

        var offsetSeconds: TimeInterval = 0
        var syncedItems: [(time: TimeInterval, text: String)] = []

        for rawLine in rawLines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }

            // Parse [offset:ms] if present
            if trimmed.lowercased().hasPrefix("[offset:"), trimmed.hasSuffix("]") {
                let inner = String(trimmed.dropFirst(8).dropLast())
                if let ms = Double(inner.trimmingCharacters(in: .whitespaces)) {
                    offsetSeconds = ms / 1000.0
                }
                continue
            }

            let fullRange = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
            if metadataTagRegex.firstMatch(in: trimmed, range: fullRange) != nil {
                continue
            }

            let matches = timestampRegex.matches(in: trimmed, range: fullRange)
            if matches.isEmpty { continue }

            var times: [TimeInterval] = []
            for m in matches {
                guard let minRange = Range(m.range(at: 1), in: trimmed),
                      let secRange = Range(m.range(at: 2), in: trimmed),
                      let minutes = Double(trimmed[minRange]),
                      let seconds = Double(trimmed[secRange]) else {
                    continue
                }
                var frac: Double = 0
                if m.range(at: 3).location != NSNotFound,
                   let fracRange = Range(m.range(at: 3), in: trimmed) {
                    let fracStr = String(trimmed[fracRange])
                    if let val = Double(fracStr) {
                        frac = val / pow(10.0, Double(fracStr.count))
                    }
                }
                times.append(max(0, minutes * 60.0 + seconds + frac - offsetSeconds))
            }

            let lastEnd = matches.last!.range.upperBound
            guard let textStart = Range(NSRange(location: lastEnd, length: 0), in: trimmed)?.lowerBound else {
                continue
            }
            let lyricText = String(trimmed[textStart...]).trimmingCharacters(in: .whitespaces)
            // Skip pure empty/credits-only lines if desired, keep instrumental breaks subtle
            if lyricText.isEmpty { continue }

            for t in times {
                syncedItems.append((time: t, text: lyricText))
            }
        }

        if !syncedItems.isEmpty {
            syncedItems.sort { $0.time < $1.time }
            let lines = syncedItems.enumerated().map { idx, item in
                LyricLine(id: idx, time: item.time, original: item.text)
            }
            return ParsedResult(lines: lines, isSynced: true)
        }

        // Fallback to plain text lines
        let plainLines = rawLines
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .enumerated()
            .map { idx, text in
                LyricLine(id: idx, time: Double(idx) * 3.0, original: text)
            }
        return ParsedResult(lines: plainLines, isSynced: false)
    }

    static func containsJapaneseKana(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            let v = scalar.value
            // Hiragana (3040-309F) or Katakana (30A0-30FF) or Halfwidth Katakana (FF65-FF9F)
            if (0x3040...0x309F).contains(v) || (0x30A0...0x30FF).contains(v) || (0xFF65...0xFF9F).contains(v) {
                return true
            }
        }
        return false
    }

    static func isLikelyJapaneseSong(lines: [LyricLine]) -> Bool {
        let joined = lines.map(\.original).joined(separator: "\n")
        return containsJapaneseKana(joined)
    }

    static func normalizeQuery(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let patterns = [
            #"\s*-\s*Single$"#,
            #"\s*-\s*EP$"#,
            #"\s*\((?:feat\.|ft\.|featuring|with)[^)]*\)"#,
            #"\s*\[(?:feat\.|ft\.|featuring|with)[^\]]*\]"#,
            #"\s*\((?:Remastered|Live|Acoustic|Instrumental|TV Size|Anime Ver\.?)[^)]*\)"#
        ]
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                let range = NSRange(s.startIndex..<s.endIndex, in: s)
                s = regex.stringByReplacingMatches(in: s, range: range, withTemplate: "")
            }
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
