using System;
using System.Collections.Generic;
using System.Linq;
using System.Net.Http;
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
    private const double MaxDurationTolerance = 18.0;

    private static readonly HttpClient Http = new()
    {
        Timeout = TimeSpan.FromSeconds(15)
    };

    private static readonly JsonSerializerOptions JsonOpts = new()
    {
        PropertyNameCaseInsensitive = true
    };

    static LyricsFetcher()
    {
        Http.DefaultRequestHeaders.UserAgent.ParseAdd("AppleMusicLyricsTranslator/1.2");
    }

    public static async Task<FetchedLyrics?> FetchBestLyricsAsync(
        TrackInfo track,
        PreferredLyricsSource preferredSource,
        CancellationToken ct = default)
    {
        if (preferredSource == PreferredLyricsSource.NetEaseFirst)
        {
            var ne = await FetchFromNetEaseAsync(track, ct);
            if (ne is not null) return ne;
            return await FetchFromLrclibAsync(track, ct);
        }
        else
        {
            var lrc = await FetchFromLrclibAsync(track, ct);
            if (lrc is not null) return lrc;
            return await FetchFromNetEaseAsync(track, ct);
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

    // MARK: - LRCLIB

    private sealed class LrclibRecord
    {
        public int Id { get; set; }
        public string? Name { get; set; }
        public string? TrackName { get; set; }
        public string? ArtistName { get; set; }
        public string? AlbumName { get; set; }
        public double? Duration { get; set; }
        public string? PlainLyrics { get; set; }
        public string? SyncedLyrics { get; set; }
    }

    private static async Task<FetchedLyrics?> FetchFromLrclibAsync(TrackInfo track, CancellationToken ct)
    {
        var cleanTitle = LrcParser.NormalizeQuery(track.Name);
        var cleanArtist = LrcParser.NormalizeQuery(track.Artist);
        var cleanAlbum = LrcParser.NormalizeQuery(track.Album);

        if (track.Duration > 10 && !string.IsNullOrEmpty(cleanTitle) && !string.IsNullOrEmpty(cleanArtist))
        {
            var url = $"https://lrclib.net/api/get?track_name={Uri.EscapeDataString(cleanTitle)}" +
                      $"&artist_name={Uri.EscapeDataString(cleanArtist)}" +
                      $"&album_name={Uri.EscapeDataString(cleanAlbum)}" +
                      $"&duration={(int)Math.Round(track.Duration)}";
            var record = await FetchJsonAsync<LrclibRecord>(url, null, ct);
            if (record is not null)
            {
                var fetched = ConvertLrclibRecord(record);
                if (fetched is not null) return fetched;
            }
        }

        var candidates = await SearchLrclibAsync(cleanTitle, cleanArtist, null, ct);
        var best = PickBestLrclibRecord(candidates, track.Duration);
        if (best is not null)
        {
            var fetched = ConvertLrclibRecord(best);
            if (fetched is not null) return fetched;
        }

        var broad = await SearchLrclibAsync(null, null, $"{cleanTitle} {cleanArtist}", ct);
        var bestBroad = PickBestLrclibRecord(broad, track.Duration);
        return bestBroad is not null ? ConvertLrclibRecord(bestBroad) : null;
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

    private static LrclibRecord? PickBestLrclibRecord(List<LrclibRecord> records, double targetDuration)
    {
        var nonEmpty = records.Where(r => !string.IsNullOrWhiteSpace(r.SyncedLyrics) || !string.IsNullOrWhiteSpace(r.PlainLyrics)).ToList();
        if (nonEmpty.Count == 0) return null;

        List<LrclibRecord> pool;
        if (targetDuration > 10)
        {
            pool = nonEmpty.Where(r => !r.Duration.HasValue || r.Duration.Value <= 0 || Math.Abs(r.Duration.Value - targetDuration) <= MaxDurationTolerance).ToList();
            if (pool.Count == 0) return null;
        }
        else
        {
            pool = nonEmpty;
        }

        return pool
            .OrderByDescending(r => !string.IsNullOrWhiteSpace(r.SyncedLyrics))
            .ThenBy(r => Math.Abs((r.Duration ?? targetDuration) - targetDuration))
            .FirstOrDefault();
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

    private static async Task<FetchedLyrics?> FetchFromNetEaseAsync(TrackInfo track, CancellationToken ct)
    {
        var query = $"{LrcParser.NormalizeQuery(track.Name)} {LrcParser.NormalizeQuery(track.Artist)}".Trim();
        if (string.IsNullOrEmpty(query)) return null;

        var candidates = await SearchNetEaseSongsAsync(query, 8, ct);
        if (candidates.Count == 0) return null;

        List<NetEaseSearchResponse.SongItem> filtered;
        if (track.Duration > 10)
        {
            filtered = candidates.Where(s => !s.Duration.HasValue || s.Duration.Value <= 0 || Math.Abs(s.Duration.Value / 1000.0 - track.Duration) <= MaxDurationTolerance).ToList();
            if (filtered.Count == 0) return null;
        }
        else
        {
            filtered = candidates;
        }

        var sorted = filtered.OrderBy(s => Math.Abs((s.Duration ?? 0) / 1000.0 - track.Duration)).Take(3);
        foreach (var song in sorted)
        {
            var bundle = await FetchNetEaseLyricBundleAsync(song.Id, ct);
            if (bundle is null) continue;
            var parsed = LrcParser.Parse(bundle.RawLrc);
            if (parsed.Lines.Count == 0) continue;

            var merged = LrcParser.MergeAnnotations(parsed.Lines, bundle.TranslatedLrc, bundle.RomajiLrc);
            return new FetchedLyrics(
                bundle.RawLrc,
                bundle.TranslatedLrc,
                bundle.RomajiLrc,
                LyricsSource.NetEase,
                parsed.IsSynced,
                merged.HasTranslation,
                merged.Lines);
        }
        return null;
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

            output.Add(new LyricSearchCandidate
            {
                Id = $"netease-{song.Id}",
                Title = song.Name,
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

    private sealed class ItunesSearchResponse
    {
        public List<ItunesItem>? Results { get; set; }
        public sealed class ItunesItem
        {
            [JsonPropertyName("artworkUrl100")]
            public string? ArtworkUrl100 { get; set; }
        }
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
