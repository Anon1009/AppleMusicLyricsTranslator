using System;
using System.Collections.Generic;
using System.Globalization;
using System.Linq;
using System.Text.RegularExpressions;

namespace AppleMusicLyricsTranslator;

public static class LrcParser
{
    public sealed record ParsedResult(List<LyricLine> Lines, bool IsSynced);

    private static readonly Regex TimestampRegex = new(
        @"\[(\d{1,3}):(\d{2})(?:[.:](\d{1,3}))?\]",
        RegexOptions.Compiled);

    private static readonly Regex MetadataTagRegex = new(
        @"^\[(ti|ar|al|au|by|offset|re|ve|length):.*\]$",
        RegexOptions.Compiled | RegexOptions.IgnoreCase);

    private static readonly Regex[] QueryCleanRegexes =
    {
        new(@"\s*-\s*Single$", RegexOptions.Compiled | RegexOptions.IgnoreCase),
        new(@"\s*-\s*EP$", RegexOptions.Compiled | RegexOptions.IgnoreCase),
        new(@"\s*\((?:feat\.|ft\.|featuring|with)[^)]*\)", RegexOptions.Compiled | RegexOptions.IgnoreCase),
        new(@"\s*\[(?:feat\.|ft\.|featuring|with)[^\]]*\]", RegexOptions.Compiled | RegexOptions.IgnoreCase),
        new(@"\s*\((?:from\s+[^)]*)\)", RegexOptions.Compiled | RegexOptions.IgnoreCase),
        new(@"\s*\((?:Remastered|Live|Acoustic|Instrumental|TV Size|Anime Ver\.?)[^)]*\)", RegexOptions.Compiled | RegexOptions.IgnoreCase)
    };

    public static ParsedResult Parse(string rawText)
    {
        var normalized = rawText.Replace("\r\n", "\n").Replace("\r", "\n");
        var rawLines = normalized.Split('\n');

        double offsetSeconds = 0;
        var syncedItems = new List<(double Time, string Text)>();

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
            var lyricText = textStart < trimmed.Length ? trimmed[textStart..].Trim() : "";
            if (string.IsNullOrEmpty(lyricText)) continue;

            foreach (var t in times)
            {
                syncedItems.Add((t, lyricText));
            }
        }

        if (syncedItems.Count > 0)
        {
            syncedItems.Sort((a, b) => a.Time.CompareTo(b.Time));
            var lines = syncedItems.Select((item, idx) => new LyricLine
            {
                Id = idx,
                Time = item.Time,
                Original = item.Text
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
        string[] prefixes =
        {
            "作词", "作曲", "编曲", "制作人", "监制", "混音", "母带", "录音", "和声", "吉他", "贝斯", "鼓",
            "詞：", "曲：", "词：", "曲：", "词 :", "曲 :", "詞 :", "曲 :",
            "lyricist", "composer", "arranger", "producer", "lyrics by", "composed by"
        };
        return prefixes.Any(p => lower.StartsWith(p, StringComparison.Ordinal));
    }

    public static (List<LyricLine> Lines, bool HasTranslation) MergeAnnotations(
        List<LyricLine> lines,
        string? translatedLrc,
        string? romajiLrc)
    {
        if (lines.Count == 0) return (lines, false);
        var merged = lines.Select(l => l.Clone()).ToList();
        int matchedTransCount = 0;

        if (!string.IsNullOrWhiteSpace(translatedLrc))
        {
            var parsedTrans = Parse(translatedLrc);
            if (parsedTrans.IsSynced && parsedTrans.Lines.Count > 0)
            {
                foreach (var (origIdx, annIdx) in AlignAnnotationsGlobally(merged, parsedTrans.Lines))
                {
                    var text = parsedTrans.Lines[annIdx].Original.Trim();
                    if (!string.IsNullOrEmpty(text))
                    {
                        merged[origIdx].Translation = text;
                        matchedTransCount++;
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
        List<LyricLine> annotations)
    {
        const double maxTolerance = 0.35;
        var pairs = new List<(int OrigIdx, int AnnIdx, double Diff)>();

        for (int i = 0; i < baseLines.Count; i++)
        {
            bool baseIsCredit = IsCreditLine(baseLines[i].Original);
            for (int j = 0; j < annotations.Count; j++)
            {
                bool annIsCredit = IsCreditLine(annotations[j].Original);
                if (baseIsCredit != annIsCredit) continue;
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
        string[] creditPrefixes = { "作词", "作曲", "编曲", "制作人", "词：", "曲：", "词 :", "曲 :" };
        var contentLines = lines.Where(line =>
        {
            var t = line.Original.Trim();
            return !creditPrefixes.Any(p => t.StartsWith(p, StringComparison.Ordinal));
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

    public static string NormalizeQuery(string raw)
    {
        var s = raw.Trim();
        foreach (var regex in QueryCleanRegexes)
        {
            s = regex.Replace(s, "");
        }
        return s.Trim();
    }
}
