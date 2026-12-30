import Foundation

enum LRCParser {
    struct ParsedResult {
        let lines: [LyricLine]
        let isSynced: Bool
    }

    private static let timestampRegex = try! NSRegularExpression(
        pattern: #"\[(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?\]"#
    )
    private static let inlineWordTagRegex = try! NSRegularExpression(
        pattern: #"<(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?>"#
    )
    private static let syllableLineHeaderRegex = try! NSRegularExpression(
        pattern: #"^\[(\d+),(\d+)\](.+)$"#
    )
    private static let yrcWordRegex = try! NSRegularExpression(
        pattern: #"\((\d+),(\d+),\d+\)(.*?)(?=\(\d+,\d+,\d+\)|$)"#
    )
    private static let qrcWordRegex = try! NSRegularExpression(
        pattern: #"([^\(\)]+)\((\d+),(\d+)\)"#
    )
    private static let metadataTagRegex = try! NSRegularExpression(
        pattern: #"^\[(ti|ar|al|au|by|offset|re|ve|length):.*\]$"#,
        options: [.caseInsensitive]
    )
    private static let queryCleanRegexes: [NSRegularExpression] = [
        #"\s*-\s*Single$"#,
        #"\s*-\s*EP$"#,
        #"\s*\((?:feat\.|ft\.|featuring|with)[^)]*\)"#,
        #"\s*\[(?:feat\.|ft\.|featuring|with)[^\]]*\]"#,
        #"\s*\((?:from\s+[^)]*)\)"#,
        #"\s*\((?:Remastered|Live|Acoustic|Instrumental|TV Size|Anime Ver\.?)[^)]*\)"#
    ].compactMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }

    private static let creditPrefixes: [String] = [
        "作词", "作曲", "编曲", "制作人", "监制", "混音", "母带", "录音", "和声", "吉他", "贝斯", "鼓",
        "詞：", "曲：", "词：", "曲：", "词 :", "曲 :", "詞 :", "曲 :",
        "lyricist", "composer", "arranger", "producer", "lyrics by", "composed by"
    ]
    private static let detectCreditPrefixes: [String] = [
        "作词", "作曲", "编曲", "制作人", "词：", "曲：", "词 :", "曲 :"
    ]
    private static let lettersCharacterSet = CharacterSet.letters
    private static let japaneseLocale = Locale(identifier: "ja_JP")

    private static func stripBOM(_ text: String) -> String {
        text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
    }

    static func parse(_ rawText: String) -> ParsedResult {
        let normalized = stripBOM(rawText)
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let trimmedLeading = normalized.trimmingCharacters(in: .whitespacesAndNewlines)

        // Support Apple Music / AMLL TTML XML directly
        if trimmedLeading.hasPrefix("<tt") || trimmedLeading.hasPrefix("<?xml"), trimmedLeading.contains("</tt>") {
            let ttmlLines = parseTTML(trimmedLeading)
            if !ttmlLines.isEmpty {
                return ParsedResult(lines: ttmlLines, isSynced: true)
            }
        }

        let rawLines = normalized.components(separatedBy: "\n")
        // Only group rows with explicit roles from our own exporter.
        if rawLines.contains("[by:AppleMusicLyricsTranslator]"), rawLines.contains("[re:AMLT-roles-v1]") {
            let rows = rawLines.filter { $0.hasPrefix("[") && $0.dropFirst().first?.isNumber == true }
            let roles = rawLines.first(where: { $0.hasPrefix("[ve:") }).map { Array($0.dropFirst(4).dropLast()) } ?? []
            if roles.count == rows.count, roles.first == "o" {
                var grouped: [LyricLine] = []
                for (role, row) in zip(roles, rows) {
                    guard let end = row.firstIndex(of: "]") else { continue }
                    let text = String(row[row.index(after: end)...])
                    if role == "o", let parsed = parse(row).lines.first {
                        grouped.append(LyricLine(id: grouped.count, time: parsed.time, original: text))
                    } else if !grouped.isEmpty {
                        let i = grouped.count - 1
                        if role == "k" { grouped[i].kana = text }
                        if role == "r" { grouped[i].romaji = text }
                        if role == "t" { grouped[i].translation = text }
                    }
                }
                if !grouped.isEmpty { return ParsedResult(lines: grouped, isSynced: true) }
            }
        }

        // Support standalone NetEase YRC / QQ QRC syllable format if passed directly
        let syllableDirect = parseSyllableLyrics(normalized)
        if !syllableDirect.isEmpty {
            return ParsedResult(lines: syllableDirect, isSynced: true)
        }

        var offsetSeconds: TimeInterval = 0
        var syncedItems: [(time: TimeInterval, duration: TimeInterval?, text: String, words: [LyricWord]?)] = []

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
            let rawLyricPart = String(trimmed[textStart...]).trimmingCharacters(in: .whitespaces)
            if rawLyricPart.isEmpty { continue }

            let (cleanText, inlineWords) = extractInlineEnhancedWords(
                from: rawLyricPart,
                lineStart: times.first ?? 0,
                offsetSeconds: offsetSeconds
            )
            if cleanText.isEmpty { continue }

            for t in times {
                let wordsForLine = times.count == 1 ? inlineWords : nil
                let lineDur: TimeInterval?
                if let lastW = wordsForLine?.last {
                    lineDur = max(0.1, (lastW.start + lastW.duration) - t)
                } else {
                    lineDur = nil
                }
                syncedItems.append((time: t, duration: lineDur, text: cleanText, words: wordsForLine))
            }
        }

        if !syncedItems.isEmpty {
            syncedItems.sort { $0.time < $1.time }
            let lines = syncedItems.enumerated().map { idx, item in
                LyricLine(
                    id: idx,
                    time: item.time,
                    lineDuration: item.duration,
                    original: item.text,
                    words: item.words
                )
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
        let lower = text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return false }
        return creditPrefixes.contains { lower.hasPrefix($0) }
    }

    private static func extractInlineEnhancedWords(
        from rawLyricPart: String,
        lineStart: TimeInterval,
        offsetSeconds: TimeInterval
    ) -> (cleanText: String, words: [LyricWord]?) {
        guard rawLyricPart.contains("<"), rawLyricPart.contains(">") else {
            return (rawLyricPart, nil)
        }
        let nsRange = NSRange(rawLyricPart.startIndex..<rawLyricPart.endIndex, in: rawLyricPart)
        let matches = inlineWordTagRegex.matches(in: rawLyricPart, range: nsRange)
        guard !matches.isEmpty else {
            return (rawLyricPart, nil)
        }

        var rawTokens: [(start: TimeInterval, text: String)] = []
        var cleanOut = ""

        if matches[0].range.location > 0,
           let prefixRange = Range(NSRange(location: 0, length: matches[0].range.location), in: rawLyricPart) {
            let prefix = String(rawLyricPart[prefixRange])
            cleanOut += prefix
            if !prefix.trimmingCharacters(in: .whitespaces).isEmpty {
                rawTokens.append((max(0, lineStart), prefix))
            }
        }

        for (idx, m) in matches.enumerated() {
            guard let minR = Range(m.range(at: 1), in: rawLyricPart),
                  let secR = Range(m.range(at: 2), in: rawLyricPart),
                  let mins = Double(rawLyricPart[minR]),
                  let secs = Double(rawLyricPart[secR]) else { continue }
            var frac = 0.0
            if m.range(at: 3).location != NSNotFound,
               let fracR = Range(m.range(at: 3), in: rawLyricPart) {
                let fs = String(rawLyricPart[fracR])
                if let val = Double(fs) {
                    frac = val / pow(10.0, Double(fs.count))
                }
            }
            let t = max(0, mins * 60.0 + secs + frac - offsetSeconds)
            let segStart = m.range.upperBound
            let segEnd = (idx + 1 < matches.count) ? matches[idx + 1].range.location : nsRange.upperBound
            if segEnd > segStart,
               let segRange = Range(NSRange(location: segStart, length: segEnd - segStart), in: rawLyricPart) {
                let piece = String(rawLyricPart[segRange])
                if !piece.isEmpty {
                    cleanOut += piece
                    rawTokens.append((t, piece))
                }
            }
        }

        let trimmedClean = cleanOut.trimmingCharacters(in: .whitespaces)
        guard rawTokens.count >= 2 else {
            return (trimmedClean, nil)
        }

        var words: [LyricWord] = []
        words.reserveCapacity(rawTokens.count)
        for i in 0..<rawTokens.count {
            let dur: TimeInterval
            if i + 1 < rawTokens.count {
                dur = max(0.06, min(3.5, rawTokens[i + 1].start - rawTokens[i].start))
            } else {
                dur = 0.42
            }
            words.append(LyricWord(start: rawTokens[i].start, duration: dur, text: rawTokens[i].text))
        }
        return (trimmedClean, words)
    }

    /// Parses NetEase YRC `[startMs,durMs](wStartMs,wDurMs,0)字` or QQ QRC `[startMs,durMs]字(wStartMs,wDurMs)` lines.
    static func parseSyllableLyrics(_ rawText: String) -> [LyricLine] {
        let cleanRaw = stripBOM(rawText)
        guard cleanRaw.contains("[") && cleanRaw.contains("(") else { return [] }
        let rawLines = cleanRaw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .components(separatedBy: "\n")

        var items: [(time: TimeInterval, duration: TimeInterval, text: String, words: [LyricWord])] = []

        for rawLine in rawLines {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.hasPrefix("["), !trimmed.hasPrefix("[ti:"), !trimmed.hasPrefix("{") else { continue }
            let fullRange = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
            guard let headerMatch = syllableLineHeaderRegex.firstMatch(in: trimmed, range: fullRange),
                  let startR = Range(headerMatch.range(at: 1), in: trimmed),
                  let durR = Range(headerMatch.range(at: 2), in: trimmed),
                  let bodyR = Range(headerMatch.range(at: 3), in: trimmed),
                  let lineStartMs = Double(trimmed[startR]),
                  let lineDurMs = Double(trimmed[durR]) else {
                continue
            }

            let body = String(trimmed[bodyR])
            let bodyRange = NSRange(body.startIndex..<body.endIndex, in: body)
            var words: [LyricWord] = []
            var fullText = ""

            let yrcMatches = yrcWordRegex.matches(in: body, range: bodyRange)
            if !yrcMatches.isEmpty {
                for wm in yrcMatches {
                    guard let wsR = Range(wm.range(at: 1), in: body),
                          let wdR = Range(wm.range(at: 2), in: body),
                          let wtR = Range(wm.range(at: 3), in: body),
                          let wsMs = Double(body[wsR]),
                          let wdMs = Double(body[wdR]) else { continue }
                    let piece = String(body[wtR])
                    if !piece.isEmpty {
                        fullText += piece
                        words.append(LyricWord(
                            start: max(0, wsMs / 1000.0),
                            duration: max(0.05, wdMs / 1000.0),
                            text: piece
                        ))
                    }
                }
            } else {
                let qrcMatches = qrcWordRegex.matches(in: body, range: bodyRange)
                for wm in qrcMatches {
                    guard let wtR = Range(wm.range(at: 1), in: body),
                          let wsR = Range(wm.range(at: 2), in: body),
                          let wdR = Range(wm.range(at: 3), in: body),
                          let wsMs = Double(body[wsR]),
                          let wdMs = Double(body[wdR]) else { continue }
                    let piece = String(body[wtR])
                    if !piece.isEmpty {
                        fullText += piece
                        words.append(LyricWord(
                            start: max(0, wsMs / 1000.0),
                            duration: max(0.05, wdMs / 1000.0),
                            text: piece
                        ))
                    }
                }
            }

            let cleanedText = fullText.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanedText.isEmpty && !words.isEmpty {
                items.append((
                    time: max(0, lineStartMs / 1000.0),
                    duration: max(0.1, lineDurMs / 1000.0),
                    text: cleanedText,
                    words: words
                ))
            }
        }

        guard !items.isEmpty else { return [] }
        items.sort { $0.time < $1.time }
        return items.enumerated().map { idx, item in
            LyricLine(
                id: idx,
                time: item.time,
                lineDuration: item.duration,
                original: item.text,
                words: item.words
            )
        }
    }

    /// Parses Apple Music official `syllable-lyrics` TTML or AMLL TTML XML into synced `LyricLine`s.
    /// Preserves exact syllable timing (`words`) when `<span begin="..." end="...">` nodes exist,
    /// keeps inter-word spaces intact, extracts embedded Chinese translations / romanizations, and leaves
    /// line-only `<p>` nodes with `words = nil`.
    static func parseTTML(_ rawXML: String) -> [LyricLine] {
        guard let data = stripBOM(rawXML).data(using: .utf8) else { return [] }
        let delegate = TTMLXMLParserDelegate()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = false
        parser.delegate = delegate
        guard parser.parse(), !delegate.parsedLines.isEmpty else { return [] }
        let sorted = delegate.parsedLines.sorted { $0.time < $1.time }
        return sorted.enumerated().map { idx, item in
            LyricLine(
                id: idx,
                time: item.time,
                lineDuration: item.lineDuration,
                original: item.original,
                words: item.words,
                kana: item.kana,
                romaji: item.romaji,
                translation: item.translation
            )
        }
    }

    static func parseTTMLTimestamp(_ raw: String?) -> TimeInterval? {
        guard let raw else { return nil }
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if s.hasSuffix("ms") {
            if let v = Double(s.dropLast(2)) { return max(0, v / 1000.0) }
            return nil
        }
        if s.hasSuffix("s") {
            if let v = Double(s.dropLast()) { return max(0, v) }
            return nil
        }
        let parts = s.split(separator: ":")
        switch parts.count {
        case 1:
            return Double(parts[0]).map { max(0, $0) }
        case 2:
            guard let m = Double(parts[0]), let sec = Double(parts[1]) else { return nil }
            return max(0, m * 60.0 + sec)
        case 3:
            guard let h = Double(parts[0]), let m = Double(parts[1]), let sec = Double(parts[2]) else { return nil }
            return max(0, h * 3600.0 + m * 60.0 + sec)
        default:
            return nil
        }
    }

    private final class TTMLXMLParserDelegate: NSObject, XMLParserDelegate {
        struct RawWord {
            let start: TimeInterval
            let end: TimeInterval?
            var text: String
        }

        enum SpanKind {
            case bg
            case translation(lang: String)
            case roman
            case word(begin: TimeInterval, end: TimeInterval?)
            case container
        }

        struct SpanFrame {
            var kind: SpanKind
            var text: String = ""
        }

        var parsedLines: [LyricLine] = []
        private var lyricOffset: TimeInterval = 0
        private var hasNonSpatialOffset = false

        private var inP = false
        private var pBegin: TimeInterval?
        private var pEnd: TimeInterval?
        private var pPlainText = ""
        private var mixedText = ""
        private var pWords: [RawWord] = []
        private var pendingSpaceBetweenWords = ""
        private var pTranslation: String?
        private var pTranslationIsZh = false
        private var pRomaji: String?
        private var spanStack: [SpanFrame] = []

        private var isInsideBG: Bool {
            spanStack.contains {
                if case .bg = $0.kind { return true }
                return false
            }
        }

        private var isInsideAnnotationSpan: Bool {
            spanStack.contains {
                switch $0.kind {
                case .translation, .roman: return true
                default: return false
                }
            }
        }

        private func nearestTextReceiverIndex() -> Int? {
            for idx in stride(from: spanStack.count - 1, through: 0, by: -1) {
                switch spanStack[idx].kind {
                case .bg:
                    return nil
                case .translation, .roman, .word:
                    return idx
                case .container:
                    continue
                }
            }
            return nil
        }

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            let local = localName(of: elementName)

            if local == "audio", let rawOffset = attributeDict["lyricOffset"],
               let val = Double(rawOffset.trimmingCharacters(in: .whitespacesAndNewlines)),
               abs(val) <= 0.5 {
                // Prefer non-spatial offset when multiple <audio> nodes exist; accept first valid otherwise
                let role = (attributeDict["role"] ?? "").lowercased()
                if role != "spatial" {
                    lyricOffset = val
                    hasNonSpatialOffset = true
                } else if !hasNonSpatialOffset && lyricOffset == 0 {
                    lyricOffset = val
                }
                return
            }

            if local == "p" {
                inP = true
                pBegin = LRCParser.parseTTMLTimestamp(attributeDict["begin"])
                pEnd = LRCParser.parseTTMLTimestamp(attributeDict["end"])
                pPlainText = ""
                mixedText = ""
                pWords.removeAll(keepingCapacity: true)
                pendingSpaceBetweenWords = ""
                pTranslation = nil
                pTranslationIsZh = false
                pRomaji = nil
                spanStack.removeAll(keepingCapacity: true)
                return
            }

            guard inP else { return }

            if local == "br" {
                guard !isInsideBG else { return }
                if let receiverIdx = nearestTextReceiverIndex() {
                    spanStack[receiverIdx].text += " "
                } else {
                    mixedText += " "
                    pPlainText += " "
                    appendInterWordWhitespaceIfNeeded(" ")
                }
                return
            }

            if local == "span" {
                let role = (attributeDict["ttm:role"] ?? attributeDict["role"] ?? "").lowercased()
                if role == "x-bg" || isInsideBG {
                    spanStack.append(SpanFrame(kind: .bg))
                    return
                }
                if role == "x-translation" {
                    let lang = (attributeDict["xml:lang"] ?? attributeDict["lang"] ?? "").lowercased()
                    spanStack.append(SpanFrame(kind: .translation(lang: lang)))
                } else if role == "x-roman" {
                    spanStack.append(SpanFrame(kind: .roman))
                } else if isInsideAnnotationSpan {
                    // Timed sub-spans inside x-translation / x-roman belong to that annotation, never pWords.
                    spanStack.append(SpanFrame(kind: .container))
                } else if let begin = LRCParser.parseTTMLTimestamp(attributeDict["begin"]) {
                    // If a timed wrapper <span> encloses inner timed word <span>s, demote the ancestor to .container
                    // so inter-word whitespace flows through pendingSpaceBetweenWords and no bogus outer word is emitted.
                    for idx in spanStack.indices {
                        if case .word(let parentBegin, _) = spanStack[idx].kind {
                            let existing = spanStack[idx].text
                            spanStack[idx].text = ""
                            spanStack[idx].kind = .container
                            if !existing.isEmpty {
                                if existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                    appendInterWordWhitespaceIfNeeded(existing)
                                } else {
                                    appendWord(begin: parentBegin, end: begin, text: existing)
                                }
                            }
                        }
                    }
                    let end = LRCParser.parseTTMLTimestamp(attributeDict["end"])
                    spanStack.append(SpanFrame(kind: .word(begin: begin, end: end)))
                } else {
                    spanStack.append(SpanFrame(kind: .container))
                }
            }
        }

        private func appendWord(begin: TimeInterval, end: TimeInterval?, text: String) {
            guard !text.isEmpty else { return }
            mixedText += text
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                appendInterWordWhitespaceIfNeeded(text)
                return
            }
            if !pendingSpaceBetweenWords.isEmpty, !pWords.isEmpty {
                if !pWords[pWords.count - 1].text.hasSuffix(" ") && !text.hasPrefix(" ") {
                    pWords[pWords.count - 1].text += pendingSpaceBetweenWords
                }
                pendingSpaceBetweenWords = ""
            }
            let adjBegin = max(0, begin + lyricOffset)
            let adjEnd = end.map { max(0, $0 + lyricOffset) }
            pWords.append(RawWord(start: adjBegin, end: adjEnd, text: text))
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard inP, !isInsideBG else { return }

            if let receiverIdx = nearestTextReceiverIndex() {
                spanStack[receiverIdx].text += string
                return
            }

            // Text directly inside <p> or top-level style wrapper <span>
            mixedText += string
            pPlainText += string
            appendInterWordWhitespaceIfNeeded(string)
        }

        private func appendInterWordWhitespaceIfNeeded(_ string: String) {
            let isWhitespaceOnly = string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            if isWhitespaceOnly && !string.isEmpty && !pWords.isEmpty {
                let normalizedSpace = string.contains("\n") ? " " : string
                if pendingSpaceBetweenWords.isEmpty {
                    pendingSpaceBetweenWords = normalizedSpace
                }
            }
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            let local = localName(of: elementName)
            if local == "span", inP, let frame = spanStack.popLast() {
                switch frame.kind {
                case .bg, .container:
                    break
                case .translation(let lang):
                    let cleaned = frame.text
                        .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleaned.isEmpty {
                        let isZh = lang.hasPrefix("zh") || cleaned.unicodeScalars.contains {
                            (0x4E00...0x9FFF).contains($0.value)
                        }
                        if (lang.hasPrefix("zh") || (lang.isEmpty && isZh)) && (pTranslation == nil || (lang.hasPrefix("zh") && !pTranslationIsZh)) {
                            pTranslation = cleaned
                            pTranslationIsZh = lang.hasPrefix("zh")
                        }
                    }
                case .roman:
                    let cleaned = frame.text
                        .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !cleaned.isEmpty && pRomaji == nil {
                        pRomaji = cleaned
                    }
                case .word(let begin, let end):
                    appendWord(begin: begin, end: end, text: frame.text)
                }
                return
            }

            if local == "p", inP {
                inP = false
                let rawStart = pBegin.map { max(0, $0 + lyricOffset) } ?? pWords.first?.start
                let rawEnd = pEnd.map { max(0, $0 + lyricOffset) }
                guard let lineStart = rawStart else { return }

                let words: [LyricWord]?
                let originalText: String
                let computedEnd: TimeInterval?

                if !pWords.isEmpty && !pPlainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    originalText = mixedText.trimmingCharacters(in: .whitespacesAndNewlines)
                    words = nil
                    computedEnd = rawEnd
                } else if !pWords.isEmpty {
                    var built: [LyricWord] = []
                    built.reserveCapacity(pWords.count)
                    var joined = ""
                    for i in 0..<pWords.count {
                        let w = pWords[i]
                        let endVal: TimeInterval
                        if let explicitEnd = w.end, explicitEnd > w.start + 0.04 {
                            endVal = explicitEnd
                        } else if i + 1 < pWords.count {
                            endVal = max(w.start + 0.05, pWords[i + 1].start)
                        } else if let rawEnd, rawEnd > w.start {
                            endVal = rawEnd
                        } else {
                            endVal = w.start + 0.35
                        }
                        joined += w.text
                        built.append(LyricWord(start: w.start, duration: max(0.05, endVal - w.start), text: w.text))
                    }
                    originalText = joined.trimmingCharacters(in: .whitespacesAndNewlines)
                    words = built.isEmpty ? nil : built
                    computedEnd = rawEnd ?? built.last.map { $0.start + $0.duration }
                } else {
                    originalText = pPlainText
                        .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    words = nil
                    computedEnd = rawEnd
                }

                guard !originalText.isEmpty else { return }
                let duration = computedEnd.map { max(0.1, $0 - lineStart) }
                parsedLines.append(LyricLine(
                    id: parsedLines.count,
                    time: lineStart,
                    lineDuration: duration,
                    original: originalText,
                    words: words,
                    kana: nil,
                    romaji: pRomaji,
                    translation: pTranslation
                ))
            }
        }

        private func localName(of name: String) -> String {
            if let idx = name.lastIndex(of: ":") {
                return String(name[name.index(after: idx)...]).lowercased()
            }
            return name.lowercased()
        }
    }

    private static func normalizedTextForCoverage(_ raw: String) -> String {
        let folded = raw.precomposedStringWithCompatibilityMapping.lowercased()
        var out = String.UnicodeScalarView()
        for scalar in folded.unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar)
                || (0x3040...0x30FF).contains(scalar.value)
                || (0x4E00...0x9FFF).contains(scalar.value)
                || (0xAC00...0xD7AF).contains(scalar.value) {
                out.append(scalar)
            }
        }
        return String(out)
    }

    /// Prevents attaching truncated/split syllable lines (e.g. half-line TTML) onto a full combined LRC line.
    static func areSyllableWordsCompatible(baseOriginal: String, words: [LyricWord]) -> Bool {
        let baseNorm = normalizedTextForCoverage(baseOriginal)
        let wordsNorm = normalizedTextForCoverage(words.map(\.text).joined())
        guard !baseNorm.isEmpty, !wordsNorm.isEmpty else { return false }
        if baseNorm == wordsNorm { return true }
        let ratio = Double(wordsNorm.count) / Double(baseNorm.count)
        guard ratio >= 0.85 && ratio <= 1.15 else { return false }
        // Require high positional or substring overlap so mismatched lines never overwrite original text
        if baseNorm.contains(wordsNorm) || wordsNorm.contains(baseNorm) {
            return true
        }
        let bChars = Array(baseNorm)
        let wChars = Array(wordsNorm)
        let minLen = min(bChars.count, wChars.count)
        var wCounts: [Character: Int] = [:]
        wCounts.reserveCapacity(wChars.count)
        for ch in wChars {
            wCounts[ch, default: 0] += 1
        }
        var common = 0
        for ch in bChars {
            if let rem = wCounts[ch], rem > 0 {
                common += 1
                wCounts[ch] = rem - 1
            }
        }
        return Double(common) / Double(max(1, minLen)) >= 0.80
    }

    static func mergeAnnotations(
        into lines: [LyricLine],
        translatedLRC: String?,
        romajiLRC: String?,
        yrcLRC: String? = nil
    ) -> (lines: [LyricLine], hasTranslation: Bool) {
        guard !lines.isEmpty else { return (lines, false) }
        var merged = lines
        var matchedTransCount = merged.filter {
            !isCreditLine($0.original) && !($0.translation?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        }.count

        if let yrcLRC, !yrcLRC.isEmpty {
            let trimmedYrc = stripBOM(yrcLRC).trimmingCharacters(in: .whitespacesAndNewlines)
            let syllableLines: [LyricLine]
            if trimmedYrc.hasPrefix("<tt") || trimmedYrc.hasPrefix("<?xml") {
                syllableLines = parseTTML(trimmedYrc)
            } else {
                syllableLines = parseSyllableLyrics(trimmedYrc)
            }
            if !syllableLines.isEmpty {
                let pairs = alignAnnotationsGlobally(baseLines: merged, annotations: syllableLines, maxTolerance: 0.85)
                for (origIdx, yrcIdx) in pairs {
                    let src = syllableLines[yrcIdx]
                    if let words = src.words, !words.isEmpty,
                       areSyllableWordsCompatible(baseOriginal: merged[origIdx].original, words: words) {
                        merged[origIdx].words = words
                        merged[origIdx].lineDuration = src.lineDuration
                    }
                    if merged[origIdx].translation == nil, let tr = src.translation, !tr.isEmpty {
                        merged[origIdx].translation = tr
                        if !isCreditLine(merged[origIdx].original) { matchedTransCount += 1 }
                    }
                    if merged[origIdx].romaji == nil, let rm = src.romaji, !rm.isEmpty {
                        merged[origIdx].romaji = rm
                    }
                }
            }
        }

        if let translatedLRC, !translatedLRC.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            let parsedTrans = parse(translatedLRC)
            if parsedTrans.isSynced && !parsedTrans.lines.isEmpty {
                let pairs = alignAnnotationsGlobally(baseLines: merged, annotations: parsedTrans.lines, maxTolerance: 0.65)
                for (origIdx, annIdx) in pairs {
                    let text = parsedTrans.lines[annIdx].original.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !text.isEmpty {
                        let hadBefore = !(merged[origIdx].translation?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
                        merged[origIdx].translation = text
                        if !hadBefore && !isCreditLine(merged[origIdx].original) {
                            matchedTransCount += 1
                        }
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
        let hasTranslation = contentCount > 0 && matchedTransCount == contentCount
        return (merged, hasTranslation)
    }

    /// Globally aligns annotations to base lyric lines by smallest timestamp delta first
    /// so exact/near-exact matches always win and intro credit lines never steal lyric translations.
    private static func alignAnnotationsGlobally(
        baseLines: [LyricLine],
        annotations: [LyricLine],
        maxTolerance: TimeInterval = 0.35
    ) -> [(origIdx: Int, annIdx: Int)] {
        struct CandidatePair {
            let origIdx: Int
            let annIdx: Int
            let diff: TimeInterval
        }

        var pairs: [CandidatePair] = []
        let baseCredits = baseLines.map { isCreditLine($0.original) }
        let annCredits = annotations.map { isCreditLine($0.original) }

        for (i, base) in baseLines.enumerated() {
            let baseIsCredit = baseCredits[i]
            for (j, ann) in annotations.enumerated() {
                // Prevent credit metadata lines from stealing actual lyric translations
                if baseIsCredit != annCredits[j] { continue }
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
            return !detectCreditPrefixes.contains { t.hasPrefix($0) }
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
                } else if lettersCharacterSet.contains(scalar) {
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
    /// Reuses a single tokenizer across all lines and skips
    /// tokenizer instantiation completely when no line requires Kanji/Romaji transcription.
    static func fillMissingJapaneseReadings(
        in lines: [LyricLine],
        includeKana: Bool = true,
        includeRomaji: Bool = true
    ) -> [LyricLine] {
        guard !lines.isEmpty, (includeKana || includeRomaji) else { return lines }
        let locale = japaneseLocale as CFLocale
        var output = lines
        var tokenizer: CFStringTokenizer?

        for idx in output.indices {
            let text = output[idx].original
            let trimmedLine = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedLine.isEmpty, !isCreditLine(text) else {
                continue
            }
            let needKana = includeKana && (output[idx].kana?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            let needRomaji = includeRomaji && (output[idx].romaji?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
            guard needKana || needRomaji else { continue }

            var lineHasKanji = false
            var lineHasKana = false
            for scalar in text.unicodeScalars {
                let v = scalar.value
                if (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) {
                    lineHasKanji = true
                } else if (0x3040...0x30FF).contains(v) {
                    lineHasKana = true
                }
                if lineHasKanji && lineHasKana { break }
            }

            // Fast path: if line has no Kanji and romaji isn't needed, kana equals original text with zero CFStringTokenizer work.
            if !needRomaji && !lineHasKanji {
                if needKana {
                    output[idx].kana = trimmedLine
                }
                continue
            }
            // Pure ASCII / non-Japanese line needs no MeCab tokenization.
            if !lineHasKanji && !lineHasKana {
                if needKana { output[idx].kana = trimmedLine }
                if needRomaji { output[idx].romaji = trimmedLine }
                continue
            }

            let cfStr = text as CFString
            let totalLen = CFStringGetLength(cfStr)
            let fullRange = CFRange(location: 0, length: totalLen)
            let activeTokenizer: CFStringTokenizer
            if let existing = tokenizer {
                CFStringTokenizerSetString(existing, cfStr, fullRange)
                activeTokenizer = existing
            } else {
                guard let created = CFStringTokenizerCreate(
                    kCFAllocatorDefault,
                    cfStr,
                    fullRange,
                    kCFStringTokenizerUnitWord,
                    locale
                ) else { continue }
                tokenizer = created
                activeTokenizer = created
            }

            var kanaOut = ""
            var romajiTokens: [String] = []
            var lastEnd = 0

            while CFStringTokenizerAdvanceToNextToken(activeTokenizer) != [] {
                let r = CFStringTokenizerGetCurrentTokenRange(activeTokenizer)
                if needKana && r.location > lastEnd {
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
                let latin = (hasKanji || (needRomaji && hasKana))
                    ? (CFStringTokenizerCopyCurrentTokenAttribute(
                        activeTokenizer,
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

    static func exportBilingualLRC(
        lines: [LyricLine],
        track: TrackInfo,
        timeOffset: TimeInterval,
        readingMode: ReadingMode,
        isJapaneseTrack: Bool,
        includeTranslation: Bool
    ) -> String {
        var out: [String] = []
        if !track.name.isEmpty { out.append("[ti:\(track.name)]") }
        if !track.artist.isEmpty { out.append("[ar:\(track.artist)]") }
        if !track.album.isEmpty { out.append("[al:\(track.album)]") }
        out.append("[by:AppleMusicLyricsTranslator]")
        let header = out.count
        var roles = ""
        out.append("")

        for line in lines {
            let calibrated = max(0, line.time - timeOffset)
            let tag = formatLRCTimestamp(calibrated)
            roles.append("o")
            out.append("\(tag)\(line.original)")

            if isJapaneseTrack && (readingMode == .kana || readingMode == .both),
               let kana = line.kana?.trimmingCharacters(in: .whitespacesAndNewlines),
               !kana.isEmpty, kana != line.original {
                roles.append("k")
                out.append("\(tag)\(kana)")
            }
            if (readingMode == .romaji || readingMode == .both),
               let romaji = line.romaji?.trimmingCharacters(in: .whitespacesAndNewlines),
               !romaji.isEmpty {
                roles.append("r")
                out.append("\(tag)\(romaji)")
            }
            if includeTranslation,
               let zh = line.translation?.trimmingCharacters(in: .whitespacesAndNewlines),
               !zh.isEmpty {
                roles.append("t")
                out.append("\(tag)\(zh)")
            }
        }
        out.insert(contentsOf: ["[re:AMLT-roles-v1]", "[ve:\(roles)]"], at: header)
        return out.joined(separator: "\n") + "\n"
    }

    private static func formatLRCTimestamp(_ seconds: TimeInterval) -> String {
        let totalCentis = seconds.isFinite ? Int((min(59999.99, max(0, seconds)) * 100.0).rounded()) : 0
        let mins = totalCentis / 6000
        let secs = (totalCentis % 6000) / 100
        let centis = totalCentis % 100
        return String(format: "[%02d:%02d.%02d]", mins, secs, centis)
    }

    static func normalizeQuery(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard s.contains("-") || s.contains("(") || s.contains("[") else {
            return s
        }
        for regex in queryCleanRegexes {
            let range = NSRange(s.startIndex..<s.endIndex, in: s)
            s = regex.stringByReplacingMatches(in: s, range: range, withTemplate: "")
        }
        return s.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
