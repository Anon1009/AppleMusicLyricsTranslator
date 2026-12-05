using System;
using System.Collections.Generic;
using System.Linq;
using System.Net.Http;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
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
    List<LyricLine> Lines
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

    private static readonly JsonSerializerOptions JsonOpts = new()
    {
        PropertyNameCaseInsensitive = true
    };

    static LyricsFetcher()
    {
        Http.DefaultRequestHeaders.UserAgent.ParseAdd("AppleMusicLyricsTranslator/1.2");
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

        public string OriginalTitle { get; }
        public string OriginalArtist { get; }
        public string OriginalAlbum { get; }
        public double Duration { get; }
        public List<string> ValidTitles { get; private set; }
        public List<string> ValidArtists { get; private set; }

        public TrackMatchContext(TrackInfo track)
        {
            OriginalTitle = track.Name;
            OriginalArtist = track.Artist;
            OriginalAlbum = track.Album;
            Duration = track.Duration;
            ValidTitles = Deduplicate(new[] { LrcParser.NormalizeQuery(track.Name), track.Name });
            ValidArtists = Deduplicate(new[] { LrcParser.NormalizeQuery(track.Artist), track.Artist });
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
            ValidTitles = Deduplicate(expanded);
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
            ValidArtists = Deduplicate(expanded);
        }

        private static List<string> Deduplicate(IEnumerable<string> items)
        {
            var seen = new HashSet<string>(StringComparer.Ordinal);
            var result = new List<string>();
            foreach (var item in items)
            {
                var trimmed = item.Trim();
                if (string.IsNullOrEmpty(trimmed)) continue;
                var key = NormalizeKey(trimmed);
                if (!string.IsNullOrEmpty(key) && seen.Add(key))
                {
                    result.Add(trimmed);
                }
            }
            return result;
        }

        public bool IsUnwantedVariant(string candidateTitle, IEnumerable<string> candidateArtists)
        {
            var origLower = $"{OriginalTitle} {OriginalAlbum}".ToLowerInvariant();
            var candLower = $"{candidateTitle} {string.Join(" ", candidateArtists)}".ToLowerInvariant();
            foreach (var token in UnwantedSubstrings)
            {
                if (candLower.Contains(token, StringComparison.Ordinal) && !origLower.Contains(token, StringComparison.Ordinal))
                {
                    return true;
                }
            }

            var origWords = WordTokens($"{OriginalTitle} {OriginalAlbum}");
            var candWords = WordTokens(candidateTitle);
            foreach (var word in UnwantedWords)
            {
                if (candWords.Contains(word) && !origWords.Contains(word))
                {
                    return true;
                }
            }
            return false;
        }

        public readonly record struct TitleMatchDetail(double Score, bool IsPrimaryMatch, bool MatchesOriginalDirectly);

        public TitleMatchDetail TitleMatchDetails(string title, IEnumerable<string>? aliases = null)
        {
            var primaryVariants = new List<string>();
            void AddVariants(List<string> target, string raw)
            {
                if (string.IsNullOrWhiteSpace(raw)) return;
                target.Add(raw);
                target.Add(LrcParser.NormalizeQuery(raw));
                target.AddRange(SplitBilingualSegments(raw));
            }

            AddVariants(primaryVariants, title);

            double primaryBest = 0.0;
            foreach (var cand in primaryVariants)
            {
                foreach (var valid in ValidTitles)
                {
                    primaryBest = Math.Max(primaryBest, SimilarityScore(cand, valid));
                    if (primaryBest >= 1.0) break;
                }
                if (primaryBest >= 1.0) break;
            }

            var origVariants = new List<string>();
            if (!string.IsNullOrWhiteSpace(OriginalTitle))
            {
                origVariants.Add(LrcParser.NormalizeQuery(OriginalTitle));
                origVariants.Add(OriginalTitle);
            }
            double directOrigBest = 0.0;
            foreach (var cand in primaryVariants)
            {
                foreach (var orig in origVariants)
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

            var aliasVariants = new List<string>();
            if (aliases is not null)
            {
                foreach (var al in aliases) AddVariants(aliasVariants, al);
            }

            double rawAliasBest = 0.0;
            foreach (var cand in aliasVariants)
            {
                foreach (var valid in ValidTitles)
                {
                    rawAliasBest = Math.Max(rawAliasBest, SimilarityScore(cand, valid));
                    if (rawAliasBest >= 1.0) break;
                }
                if (rawAliasBest >= 1.0) break;
            }

            bool origHasNonLatin = ContainsCjkOrKanaOrHangul(OriginalTitle);
            bool candHasNonLatin = ContainsCjkOrKanaOrHangul(title);
            double aliasWeight = (origHasNonLatin && !candHasNonLatin) ? 0.68 : 0.78;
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
            var origClean = LrcParser.NormalizeQuery(OriginalAlbum);
            if (string.IsNullOrWhiteSpace(origClean) || string.IsNullOrWhiteSpace(album)) return 0.0;
            var candClean = LrcParser.NormalizeQuery(album);
            return Math.Max(SimilarityScore(candClean, origClean), SimilarityScore(album, OriginalAlbum));
        }

        public double ArtistMatchScore(IEnumerable<string> artists)
        {
            if (ValidArtists.Count == 0) return 1.0;
            var list = artists.Where(a => !string.IsNullOrWhiteSpace(a)).ToList();
            var joined = string.Join(" ", list);
            list.Add(joined);

            double best = 0.0;
            foreach (var cand in list)
            {
                foreach (var valid in ValidArtists)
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
        {
            var ka = NormalizeKey(a);
            var kb = NormalizeKey(b);
            if (string.IsNullOrEmpty(ka) || string.IsNullOrEmpty(kb)) return 0.0;
            if (ka == kb) return 1.0;

            int shorter = Math.Min(ka.Length, kb.Length);
            int longer = Math.Max(ka.Length, kb.Length);
            bool hasNonLatin = ContainsCjkOrKanaOrHangul(ka) || ContainsCjkOrKanaOrHangul(kb);

            int minSubLen = hasNonLatin ? 2 : 4;
            if (shorter >= minSubLen && (ka.Contains(kb, StringComparison.Ordinal) || kb.Contains(ka, StringComparison.Ordinal)))
            {
                double ratio = (double)shorter / longer;
                return 0.72 + 0.23 * ratio;
            }

            var ta = WordTokens(a);
            var tb = WordTokens(b);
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
        CancellationToken ct = default)
    {
        var ctx = new TrackMatchContext(track);

        if (!string.IsNullOrWhiteSpace(ctx.OriginalArtist))
        {
            var artistAliases = await FetchNetEaseArtistAliasesAsync(LrcParser.NormalizeQuery(ctx.OriginalArtist), ct);
            ctx.AddArtists(artistAliases);
        }

        if (preferredSource == PreferredLyricsSource.NetEaseFirst)
        {
            var direct = await FetchFromNetEaseAsync(ctx, null, ct);
            if (direct is not null) return direct;

            var itunes = await ResolveAliasesViaItunesAsync(ctx, ct);
            if (itunes.Titles.Count > 0 || itunes.Artists.Count > 0)
            {
                ctx.AddTitles(itunes.Titles);
                ctx.AddArtists(itunes.Artists);
                var resolvedNe = await FetchFromNetEaseAsync(ctx, itunes.Queries, ct);
                if (resolvedNe is not null) return resolvedNe;
            }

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
                }
            }

            if (providerConfig is not null)
            {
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
                }
            }

            return lrcCandidate?.Fetched;
        }
        else
        {
            var lrcDirect = await FetchBestLrclibMatchAsync(ctx, ct);
            if (lrcDirect is not null) return lrcDirect.Value.Fetched;

            var neDirect = await FetchFromNetEaseAsync(ctx, null, ct);
            if (neDirect is not null) return neDirect;

            var itunes = await ResolveAliasesViaItunesAsync(ctx, ct);
            if (itunes.Titles.Count > 0 || itunes.Artists.Count > 0)
            {
                ctx.AddTitles(itunes.Titles);
                ctx.AddArtists(itunes.Artists);
                var lrcResolved = await FetchBestLrclibMatchAsync(ctx, ct);
                if (lrcResolved is not null) return lrcResolved.Value.Fetched;
                var neResolved = await FetchFromNetEaseAsync(ctx, itunes.Queries, ct);
                if (neResolved is not null) return neResolved;
            }

            if (providerConfig is not null)
            {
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
                    var lrcLlm = await FetchBestLrclibMatchAsync(ctx, ct);
                    if (lrcLlm is not null) return lrcLlm.Value.Fetched;
                }
            }

            return null;
        }
    }

    public static async Task<List<LyricSearchCandidate>> SearchCandidatesAsync(string query, CancellationToken ct = default)
    {
        var neTask = SearchNetEaseCandidatesAsync(query, ct);
        var lrcTask = SearchLrclibAsync(null, null, query, ct);
        await Task.WhenAll(neTask, lrcTask);

        var results = new List<LyricSearchCandidate>(neTask.Result);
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

        foreach (var country in storefronts)
        {
            var url = $"https://itunes.apple.com/search?term={Uri.EscapeDataString(term)}&entity=song&limit=10&country={country}";
            var resp = await FetchJsonAsync<ItunesSearchResponse>(url, null, ct);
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

                bool titleChanged = TrackMatchContext.NormalizeKey(resolvedTitle) != TrackMatchContext.NormalizeKey(cleanTitle);
                bool artistChanged = TrackMatchContext.NormalizeKey(resolvedArtist) != TrackMatchContext.NormalizeKey(cleanArtist);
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
        public sealed class LyricBlock
        {
            public string? Lyric { get; set; }
        }
    }

    private sealed record NetEaseLyricBundle(string RawLrc, string? TranslatedLrc, string? RomajiLrc);

    private static async Task<List<string>> FetchNetEaseArtistAliasesAsync(string artist, CancellationToken ct)
    {
        var trimmed = artist.Trim();
        if (string.IsNullOrEmpty(trimmed)) return new List<string>();

        var url = $"https://music.163.com/api/search/get?s={Uri.EscapeDataString(trimmed)}&type=100&limit=3";
        var res = await FetchJsonAsync<NetEaseArtistSearchResponse>(url, "Mozilla/5.0", ct);
        var artists = res?.Result?.Artists;
        if (artists is null || artists.Count == 0) return new List<string>();

        var targetKey = TrackMatchContext.NormalizeKey(trimmed);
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
                return names;
            }
        }
        return new List<string>();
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

            var merged = LrcParser.MergeAnnotations(parsed.Lines, bundle.TranslatedLrc, bundle.RomajiLrc);
            var fetched = new FetchedLyrics(
                bundle.RawLrc,
                bundle.TranslatedLrc,
                bundle.RomajiLrc,
                LyricsSource.NetEase,
                parsed.IsSynced,
                merged.HasTranslation,
                merged.Lines);

            if (fetched.IsSynced && fetched.HasBuiltInTranslation) return fetched;
            if (fetched.IsSynced && bestSyncedWithoutTrans is null) bestSyncedWithoutTrans = fetched;
            else bestPlain ??= fetched;
        }

        return bestSyncedWithoutTrans ?? bestPlain;
    }

    private static async Task<List<LyricSearchCandidate>> SearchNetEaseCandidatesAsync(string query, CancellationToken ct)
    {
        var songs = await SearchNetEaseSongsAsync(query, 6, ct);
        var output = new List<LyricSearchCandidate>();
        foreach (var song in songs)
        {
            var bundle = await FetchNetEaseLyricBundleAsync(song.Id, ct);
            if (bundle is null) continue;
            var parsed = LrcParser.Parse(bundle.RawLrc);
            if (parsed.Lines.Count == 0) continue;
            var merged = LrcParser.MergeAnnotations(parsed.Lines, bundle.TranslatedLrc, bundle.RomajiLrc);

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
                RomajiRawText = bundle.RomajiLrc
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
        var url = $"https://music.163.com/api/song/lyric?id={songId}&lv=1&tv=1&rv=1";
        var res = await FetchJsonAsync<NetEaseLyricResponse>(url, "Mozilla/5.0", ct);
        var raw = res?.Lrc?.Lyric?.Trim() ?? "";
        if (string.IsNullOrEmpty(raw)) return null;

        var trans = res?.Tlyric?.Lyric?.Trim();
        var roma = res?.Romalrc?.Lyric?.Trim();
        return new NetEaseLyricBundle(
            raw,
            string.IsNullOrEmpty(trans) ? null : trans,
            string.IsNullOrEmpty(roma) ? null : roma);
    }

    private static async Task<T?> FetchJsonAsync<T>(string url, string? userAgentOverride, CancellationToken ct)
    {
        try
        {
            using var req = new HttpRequestMessage(HttpMethod.Get, url);
            if (!string.IsNullOrEmpty(userAgentOverride))
            {
                req.Headers.UserAgent.Clear();
                req.Headers.UserAgent.ParseAdd(userAgentOverride);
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
}
