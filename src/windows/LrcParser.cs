using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Text;
using System.Text.RegularExpressions;
using System.Xml.Linq;

namespace AppleMusicLyricsTranslator;

public static class LrcParser
{
    public sealed record ParsedResult(List<LyricLine> Lines, bool IsSynced);

    private static readonly Regex TimestampRegex = new(
        @"\[(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?\]",
        RegexOptions.Compiled);

    private static readonly Regex InlineWordTagRegex = new(
        @"<(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?>",
        RegexOptions.Compiled);

    private static readonly Regex SyllableLineHeaderRegex = new(
        @"^\[(\d+),(\d+)\](.+)$",
        RegexOptions.Compiled);

    private static readonly Regex YrcWordRegex = new(
        @"\((\d+),(\d+),\d+\)(.*?)(?=\(\d+,\d+,\d+\)|$)",
        RegexOptions.Compiled);

    private static readonly Regex QrcWordRegex = new(
        @"([^\(\)]+)\((\d+),(\d+)\)",
        RegexOptions.Compiled);

    private static readonly Regex MetadataTagRegex = new(
        @"^\[(ti|ar|al|au|by|offset|re|ve|length):.*\]$",
        RegexOptions.Compiled | RegexOptions.IgnoreCase);

    private static readonly Regex WhitespaceCollapseRegex = new(
        @"\s+",
        RegexOptions.Compiled);

    private static readonly Regex[] QueryCleanRegexes =
    {
        new(@"\s*-\s*Single$", RegexOptions.Compiled | RegexOptions.IgnoreCase),
        new(@"\s*-\s*EP$", RegexOptions.Compiled | RegexOptions.IgnoreCase),
        new(@"\s*\((?:feat\.|ft\.|featuring|with)[^)]*\)", RegexOptions.Compiled | RegexOptions.IgnoreCase),
        new(@"\s*\[(?:feat\.|ft\.|featuring|with)[^\]]*\]", RegexOptions.Compiled | RegexOptions.IgnoreCase),
        new(@"\s*\((?:from\s+[^)]*)\)", RegexOptions.Compiled | RegexOptions.IgnoreCase),
        new(@"\s*\((?:Remastered|Live|Acoustic|Instrumental|TV Size|Anime Ver\.?)[^)]*\)", RegexOptions.Compiled | RegexOptions.IgnoreCase)
    };

    private static readonly char[] QueryTriggerChars = { '-', '(', '[' };

    private static readonly string[] CreditPrefixes =
    {
        "作词", "作曲", "编曲", "制作人", "监制", "混音", "母带", "录音", "和声", "吉他", "贝斯", "鼓",
        "詞：", "曲：", "词：", "曲：", "词 :", "曲 :", "詞 :", "曲 :",
        "lyricist", "composer", "arranger", "producer", "lyrics by", "composed by"
    };

    private static readonly string[] DetectCreditPrefixes =
    {
        "作词", "作曲", "编曲", "制作人", "词：", "曲：", "词 :", "曲 :"
    };

    public static ParsedResult Parse(string rawText)
    {
        var normalized = rawText.Replace("\r\n", "\n").Replace("\r", "\n");
        var trimmedLeading = normalized.Trim().TrimStart('\uFEFF').TrimStart();
        if ((trimmedLeading.StartsWith("<tt", StringComparison.OrdinalIgnoreCase) ||
             trimmedLeading.StartsWith("<?xml", StringComparison.OrdinalIgnoreCase)) &&
            trimmedLeading.Contains("</tt>", StringComparison.OrdinalIgnoreCase))
        {
            var ttmlLines = ParseTtml(trimmedLeading);
            if (ttmlLines.Count > 0)
            {
                return new ParsedResult(ttmlLines, true);
            }
        }

        var syllableDirect = ParseSyllableLyrics(normalized);
        if (syllableDirect.Count > 0)
        {
            return new ParsedResult(syllableDirect, true);
        }

        var rawLines = normalized.Split('\n');

        double offsetSeconds = 0;
        var syncedItems = new List<(double Time, double? Duration, string Text, List<LyricWord>? Words)>();

        foreach (var rawLine in rawLines)
        {
            var trimmed = rawLine.Trim();
            if (string.IsNullOrEmpty(trimmed)) continue;

            if (trimmed.StartsWith("[offset:", StringComparison.OrdinalIgnoreCase) && trimmed.EndsWith(']'))
            {
                var inner = trimmed[8..^1].Trim();
                if (double.TryParse(inner, NumberStyles.Float, CultureInfo.InvariantCulture, out var ms))
                {
                    offsetSeconds = ms / 1000.0;
                }
                continue;
            }

            if (MetadataTagRegex.IsMatch(trimmed)) continue;

            var matches = TimestampRegex.Matches(trimmed);
            if (matches.Count == 0) continue;

            var times = new List<double>();
            foreach (Match m in matches)
            {
                if (!double.TryParse(m.Groups[1].Value, NumberStyles.Integer, CultureInfo.InvariantCulture, out var minutes)) continue;
                if (!double.TryParse(m.Groups[2].Value, NumberStyles.Integer, CultureInfo.InvariantCulture, out var seconds)) continue;

                double frac = 0;
                if (m.Groups[3].Success && double.TryParse(m.Groups[3].Value, NumberStyles.Integer, CultureInfo.InvariantCulture, out var fracVal))
                {
                    frac = fracVal / Math.Pow(10.0, m.Groups[3].Value.Length);
                }
                times.Add(Math.Max(0, minutes * 60.0 + seconds + frac - offsetSeconds));
            }

            var lastMatch = matches[^1];
            var textStart = lastMatch.Index + lastMatch.Length;
            var rawLyricPart = textStart < trimmed.Length ? trimmed[textStart..].Trim() : "";
            if (string.IsNullOrEmpty(rawLyricPart)) continue;

            var (cleanText, inlineWords) = ExtractInlineEnhancedWords(
                rawLyricPart,
                offsetSeconds,
                times.Count == 1 ? times[0] : null);
            if (string.IsNullOrEmpty(cleanText)) continue;

            foreach (var t in times)
            {
                double? lineDur = inlineWords is { Count: > 0 }
                    ? Math.Max(0.1, (inlineWords[^1].Start + inlineWords[^1].Duration) - t)
                    : null;
                syncedItems.Add((t, lineDur, cleanText, times.Count == 1 ? inlineWords : null));
            }
        }

        if (syncedItems.Count > 0)
        {
            syncedItems.Sort((a, b) => a.Time.CompareTo(b.Time));
            var lines = syncedItems.Select((item, idx) => new LyricLine
            {
                Id = idx,
                Time = item.Time,
                LineDuration = item.Duration,
                Original = item.Text,
                Words = item.Words
            }).ToList();
            return new ParsedResult(lines, true);
        }

        var plainLines = rawLines
            .Select(l => l.Trim())
            .Where(l => !string.IsNullOrEmpty(l))
            .Select((text, idx) => new LyricLine
            {
                Id = idx,
                Time = idx * 3.0,
                Original = text
            })
            .ToList();
        return new ParsedResult(plainLines, false);
    }

    public static bool IsCreditLine(string text)
    {
        var lower = text.Trim().ToLowerInvariant();
        if (lower.Length == 0) return false;
        return CreditPrefixes.Any(p => lower.StartsWith(p, StringComparison.Ordinal));
    }

    private static (string CleanText, List<LyricWord>? Words) ExtractInlineEnhancedWords(
        string rawPart,
        double offsetSeconds,
        double? lineStartTime)
    {
        if (!rawPart.Contains('<') || !rawPart.Contains('>')) return (rawPart, null);
        var matches = InlineWordTagRegex.Matches(rawPart);
        if (matches.Count == 0) return (rawPart, null);

        var rawTokens = new List<(double Start, string Text)>();
        var sb = new StringBuilder();
        if (matches[0].Index > 0)
        {
            var leading = rawPart[..matches[0].Index];
            sb.Append(leading);
            if (lineStartTime.HasValue && leading.Length > 0)
            {
                rawTokens.Add((lineStartTime.Value, leading));
            }
        }

        for (int i = 0; i < matches.Count; i++)
        {
            var m = matches[i];
            if (!double.TryParse(m.Groups[1].Value, NumberStyles.Integer, CultureInfo.InvariantCulture, out var mins)) continue;
            if (!double.TryParse(m.Groups[2].Value, NumberStyles.Integer, CultureInfo.InvariantCulture, out var secs)) continue;
            double frac = 0;
            if (m.Groups[3].Success && double.TryParse(m.Groups[3].Value, NumberStyles.Integer, CultureInfo.InvariantCulture, out var fv))
            {
                frac = fv / Math.Pow(10.0, m.Groups[3].Value.Length);
            }
            double t = Math.Max(0, mins * 60.0 + secs + frac - offsetSeconds);
            int segStart = m.Index + m.Length;
            int segEnd = (i + 1 < matches.Count) ? matches[i + 1].Index : rawPart.Length;
            if (segEnd > segStart)
            {
                var piece = rawPart[segStart..segEnd];
                if (piece.Length > 0)
                {
                    sb.Append(piece);
                    rawTokens.Add((t, piece));
                }
            }
        }

        var cleaned = sb.ToString().Trim();
        if (rawTokens.Count < 2) return (cleaned, null);

        var words = new List<LyricWord>(rawTokens.Count);
        for (int i = 0; i < rawTokens.Count; i++)
        {
            double dur = (i + 1 < rawTokens.Count)
                ? Math.Clamp(rawTokens[i + 1].Start - rawTokens[i].Start, 0.06, 3.5)
                : 0.42;
            words.Add(new LyricWord { Start = rawTokens[i].Start, Duration = dur, Text = rawTokens[i].Text });
        }
        return (cleaned, words);
    }

    public static List<LyricLine> ParseSyllableLyrics(string rawText)
    {
        if (!rawText.Contains('[') || !rawText.Contains('(')) return new List<LyricLine>();
        var rawLines = rawText.Replace("\r\n", "\n").Replace("\r", "\n").Split('\n');
        var items = new List<(double Time, double Duration, string Text, List<LyricWord> Words)>();

        foreach (var rawLine in rawLines)
        {
            var trimmed = rawLine.Trim();
            if (!trimmed.StartsWith('[') || trimmed.StartsWith("[ti:", StringComparison.OrdinalIgnoreCase)) continue;
            var hm = SyllableLineHeaderRegex.Match(trimmed);
            if (!hm.Success) continue;
            if (!double.TryParse(hm.Groups[1].Value, NumberStyles.Float, CultureInfo.InvariantCulture, out var lineStartMs)) continue;
            if (!double.TryParse(hm.Groups[2].Value, NumberStyles.Float, CultureInfo.InvariantCulture, out var lineDurMs)) continue;

            var body = hm.Groups[3].Value;
            var words = new List<LyricWord>();
            var sb = new System.Text.StringBuilder();

            var yrcMatches = YrcWordRegex.Matches(body);
            if (yrcMatches.Count > 0)
            {
                foreach (Match wm in yrcMatches)
                {
                    if (!double.TryParse(wm.Groups[1].Value, NumberStyles.Float, CultureInfo.InvariantCulture, out var wsMs)) continue;
                    if (!double.TryParse(wm.Groups[2].Value, NumberStyles.Float, CultureInfo.InvariantCulture, out var wdMs)) continue;
                    var piece = wm.Groups[3].Value;
                    if (piece.Length > 0)
                    {
                        sb.Append(piece);
                        words.Add(new LyricWord { Start = Math.Max(0, wsMs / 1000.0), Duration = Math.Max(0.05, wdMs / 1000.0), Text = piece });
                    }
                }
            }
            else
            {
                foreach (Match wm in QrcWordRegex.Matches(body))
                {
                    var piece = wm.Groups[1].Value;
                    if (!double.TryParse(wm.Groups[2].Value, NumberStyles.Float, CultureInfo.InvariantCulture, out var wsMs)) continue;
                    if (!double.TryParse(wm.Groups[3].Value, NumberStyles.Float, CultureInfo.InvariantCulture, out var wdMs)) continue;
                    if (piece.Length > 0)
                    {
                        sb.Append(piece);
                        words.Add(new LyricWord { Start = Math.Max(0, wsMs / 1000.0), Duration = Math.Max(0.05, wdMs / 1000.0), Text = piece });
                    }
                }
            }

            var cleaned = sb.ToString().Trim();
            if (!string.IsNullOrEmpty(cleaned) && words.Count > 0)
            {
                items.Add((Math.Max(0, lineStartMs / 1000.0), Math.Max(0.1, lineDurMs / 1000.0), cleaned, words));
            }
        }

        if (items.Count == 0) return new List<LyricLine>();
        items.Sort((a, b) => a.Time.CompareTo(b.Time));
        return items.Select((item, idx) => new LyricLine
        {
            Id = idx,
            Time = item.Time,
            LineDuration = item.Duration,
            Original = item.Text,
            Words = item.Words
        }).ToList();
    }

    /// <summary>
    /// Parses Apple Music official syllable-lyrics TTML or AMLL TTML XML into synced LyricLines.
    /// Keeps exact syllable timestamps when timed span nodes exist, preserves inter-word spaces,
    /// extracts embedded translations/romanizations, and leaves line-only paragraphs with Words = null.
    /// </summary>
    public static List<LyricLine> ParseTtml(string rawXml)
    {
        if (string.IsNullOrWhiteSpace(rawXml)) return new List<LyricLine>();
        try
        {
            var cleanedXml = rawXml.Trim().TrimStart('\uFEFF').TrimStart();
            var doc = XDocument.Parse(cleanedXml, LoadOptions.PreserveWhitespace);
            double lyricOffset = 0;
            bool hasNonSpatialOffset = false;
            foreach (var audioEl in doc.Descendants().Where(e => e.Name.LocalName.Equals("audio", StringComparison.OrdinalIgnoreCase)))
            {
                var rawOff = GetAttrValue(audioEl, "lyricOffset");
                if (!string.IsNullOrWhiteSpace(rawOff) &&
                    double.TryParse(rawOff.Trim(), NumberStyles.Float, CultureInfo.InvariantCulture, out var offVal) &&
                    Math.Abs(offVal) <= 0.5)
                {
                    var role = (GetAttrValue(audioEl, "role") ?? "").ToLowerInvariant();
                    if (role != "spatial")
                    {
                        lyricOffset = offVal;
                        hasNonSpatialOffset = true;
                    }
                    else if (!hasNonSpatialOffset && lyricOffset == 0)
                    {
                        lyricOffset = offVal;
                    }
                }
            }

            var parsed = new List<LyricLine>();

            foreach (var p in doc.Descendants().Where(e => e.Name.LocalName.Equals("p", StringComparison.OrdinalIgnoreCase)))
            {
                var pBeginRaw = ParseTtmlTimestamp(GetAttrValue(p, "begin"));
                var pEndRaw = ParseTtmlTimestamp(GetAttrValue(p, "end"));
                double? pBegin = pBeginRaw.HasValue ? Math.Max(0, pBeginRaw.Value + lyricOffset) : null;
                double? pEnd = pEndRaw.HasValue ? Math.Max(0, pEndRaw.Value + lyricOffset) : null;

                var rawWords = new List<(double Start, double? End, string Text)>();
                var plainSb = new StringBuilder();
                string pendingSpaceBetweenWords = "";
                string? translation = null;
                bool translationIsZh = false;
                string? romaji = null;

                void AppendInterWordWhitespaceIfNeeded(string val)
                {
                    if (!string.IsNullOrEmpty(val) && string.IsNullOrWhiteSpace(val) && rawWords.Count > 0)
                    {
                        var normalizedSpace = val.Contains('\n') ? " " : val;
                        if (string.IsNullOrEmpty(pendingSpaceBetweenWords))
                        {
                            pendingSpaceBetweenWords = normalizedSpace;
                        }
                    }
                }

                bool HasTimedChildWordSpan(XElement parentEl)
                {
                    foreach (var childEl in parentEl.Elements())
                    {
                        if (!childEl.Name.LocalName.Equals("span", StringComparison.OrdinalIgnoreCase)) continue;
                        var cRole = (GetAttrValue(childEl, "role") ?? "").ToLowerInvariant();
                        if (cRole is "x-bg" or "x-translation" or "x-roman") continue;
                        if (ParseTtmlTimestamp(GetAttrValue(childEl, "begin")).HasValue || HasTimedChildWordSpan(childEl))
                        {
                            return true;
                        }
                    }
                    return false;
                }

                void CaptureMetaSpan(XElement el, string role)
                {
                    if (role == "x-translation")
                    {
                        var cleaned = el.Value.Trim();
                        if (!string.IsNullOrEmpty(cleaned))
                        {
                            var lang = (GetAttrValue(el, "lang") ?? "").ToLowerInvariant();
                            bool isZh = lang.StartsWith("zh", StringComparison.Ordinal) ||
                                        cleaned.Any(ch => ch >= '\u4E00' && ch <= '\u9FFF');
                            if (translation is null || (isZh && !translationIsZh))
                            {
                                translation = cleaned;
                                translationIsZh = isZh;
                            }
                        }
                    }
                    else if (role == "x-roman")
                    {
                        var cleaned = el.Value.Trim();
                        if (!string.IsNullOrEmpty(cleaned) && romaji is null)
                        {
                            romaji = cleaned;
                        }
                    }
                }

                string ExtractWordSpanText(XElement wordEl)
                {
                    var wordSb = new StringBuilder();
                    foreach (var child in wordEl.Nodes())
                    {
                        if (child is XText childTxt)
                        {
                            wordSb.Append(childTxt.Value);
                        }
                        else if (child is XElement childEl)
                        {
                            if (childEl.Name.LocalName.Equals("br", StringComparison.OrdinalIgnoreCase))
                            {
                                wordSb.Append(' ');
                            }
                            else if (childEl.Name.LocalName.Equals("span", StringComparison.OrdinalIgnoreCase))
                            {
                                var childRole = (GetAttrValue(childEl, "role") ?? "").ToLowerInvariant();
                                if (childRole == "x-bg") continue;
                                if (childRole is "x-translation" or "x-roman")
                                {
                                    CaptureMetaSpan(childEl, childRole);
                                    continue;
                                }
                                wordSb.Append(ExtractWordSpanText(childEl));
                            }
                        }
                    }
                    return wordSb.ToString();
                }

                void Traverse(XContainer container)
                {
                    foreach (var node in container.Nodes())
                    {
                        if (node is XText txt)
                        {
                            var val = txt.Value;
                            plainSb.Append(val);
                            AppendInterWordWhitespaceIfNeeded(val);
                        }
                        else if (node is XElement brEl && brEl.Name.LocalName.Equals("br", StringComparison.OrdinalIgnoreCase))
                        {
                            plainSb.Append(' ');
                            AppendInterWordWhitespaceIfNeeded(" ");
                        }
                        else if (node is XElement el && el.Name.LocalName.Equals("span", StringComparison.OrdinalIgnoreCase))
                        {
                            var role = (GetAttrValue(el, "role") ?? "").ToLowerInvariant();
                            if (role == "x-bg") continue;

                            if (role is "x-translation" or "x-roman")
                            {
                                CaptureMetaSpan(el, role);
                                continue;
                            }

                            var spanBegin = ParseTtmlTimestamp(GetAttrValue(el, "begin"));
                            var spanEnd = ParseTtmlTimestamp(GetAttrValue(el, "end"));
                            bool hasTimedChildSpan = HasTimedChildWordSpan(el);

                            if (spanBegin.HasValue && !hasTimedChildSpan)
                            {
                                var spanText = ExtractWordSpanText(el);
                                if (!string.IsNullOrEmpty(spanText))
                                {
                                    if (string.IsNullOrWhiteSpace(spanText))
                                    {
                                        AppendInterWordWhitespaceIfNeeded(spanText);
                                    }
                                    else
                                    {
                                        if (!string.IsNullOrEmpty(pendingSpaceBetweenWords) && rawWords.Count > 0)
                                        {
                                            var last = rawWords[^1];
                                            if (!last.Text.EndsWith(' ') && !spanText.StartsWith(' '))
                                            {
                                                rawWords[^1] = (last.Start, last.End, last.Text + pendingSpaceBetweenWords);
                                            }
                                            pendingSpaceBetweenWords = "";
                                        }
                                        double adjBegin = Math.Max(0, spanBegin.Value + lyricOffset);
                                        double? adjEnd = spanEnd.HasValue
                                            ? Math.Max(0, spanEnd.Value + lyricOffset)
                                            : null;
                                        rawWords.Add((adjBegin, adjEnd, spanText));
                                    }
                                }
                            }
                            else
                            {
                                Traverse(el);
                            }
                        }
                    }
                }

                Traverse(p);

                double? lineStart = pBegin ?? (rawWords.Count > 0 ? rawWords[0].Start : null);
                if (!lineStart.HasValue) continue;

                List<LyricWord>? words = null;
                string originalText;
                double? computedEnd;

                if (rawWords.Count > 0)
                {
                    words = new List<LyricWord>(rawWords.Count);
                    var joined = new StringBuilder();
                    for (int i = 0; i < rawWords.Count; i++)
                    {
                        var w = rawWords[i];
                        double endVal;
                        if (w.End.HasValue && w.End.Value > w.Start + 0.04)
                        {
                            endVal = w.End.Value;
                        }
                        else if (i + 1 < rawWords.Count)
                        {
                            endVal = Math.Max(w.Start + 0.05, rawWords[i + 1].Start);
                        }
                        else if (pEnd.HasValue && pEnd.Value > w.Start)
                        {
                            endVal = pEnd.Value;
                        }
                        else
                        {
                            endVal = w.Start + 0.35;
                        }
                        joined.Append(w.Text);
                        words.Add(new LyricWord
                        {
                            Start = w.Start,
                            Duration = Math.Max(0.05, endVal - w.Start),
                            Text = w.Text
                        });
                    }
                    originalText = joined.ToString().Trim();
                    computedEnd = pEnd ?? (words[^1].Start + words[^1].Duration);
                }
                else
                {
                    originalText = WhitespaceCollapseRegex.Replace(plainSb.ToString(), " ").Trim();
                    computedEnd = pEnd;
                }

                if (string.IsNullOrEmpty(originalText)) continue;
                double? lineDur = computedEnd.HasValue ? Math.Max(0.1, computedEnd.Value - lineStart.Value) : null;

                parsed.Add(new LyricLine
                {
                    Id = parsed.Count,
                    Time = lineStart.Value,
                    LineDuration = lineDur,
                    Original = originalText,
                    Words = words,
                    Romaji = romaji,
                    Translation = translation
                });
            }

            if (parsed.Count == 0) return parsed;
            parsed.Sort((a, b) => a.Time.CompareTo(b.Time));
            for (int i = 0; i < parsed.Count; i++) parsed[i].Id = i;
            return parsed;
        }
        catch
        {
            return new List<LyricLine>();
        }
    }

    private static string? GetAttrValue(XElement el, string localName)
    {
        foreach (var attr in el.Attributes())
        {
            if (attr.Name.LocalName.Equals(localName, StringComparison.OrdinalIgnoreCase))
            {
                return attr.Value;
            }
        }
        return null;
    }

    public static double? ParseTtmlTimestamp(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw)) return null;
        var s = raw.Trim();
        if (s.EndsWith("ms", StringComparison.OrdinalIgnoreCase))
        {
            return double.TryParse(s[..^2], NumberStyles.Float, CultureInfo.InvariantCulture, out var ms)
                ? Math.Max(0, ms / 1000.0)
                : null;
        }
        if (s.EndsWith("s", StringComparison.OrdinalIgnoreCase))
        {
            return double.TryParse(s[..^1], NumberStyles.Float, CultureInfo.InvariantCulture, out var secOnly)
                ? Math.Max(0, secOnly)
                : null;
        }
        var parts = s.Split(':');
        if (parts.Length == 1 && double.TryParse(parts[0], NumberStyles.Float, CultureInfo.InvariantCulture, out var v1))
            return Math.Max(0, v1);
        if (parts.Length == 2 &&
            double.TryParse(parts[0], NumberStyles.Float, CultureInfo.InvariantCulture, out var m2) &&
            double.TryParse(parts[1], NumberStyles.Float, CultureInfo.InvariantCulture, out var s2))
            return Math.Max(0, m2 * 60.0 + s2);
        if (parts.Length == 3 &&
            double.TryParse(parts[0], NumberStyles.Float, CultureInfo.InvariantCulture, out var h3) &&
            double.TryParse(parts[1], NumberStyles.Float, CultureInfo.InvariantCulture, out var m3) &&
            double.TryParse(parts[2], NumberStyles.Float, CultureInfo.InvariantCulture, out var s3))
            return Math.Max(0, h3 * 3600.0 + m3 * 60.0 + s3);
        return null;
    }

    private static string NormalizedTextForCoverage(string raw)
    {
        var folded = raw.Normalize(NormalizationForm.FormKC).ToLowerInvariant();
        var sb = new StringBuilder(folded.Length);
        foreach (var ch in folded)
        {
            if (char.IsLetterOrDigit(ch) || (ch >= '\u3040' && ch <= '\u30FF') || (ch >= '\u4E00' && ch <= '\u9FFF') || (ch >= '\uAC00' && ch <= '\uD7AF'))
            {
                sb.Append(ch);
            }
        }
        return sb.ToString();
    }

    public static bool AreSyllableWordsCompatible(string baseOriginal, List<LyricWord> words)
    {
        var baseNorm = NormalizedTextForCoverage(baseOriginal);
        var wordsNorm = NormalizedTextForCoverage(string.Concat(words.Select(w => w.Text)));
        if (string.IsNullOrEmpty(baseNorm) || string.IsNullOrEmpty(wordsNorm)) return false;
        if (baseNorm == wordsNorm) return true;
        double ratio = (double)wordsNorm.Length / baseNorm.Length;
        if (ratio < 0.85 || ratio > 1.15) return false;
        if (baseNorm.Contains(wordsNorm, StringComparison.Ordinal) || wordsNorm.Contains(baseNorm, StringComparison.Ordinal))
            return true;
        var freq = new Dictionary<char, int>();
        foreach (var ch in wordsNorm)
        {
            freq[ch] = freq.TryGetValue(ch, out var c) ? c + 1 : 1;
        }
        int common = 0;
        foreach (var ch in baseNorm)
        {
            if (freq.TryGetValue(ch, out var c) && c > 0)
            {
                common++;
                freq[ch] = c - 1;
            }
        }
        return (double)common / Math.Max(1, Math.Min(baseNorm.Length, wordsNorm.Length)) >= 0.80;
    }

    public static (List<LyricLine> Lines, bool HasTranslation) MergeAnnotations(
        List<LyricLine> lines,
        string? translatedLrc,
        string? romajiLrc,
        string? yrcLrc = null)
    {
        if (lines.Count == 0) return (lines, false);
        var merged = lines.Select(l => l.Clone()).ToList();
        int matchedTransCount = merged.Count(l => !IsCreditLine(l.Original) && !string.IsNullOrWhiteSpace(l.Translation));

        if (!string.IsNullOrWhiteSpace(yrcLrc))
        {
            var trimmedYrc = yrcLrc.Trim().TrimStart('\uFEFF').TrimStart();
            var syllableLines = (trimmedYrc.StartsWith("<tt", StringComparison.OrdinalIgnoreCase) ||
                                 trimmedYrc.StartsWith("<?xml", StringComparison.OrdinalIgnoreCase))
                ? ParseTtml(trimmedYrc)
                : ParseSyllableLyrics(trimmedYrc);

            if (syllableLines.Count > 0)
            {
                foreach (var (origIdx, yrcIdx) in AlignAnnotationsGlobally(merged, syllableLines, 0.85))
                {
                    var src = syllableLines[yrcIdx];
                    if (src.Words is { Count: > 0 } && AreSyllableWordsCompatible(merged[origIdx].Original, src.Words))
                    {
                        merged[origIdx].Words = src.Words;
                        merged[origIdx].LineDuration = src.LineDuration;
                    }
                    if (string.IsNullOrWhiteSpace(merged[origIdx].Translation) && !string.IsNullOrWhiteSpace(src.Translation))
                    {
                        merged[origIdx].Translation = src.Translation;
                        if (!IsCreditLine(merged[origIdx].Original)) matchedTransCount++;
                    }
                    if (string.IsNullOrWhiteSpace(merged[origIdx].Romaji) && !string.IsNullOrWhiteSpace(src.Romaji))
                    {
                        merged[origIdx].Romaji = src.Romaji;
                    }
                }
            }
        }

        if (!string.IsNullOrWhiteSpace(translatedLrc))
        {
            var parsedTrans = Parse(translatedLrc);
            if (parsedTrans.IsSynced && parsedTrans.Lines.Count > 0)
            {
                foreach (var (origIdx, annIdx) in AlignAnnotationsGlobally(merged, parsedTrans.Lines, 0.65))
                {
                    var text = parsedTrans.Lines[annIdx].Original.Trim();
                    if (!string.IsNullOrEmpty(text))
                    {
                        bool hadBefore = !string.IsNullOrWhiteSpace(merged[origIdx].Translation);
                        merged[origIdx].Translation = text;
                        if (!hadBefore && !IsCreditLine(merged[origIdx].Original))
                        {
                            matchedTransCount++;
                        }
                    }
                }
            }
        }

        if (!string.IsNullOrWhiteSpace(romajiLrc))
        {
            var parsedRoma = Parse(romajiLrc);
            if (parsedRoma.IsSynced && parsedRoma.Lines.Count > 0)
            {
                foreach (var (origIdx, annIdx) in AlignAnnotationsGlobally(merged, parsedRoma.Lines))
                {
                    var text = parsedRoma.Lines[annIdx].Original.Trim();
                    if (!string.IsNullOrEmpty(text))
                    {
                        merged[origIdx].Romaji = text;
                    }
                }
            }
        }

        int contentCount = merged.Count(l => !IsCreditLine(l.Original));
        double coverage = (double)matchedTransCount / Math.Max(1, contentCount);
        bool hasTranslation = matchedTransCount >= 3 && coverage >= 0.35;
        return (merged, hasTranslation);
    }

    private static List<(int OrigIdx, int AnnIdx)> AlignAnnotationsGlobally(
        List<LyricLine> baseLines,
        List<LyricLine> annotations,
        double maxTolerance = 0.35)
    {
        var pairs = new List<(int OrigIdx, int AnnIdx, double Diff)>();
        var baseCredits = new bool[baseLines.Count];
        for (int i = 0; i < baseLines.Count; i++) baseCredits[i] = IsCreditLine(baseLines[i].Original);
        var annCredits = new bool[annotations.Count];
        for (int j = 0; j < annotations.Count; j++) annCredits[j] = IsCreditLine(annotations[j].Original);

        for (int i = 0; i < baseLines.Count; i++)
        {
            bool baseIsCredit = baseCredits[i];
            for (int j = 0; j < annotations.Count; j++)
            {
                if (baseIsCredit != annCredits[j]) continue;
                double diff = Math.Abs(baseLines[i].Time - annotations[j].Time);
                if (diff <= maxTolerance)
                {
                    pairs.Add((i, j, diff));
                }
            }
        }

        pairs.Sort((a, b) =>
        {
            if (Math.Abs(a.Diff - b.Diff) > 0.001) return a.Diff.CompareTo(b.Diff);
            if (a.OrigIdx != b.OrigIdx) return a.OrigIdx.CompareTo(b.OrigIdx);
            return a.AnnIdx.CompareTo(b.AnnIdx);
        });

        var usedOrig = new HashSet<int>();
        var usedAnn = new HashSet<int>();
        var matched = new List<(int OrigIdx, int AnnIdx)>();

        foreach (var pair in pairs)
        {
            if (usedOrig.Contains(pair.OrigIdx) || usedAnn.Contains(pair.AnnIdx)) continue;
            usedOrig.Add(pair.OrigIdx);
            usedAnn.Add(pair.AnnIdx);
            matched.Add((pair.OrigIdx, pair.AnnIdx));
        }
        return matched;
    }

    public static SongLanguage DetectLanguage(List<LyricLine> lines)
    {
        var contentLines = lines.Where(line =>
        {
            var t = line.Original.Trim();
            return !DetectCreditPrefixes.Any(p => t.StartsWith(p, StringComparison.Ordinal));
        }).ToList();

        var targetLines = contentLines.Count > 0 ? contentLines : lines;

        int kanaCount = 0, hangulCount = 0, cjkCount = 0, asciiLatinCount = 0, extendedLatinCount = 0, otherScriptCount = 0;

        foreach (var line in targetLines)
        {
            foreach (var rune in line.Original.EnumerateRunes())
            {
                int v = rune.Value;
                if ((v >= 0x3040 && v <= 0x309F) || (v >= 0x30A0 && v <= 0x30FF) || (v >= 0xFF65 && v <= 0xFF9F))
                    kanaCount++;
                else if ((v >= 0xAC00 && v <= 0xD7AF) || (v >= 0x1100 && v <= 0x11FF) || (v >= 0x3130 && v <= 0x318F))
                    hangulCount++;
                else if ((v >= 0x4E00 && v <= 0x9FFF) || (v >= 0x3400 && v <= 0x4DBF))
                    cjkCount++;
                else if ((v >= 0x41 && v <= 0x5A) || (v >= 0x61 && v <= 0x7A))
                    asciiLatinCount++;
                else if (v >= 0x00C0 && v <= 0x024F)
                    extendedLatinCount++;
                else if (System.Text.Rune.IsLetter(rune))
                    otherScriptCount++;
            }
        }

        int total = Math.Max(1, kanaCount + hangulCount + cjkCount + asciiLatinCount + extendedLatinCount + otherScriptCount);

        if (kanaCount >= 3 || (double)kanaCount / total >= 0.08) return SongLanguage.Japanese;
        if (hangulCount >= 3 || (double)hangulCount / total >= 0.08) return SongLanguage.Korean;
        if (cjkCount >= 3 && (double)cjkCount / total >= 0.25) return SongLanguage.Chinese;
        if (otherScriptCount > asciiLatinCount) return SongLanguage.Other;
        if (extendedLatinCount >= 4 && (double)extendedLatinCount / Math.Max(1, asciiLatinCount + extendedLatinCount) >= 0.06)
            return SongLanguage.Other;
        if (asciiLatinCount > 0) return SongLanguage.English;
        return SongLanguage.Other;
    }

    public static string ExportBilingualLrc(
        List<LyricLine> lines,
        TrackInfo track,
        double timeOffset,
        ReadingMode readingMode,
        SongLanguage language,
        bool includeTranslation)
    {
        var sb = new System.Text.StringBuilder();
        if (!string.IsNullOrWhiteSpace(track.Name)) sb.AppendLine($"[ti:{track.Name}]");
        if (!string.IsNullOrWhiteSpace(track.Artist)) sb.AppendLine($"[ar:{track.Artist}]");
        if (!string.IsNullOrWhiteSpace(track.Album)) sb.AppendLine($"[al:{track.Album}]");
        sb.AppendLine("[by:AppleMusicLyricsTranslator]");
        sb.AppendLine();

        bool isJa = language == SongLanguage.Japanese;
        foreach (var line in lines)
        {
            double calibrated = Math.Max(0, line.Time - timeOffset);
            string tag = FormatLrcTimestamp(calibrated);
            sb.AppendLine($"{tag}{line.Original}");

            if (isJa && (readingMode == ReadingMode.Kana || readingMode == ReadingMode.Both)
                && !string.IsNullOrWhiteSpace(line.Kana) && line.Kana.Trim() != line.Original)
            {
                sb.AppendLine($"{tag}{line.Kana.Trim()}");
            }
            if ((readingMode == ReadingMode.Romaji || readingMode == ReadingMode.Both)
                && !string.IsNullOrWhiteSpace(line.Romaji))
            {
                sb.AppendLine($"{tag}{line.Romaji.Trim()}");
            }
            if (includeTranslation && !string.IsNullOrWhiteSpace(line.Translation))
            {
                sb.AppendLine($"{tag}{line.Translation.Trim()}");
            }
        }
        return sb.ToString();
    }

    private static string FormatLrcTimestamp(double seconds)
    {
        int totalCentis = Math.Max(0, (int)Math.Round(seconds * 100.0));
        int mins = totalCentis / 6000;
        int secs = (totalCentis % 6000) / 100;
        int centis = totalCentis % 100;
        return $"[{mins:00}:{secs:00}.{centis:00}]";
    }

    public static string NormalizeQuery(string raw)
    {
        var s = raw.Trim();
        if (s.IndexOfAny(QueryTriggerChars) < 0) return s;
        foreach (var regex in QueryCleanRegexes)
        {
            s = regex.Replace(s, "");
        }
        return s.Trim();
    }
}
