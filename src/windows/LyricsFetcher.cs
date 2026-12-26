using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.IO;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.RegularExpressions;
using System.Threading;
using System.Threading.Tasks;

namespace AppleMusicLyricsTranslator;

public sealed record FetchedLyrics(
    string RawText,
    string? TranslatedRawText,
    string? RomajiRawText,
    LyricsSource Source,
    bool IsSynced,
    bool HasBuiltInTranslation,
    List<LyricLine> Lines,
    string? YrcRawText = null,
    string? AmllPlatformFolder = null,
    string? AmllTrackId = null
);

public sealed class LyricSearchCandidate
{
    public string Id { get; init; } = "";
    public string Title { get; init; } = "";
    public string Artist { get; init; } = "";
    public string Album { get; init; } = "";
    public double? Duration { get; init; }
    public LyricsSource Source { get; init; }
    public bool IsSynced { get; init; }
    public bool HasBuiltInTranslation { get; init; }
    public string RawText { get; init; } = "";
    public string? TranslatedRawText { get; init; }
    public string? RomajiRawText { get; init; }
    public string? YrcRawText { get; init; }

    public string Subtitle =>
        $"{Source.ToDisplayName()} · {(IsSynced ? "时间轴" : "纯文本")}{(HasBuiltInTranslation ? " · 自带译文" : "")}" +
        (string.IsNullOrWhiteSpace(Album) ? "" : $" · {Album}");
}

public static class LyricsFetcher
{
    private const double MaxDurationTolerance = 15.0;

    private static readonly HttpClient Http = new()
    {
        Timeout = TimeSpan.FromSeconds(12)
    };

    private static readonly HttpClient FastHttp = new()
    {
        Timeout = TimeSpan.FromSeconds(3.5)
    };

    private static readonly Regex JwtRegex = new(
        @"eyJ[A-Za-z0-9_-]{10,}\.eyJ[A-Za-z0-9_-]{10,}\.[A-Za-z0-9_-]{10,}",
        RegexOptions.Compiled);

    private static readonly Regex AppleMusicAssetJsRegex = new(
        @"(/assets/index[A-Za-z0-9._~-]*\.js)",
        RegexOptions.Compiled);

    private static readonly SemaphoreSlim AppleAuthLock = new(1, 1);
    private static string? _cachedAppleDevToken;
    private static DateTime _cachedAppleDevTokenExpiresAt = DateTime.MinValue;
    private static bool _appleDevTokenLoadedFromDisk;
    private static readonly ConcurrentDictionary<string, string> StorefrontByMut = new(StringComparer.Ordinal);
    private static readonly ConcurrentDictionary<string, List<string>> ArtistAliasCache = new(StringComparer.Ordinal);

    private static readonly string AppleAuthCachePath = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
        "AppleMusicLyricsTranslator",
        "am_auth_cache.json");

    private sealed class AppleAuthDiskCache
    {
        public string? DeveloperToken { get; set; }
        public DateTime? DeveloperTokenExpiresAt { get; set; }
    }

    private static readonly JsonSerializerOptions JsonOpts = new()
    {
        PropertyNameCaseInsensitive = true
    };

    static LyricsFetcher()
    {
        Http.DefaultRequestHeaders.UserAgent.ParseAdd("AppleMusicLyricsTranslator/1.4");
        FastHttp.DefaultRequestHeaders.UserAgent.ParseAdd("AppleMusicLyricsTranslator/1.4");
    }

    // MARK: - Strict Cross-Language Matching Context

    private sealed class TrackMatchContext
    {
        private static readonly string[] UnwantedSubstrings =
        {
            "instrumental", "off vocal", "off-vocal", "karaoke", "ringtone",
            "marimba", "8-bit", "8 bit", "music box", "lullaby",
            "english ver", "eng ver", "japanese ver", "jp ver", "jpn ver",
            "chinese ver", "korean ver", "dome live", "sped up", "slowed", "nightcore",
            "伴奏", "纯音乐", "消音", "翻唱", "dj版", "dj remix", "メロディー",
            "ライブ", "现场版", "演唱会"
        };

        private static readonly string[] UnwantedWords =
        {
            "live", "cover", "remix", "acoustic", "concert", "unplugged"
        };

        private static readonly string[] BilingualSeparators = { " - ", " / ", " | ", "（", "(" };

        private readonly struct NormalizedEntry
        {
            public string Raw { get; }
            public string Key { get; }
            public HashSet<string> Tokens { get; }
            public bool HasNonLatin { get; }

            public NormalizedEntry(string raw)
            {
                Raw = raw;
                var normalized = raw.Normalize(NormalizationForm.FormKC).ToLowerInvariant();
                var keySb = new StringBuilder(normalized.Length);
                var tokSb = new StringBuilder();
                var tokens = new HashSet<string>(StringComparer.Ordinal);

                foreach (var rune in normalized.EnumerateRunes())
                {
                    if (Rune.IsLetterOrDigit(rune))
                    {
                        keySb.Append(rune);
                        tokSb.Append(rune);
                    }
                    else if (tokSb.Length > 0)
                    {
                        tokens.Add(tokSb.ToString());
                        tokSb.Clear();
                    }
                }
                if (tokSb.Length > 0) tokens.Add(tokSb.ToString());

                Key = keySb.ToString();
                Tokens = tokens;
                HasNonLatin = ContainsCjkOrKanaOrHangul(Key);
            }
        }

        public string OriginalTitle { get; }
        public string OriginalArtist { get; }
        public string OriginalAlbum { get; }
        public double Duration { get; }
        public List<string> ValidTitles { get; private set; }
        public List<string> ValidArtists { get; private set; }

        private List<NormalizedEntry> _validTitleEntries;
        private List<NormalizedEntry> _validArtistEntries;
        private readonly List<NormalizedEntry> _origTitleEntries;
        private readonly bool _origHasNonLatin;
        private readonly string _origTitleAlbumLower;
        private readonly HashSet<string> _origTitleAlbumWords;
        private readonly NormalizedEntry? _origAlbumCleanEntry;
        private readonly NormalizedEntry? _origAlbumRawEntry;

        public TrackMatchContext(TrackInfo track)
        {
            OriginalTitle = track.Name;
            OriginalArtist = track.Artist;
            OriginalAlbum = track.Album;
            Duration = track.Duration;

            var cleanTitle = LrcParser.NormalizeQuery(track.Name);
            var cleanArtist = LrcParser.NormalizeQuery(track.Artist);
            _validTitleEntries = DeduplicateEntries(new[] { cleanTitle, track.Name });
            _validArtistEntries = DeduplicateEntries(new[] { cleanArtist, track.Artist });
            ValidTitles = _validTitleEntries.Select(e => e.Raw).ToList();
            ValidArtists = _validArtistEntries.Select(e => e.Raw).ToList();

            _origTitleEntries = new List<NormalizedEntry>();
            if (!string.IsNullOrWhiteSpace(OriginalTitle))
            {
                _origTitleEntries.Add(new NormalizedEntry(cleanTitle));
                _origTitleEntries.Add(new NormalizedEntry(OriginalTitle));
            }
            _origHasNonLatin = ContainsCjkOrKanaOrHangul(OriginalTitle);
            var combinedOrig = $"{OriginalTitle} {OriginalAlbum}";
            _origTitleAlbumLower = combinedOrig.ToLowerInvariant();
            _origTitleAlbumWords = WordTokens(combinedOrig);

            var origAlbumClean = LrcParser.NormalizeQuery(OriginalAlbum);
            if (!string.IsNullOrWhiteSpace(origAlbumClean))
            {
                _origAlbumCleanEntry = new NormalizedEntry(origAlbumClean);
                _origAlbumRawEntry = new NormalizedEntry(OriginalAlbum);
            }
        }

        public void AddTitles(IEnumerable<string> newTitles)
        {
            var expanded = new List<string>(ValidTitles);
            foreach (var t in newTitles)
            {
                var trimmed = t.Trim();
                if (string.IsNullOrEmpty(trimmed)) continue;
                expanded.Add(LrcParser.NormalizeQuery(trimmed));
                expanded.Add(trimmed);
            }
            _validTitleEntries = DeduplicateEntries(expanded);
            ValidTitles = _validTitleEntries.Select(e => e.Raw).ToList();
        }

        public void AddArtists(IEnumerable<string> newArtists)
        {
            var expanded = new List<string>(ValidArtists);
            foreach (var a in newArtists)
            {
                var trimmed = a.Trim();
                if (string.IsNullOrEmpty(trimmed)) continue;
                expanded.Add(LrcParser.NormalizeQuery(trimmed));
                expanded.Add(trimmed);
            }
            _validArtistEntries = DeduplicateEntries(expanded);
            ValidArtists = _validArtistEntries.Select(e => e.Raw).ToList();
        }

        private static List<NormalizedEntry> DeduplicateEntries(IEnumerable<string> items)
        {
            var seen = new HashSet<string>(StringComparer.Ordinal);
            var result = new List<NormalizedEntry>();
            foreach (var item in items)
            {
                var trimmed = item.Trim();
                if (string.IsNullOrEmpty(trimmed)) continue;
                var entry = new NormalizedEntry(trimmed);
                if (!string.IsNullOrEmpty(entry.Key) && seen.Add(entry.Key))
                {
                    result.Add(entry);
                }
            }
            return result;
        }

        public bool IsUnwantedVariant(string candidateTitle, IEnumerable<string> candidateArtists)
        {
            var candLower = $"{candidateTitle} {string.Join(" ", candidateArtists)}".ToLowerInvariant();
            foreach (var token in UnwantedSubstrings)
            {
                if (candLower.Contains(token, StringComparison.Ordinal) && !_origTitleAlbumLower.Contains(token, StringComparison.Ordinal))
                {
                    return true;
                }
            }

            var candWords = WordTokens(candidateTitle);
            foreach (var word in UnwantedWords)
            {
                if (candWords.Contains(word) && !_origTitleAlbumWords.Contains(word))
                {
                    return true;
                }
            }
            return false;
        }

        public readonly record struct TitleMatchDetail(double Score, bool IsPrimaryMatch, bool MatchesOriginalDirectly);

        public TitleMatchDetail TitleMatchDetails(string title, IEnumerable<string>? aliases = null)
        {
            var primaryVariants = new List<NormalizedEntry>();
            static void AddVariants(List<NormalizedEntry> target, string raw)
            {
                if (string.IsNullOrWhiteSpace(raw)) return;
                target.Add(new NormalizedEntry(raw));
                target.Add(new NormalizedEntry(LrcParser.NormalizeQuery(raw)));
                foreach (var seg in SplitBilingualSegments(raw))
                {
                    target.Add(new NormalizedEntry(seg));
                }
            }

            AddVariants(primaryVariants, title);

            double primaryBest = 0.0;
            foreach (var cand in primaryVariants)
            {
                foreach (var valid in _validTitleEntries)
                {
                    primaryBest = Math.Max(primaryBest, SimilarityScore(cand, valid));
                    if (primaryBest >= 1.0) break;
                }
                if (primaryBest >= 1.0) break;
            }

            double directOrigBest = 0.0;
            foreach (var cand in primaryVariants)
            {
                foreach (var orig in _origTitleEntries)
                {
                    directOrigBest = Math.Max(directOrigBest, SimilarityScore(cand, orig));
                    if (directOrigBest >= 1.0) break;
                }
                if (directOrigBest >= 1.0) break;
            }

            if (primaryBest >= 0.6)
            {
                return new TitleMatchDetail(primaryBest, true, directOrigBest >= 0.85);
            }

            var aliasVariants = new List<NormalizedEntry>();
            if (aliases is not null)
            {
                foreach (var al in aliases) AddVariants(aliasVariants, al);
            }

            double rawAliasBest = 0.0;
            foreach (var cand in aliasVariants)
            {
                foreach (var valid in _validTitleEntries)
                {
                    rawAliasBest = Math.Max(rawAliasBest, SimilarityScore(cand, valid));
                    if (rawAliasBest >= 1.0) break;
                }
                if (rawAliasBest >= 1.0) break;
            }

            bool candHasNonLatin = ContainsCjkOrKanaOrHangul(title);
            double aliasWeight = (_origHasNonLatin && !candHasNonLatin) ? 0.68 : 0.78;
            double discountedAlias = rawAliasBest * aliasWeight;

            if (discountedAlias > primaryBest)
            {
                return new TitleMatchDetail(discountedAlias, false, false);
            }
            return new TitleMatchDetail(primaryBest, primaryBest > 0, directOrigBest >= 0.85);
        }

        public double TitleMatchScore(string title, IEnumerable<string>? aliases = null)
            => TitleMatchDetails(title, aliases).Score;

        public double AlbumMatchScore(string? album)
        {
            if (!_origAlbumCleanEntry.HasValue || !_origAlbumRawEntry.HasValue || string.IsNullOrWhiteSpace(album)) return 0.0;
            var candClean = new NormalizedEntry(LrcParser.NormalizeQuery(album));
            var candRaw = new NormalizedEntry(album);
            return Math.Max(SimilarityScore(candClean, _origAlbumCleanEntry.Value), SimilarityScore(candRaw, _origAlbumRawEntry.Value));
        }

        public double ArtistMatchScore(IEnumerable<string> artists)
        {
            if (_validArtistEntries.Count == 0) return 1.0;
            var rawList = artists.Where(a => !string.IsNullOrWhiteSpace(a)).ToList();
            var joined = string.Join(" ", rawList);
            rawList.Add(joined);

            double best = 0.0;
            foreach (var candRaw in rawList)
            {
                var cand = new NormalizedEntry(candRaw);
                foreach (var valid in _validArtistEntries)
                {
                    best = Math.Max(best, SimilarityScore(cand, valid));
                    if (best >= 1.0) return 1.0;
                }
            }
            return best;
        }

        public double DurationDiff(double? candidateDuration)
        {
            if (Duration <= 10 || !candidateDuration.HasValue || candidateDuration.Value <= 0) return 0;
            return Math.Abs(candidateDuration.Value - Duration);
        }

        public bool IsDurationAcceptable(double? candidateDuration, double maxDiff = MaxDurationTolerance)
        {
            if (Duration <= 10 || !candidateDuration.HasValue || candidateDuration.Value <= 0) return true;
            return Math.Abs(candidateDuration.Value - Duration) <= maxDiff;
        }

        public static string NormalizeKey(string raw)
        {
            var normalized = raw.Normalize(NormalizationForm.FormKC).ToLowerInvariant();
            var sb = new StringBuilder(normalized.Length);
            foreach (var rune in normalized.EnumerateRunes())
            {
                if (Rune.IsLetterOrDigit(rune))
                {
                    sb.Append(rune);
                }
            }
            return sb.ToString();
        }

        private static HashSet<string> WordTokens(string raw)
        {
            var normalized = raw.Normalize(NormalizationForm.FormKC).ToLowerInvariant();
            var tokens = new HashSet<string>(StringComparer.Ordinal);
            var sb = new StringBuilder();
            foreach (var rune in normalized.EnumerateRunes())
            {
                if (Rune.IsLetterOrDigit(rune))
                {
                    sb.Append(rune);
                }
                else if (sb.Length > 0)
                {
                    tokens.Add(sb.ToString());
                    sb.Clear();
                }
            }
            if (sb.Length > 0) tokens.Add(sb.ToString());
            return tokens;
        }

        public static double SimilarityScore(string a, string b)
            => SimilarityScore(new NormalizedEntry(a), new NormalizedEntry(b));

        private static double SimilarityScore(NormalizedEntry a, NormalizedEntry b)
        {
            var ka = a.Key;
            var kb = b.Key;
            if (string.IsNullOrEmpty(ka) || string.IsNullOrEmpty(kb)) return 0.0;
            if (ka == kb) return 1.0;

            int shorter = Math.Min(ka.Length, kb.Length);
            int longer = Math.Max(ka.Length, kb.Length);
            bool hasNonLatin = a.HasNonLatin || b.HasNonLatin;

            int minSubLen = hasNonLatin ? 2 : 4;
            if (shorter >= minSubLen && (ka.Contains(kb, StringComparison.Ordinal) || kb.Contains(ka, StringComparison.Ordinal)))
            {
                double ratio = (double)shorter / longer;
                return 0.72 + 0.23 * ratio;
            }

            var ta = a.Tokens;
            var tb = b.Tokens;
            if (ta.Count >= 2 && tb.Count >= 2)
            {
                int inter = ta.Intersect(tb).Count();
                int union = ta.Union(tb).Count();
                if (union > 0)
                {
                    double jaccard = (double)inter / union;
                    if (jaccard >= 0.6) return 0.78 * jaccard;
                }
            }

            if (hasNonLatin && shorter >= 2)
            {
                var setA = new HashSet<char>(ka);
                var setB = new HashSet<char>(kb);
                int inter = setA.Intersect(setB).Count();
                int union = setA.Union(setB).Count();
                double overlap = (double)inter / Math.Max(1, union);
                if (overlap >= 0.65) return 0.75 * overlap;
            }

            return 0.0;
        }

        public static bool ContainsCjkOrKanaOrHangul(string s)
        {
            foreach (var rune in s.EnumerateRunes())
            {
                int v = rune.Value;
                if ((v >= 0x3040 && v <= 0x30FF) || (v >= 0x4E00 && v <= 0x9FFF) ||
                    (v >= 0x3400 && v <= 0x4DBF) || (v >= 0xAC00 && v <= 0xD7AF))
                {
                    return true;
                }
            }
            return false;
        }

        public static List<string> SplitBilingualSegments(string text)
        {
            var segments = new List<string>();
            foreach (var sep in BilingualSeparators)
            {
                if (text.Contains(sep, StringComparison.Ordinal))
                {
                    var parts = text.Split(sep, StringSplitOptions.RemoveEmptyEntries);
                    foreach (var p in parts)
                    {
                        var clean = p.Trim(' ', '(', ')', '（', '）', '[', ']', '【', '】');
                        if (!string.IsNullOrEmpty(clean)) segments.Add(clean);
                    }
                }
            }
            return segments;
        }
    }

    // MARK: - Public Entry Points

    public static async Task<FetchedLyrics?> FetchBestLyricsAsync(
        TrackInfo track,
        PreferredLyricsSource preferredSource,
        LyricsTranslator.ProviderConfig? providerConfig = null,
        CancellationToken ct = default,
        string? appleMusicMediaUserToken = null,
        bool preferBuiltInTranslation = true)
    {
        var ctx = new TrackMatchContext(track);

        // Concurrent fast lane when Media-User-Token is configured: race Apple Music TTML and primary source in parallel
        FetchedLyrics? appleLineOnlyFallback = null;
        var cleanMut = appleMusicMediaUserToken?.Trim() ?? "";
        bool skipDirectPrimary = false;
        if (!string.IsNullOrEmpty(cleanMut))
        {
            skipDirectPrimary = true;
            var amCtx = new TrackMatchContext(track);
            var primaryCtx = new TrackMatchContext(track);

            var amTask = FetchFromAppleMusicOfficialAsync(amCtx, cleanMut, ct);
            var primaryTask = Task.Run(async () =>
            {
                var aliases = new List<string>();
                if (!string.IsNullOrWhiteSpace(primaryCtx.OriginalArtist))
                {
                    aliases = await FetchNetEaseArtistAliasesAsync(LrcParser.NormalizeQuery(primaryCtx.OriginalArtist), ct);
                    primaryCtx.AddArtists(aliases);
                }
                FetchedLyrics? hit = preferredSource switch
                {
                    PreferredLyricsSource.NetEaseFirst => await FetchFromNetEaseAsync(primaryCtx, null, ct)
                                                          ?? await FetchFromQQMusicAsync(primaryCtx, null, ct),
                    PreferredLyricsSource.QQMusicFirst => await FetchFromQQMusicAsync(primaryCtx, null, ct)
                                                          ?? await FetchFromNetEaseAsync(primaryCtx, null, ct),
                    _ => (await FetchBestLrclibMatchAsync(primaryCtx, ct))?.Fetched
                         ?? await FetchFromNetEaseAsync(primaryCtx, null, ct)
                         ?? await FetchFromQQMusicAsync(primaryCtx, null, ct)
                };
                return (Hit: hit, Aliases: aliases);
            }, ct);

            await Task.WhenAll(amTask, primaryTask);
            var amResult = amTask.Result;
            var (primaryResult, discoveredAliases) = primaryTask.Result;
            if (discoveredAliases.Count > 0)
            {
                ctx.AddArtists(discoveredAliases);
            }

            if (amResult is not null)
            {
                if (amResult.Lines.Any(l => l.Words is { Count: > 0 }))
                {
                    if (preferBuiltInTranslation &&
                        !amResult.HasBuiltInTranslation &&
                        primaryResult is not null &&
                        (!string.IsNullOrWhiteSpace(primaryResult.TranslatedRawText) || !string.IsNullOrWhiteSpace(primaryResult.RomajiRawText)) &&
                        LrcParser.DetectLanguage(amResult.Lines).NeedsTranslation())
                    {
                        var merged = LrcParser.MergeAnnotations(amResult.Lines, primaryResult.TranslatedRawText, primaryResult.RomajiRawText);
                        return new FetchedLyrics(
                            amResult.RawText,
                            primaryResult.TranslatedRawText,
                            primaryResult.RomajiRawText,
                            LyricsSource.AppleMusic,
                            true,
                            merged.HasTranslation,
                            merged.Lines,
                            amResult.YrcRawText);
                    }
                    return amResult;
                }
                appleLineOnlyFallback = amResult;
            }

            if (primaryResult is not null)
            {
                return primaryResult;
            }
        }
        else if (!string.IsNullOrWhiteSpace(ctx.OriginalArtist))
        {
            var artistAliases = await FetchNetEaseArtistAliasesAsync(LrcParser.NormalizeQuery(ctx.OriginalArtist), ct);
            ctx.AddArtists(artistAliases);
        }

        if (preferredSource == PreferredLyricsSource.NetEaseFirst)
        {
            ct.ThrowIfCancellationRequested();
            if (!skipDirectPrimary)
            {
                var direct = await FetchFromNetEaseAsync(ctx, null, ct);
                if (direct is not null) return direct;
                var directQq = await FetchFromQQMusicAsync(ctx, null, ct);
                if (directQq is not null) return directQq;
            }

            ct.ThrowIfCancellationRequested();
            var itunes = await ResolveAliasesViaItunesAsync(ctx, ct);
            if (itunes.Titles.Count > 0 || itunes.Artists.Count > 0)
            {
                ctx.AddTitles(itunes.Titles);
                ctx.AddArtists(itunes.Artists);
                var resolvedNe = await FetchFromNetEaseAsync(ctx, itunes.Queries, ct);
                if (resolvedNe is not null) return resolvedNe;
                var resolvedQq = await FetchFromQQMusicAsync(ctx, itunes.Queries, ct);
                if (resolvedQq is not null) return resolvedQq;
            }

            ct.ThrowIfCancellationRequested();
            var lrcCandidate = await FetchBestLrclibMatchAsync(ctx, ct);
            if (lrcCandidate is not null)
            {
                var nativeHints = TrackMatchContext.SplitBilingualSegments(lrcCandidate.Value.TrackName)
                    .Where(TrackMatchContext.ContainsCjkOrKanaOrHangul)
                    .ToList();
                if (nativeHints.Count > 0)
                {
                    ctx.AddTitles(nativeHints);
                    var hintArtist = ctx.ValidArtists.FirstOrDefault(TrackMatchContext.ContainsCjkOrKanaOrHangul)
                                     ?? LrcParser.NormalizeQuery(ctx.OriginalArtist);
                    var queries = nativeHints.Select(h => $"{h} {hintArtist}".Trim()).ToList();
                    var hintNe = await FetchFromNetEaseAsync(ctx, queries, ct);
                    if (hintNe is not null) return hintNe;
                    var hintQq = await FetchFromQQMusicAsync(ctx, queries, ct);
                    if (hintQq is not null) return hintQq;
                }
            }

            if (providerConfig is not null)
            {
                ct.ThrowIfCancellationRequested();
                var llmAliases = await LyricsTranslator.ResolveNativeAliasesAsync(
                    LrcParser.NormalizeQuery(ctx.OriginalTitle),
                    LrcParser.NormalizeQuery(ctx.OriginalArtist),
                    providerConfig,
                    ct);
                if (llmAliases.Titles.Count > 0 || llmAliases.Artists.Count > 0)
                {
                    ctx.AddTitles(llmAliases.Titles);
                    ctx.AddArtists(llmAliases.Artists);
                    var targetArtist = llmAliases.Artists.FirstOrDefault()
                                       ?? ctx.ValidArtists.FirstOrDefault(TrackMatchContext.ContainsCjkOrKanaOrHangul)
                                       ?? LrcParser.NormalizeQuery(ctx.OriginalArtist);
                    var llmQueries = llmAliases.Titles.Take(2).Select(t => $"{t} {targetArtist}".Trim()).ToList();
                    var llmNe = await FetchFromNetEaseAsync(ctx, llmQueries, ct);
                    if (llmNe is not null) return llmNe;
                    var llmQq = await FetchFromQQMusicAsync(ctx, llmQueries, ct);
                    if (llmQq is not null) return llmQq;
                }
            }

            return lrcCandidate?.Fetched ?? appleLineOnlyFallback;
        }
        else if (preferredSource == PreferredLyricsSource.QQMusicFirst)
        {
            ct.ThrowIfCancellationRequested();
            if (!skipDirectPrimary)
            {
                var directQq = await FetchFromQQMusicAsync(ctx, null, ct);
                if (directQq is not null) return directQq;
                var directNe = await FetchFromNetEaseAsync(ctx, null, ct);
                if (directNe is not null) return directNe;
            }

            ct.ThrowIfCancellationRequested();
            var itunes = await ResolveAliasesViaItunesAsync(ctx, ct);
            if (itunes.Titles.Count > 0 || itunes.Artists.Count > 0)
            {
                ctx.AddTitles(itunes.Titles);
                ctx.AddArtists(itunes.Artists);
                var resolvedQq = await FetchFromQQMusicAsync(ctx, itunes.Queries, ct);
                if (resolvedQq is not null) return resolvedQq;
                var resolvedNe = await FetchFromNetEaseAsync(ctx, itunes.Queries, ct);
                if (resolvedNe is not null) return resolvedNe;
            }

            ct.ThrowIfCancellationRequested();
            var lrcCandidate = await FetchBestLrclibMatchAsync(ctx, ct);
            if (lrcCandidate is not null)
            {
                var nativeHints = TrackMatchContext.SplitBilingualSegments(lrcCandidate.Value.TrackName)
                    .Where(TrackMatchContext.ContainsCjkOrKanaOrHangul)
                    .ToList();
                if (nativeHints.Count > 0)
                {
                    ctx.AddTitles(nativeHints);
                    var hintArtist = ctx.ValidArtists.FirstOrDefault(TrackMatchContext.ContainsCjkOrKanaOrHangul)
                                     ?? LrcParser.NormalizeQuery(ctx.OriginalArtist);
                    var queries = nativeHints.Select(h => $"{h} {hintArtist}".Trim()).ToList();
                    var hintQq = await FetchFromQQMusicAsync(ctx, queries, ct);
                    if (hintQq is not null) return hintQq;
                    var hintNe = await FetchFromNetEaseAsync(ctx, queries, ct);
                    if (hintNe is not null) return hintNe;
                }
            }

            if (providerConfig is not null)
            {
                ct.ThrowIfCancellationRequested();
                var llmAliases = await LyricsTranslator.ResolveNativeAliasesAsync(
                    LrcParser.NormalizeQuery(ctx.OriginalTitle),
                    LrcParser.NormalizeQuery(ctx.OriginalArtist),
                    providerConfig,
                    ct);
                if (llmAliases.Titles.Count > 0 || llmAliases.Artists.Count > 0)
                {
                    ctx.AddTitles(llmAliases.Titles);
                    ctx.AddArtists(llmAliases.Artists);
                    var targetArtist = llmAliases.Artists.FirstOrDefault()
                                       ?? ctx.ValidArtists.FirstOrDefault(TrackMatchContext.ContainsCjkOrKanaOrHangul)
                                       ?? LrcParser.NormalizeQuery(ctx.OriginalArtist);
                    var llmQueries = llmAliases.Titles.Take(2).Select(t => $"{t} {targetArtist}".Trim()).ToList();
                    var llmQq = await FetchFromQQMusicAsync(ctx, llmQueries, ct);
                    if (llmQq is not null) return llmQq;
                    var llmNe = await FetchFromNetEaseAsync(ctx, llmQueries, ct);
                    if (llmNe is not null) return llmNe;
                }
            }

            return lrcCandidate?.Fetched ?? appleLineOnlyFallback;
        }
        else
        {
            ct.ThrowIfCancellationRequested();
            if (!skipDirectPrimary)
            {
                var lrcDirect = await FetchBestLrclibMatchAsync(ctx, ct);
                if (lrcDirect is not null) return lrcDirect.Value.Fetched;

                var neDirect = await FetchFromNetEaseAsync(ctx, null, ct);
                if (neDirect is not null) return neDirect;
                var qqDirect = await FetchFromQQMusicAsync(ctx, null, ct);
                if (qqDirect is not null) return qqDirect;
            }

            ct.ThrowIfCancellationRequested();
            var itunes = await ResolveAliasesViaItunesAsync(ctx, ct);
            if (itunes.Titles.Count > 0 || itunes.Artists.Count > 0)
            {
                ctx.AddTitles(itunes.Titles);
                ctx.AddArtists(itunes.Artists);
                var lrcResolved = await FetchBestLrclibMatchAsync(ctx, ct);
                if (lrcResolved is not null) return lrcResolved.Value.Fetched;
                var neResolved = await FetchFromNetEaseAsync(ctx, itunes.Queries, ct);
                if (neResolved is not null) return neResolved;
                var qqResolved = await FetchFromQQMusicAsync(ctx, itunes.Queries, ct);
                if (qqResolved is not null) return qqResolved;
            }

            if (providerConfig is not null)
            {
                ct.ThrowIfCancellationRequested();
                var llmAliases = await LyricsTranslator.ResolveNativeAliasesAsync(
                    LrcParser.NormalizeQuery(ctx.OriginalTitle),
                    LrcParser.NormalizeQuery(ctx.OriginalArtist),
                    providerConfig,
                    ct);
                if (llmAliases.Titles.Count > 0 || llmAliases.Artists.Count > 0)
                {
                    ctx.AddTitles(llmAliases.Titles);
                    ctx.AddArtists(llmAliases.Artists);
                    var targetArtist = llmAliases.Artists.FirstOrDefault() ?? LrcParser.NormalizeQuery(ctx.OriginalArtist);
                    var llmQueries = llmAliases.Titles.Take(2).Select(t => $"{t} {targetArtist}".Trim()).ToList();
                    var neLlm = await FetchFromNetEaseAsync(ctx, llmQueries, ct);
                    if (neLlm is not null) return neLlm;
                    var qqLlm = await FetchFromQQMusicAsync(ctx, llmQueries, ct);
                    if (qqLlm is not null) return qqLlm;
                    var lrcLlm = await FetchBestLrclibMatchAsync(ctx, ct);
                    if (lrcLlm is not null) return lrcLlm.Value.Fetched;
                }
            }

            return appleLineOnlyFallback;
        }
    }

    public static async Task<List<LyricSearchCandidate>> SearchCandidatesAsync(string query, CancellationToken ct = default)
    {
        var neTask = SearchNetEaseCandidatesAsync(query, ct);
        var qqTask = SearchQQMusicCandidatesAsync(query, ct);
        var lrcTask = SearchLrclibAsync(null, null, query, ct);
        await Task.WhenAll(neTask, qqTask, lrcTask);

        var results = new List<LyricSearchCandidate>(neTask.Result.Count + qqTask.Result.Count + lrcTask.Result.Count);
        results.AddRange(neTask.Result);
        results.AddRange(qqTask.Result);
        foreach (var item in lrcTask.Result)
        {
            var raw = item.SyncedLyrics ?? item.PlainLyrics ?? "";
            if (string.IsNullOrWhiteSpace(raw)) continue;
            results.Add(new LyricSearchCandidate
            {
                Id = $"lrclib-{item.Id}",
                Title = item.TrackName ?? item.Name ?? query,
                Artist = item.ArtistName ?? "",
                Album = item.AlbumName ?? "",
                Duration = item.Duration,
                Source = LyricsSource.Lrclib,
                IsSynced = !string.IsNullOrWhiteSpace(item.SyncedLyrics),
                HasBuiltInTranslation = false,
                RawText = raw
            });
        }
        return results;
    }

    public static async Task<byte[]?> FetchFallbackArtworkAsync(TrackInfo track, CancellationToken ct = default)
    {
        var query = $"{LrcParser.NormalizeQuery(track.Name)} {LrcParser.NormalizeQuery(track.Artist)}".Trim();
        if (string.IsNullOrEmpty(query)) return null;

        try
        {
            var url = $"https://itunes.apple.com/search?term={Uri.EscapeDataString(query)}&entity=song&limit=1";
            var res = await FetchJsonAsync<ItunesSearchResponse>(url, null, ct);
            var rawUrl = res?.Results?.FirstOrDefault()?.ArtworkUrl100;
            if (string.IsNullOrWhiteSpace(rawUrl)) return null;

            var hiRes = rawUrl.Replace("100x100bb", "600x600bb", StringComparison.Ordinal);
            return await Http.GetByteArrayAsync(hiRes, ct);
        }
        catch
        {
            return null;
        }
    }

    // MARK: - iTunes Cross-Region Storefront Alias Resolution

    private sealed class ItunesSearchResponse
    {
        public List<ItunesItem>? Results { get; set; }
        public sealed class ItunesItem
        {
            public long? TrackId { get; set; }
            public string? TrackName { get; set; }
            public string? ArtistName { get; set; }
            public double? TrackTimeMillis { get; set; }
            [JsonPropertyName("artworkUrl100")]
            public string? ArtworkUrl100 { get; set; }
        }
    }

    private static async Task<(List<string> Titles, List<string> Artists, List<string> Queries)> ResolveAliasesViaItunesAsync(
        TrackMatchContext ctx,
        CancellationToken ct)
    {
        var cleanTitle = LrcParser.NormalizeQuery(ctx.OriginalTitle);
        var cleanArtist = LrcParser.NormalizeQuery(ctx.OriginalArtist);
        var titles = new List<string>();
        var artists = new List<string>();
        var queries = new List<string>();

        if (string.IsNullOrEmpty(cleanTitle)) return (titles, artists, queries);

        var term = string.IsNullOrEmpty(cleanArtist) ? cleanTitle : $"{cleanTitle} {cleanArtist}";
        string[] storefronts = { "jp", "kr", "cn" };
        var cleanTitleKey = TrackMatchContext.NormalizeKey(cleanTitle);
        var cleanArtistKey = TrackMatchContext.NormalizeKey(cleanArtist);

        var lookupTasks = storefronts.Select(country =>
        {
            var url = $"https://itunes.apple.com/search?term={Uri.EscapeDataString(term)}&entity=song&limit=10&country={country}";
            return FetchJsonAsync<ItunesSearchResponse>(url, null, ct);
        }).ToArray();
        var storefrontResponses = await Task.WhenAll(lookupTasks);

        foreach (var resp in storefrontResponses)
        {
            if (resp?.Results is null || resp.Results.Count == 0) continue;

            var candidates = resp.Results
                .Where(item =>
                {
                    if (string.IsNullOrWhiteSpace(item.TrackName)) return false;
                    var aName = item.ArtistName ?? "";
                    if (ctx.IsUnwantedVariant(item.TrackName, new[] { aName })) return false;
                    double? dur = item.TrackTimeMillis.HasValue ? item.TrackTimeMillis.Value / 1000.0 : null;
                    return ctx.IsDurationAcceptable(dur, 5.5);
                })
                .OrderBy(item => ctx.DurationDiff(item.TrackTimeMillis.HasValue ? item.TrackTimeMillis.Value / 1000.0 : null))
                .Take(3);

            foreach (var item in candidates)
            {
                if (string.IsNullOrWhiteSpace(item.TrackName) || string.IsNullOrWhiteSpace(item.ArtistName)) continue;
                var resolvedTitle = LrcParser.NormalizeQuery(item.TrackName);
                var resolvedArtist = LrcParser.NormalizeQuery(item.ArtistName);

                bool verified = ctx.ArtistMatchScore(new[] { resolvedArtist, item.ArtistName }) >= 0.6;
                if (!verified && item.TrackId.HasValue)
                {
                    verified = await VerifyItunesTrackIdAsync(item.TrackId.Value, ctx, ct);
                }
                if (!verified) continue;

                bool titleChanged = TrackMatchContext.NormalizeKey(resolvedTitle) != cleanTitleKey;
                bool artistChanged = TrackMatchContext.NormalizeKey(resolvedArtist) != cleanArtistKey;
                if (titleChanged || artistChanged)
                {
                    titles.Add(resolvedTitle);
                    artists.Add(resolvedArtist);
                    queries.Add($"{resolvedTitle} {resolvedArtist}".Trim());
                    return (titles, artists, queries);
                }
            }
        }

        return (titles, artists, queries);
    }

    private static async Task<bool> VerifyItunesTrackIdAsync(long trackId, TrackMatchContext ctx, CancellationToken ct)
    {
        foreach (var country in new[] { "us", "cn" })
        {
            var url = $"https://itunes.apple.com/lookup?id={trackId}&country={country}";
            var resp = await FetchJsonAsync<ItunesSearchResponse>(url, null, ct);
            var first = resp?.Results?.FirstOrDefault();
            if (first is null) continue;

            var tName = first.TrackName ?? "";
            var aName = first.ArtistName ?? "";
            if (ctx.TitleMatchScore(tName) >= 0.65 && ctx.ArtistMatchScore(new[] { aName }) >= 0.6)
            {
                return true;
            }
        }
        return false;
    }

    // MARK: - LRCLIB

    private sealed class LrclibRecord
    {
        public int Id { get; set; }
        public string? Name { get; set; }
        public string? TrackName { get; set; }
        public string? ArtistName { get; set; }
        public string? AlbumName { get; set; }
        public double? Duration { get; set; }
        public bool? Instrumental { get; set; }
        public string? PlainLyrics { get; set; }
        public string? SyncedLyrics { get; set; }
    }

    private static async Task<(FetchedLyrics Fetched, string TrackName)?> FetchBestLrclibMatchAsync(
        TrackMatchContext ctx,
        CancellationToken ct)
    {
        var cleanTitle = LrcParser.NormalizeQuery(ctx.OriginalTitle);
        var cleanArtist = LrcParser.NormalizeQuery(ctx.OriginalArtist);
        var cleanAlbum = LrcParser.NormalizeQuery(ctx.OriginalAlbum);

        if (ctx.Duration > 10 && !string.IsNullOrEmpty(cleanTitle) && !string.IsNullOrEmpty(cleanArtist))
        {
            var url = $"https://lrclib.net/api/get?track_name={Uri.EscapeDataString(cleanTitle)}" +
                      $"&artist_name={Uri.EscapeDataString(cleanArtist)}" +
                      $"&album_name={Uri.EscapeDataString(cleanAlbum)}" +
                      $"&duration={(int)Math.Round(ctx.Duration)}";
            var record = await FetchJsonAsync<LrclibRecord>(url, null, ct);
            if (record is not null)
            {
                var fetched = ConvertLrclibRecord(record);
                if (fetched is not null) return (fetched, record.TrackName ?? record.Name ?? cleanTitle);
            }
        }

        var collected = new List<LrclibRecord>();
        var primaryArtist = ctx.ValidArtists.FirstOrDefault() ?? cleanArtist;
        foreach (var title in ctx.ValidTitles.Take(3))
        {
            var exact = await SearchLrclibAsync(title, primaryArtist, null, ct);
            collected.AddRange(exact);
            if (collected.Count == 0)
            {
                var broad = await SearchLrclibAsync(null, null, $"{title} {primaryArtist}", ct);
                collected.AddRange(broad);
            }
        }

        var best = PickBestLrclibRecord(collected, ctx);
        if (best is not null)
        {
            var fetched = ConvertLrclibRecord(best);
            if (fetched is not null) return (fetched, best.TrackName ?? best.Name ?? cleanTitle);
        }
        return null;
    }

    private static async Task<List<LrclibRecord>> SearchLrclibAsync(string? trackName, string? artistName, string? genericQuery, CancellationToken ct)
    {
        var parts = new List<string>();
        if (!string.IsNullOrWhiteSpace(genericQuery))
        {
            parts.Add($"q={Uri.EscapeDataString(genericQuery.Trim())}");
        }
        else
        {
            if (!string.IsNullOrWhiteSpace(trackName)) parts.Add($"track_name={Uri.EscapeDataString(trackName)}");
            if (!string.IsNullOrWhiteSpace(artistName)) parts.Add($"artist_name={Uri.EscapeDataString(artistName)}");
        }
        if (parts.Count == 0) return new List<LrclibRecord>();

        var url = "https://lrclib.net/api/search?" + string.Join("&", parts);
        return await FetchJsonAsync<List<LrclibRecord>>(url, null, ct) ?? new List<LrclibRecord>();
    }

    private static LrclibRecord? PickBestLrclibRecord(List<LrclibRecord> records, TrackMatchContext ctx)
    {
        LrclibRecord? best = null;
        double bestScore = double.NegativeInfinity;

        foreach (var record in records)
        {
            if (string.IsNullOrWhiteSpace(record.SyncedLyrics) && string.IsNullOrWhiteSpace(record.PlainLyrics)) continue;
            if (record.Instrumental == true) continue;

            var title = record.TrackName ?? record.Name ?? "";
            var artist = record.ArtistName ?? "";
            if (ctx.IsUnwantedVariant(title, new[] { artist })) continue;
            if (!ctx.IsDurationAcceptable(record.Duration)) continue;

            double tScore = ctx.TitleMatchScore(title);
            double aScore = ctx.ArtistMatchScore(new[] { artist });
            if (tScore < 0.6 || aScore < 0.55) continue;

            double syncedBonus = !string.IsNullOrWhiteSpace(record.SyncedLyrics) ? 3.0 : 0.0;
            double durPenalty = ctx.DurationDiff(record.Duration) / 10.0;
            double total = syncedBonus + tScore * 2.0 + aScore * 1.5 - durPenalty;
            if (total > bestScore)
            {
                bestScore = total;
                best = record;
            }
        }
        return best;
    }

    private static FetchedLyrics? ConvertLrclibRecord(LrclibRecord record)
    {
        if (!string.IsNullOrWhiteSpace(record.SyncedLyrics))
        {
            var parsed = LrcParser.Parse(record.SyncedLyrics);
            if (parsed.Lines.Count > 0)
            {
                return new FetchedLyrics(record.SyncedLyrics, null, null, LyricsSource.Lrclib, parsed.IsSynced, false, parsed.Lines);
            }
        }
        if (!string.IsNullOrWhiteSpace(record.PlainLyrics))
        {
            var parsed = LrcParser.Parse(record.PlainLyrics);
            if (parsed.Lines.Count > 0)
            {
                return new FetchedLyrics(record.PlainLyrics, null, null, LyricsSource.Lrclib, false, false, parsed.Lines);
            }
        }
        return null;
    }

    // MARK: - NetEase Cloud Music

    private sealed class NetEaseArtistSearchResponse
    {
        public ResultBlock? Result { get; set; }
        public sealed class ResultBlock
        {
            public List<ArtistItem>? Artists { get; set; }
        }
        public sealed class ArtistItem
        {
            public long Id { get; set; }
            public string? Name { get; set; }
            public List<string>? Alias { get; set; }
            public string? Trans { get; set; }
        }
    }

    private sealed class NetEaseSearchResponse
    {
        public ResultBlock? Result { get; set; }
        public sealed class ResultBlock
        {
            public List<SongItem>? Songs { get; set; }
        }
        public sealed class SongItem
        {
            public long Id { get; set; }
            public string Name { get; set; } = "";
            public int? Duration { get; set; }
            public List<NameBlock>? Artists { get; set; }
            public NameBlock? Album { get; set; }
            public List<string>? Alias { get; set; }
            public List<string>? TransNames { get; set; }
        }
        public sealed class NameBlock
        {
            public string? Name { get; set; }
        }
    }

    private sealed class NetEaseLyricResponse
    {
        public LyricBlock? Lrc { get; set; }
        public LyricBlock? Tlyric { get; set; }
        public LyricBlock? Romalrc { get; set; }
        public LyricBlock? Yrc { get; set; }
        public LyricBlock? Ytlrc { get; set; }
        public LyricBlock? Yromalrc { get; set; }
        public sealed class LyricBlock
        {
            public string? Lyric { get; set; }
        }
    }

    private sealed record NetEaseLyricBundle(string RawLrc, string? TranslatedLrc, string? RomajiLrc, string? YrcLrc);

    private static async Task<List<string>> FetchNetEaseArtistAliasesAsync(string artist, CancellationToken ct)
    {
        var trimmed = artist.Trim();
        if (string.IsNullOrEmpty(trimmed)) return new List<string>();
        var targetKey = TrackMatchContext.NormalizeKey(trimmed);
        if (!string.IsNullOrEmpty(targetKey) && ArtistAliasCache.TryGetValue(targetKey, out var cachedAliases))
        {
            return cachedAliases;
        }

        var url = $"https://music.163.com/api/search/get?s={Uri.EscapeDataString(trimmed)}&type=100&limit=3";
        var res = await FetchJsonAsync<NetEaseArtistSearchResponse>(url, "Mozilla/5.0", ct);
        if (res is null)
        {
            // Transient network error: do not poison cache with an empty list
            return new List<string>();
        }
        var artists = res.Result?.Artists;
        if (artists is null || artists.Count == 0)
        {
            CacheArtistAliases(targetKey, new List<string>());
            return new List<string>();
        }

        for (int i = 0; i < artists.Count; i++)
        {
            var item = artists[i];
            var names = new List<string>();
            if (!string.IsNullOrWhiteSpace(item.Name)) names.Add(item.Name);
            if (!string.IsNullOrWhiteSpace(item.Trans)) names.Add(item.Trans);
            if (item.Alias is not null) names.AddRange(item.Alias.Where(a => !string.IsNullOrWhiteSpace(a)));

            bool directMatch = names.Any(n =>
            {
                var k = TrackMatchContext.NormalizeKey(n);
                return !string.IsNullOrEmpty(k) && (k == targetKey || k.Contains(targetKey, StringComparison.Ordinal) || targetKey.Contains(k, StringComparison.Ordinal));
            });

            if (directMatch || (i == 0 && !TrackMatchContext.ContainsCjkOrKanaOrHangul(trimmed)))
            {
                CacheArtistAliases(targetKey, names);
                return names;
            }
        }
        CacheArtistAliases(targetKey, new List<string>());
        return new List<string>();
    }

    private static void CacheArtistAliases(string key, List<string> aliases)
    {
        if (string.IsNullOrEmpty(key)) return;
        if (ArtistAliasCache.Count >= 256)
        {
            ArtistAliasCache.Clear();
        }
        ArtistAliasCache[key] = aliases;
    }

    private static async Task<FetchedLyrics?> FetchFromNetEaseAsync(
        TrackMatchContext ctx,
        List<string>? prioritizedQueries,
        CancellationToken ct)
    {
        List<string> queries;
        if (prioritizedQueries is not null && prioritizedQueries.Count > 0)
        {
            queries = prioritizedQueries;
        }
        else
        {
            queries = new List<string>();
            var cleanTitle = LrcParser.NormalizeQuery(ctx.OriginalTitle);
            var cleanArtist = LrcParser.NormalizeQuery(ctx.OriginalArtist);
            if (!string.IsNullOrEmpty(cleanTitle))
            {
                queries.Add($"{cleanTitle} {cleanArtist}".Trim());
                var nativeArtist = ctx.ValidArtists.FirstOrDefault(a =>
                    TrackMatchContext.NormalizeKey(a) != TrackMatchContext.NormalizeKey(cleanArtist));
                if (!string.IsNullOrEmpty(nativeArtist))
                {
                    queries.Add($"{cleanTitle} {nativeArtist}".Trim());
                }
            }
        }

        var scoredSongs = new List<(NetEaseSearchResponse.SongItem Song, double Score, bool IsPrimaryMatch)>();
        var seenIds = new HashSet<long>();

        foreach (var q in queries)
        {
            if (string.IsNullOrWhiteSpace(q)) continue;
            var candidates = await SearchNetEaseSongsAsync(q, 10, ct);
            foreach (var song in candidates)
            {
                if (!seenIds.Add(song.Id)) continue;
                var songArtists = song.Artists?.Select(a => a.Name).Where(n => !string.IsNullOrWhiteSpace(n)).Cast<string>().ToList()
                                  ?? new List<string>();
                if (ctx.IsUnwantedVariant(song.Name, songArtists)) continue;

                double? durSec = song.Duration.HasValue ? song.Duration.Value / 1000.0 : null;
                if (!ctx.IsDurationAcceptable(durSec)) continue;

                var allAliases = new List<string>();
                if (song.Alias is not null) allAliases.AddRange(song.Alias);
                if (song.TransNames is not null) allAliases.AddRange(song.TransNames);

                var tDetail = ctx.TitleMatchDetails(song.Name, allAliases);
                double aScore = ctx.ArtistMatchScore(songArtists);

                // Strict gate: MUST verify both title AND artist
                if (tDetail.Score < 0.6 || aScore < 0.55) continue;

                double directBonus = tDetail.MatchesOriginalDirectly ? 0.30 : 0.0;
                double albumBonus = ctx.AlbumMatchScore(song.Album?.Name) >= 0.8 ? 0.25 : 0.0;
                double durPenalty = ctx.DurationDiff(durSec) / 10.0;
                double score = tDetail.Score * 2.5 + directBonus + aScore * 1.8 + albumBonus - durPenalty;
                scoredSongs.Add((song, score, tDetail.IsPrimaryMatch));
            }
            if (scoredSongs.Any(s => s.IsPrimaryMatch && s.Score >= 4.0)) break;
        }

        var ranked = scoredSongs.OrderByDescending(s => s.Score).Take(4).ToList();
        if (ranked.Count == 0) return null;
        var topEntry = ranked[0];

        FetchedLyrics? bestSyncedWithoutTrans = null;
        FetchedLyrics? bestPlain = null;

        foreach (var entry in ranked)
        {
            if (topEntry.IsPrimaryMatch && !entry.IsPrimaryMatch && bestSyncedWithoutTrans is not null)
            {
                continue;
            }
            bool sameTierAsTop = (topEntry.Score - entry.Score) <= 0.55 && (!topEntry.IsPrimaryMatch || entry.IsPrimaryMatch);
            if (bestSyncedWithoutTrans is not null && !sameTierAsTop)
            {
                break;
            }

            var bundle = await FetchNetEaseLyricBundleAsync(entry.Song.Id, ct);
            if (bundle is null) continue;
            var parsed = LrcParser.Parse(bundle.RawLrc);
            if (parsed.Lines.Count == 0) continue;

            var merged = LrcParser.MergeAnnotations(parsed.Lines, bundle.TranslatedLrc, bundle.RomajiLrc, bundle.YrcLrc);
            var fetched = new FetchedLyrics(
                bundle.RawLrc,
                bundle.TranslatedLrc,
                bundle.RomajiLrc,
                LyricsSource.NetEase,
                parsed.IsSynced,
                merged.HasTranslation,
                merged.Lines,
                bundle.YrcLrc,
                "ncm-lyrics",
                entry.Song.Id.ToString());

            if (fetched.IsSynced && fetched.HasBuiltInTranslation) return fetched;
            if (fetched.IsSynced && bestSyncedWithoutTrans is null) bestSyncedWithoutTrans = fetched;
            else bestPlain ??= fetched;
        }

        return bestSyncedWithoutTrans ?? bestPlain;
    }

    private static async Task<List<LyricSearchCandidate>> SearchNetEaseCandidatesAsync(string query, CancellationToken ct)
    {
        var songs = await SearchNetEaseSongsAsync(query, 6, ct);
        if (songs.Count == 0) return new List<LyricSearchCandidate>();

        var bundleTasks = songs.Select(s => FetchNetEaseLyricBundleAsync(s.Id, ct)).ToArray();
        var bundles = await Task.WhenAll(bundleTasks);

        var output = new List<LyricSearchCandidate>(songs.Count);
        for (int i = 0; i < songs.Count; i++)
        {
            var song = songs[i];
            var bundle = bundles[i];
            if (bundle is null) continue;
            var parsed = LrcParser.Parse(bundle.RawLrc);
            if (parsed.Lines.Count == 0) continue;
            var merged = LrcParser.MergeAnnotations(parsed.Lines, bundle.TranslatedLrc, bundle.RomajiLrc, bundle.YrcLrc);

            var firstAlias = song.TransNames?.FirstOrDefault(s => !string.IsNullOrWhiteSpace(s))
                             ?? song.Alias?.FirstOrDefault(s => !string.IsNullOrWhiteSpace(s));
            var displayTitle = string.IsNullOrWhiteSpace(firstAlias) ? song.Name : $"{song.Name} ({firstAlias})";

            output.Add(new LyricSearchCandidate
            {
                Id = $"netease-{song.Id}",
                Title = displayTitle,
                Artist = string.Join(", ", song.Artists?.Select(a => a.Name).Where(n => !string.IsNullOrEmpty(n)) ?? Array.Empty<string?>()),
                Album = song.Album?.Name ?? "",
                Duration = song.Duration.HasValue ? song.Duration.Value / 1000.0 : null,
                Source = LyricsSource.NetEase,
                IsSynced = parsed.IsSynced,
                HasBuiltInTranslation = merged.HasTranslation,
                RawText = bundle.RawLrc,
                TranslatedRawText = bundle.TranslatedLrc,
                RomajiRawText = bundle.RomajiLrc,
                YrcRawText = bundle.YrcLrc
            });
        }
        return output;
    }

    private static async Task<List<NetEaseSearchResponse.SongItem>> SearchNetEaseSongsAsync(string query, int limit, CancellationToken ct)
    {
        var url = $"https://music.163.com/api/search/get?s={Uri.EscapeDataString(query)}&type=1&limit={limit}";
        var res = await FetchJsonAsync<NetEaseSearchResponse>(url, "Mozilla/5.0", ct);
        return res?.Result?.Songs ?? new List<NetEaseSearchResponse.SongItem>();
    }

    private static async Task<NetEaseLyricBundle?> FetchNetEaseLyricBundleAsync(long songId, CancellationToken ct)
    {
        var v1Url = $"https://interface3.music.163.com/api/song/lyric/v1?id={songId}&lv=0&kv=0&tv=0&rv=0&yv=0&ytv=0&yrv=0";
        var res = await FetchJsonAsync<NetEaseLyricResponse>(v1Url, "Mozilla/5.0", ct);
        if (res?.Lrc?.Lyric is null && res?.Yrc?.Lyric is null)
        {
            var legacyUrl = $"https://music.163.com/api/song/lyric?id={songId}&lv=1&tv=1&rv=1";
            res = await FetchJsonAsync<NetEaseLyricResponse>(legacyUrl, "Mozilla/5.0", ct);
        }

        var yrc = res?.Yrc?.Lyric?.Trim();
        var raw = res?.Lrc?.Lyric?.Trim() ?? "";
        if (string.IsNullOrEmpty(raw) && !string.IsNullOrEmpty(yrc))
        {
            raw = yrc;
        }
        if (string.IsNullOrEmpty(raw)) return null;

        var trans = res?.Tlyric?.Lyric?.Trim();
        if (string.IsNullOrEmpty(trans)) trans = res?.Ytlrc?.Lyric?.Trim();

        var roma = res?.Romalrc?.Lyric?.Trim();
        if (string.IsNullOrEmpty(roma)) roma = res?.Yromalrc?.Lyric?.Trim();

        return new NetEaseLyricBundle(
            raw,
            string.IsNullOrEmpty(trans) ? null : trans,
            string.IsNullOrEmpty(roma) ? null : roma,
            string.IsNullOrEmpty(yrc) ? null : yrc);
    }

    // MARK: - QQ Music Lyrics Source

    private sealed class QQMusicSearchResponse
    {
        public DataBlock? Data { get; set; }
        public sealed class DataBlock
        {
            public SongBlock? Song { get; set; }
        }
        public sealed class SongBlock
        {
            public List<SongItem>? List { get; set; }
        }
        public sealed class SingerItem
        {
            public string Name { get; set; } = "";
        }
        public sealed class SongItem
        {
            public long? Songid { get; set; }
            public string Songmid { get; set; } = "";
            public string Songname { get; set; } = "";
            public List<SingerItem>? Singer { get; set; }
            public string? Albumname { get; set; }
            public int? Interval { get; set; }
        }
    }

    private sealed class QQMusicLyricResponse
    {
        public string? Lyric { get; set; }
        public string? Trans { get; set; }
    }

    private sealed record QQMusicLyricBundle(string RawLrc, string? TranslatedLrc);

    private static async Task<FetchedLyrics?> FetchFromQQMusicAsync(
        TrackMatchContext ctx,
        List<string>? prioritizedQueries,
        CancellationToken ct)
    {
        List<string> queries;
        if (prioritizedQueries is not null && prioritizedQueries.Count > 0)
        {
            queries = prioritizedQueries;
        }
        else
        {
            queries = new List<string>();
            var cleanTitle = LrcParser.NormalizeQuery(ctx.OriginalTitle);
            var cleanArtist = LrcParser.NormalizeQuery(ctx.OriginalArtist);
            if (!string.IsNullOrEmpty(cleanTitle))
            {
                queries.Add($"{cleanTitle} {cleanArtist}".Trim());
                var nativeArtist = ctx.ValidArtists.FirstOrDefault(a =>
                    TrackMatchContext.NormalizeKey(a) != TrackMatchContext.NormalizeKey(cleanArtist));
                if (!string.IsNullOrEmpty(nativeArtist))
                {
                    queries.Add($"{cleanTitle} {nativeArtist}".Trim());
                }
            }
        }

        var scoredSongs = new List<(QQMusicSearchResponse.SongItem Song, double Score, bool IsPrimaryMatch)>();
        var seenMids = new HashSet<string>(StringComparer.Ordinal);

        foreach (var q in queries)
        {
            if (string.IsNullOrWhiteSpace(q)) continue;
            var candidates = await SearchQQMusicSongsAsync(q, 10, ct);
            foreach (var song in candidates)
            {
                if (string.IsNullOrEmpty(song.Songmid) || !seenMids.Add(song.Songmid)) continue;
                var songArtists = song.Singer?.Select(s => s.Name).Where(n => !string.IsNullOrWhiteSpace(n)).ToList()
                                  ?? new List<string>();
                if (ctx.IsUnwantedVariant(song.Songname, songArtists)) continue;

                double? durSec = song.Interval.HasValue ? (double)song.Interval.Value : null;
                if (!ctx.IsDurationAcceptable(durSec)) continue;

                var tDetail = ctx.TitleMatchDetails(song.Songname);
                double aScore = ctx.ArtistMatchScore(songArtists);
                if (tDetail.Score < 0.6 || aScore < 0.55) continue;

                double directBonus = tDetail.MatchesOriginalDirectly ? 0.30 : 0.0;
                double albumBonus = ctx.AlbumMatchScore(song.Albumname) >= 0.8 ? 0.25 : 0.0;
                double durPenalty = ctx.DurationDiff(durSec) / 10.0;
                double score = tDetail.Score * 2.5 + directBonus + aScore * 1.8 + albumBonus - durPenalty;
                scoredSongs.Add((song, score, tDetail.IsPrimaryMatch));
            }
            if (scoredSongs.Any(s => s.IsPrimaryMatch && s.Score >= 4.0)) break;
        }

        var ranked = scoredSongs.OrderByDescending(s => s.Score).Take(4).ToList();
        if (ranked.Count == 0) return null;
        var topEntry = ranked[0];

        FetchedLyrics? bestSyncedWithoutTrans = null;
        FetchedLyrics? bestPlain = null;

        foreach (var entry in ranked)
        {
            if (topEntry.IsPrimaryMatch && !entry.IsPrimaryMatch && bestSyncedWithoutTrans is not null)
            {
                continue;
            }
            bool sameTierAsTop = (topEntry.Score - entry.Score) <= 0.55 && (!topEntry.IsPrimaryMatch || entry.IsPrimaryMatch);
            if (bestSyncedWithoutTrans is not null && !sameTierAsTop)
            {
                break;
            }

            var bundle = await FetchQQMusicLyricBundleAsync(entry.Song.Songmid, ct);
            if (bundle is null) continue;
            var parsed = LrcParser.Parse(bundle.RawLrc);
            if (parsed.Lines.Count == 0) continue;

            var merged = LrcParser.MergeAnnotations(parsed.Lines, bundle.TranslatedLrc, null);
            string? qqIdStr = entry.Song.Songid is > 0 ? entry.Song.Songid.Value.ToString() : null;
            var fetched = new FetchedLyrics(
                bundle.RawLrc,
                bundle.TranslatedLrc,
                null,
                LyricsSource.QQMusic,
                parsed.IsSynced,
                merged.HasTranslation,
                merged.Lines,
                null,
                qqIdStr is not null ? "qq-lyrics" : null,
                qqIdStr);

            if (fetched.IsSynced && fetched.HasBuiltInTranslation) return fetched;
            if (fetched.IsSynced && bestSyncedWithoutTrans is null) bestSyncedWithoutTrans = fetched;
            else bestPlain ??= fetched;
        }

        return bestSyncedWithoutTrans ?? bestPlain;
    }

    private static async Task<List<LyricSearchCandidate>> SearchQQMusicCandidatesAsync(string query, CancellationToken ct)
    {
        var songs = (await SearchQQMusicSongsAsync(query, 6, ct))
            .Where(s => !string.IsNullOrEmpty(s.Songmid))
            .ToList();
        if (songs.Count == 0) return new List<LyricSearchCandidate>();

        var bundles = await Task.WhenAll(songs.Select(s => FetchQQMusicLyricBundleAsync(s.Songmid, ct)));
        var output = new List<LyricSearchCandidate>(songs.Count);

        for (int i = 0; i < songs.Count; i++)
        {
            var song = songs[i];
            var bundle = bundles[i];
            if (bundle is null) continue;
            var parsed = LrcParser.Parse(bundle.RawLrc);
            if (parsed.Lines.Count == 0) continue;
            var merged = LrcParser.MergeAnnotations(parsed.Lines, bundle.TranslatedLrc, null);

            output.Add(new LyricSearchCandidate
            {
                Id = $"qqmusic-{song.Songmid}",
                Title = song.Songname,
                Artist = string.Join(", ", song.Singer?.Select(s => s.Name).Where(n => !string.IsNullOrEmpty(n)) ?? Array.Empty<string>()),
                Album = song.Albumname ?? "",
                Duration = song.Interval.HasValue ? (double)song.Interval.Value : null,
                Source = LyricsSource.QQMusic,
                IsSynced = parsed.IsSynced,
                HasBuiltInTranslation = merged.HasTranslation,
                RawText = bundle.RawLrc,
                TranslatedRawText = bundle.TranslatedLrc
            });
        }
        return output;
    }

    private static async Task<List<QQMusicSearchResponse.SongItem>> SearchQQMusicSongsAsync(string query, int limit, CancellationToken ct)
    {
        var url = $"https://c.y.qq.com/soso/fcgi-bin/client_search_cp?p=1&n={limit}&w={Uri.EscapeDataString(query)}&format=json";
        var res = await FetchJsonAsync<QQMusicSearchResponse>(url, "Mozilla/5.0", ct, "https://y.qq.com/");
        return res?.Data?.Song?.List ?? new List<QQMusicSearchResponse.SongItem>();
    }

    private static async Task<QQMusicLyricBundle?> FetchQQMusicLyricBundleAsync(string songMid, CancellationToken ct)
    {
        var url = $"https://c.y.qq.com/lyric/fcgi-bin/fcg_query_lyric_new.fcg?songmid={Uri.EscapeDataString(songMid)}&g_tk=5381&format=json&inCharset=utf8&outCharset=utf-8&nobase64=0";
        var res = await FetchJsonAsync<QQMusicLyricResponse>(url, "Mozilla/5.0", ct, "https://y.qq.com/");
        var raw = DecodeQqBase64Lyric(res?.Lyric);
        if (string.IsNullOrEmpty(raw)) return null;
        var trans = DecodeQqBase64Lyric(res?.Trans);
        return new QQMusicLyricBundle(raw, string.IsNullOrEmpty(trans) ? null : trans);
    }

    private static string? DecodeQqBase64Lyric(string? base64)
    {
        if (string.IsNullOrWhiteSpace(base64)) return null;
        try
        {
            var bytes = Convert.FromBase64String(base64.Trim());
            var text = Encoding.UTF8.GetString(bytes)
                .Replace("&apos;", "'", StringComparison.Ordinal)
                .Replace("&#39;", "'", StringComparison.Ordinal)
                .Replace("&quot;", "\"", StringComparison.Ordinal)
                .Replace("&amp;", "&", StringComparison.Ordinal)
                .Replace("&lt;", "<", StringComparison.Ordinal)
                .Replace("&gt;", ">", StringComparison.Ordinal)
                .Trim();
            return string.IsNullOrEmpty(text) ? null : text;
        }
        catch
        {
            return null;
        }
    }

    private static async Task<T?> FetchJsonAsync<T>(string url, string? userAgentOverride, CancellationToken ct, string? referer = null)
    {
        try
        {
            using var req = new HttpRequestMessage(HttpMethod.Get, url);
            if (!string.IsNullOrEmpty(userAgentOverride))
            {
                req.Headers.UserAgent.Clear();
                req.Headers.UserAgent.ParseAdd(userAgentOverride);
            }
            if (!string.IsNullOrEmpty(referer))
            {
                req.Headers.Referrer = new Uri(referer);
            }
            using var resp = await Http.SendAsync(req, ct);
            if (!resp.IsSuccessStatusCode) return default;
            var json = await resp.Content.ReadAsStringAsync(ct);
            return JsonSerializer.Deserialize<T>(json, JsonOpts);
        }
        catch
        {
            return default;
        }
    }

    // MARK: - Tier 1: Apple Music Official Syllable Lyrics (TTML)

    private sealed class AppleMusicStorefrontResponse
    {
        public List<StorefrontItem>? Data { get; set; }
        public sealed class StorefrontItem { public string? Id { get; set; } }
    }

    private sealed class AppleMusicCatalogSearchResponse
    {
        public SearchResults? Results { get; set; }
        public sealed class SearchResults { public SongCollection? Songs { get; set; } }
        public sealed class SongCollection { public List<SongEntry>? Data { get; set; } }
        public sealed class SongEntry
        {
            public string Id { get; set; } = "";
            public SongAttributes? Attributes { get; set; }
        }
        public sealed class SongAttributes
        {
            public string? Name { get; set; }
            public string? ArtistName { get; set; }
            public string? AlbumName { get; set; }
            public double? DurationInMillis { get; set; }
        }
    }

    private sealed class AppleMusicLyricsResponse
    {
        public List<LyricEntry>? Data { get; set; }
        public sealed class LyricEntry { public LyricAttrs? Attributes { get; set; } }
        public sealed class LyricAttrs
        {
            public string? Ttml { get; set; }
            public string? TtmlLocalizations { get; set; }
        }
    }

    public static async Task<string> TestAppleMusicTokenAsync(string mediaUserToken, CancellationToken ct = default)
    {
        var trimmed = mediaUserToken.Trim();
        if (string.IsNullOrEmpty(trimmed))
        {
            throw new InvalidOperationException("请先粘贴 music.apple.com 的 media-user-token");
        }

        var devToken = await GetAppleMusicDeveloperTokenAsync(forceRefresh: false, ct);
        if (string.IsNullOrEmpty(devToken))
        {
            throw new InvalidOperationException("无法获取 Apple Music 网页端公开令牌，请检查网络或代理");
        }

        var (statusCode, storefront) = await QueryAppleMusicStorefrontAsync(devToken, trimmed, ct);
        if (statusCode == 401)
        {
            await InvalidateAppleDeveloperTokenAsync(ct);
            devToken = await GetAppleMusicDeveloperTokenAsync(forceRefresh: true, ct);
            if (!string.IsNullOrEmpty(devToken))
            {
                (statusCode, storefront) = await QueryAppleMusicStorefrontAsync(devToken, trimmed, ct);
            }
        }

        if (!string.IsNullOrEmpty(storefront))
        {
            if (StorefrontByMut.Count >= 16) StorefrontByMut.Clear();
            StorefrontByMut[trimmed] = storefront;
            return $"连接成功 · Apple Music 区域：{storefront.ToUpperInvariant()}";
        }
        if (statusCode is 401 or 403)
        {
            throw new InvalidOperationException("Token 无效或已过期，请重新登录 music.apple.com 复制 media-user-token");
        }
        throw new InvalidOperationException($"连接 Apple Music 失败（HTTP {statusCode}）");
    }

    private static DateTime? DecodeJwtExpiryUtc(string jwt)
    {
        try
        {
            var parts = jwt.Split('.');
            if (parts.Length < 2) return null;
            var b64 = parts[1].Replace('-', '+').Replace('_', '/');
            int pad = b64.Length % 4;
            if (pad > 0) b64 += new string('=', 4 - pad);
            var json = Encoding.UTF8.GetString(Convert.FromBase64String(b64));
            using var doc = JsonDocument.Parse(json);
            if (doc.RootElement.TryGetProperty("exp", out var expEl) && expEl.TryGetInt64(out var expSec))
            {
                return DateTimeOffset.FromUnixTimeSeconds(expSec).UtcDateTime;
            }
        }
        catch
        {
            // Ignore malformed JWT payload
        }
        return null;
    }

    private static void LoadAppleDevTokenFromDiskLocked()
    {
        if (_appleDevTokenLoadedFromDisk) return;
        _appleDevTokenLoadedFromDisk = true;
        try
        {
            if (!File.Exists(AppleAuthCachePath)) return;
            var payload = JsonSerializer.Deserialize<AppleAuthDiskCache>(File.ReadAllText(AppleAuthCachePath), JsonOpts);
            if (!string.IsNullOrEmpty(payload?.DeveloperToken) &&
                payload.DeveloperTokenExpiresAt.HasValue &&
                payload.DeveloperTokenExpiresAt.Value > DateTime.UtcNow.AddHours(1))
            {
                _cachedAppleDevToken = payload.DeveloperToken;
                _cachedAppleDevTokenExpiresAt = payload.DeveloperTokenExpiresAt.Value;
            }
        }
        catch
        {
            // Ignore disk read error
        }
    }

    private static void PersistAppleDevTokenLocked()
    {
        try
        {
            var dir = Path.GetDirectoryName(AppleAuthCachePath);
            if (!string.IsNullOrEmpty(dir)) Directory.CreateDirectory(dir);
            var payload = new AppleAuthDiskCache
            {
                DeveloperToken = _cachedAppleDevToken,
                DeveloperTokenExpiresAt = _cachedAppleDevTokenExpiresAt > DateTime.UtcNow ? _cachedAppleDevTokenExpiresAt : null
            };
            var tmpPath = $"{AppleAuthCachePath}.{Guid.NewGuid():N}.tmp";
            try
            {
                File.WriteAllText(tmpPath, JsonSerializer.Serialize(payload, JsonOpts));
                File.Move(tmpPath, AppleAuthCachePath, overwrite: true);
            }
            finally
            {
                if (File.Exists(tmpPath))
                {
                    try { File.Delete(tmpPath); } catch { }
                }
            }
        }
        catch
        {
            // Ignore disk write error
        }
    }

    private static async Task InvalidateAppleDeveloperTokenAsync(CancellationToken ct)
    {
        await AppleAuthLock.WaitAsync(ct);
        try
        {
            _cachedAppleDevToken = null;
            _cachedAppleDevTokenExpiresAt = DateTime.MinValue;
            PersistAppleDevTokenLocked();
        }
        finally
        {
            AppleAuthLock.Release();
        }
    }

    private static async Task<string?> GetAppleMusicDeveloperTokenAsync(bool forceRefresh, CancellationToken ct)
    {
        if (!forceRefresh &&
            !string.IsNullOrEmpty(_cachedAppleDevToken) &&
            _cachedAppleDevTokenExpiresAt > DateTime.UtcNow.AddHours(1))
        {
            return _cachedAppleDevToken;
        }

        await AppleAuthLock.WaitAsync(ct);
        try
        {
            LoadAppleDevTokenFromDiskLocked();
            if (!forceRefresh &&
                !string.IsNullOrEmpty(_cachedAppleDevToken) &&
                _cachedAppleDevTokenExpiresAt > DateTime.UtcNow.AddHours(1))
            {
                return _cachedAppleDevToken;
            }

            var fresh = await ScrapeAppleMusicDeveloperTokenAsync(ct);
            if (!string.IsNullOrEmpty(fresh))
            {
                _cachedAppleDevToken = fresh;
                _cachedAppleDevTokenExpiresAt = DecodeJwtExpiryUtc(fresh) ?? DateTime.UtcNow.AddHours(24);
                PersistAppleDevTokenLocked();
                return fresh;
            }
            return _cachedAppleDevToken;
        }
        finally
        {
            AppleAuthLock.Release();
        }
    }

    private static async Task<string?> ScrapeAppleMusicDeveloperTokenAsync(CancellationToken ct)
    {
        try
        {
            using var req = new HttpRequestMessage(HttpMethod.Get, "https://music.apple.com/us/browse");
            req.Headers.UserAgent.Clear();
            req.Headers.UserAgent.ParseAdd("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36");
            using var resp = await Http.SendAsync(req, ct);
            if (!resp.IsSuccessStatusCode) return null;
            var html = await resp.Content.ReadAsStringAsync(ct);

            var direct = JwtRegex.Match(html);
            if (direct.Success) return direct.Value;

            var jsPaths = new List<string>();
            var seen = new HashSet<string>(StringComparer.Ordinal);
            foreach (Match m in AppleMusicAssetJsRegex.Matches(html))
            {
                var p = m.Groups[1].Value;
                if (seen.Add(p)) jsPaths.Add(p);
            }

            foreach (var p in jsPaths.Take(5))
            {
                using var jsReq = new HttpRequestMessage(HttpMethod.Get, $"https://music.apple.com{p}");
                jsReq.Headers.UserAgent.Clear();
                jsReq.Headers.UserAgent.ParseAdd("Mozilla/5.0");
                using var jsResp = await Http.SendAsync(jsReq, ct);
                if (!jsResp.IsSuccessStatusCode) continue;
                var js = await jsResp.Content.ReadAsStringAsync(ct);
                var jm = JwtRegex.Match(js);
                if (jm.Success) return jm.Value;
            }
            return null;
        }
        catch
        {
            return null;
        }
    }

    private static HttpRequestMessage BuildAppleMusicRequest(string url, string devToken, string mediaUserToken)
    {
        var req = new HttpRequestMessage(HttpMethod.Get, url);
        req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", devToken);
        req.Headers.TryAddWithoutValidation("Media-User-Token", mediaUserToken);
        req.Headers.TryAddWithoutValidation("Origin", "https://music.apple.com");
        req.Headers.Referrer = new Uri("https://music.apple.com/");
        req.Headers.UserAgent.Clear();
        req.Headers.UserAgent.ParseAdd("Mozilla/5.0 (Windows NT 10.0; Win64; x64)");
        return req;
    }

    private static async Task<(int StatusCode, string? Storefront)> QueryAppleMusicStorefrontAsync(
        string devToken,
        string mediaUserToken,
        CancellationToken ct)
    {
        try
        {
            using var req = BuildAppleMusicRequest("https://amp-api.music.apple.com/v1/me/storefront", devToken, mediaUserToken);
            using var resp = await Http.SendAsync(req, ct);
            int code = (int)resp.StatusCode;
            if (resp.IsSuccessStatusCode)
            {
                var json = await resp.Content.ReadAsStringAsync(ct);
                var decoded = JsonSerializer.Deserialize<AppleMusicStorefrontResponse>(json, JsonOpts);
                var sf = decoded?.Data?.FirstOrDefault()?.Id?.Trim().ToLowerInvariant();
                if (!string.IsNullOrEmpty(sf)) return (code, sf);
            }
            return (code, null);
        }
        catch
        {
            return (0, null);
        }
    }

    private static async Task<string> ResolveAppleMusicStorefrontAsync(string devToken, string mediaUserToken, CancellationToken ct)
    {
        if (StorefrontByMut.TryGetValue(mediaUserToken, out var cached) && !string.IsNullOrEmpty(cached))
        {
            return cached;
        }
        var (_, sf) = await QueryAppleMusicStorefrontAsync(devToken, mediaUserToken, ct);
        if (!string.IsNullOrEmpty(sf))
        {
            if (StorefrontByMut.Count >= 16) StorefrontByMut.Clear();
            StorefrontByMut[mediaUserToken] = sf;
            return sf;
        }
        return "us";
    }

    private static async Task<FetchedLyrics?> FetchFromAppleMusicOfficialAsync(
        TrackMatchContext ctx,
        string mediaUserToken,
        CancellationToken ct)
    {
        var devToken = await GetAppleMusicDeveloperTokenAsync(forceRefresh: false, ct);
        if (string.IsNullOrEmpty(devToken)) return null;

        bool refreshedDevToken = false;
        var userStorefront = await ResolveAppleMusicStorefrontAsync(devToken, mediaUserToken, ct);
        var (candidates, searchUnauthorized) = await FindAppleMusicTrackCandidatesAsync(ctx, devToken, mediaUserToken, userStorefront, ct);
        if (searchUnauthorized && !refreshedDevToken)
        {
            refreshedDevToken = true;
            await InvalidateAppleDeveloperTokenAsync(ct);
            var freshToken = await GetAppleMusicDeveloperTokenAsync(forceRefresh: true, ct);
            if (!string.IsNullOrEmpty(freshToken))
            {
                devToken = freshToken;
                userStorefront = await ResolveAppleMusicStorefrontAsync(devToken, mediaUserToken, ct);
                (candidates, _) = await FindAppleMusicTrackCandidatesAsync(ctx, devToken, mediaUserToken, userStorefront, ct);
            }
        }
        if (candidates.Count == 0) return null;

        FetchedLyrics? lineOnlyFallback = null;
        foreach (var cand in candidates.Take(2))
        {
            var regions = cand.Storefront == userStorefront
                ? new[] { userStorefront }
                : new[] { userStorefront, cand.Storefront };

            foreach (var region in regions)
            {
                var (ttml, unauthorized) = await FetchAppleMusicSyllableTtmlAsync(cand.Id, region, devToken, mediaUserToken, ct);
                if (unauthorized && !refreshedDevToken)
                {
                    refreshedDevToken = true;
                    await InvalidateAppleDeveloperTokenAsync(ct);
                    var freshToken = await GetAppleMusicDeveloperTokenAsync(forceRefresh: true, ct);
                    if (string.IsNullOrEmpty(freshToken)) return lineOnlyFallback;
                    devToken = freshToken;
                    (ttml, unauthorized) = await FetchAppleMusicSyllableTtmlAsync(cand.Id, region, devToken, mediaUserToken, ct);
                }
                if (unauthorized) return lineOnlyFallback;
                if (string.IsNullOrWhiteSpace(ttml)) continue;

                var lines = LrcParser.ParseTtml(ttml);
                if (lines.Count == 0) continue;

                bool hasSyllables = lines.Any(l => l.Words is { Count: > 0 });
                bool hasBuiltInTrans = lines.Count(l => !LrcParser.IsCreditLine(l.Original) && !string.IsNullOrWhiteSpace(l.Translation)) >= 3;

                var fetched = new FetchedLyrics(
                    ttml,
                    null,
                    null,
                    LyricsSource.AppleMusic,
                    true,
                    hasBuiltInTrans,
                    lines,
                    hasSyllables ? ttml : null,
                    hasSyllables ? null : "am-lyrics",
                    hasSyllables ? null : cand.Id);

                if (hasSyllables) return fetched;
                lineOnlyFallback ??= fetched;
                break;
            }
        }
        return lineOnlyFallback;
    }

    private static async Task<(List<(string Id, string Storefront, double Score)> Candidates, bool Unauthorized)> FindAppleMusicTrackCandidatesAsync(
        TrackMatchContext ctx,
        string devToken,
        string mediaUserToken,
        string userStorefront,
        CancellationToken ct)
    {
        var cleanTitle = LrcParser.NormalizeQuery(ctx.OriginalTitle);
        var cleanArtist = LrcParser.NormalizeQuery(ctx.OriginalArtist);
        if (string.IsNullOrEmpty(cleanTitle)) return (new List<(string, string, double)>(), false);
        var term = string.IsNullOrEmpty(cleanArtist) ? cleanTitle : $"{cleanTitle} {cleanArtist}";

        var scored = new List<(string Id, string Storefront, double Score)>();
        var seen = new HashSet<string>(StringComparer.Ordinal);
        bool unauthorized = false;

        try
        {
            var searchUrl = $"https://amp-api.music.apple.com/v1/catalog/{userStorefront}/search?types=songs&limit=10&term={Uri.EscapeDataString(term)}";
            using var req = BuildAppleMusicRequest(searchUrl, devToken, mediaUserToken);
            using var resp = await Http.SendAsync(req, ct);
            if (resp.StatusCode == HttpStatusCode.Unauthorized)
            {
                unauthorized = true;
            }
            else if (resp.IsSuccessStatusCode)
            {
                var json = await resp.Content.ReadAsStringAsync(ct);
                var decoded = JsonSerializer.Deserialize<AppleMusicCatalogSearchResponse>(json, JsonOpts);
                var songs = decoded?.Results?.Songs?.Data;
                if (songs is not null)
                {
                    foreach (var s in songs)
                    {
                        if (string.IsNullOrEmpty(s.Id) || !seen.Add(s.Id)) continue;
                        var name = s.Attributes?.Name ?? "";
                        var artist = s.Attributes?.ArtistName ?? "";
                        var album = s.Attributes?.AlbumName ?? "";
                        double? dur = s.Attributes?.DurationInMillis.HasValue == true ? s.Attributes.DurationInMillis.Value / 1000.0 : null;
                        if (string.IsNullOrEmpty(name)) continue;
                        if (ctx.IsUnwantedVariant(name, new[] { artist })) continue;
                        if (!ctx.IsDurationAcceptable(dur, 6.0)) continue;

                        var tDetail = ctx.TitleMatchDetails(name);
                        var aScore = ctx.ArtistMatchScore(new[] { artist });
                        if (tDetail.Score < 0.55 || aScore < 0.55) continue;

                        double albumBonus = ctx.AlbumMatchScore(album) >= 0.8 ? 0.30 : 0.0;
                        double directBonus = tDetail.MatchesOriginalDirectly ? 0.35 : 0.0;
                        double durPenalty = ctx.DurationDiff(dur) / 10.0;
                        double score = tDetail.Score * 2.5 + directBonus + aScore * 1.8 + albumBonus - durPenalty;
                        scored.Add((s.Id, userStorefront, score));
                    }
                }
            }
        }
        catch
        {
            // Fallback to iTunes Search below
        }

        if (scored.Count > 0)
        {
            scored.Sort((a, b) => b.Score.CompareTo(a.Score));
            return (scored, unauthorized);
        }
        if (unauthorized)
        {
            return (scored, true);
        }

        var storefronts = new List<string> { userStorefront };
        foreach (var sf in new[] { "jp", "us", "cn" })
        {
            if (!storefronts.Contains(sf)) storefronts.Add(sf);
        }

        var tasks = storefronts.Select(async sf =>
        {
            var url = $"https://itunes.apple.com/search?term={Uri.EscapeDataString(term)}&entity=song&limit=8&country={sf}";
            var res = await FetchJsonAsync<ItunesSearchResponse>(url, null, ct);
            return (sf, res?.Results ?? new List<ItunesSearchResponse.ItunesItem>());
        }).ToArray();

        var regionResults = await Task.WhenAll(tasks);
        foreach (var (sf, items) in regionResults)
        {
            foreach (var item in items)
            {
                if (!item.TrackId.HasValue) continue;
                var idStr = item.TrackId.Value.ToString();
                if (!seen.Add(idStr)) continue;

                var name = item.TrackName ?? "";
                var artist = item.ArtistName ?? "";
                double? dur = item.TrackTimeMillis.HasValue ? item.TrackTimeMillis.Value / 1000.0 : null;
                if (string.IsNullOrEmpty(name)) continue;
                if (ctx.IsUnwantedVariant(name, new[] { artist })) continue;
                if (!ctx.IsDurationAcceptable(dur, 6.0)) continue;

                var tDetail = ctx.TitleMatchDetails(name);
                var aScore = ctx.ArtistMatchScore(new[] { artist });
                if (tDetail.Score < 0.55 || aScore < 0.55) continue;

                double directBonus = tDetail.MatchesOriginalDirectly ? 0.35 : 0.0;
                double durPenalty = ctx.DurationDiff(dur) / 10.0;
                double score = tDetail.Score * 2.5 + directBonus + aScore * 1.8 - durPenalty;
                scored.Add((idStr, sf, score));
            }
        }

        scored.Sort((a, b) => b.Score.CompareTo(a.Score));
        return (scored, false);
    }

    private static async Task<(string? Ttml, bool Unauthorized)> FetchAppleMusicSyllableTtmlAsync(
        string songId,
        string storefront,
        string devToken,
        string mediaUserToken,
        CancellationToken ct)
    {
        foreach (var endpoint in new[] { "syllable-lyrics", "lyrics" })
        {
            try
            {
                var url = $"https://amp-api.music.apple.com/v1/catalog/{storefront}/songs/{songId}/{endpoint}";
                using var req = BuildAppleMusicRequest(url, devToken, mediaUserToken);
                using var resp = await Http.SendAsync(req, ct);
                if (resp.StatusCode == HttpStatusCode.Unauthorized)
                {
                    return (null, true);
                }
                if (!resp.IsSuccessStatusCode) continue;
                var json = await resp.Content.ReadAsStringAsync(ct);
                var decoded = JsonSerializer.Deserialize<AppleMusicLyricsResponse>(json, JsonOpts);
                var attrs = decoded?.Data?.FirstOrDefault()?.Attributes;
                if (attrs is null) continue;
                if (!string.IsNullOrWhiteSpace(attrs.Ttml)) return (attrs.Ttml.Trim(), false);
                if (!string.IsNullOrWhiteSpace(attrs.TtmlLocalizations)) return (attrs.TtmlLocalizations.Trim(), false);
            }
            catch
            {
                // Try next endpoint
            }
        }
        return (null, false);
    }

    // MARK: - Tier 2: Community AMLL TTML DB (Non-Blocking Background Enrichment, Race Mirrors)

    public static async Task<FetchedLyrics?> FetchAmllSyllableUpgradeAsync(FetchedLyrics baseLyrics, CancellationToken ct = default)
    {
        if (string.IsNullOrWhiteSpace(baseLyrics.AmllPlatformFolder) ||
            string.IsNullOrWhiteSpace(baseLyrics.AmllTrackId) ||
            baseLyrics.Lines.Any(l => l.Words is { Count: > 0 }))
        {
            return null;
        }

        var ttml = await FetchAmllSyllableTtmlAsync(baseLyrics.AmllPlatformFolder, baseLyrics.AmllTrackId, ct);
        if (string.IsNullOrWhiteSpace(ttml)) return null;

        var ttmlLines = LrcParser.ParseTtml(ttml);
        if (ttmlLines.Count == 0 || !ttmlLines.Any(l => l.Words is { Count: > 0 })) return null;

        int ttmlTransCount = ttmlLines.Count(l => !LrcParser.IsCreditLine(l.Original) && !string.IsNullOrWhiteSpace(l.Translation));
        int contentCount = Math.Max(1, ttmlLines.Count(l => !LrcParser.IsCreditLine(l.Original)));
        bool ttmlHasOwnTranslation = ttmlTransCount >= 3 && (double)ttmlTransCount / contentCount >= 0.35;

        List<LyricLine> finalLines;
        bool hasTrans;
        if (ttmlHasOwnTranslation)
        {
            var merged = LrcParser.MergeAnnotations(ttmlLines, null, baseLyrics.RomajiRawText);
            finalLines = merged.Lines;
            hasTrans = true;
        }
        else
        {
            var merged = LrcParser.MergeAnnotations(ttmlLines, baseLyrics.TranslatedRawText, baseLyrics.RomajiRawText);
            finalLines = merged.Lines;
            hasTrans = merged.HasTranslation;
        }

        return new FetchedLyrics(
            ttml,
            baseLyrics.TranslatedRawText,
            baseLyrics.RomajiRawText,
            baseLyrics.Source,
            true,
            hasTrans,
            finalLines,
            ttml);
    }

    private static async Task<string?> FetchAmllSyllableTtmlAsync(string platformFolder, string id, CancellationToken ct)
    {
        var cleanId = id.Trim();
        if (string.IsNullOrEmpty(cleanId)) return null;
        string[] urls =
        {
            $"https://fastly.jsdelivr.net/gh/amll-dev/amll-ttml-db@main/{platformFolder}/{cleanId}.ttml",
            $"https://raw.githubusercontent.com/amll-dev/amll-ttml-db/refs/heads/main/{platformFolder}/{cleanId}.ttml"
        };

        using var raceCts = CancellationTokenSource.CreateLinkedTokenSource(ct);
        var tasks = urls.Select(async url =>
        {
            try
            {
                using var resp = await FastHttp.GetAsync(url, raceCts.Token);
                if (!resp.IsSuccessStatusCode) return (string?)null;
                var text = (await resp.Content.ReadAsStringAsync(raceCts.Token)).Trim();
                return text.Contains("<p", StringComparison.OrdinalIgnoreCase) ? text : null;
            }
            catch
            {
                return (string?)null;
            }
        }).ToList();

        while (tasks.Count > 0)
        {
            var finished = await Task.WhenAny(tasks);
            tasks.Remove(finished);
            var hit = await finished;
            if (!string.IsNullOrEmpty(hit))
            {
                raceCts.Cancel();
                return hit;
            }
        }
        return null;
    }
}
