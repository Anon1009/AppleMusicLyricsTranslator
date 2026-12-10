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

    static func isCreditLine(_ text: String) -> Bool {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let prefixes = [
            "作词", "作曲", "编曲", "制作人", "监制", "混音", "母带", "录音", "和声", "吉他", "贝斯", "鼓",
            "詞：", "曲：", "词：", "曲：", "词 :", "曲 :", "詞 :", "曲 :",
            "lyricist", "composer", "arranger", "producer", "lyrics by", "composed by"
        ]
        let lower = t.lowercased()
        return prefixes.contains { lower.hasPrefix($0) }
    }

    static func mergeAnnotations(
        into lines: [LyricLine],
        translatedLRC: String?,
        romajiLRC: String?
    ) -> (lines: [LyricLine], hasTranslation: Bool) {
        guard !lines.isEmpty else { return (lines, false) }
        var merged = lines
        var matchedTransCount = 0

        if let translatedLRC, !translatedLRC.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let parsedTrans = parse(translatedLRC)
            if parsedTrans.isSynced && !parsedTrans.lines.isEmpty {
                let pairs = alignAnnotationsGlobally(baseLines: merged, annotations: parsedTrans.lines)
                for (origIdx, annIdx) in pairs {
                    let text = parsedTrans.lines[annIdx].original.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty {
                        merged[origIdx].translation = text
                        matchedTransCount += 1
                    }
                }
            }
        }

        if let romajiLRC, !romajiLRC.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let parsedRoma = parse(romajiLRC)
            if parsedRoma.isSynced && !parsedRoma.lines.isEmpty {
                let pairs = alignAnnotationsGlobally(baseLines: merged, annotations: parsedRoma.lines)
                for (origIdx, annIdx) in pairs {
                    let text = parsedRoma.lines[annIdx].original.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty {
                        merged[origIdx].romaji = text
                    }
                }
            }
        }

        let contentCount = merged.filter { !isCreditLine($0.original) }.count
        let denom = max(1, contentCount)
        let coverage = Double(matchedTransCount) / Double(denom)
        let hasTranslation = matchedTransCount >= 3 && coverage >= 0.35
        return (merged, hasTranslation)
    }

    /// Globally aligns annotations to base lyric lines by smallest timestamp delta first
    /// so exact/near-exact matches always win and intro credit lines never steal lyric translations.
    private static func alignAnnotationsGlobally(
        baseLines: [LyricLine],
        annotations: [LyricLine]
    ) -> [(origIdx: Int, annIdx: Int)] {
        struct CandidatePair {
            let origIdx: Int
            let annIdx: Int
            let diff: TimeInterval
        }

        var pairs: [CandidatePair] = []
        let maxTolerance: TimeInterval = 0.35

        for (i, base) in baseLines.enumerated() {
            let baseIsCredit = isCreditLine(base.original)
            for (j, ann) in annotations.enumerated() {
                let annIsCredit = isCreditLine(ann.original)
                // Prevent credit metadata lines from stealing actual lyric translations
                if baseIsCredit != annIsCredit { continue }
                let diff = abs(base.time - ann.time)
                if diff <= maxTolerance {
                    pairs.append(CandidatePair(origIdx: i, annIdx: j, diff: diff))
                }
            }
        }

        // Exact matches (diff ~ 0) first; preserve lyric order on ties (e.g. duplicate timestamps)
        pairs.sort { lhs, rhs in
            if abs(lhs.diff - rhs.diff) > 0.001 {
                return lhs.diff < rhs.diff
            }
            if lhs.origIdx != rhs.origIdx {
                return lhs.origIdx < rhs.origIdx
            }
            return lhs.annIdx < rhs.annIdx
        }

        var usedOrig = Set<Int>()
        var usedAnn = Set<Int>()
        var matched: [(origIdx: Int, annIdx: Int)] = []

        for pair in pairs {
            if usedOrig.contains(pair.origIdx) || usedAnn.contains(pair.annIdx) {
                continue
            }
            usedOrig.insert(pair.origIdx)
            usedAnn.insert(pair.annIdx)
            matched.append((pair.origIdx, pair.annIdx))
        }
        return matched
    }

    static func containsJapaneseKana(_ text: String) -> Bool {
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x3040...0x309F).contains(v) || (0x30A0...0x30FF).contains(v) || (0xFF65...0xFF9F).contains(v) {
                return true
            }
        }
        return false
    }

    static func detectLanguage(lines: [LyricLine]) -> SongLanguage {
        // Ignore typical credit headers at the start (e.g. 作词/作曲 lines in Chinese NetEase LRC)
        let contentLines = lines.filter { line in
            let t = line.original.trimmingCharacters(in: .whitespaces)
            let creditPrefixes = ["作词", "作曲", "编曲", "制作人", "词：", "曲：", "词 :", "曲 :"]
            return !creditPrefixes.contains { t.hasPrefix($0) }
        }
        let targetLines = contentLines.isEmpty ? lines : contentLines

        var kanaCount = 0
        var hangulCount = 0
        var cjkCount = 0
        var asciiLatinCount = 0
        var extendedLatinCount = 0
        var otherScriptCount = 0

        for line in targetLines {
            for scalar in line.original.unicodeScalars {
                let v = scalar.value
                if (0x3040...0x309F).contains(v) || (0x30A0...0x30FF).contains(v) || (0xFF65...0xFF9F).contains(v) {
                    kanaCount += 1
                } else if (0xAC00...0xD7AF).contains(v) || (0x1100...0x11FF).contains(v) || (0x3130...0x318F).contains(v) {
                    hangulCount += 1
                } else if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) {
                    cjkCount += 1
                } else if (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v) {
                    asciiLatinCount += 1
                } else if (0x00C0...0x024F).contains(v) {
                    extendedLatinCount += 1
                } else if CharacterSet.letters.contains(scalar) {
                    otherScriptCount += 1
                }
            }
        }

        let total = max(1, kanaCount + hangulCount + cjkCount + asciiLatinCount + extendedLatinCount + otherScriptCount)

        if kanaCount >= 3 || Double(kanaCount) / Double(total) >= 0.08 {
            return .japanese
        }
        if hangulCount >= 3 || Double(hangulCount) / Double(total) >= 0.08 {
            return .korean
        }
        if cjkCount >= 3 && Double(cjkCount) / Double(total) >= 0.25 {
            return .chinese
        }
        if otherScriptCount > asciiLatinCount {
            return .other
        }
        if extendedLatinCount >= 4 && Double(extendedLatinCount) / Double(max(1, asciiLatinCount + extendedLatinCount)) >= 0.06 {
            return .other
        }
        if asciiLatinCount > 0 {
            return .english
        }
        return .other
    }

    static func isLikelyJapaneseSong(lines: [LyricLine]) -> Bool {
        detectLanguage(lines: lines) == .japanese
    }

    /// Locally transcribes missing Japanese kana (and romaji fallback) via macOS built-in CFStringTokenizer.
    /// Zero network, zero tokens, <1ms per track; preserves existing kana/katakana/English/punctuation.
    static func fillMissingJapaneseReadings(in lines: [LyricLine]) -> [LyricLine] {
        guard !lines.isEmpty else { return lines }
        let locale = Locale(identifier: "ja_JP") as CFLocale
        var output = lines

        for idx in output.indices {
            let text = output[idx].original
            guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !isCreditLine(text) else {
                continue
            }
            let needKana = (output[idx].kana?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            let needRomaji = (output[idx].romaji?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            guard needKana || needRomaji else { continue }

            let cfStr = text as CFString
            let totalLen = CFStringGetLength(cfStr)
            let fullRange = CFRange(location: 0, length: totalLen)
            guard let tokenizer = CFStringTokenizerCreate(
                kCFAllocatorDefault,
                cfStr,
                fullRange,
                kCFStringTokenizerUnitWord,
                locale
            ) else { continue }

            var kanaOut = ""
            var romajiTokens: [String] = []
            var lastEnd = 0

            while CFStringTokenizerAdvanceToNextToken(tokenizer) != [] {
                let r = CFStringTokenizerGetCurrentTokenRange(tokenizer)
                if r.location > lastEnd {
                    if let gap = CFStringCreateWithSubstring(
                        kCFAllocatorDefault,
                        cfStr,
                        CFRange(location: lastEnd, length: r.location - lastEnd)
                    ) as String? {
                        kanaOut += gap
                    }
                }
                let token = (CFStringCreateWithSubstring(kCFAllocatorDefault, cfStr, r) as String?) ?? ""
                let hasKanji = token.unicodeScalars.contains {
                    (0x4E00...0x9FFF).contains($0.value) || (0x3400...0x4DBF).contains($0.value)
                }
                let hasKana = token.unicodeScalars.contains {
                    (0x3040...0x30FF).contains($0.value)
                }
                let latin = (hasKanji || hasKana)
                    ? (CFStringTokenizerCopyCurrentTokenAttribute(
                        tokenizer,
                        kCFStringTokenizerAttributeLatinTranscription
                    ) as? String)
                    : nil

                if needKana {
                    if hasKanji, let latin, let hira = latin.applyingTransform(.latinToHiragana, reverse: false) {
                        kanaOut += hira
                    } else {
                        kanaOut += token
                    }
                }
                if needRomaji {
                    if let latin, !latin.isEmpty {
                        romajiTokens.append(latin)
                    } else {
                        let trimmedTok = token.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !trimmedTok.isEmpty {
                            romajiTokens.append(trimmedTok)
                        }
                    }
                }
                lastEnd = r.location + r.length
            }

            if needKana && lastEnd < totalLen {
                if let tail = CFStringCreateWithSubstring(
                    kCFAllocatorDefault,
                    cfStr,
                    CFRange(location: lastEnd, length: totalLen - lastEnd)
                ) as String? {
                    kanaOut += tail
                }
            }

            if needKana {
                let cleanedKana = kanaOut.trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleanedKana.isEmpty {
                    output[idx].kana = cleanedKana
                }
            }
            if needRomaji {
                let cleanedRomaji = romajiTokens.joined(separator: " ").trimmingCharacters(in: .whitespacesAndNewlines)
                if !cleanedRomaji.isEmpty {
                    output[idx].romaji = cleanedRomaji
                }
            }
        }

        return output
    }

    static func normalizeQuery(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let patterns = [
            #"\s*-\s*Single$"#,
            #"\s*-\s*EP$"#,
            #"\s*\((?:feat\.|ft\.|featuring|with)[^)]*\)"#,
            #"\s*\[(?:feat\.|ft\.|featuring|with)[^\]]*\]"#,
            #"\s*\((?:from\s+[^)]*)\)"#,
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
