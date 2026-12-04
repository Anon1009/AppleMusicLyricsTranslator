using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.Linq;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace AppleMusicLyricsTranslator;

public sealed class LyricsCache
{
    public static LyricsCache Shared { get; } = new();

    private readonly string _cacheDir;
    private readonly string _prefsDir;
    private readonly object _lock = new();

    private static readonly JsonSerializerOptions JsonOpts = new()
    {
        Converters = { new JsonStringEnumConverter() }
    };

    private LyricsCache()
    {
        var root = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "AppleMusicLyricsTranslator");
        _cacheDir = Path.Combine(root, "cache");
        _prefsDir = Path.Combine(root, "prefs");
        Directory.CreateDirectory(_cacheDir);
        Directory.CreateDirectory(_prefsDir);
    }

    public string HashText(string text)
    {
        var bytes = SHA256.HashData(Encoding.UTF8.GetBytes(text));
        return Convert.ToHexString(bytes).ToLowerInvariant();
    }

    private string CacheFilePath(string trackKey, string rawHash) =>
        Path.Combine(_cacheDir, $"{HashText($"{trackKey}|{rawHash}")}.json");

    private string PrefsFilePath(string trackKey) =>
        Path.Combine(_prefsDir, $"{HashText(trackKey)}.json");

    public CachedTrackLyrics? Load(string trackKey, string rawHash)
    {
        lock (_lock)
        {
            var path = CacheFilePath(trackKey, rawHash);
            if (!File.Exists(path)) return null;
            try
            {
                return JsonSerializer.Deserialize<CachedTrackLyrics>(File.ReadAllText(path), JsonOpts);
            }
            catch
            {
                return null;
            }
        }
    }

    public void Save(CachedTrackLyrics entry)
    {
        lock (_lock)
        {
            try
            {
                var path = CacheFilePath(entry.TrackKey, entry.RawLyricsHash);
                File.WriteAllText(path, JsonSerializer.Serialize(entry, JsonOpts));
            }
            catch
            {
                // Ignore
            }
        }
    }

    public TrackPreferences LoadTrackPreferences(string trackKey)
    {
        lock (_lock)
        {
            var path = PrefsFilePath(trackKey);
            if (!File.Exists(path)) return new TrackPreferences();
            try
            {
                return JsonSerializer.Deserialize<TrackPreferences>(File.ReadAllText(path), JsonOpts)
                       ?? new TrackPreferences();
            }
            catch
            {
                return new TrackPreferences();
            }
        }
    }

    public void SaveTrackPreferences(TrackPreferences prefs, string trackKey)
    {
        lock (_lock)
        {
            var path = PrefsFilePath(trackKey);
            try
            {
                bool isEmpty = Math.Abs(prefs.TimeOffset) < 0.001 && string.IsNullOrEmpty(prefs.ManualRawLyrics);
                if (isEmpty)
                {
                    if (File.Exists(path)) File.Delete(path);
                    return;
                }
                File.WriteAllText(path, JsonSerializer.Serialize(prefs, JsonOpts));
            }
            catch
            {
                // Ignore
            }
        }
    }

    public void ClearAll()
    {
        lock (_lock)
        {
            try
            {
                foreach (var f in Directory.GetFiles(_cacheDir))
                {
                    File.Delete(f);
                }
            }
            catch
            {
                // Ignore
            }
        }
    }

    public (int Count, long Bytes) GetStats()
    {
        lock (_lock)
        {
            try
            {
                var files = Directory.GetFiles(_cacheDir);
                long total = files.Sum(f => new FileInfo(f).Length);
                return (files.Length, total);
            }
            catch
            {
                return (0, 0);
            }
        }
    }
}

public static class LyricsTranslator
{
    public sealed record ProviderConfig(
        LLMProviderPreset Preset,
        string BaseUrl,
        string Model,
        string ApiKey
    );

    private sealed class TranslatedItem
    {
        [JsonPropertyName("i")]
        public int I { get; set; }
        [JsonPropertyName("zh")]
        public string? Zh { get; set; }
        [JsonPropertyName("kana")]
        public string? Kana { get; set; }
        [JsonPropertyName("romaji")]
        public string? Romaji { get; set; }
    }

    private static readonly HttpClient Http = new()
    {
        Timeout = TimeSpan.FromSeconds(75)
    };

    private static readonly JsonSerializerOptions JsonOpts = new()
    {
        PropertyNameCaseInsensitive = true
    };

    public static async Task<List<LyricLine>> TranslateLinesAsync(
        List<LyricLine> lines,
        string trackTitle,
        string artist,
        SongLanguage language,
        int priorityLineIndex,
        ProviderConfig config,
        Action<string> onProgress,
        Action<List<LyricLine>> onPartialUpdate,
        CancellationToken ct)
    {
        if (config.Preset.RequiresApiKey() && string.IsNullOrWhiteSpace(config.ApiKey))
        {
            throw new InvalidOperationException("请先在设置中填写 API Key");
        }

        var result = lines.Select(l => l.Clone()).ToList();
        const int chunkSize = 25;
        int totalChunks = Math.Max(1, (int)Math.Ceiling((double)lines.Count / chunkSize));

        int clampedPriority = Math.Clamp(priorityLineIndex, 0, Math.Max(0, lines.Count - 1));
        int startChunk = Math.Min(totalChunks - 1, clampedPriority / chunkSize);
        var orderedChunks = Enumerable.Range(startChunk, totalChunks - startChunk)
            .Concat(Enumerable.Range(0, startChunk))
            .ToList();

        for (int step = 0; step < orderedChunks.Count; step++)
        {
            ct.ThrowIfCancellationRequested();
            int chunkIndex = orderedChunks[step];
            int start = chunkIndex * chunkSize;
            int count = Math.Min(chunkSize, lines.Count - start);
            var slice = lines.GetRange(start, count);

            onProgress(totalChunks > 1 ? $"AI 翻译中 ({step + 1}/{totalChunks})…" : "AI 翻译中…");

            var items = await TranslateBatchAsync(slice, trackTitle, artist, language, config, ct);
            var lookup = new Dictionary<int, TranslatedItem>();
            foreach (var item in items) lookup[item.I] = item;

            for (int idx = start; idx < start + count; idx++)
            {
                if (lookup.TryGetValue(result[idx].Id, out var t))
                {
                    if (!string.IsNullOrWhiteSpace(t.Zh)) result[idx].Translation = t.Zh.Trim();
                    if (!string.IsNullOrWhiteSpace(t.Kana)) result[idx].Kana = t.Kana.Trim();
                    if (!string.IsNullOrWhiteSpace(t.Romaji)) result[idx].Romaji = t.Romaji.Trim();
                }
            }

            onPartialUpdate(result.Select(l => l.Clone()).ToList());
        }

        return result;
    }

    public static async Task<string> TestConnectionAsync(ProviderConfig config, CancellationToken ct = default)
    {
        if (config.Preset.RequiresApiKey() && string.IsNullOrWhiteSpace(config.ApiKey))
        {
            throw new InvalidOperationException("请先在设置中填写 API Key");
        }
        var sample = new List<LyricLine> { new() { Id = 0, Time = 0, Original = "夜に駆ける" } };
        var sw = Stopwatch.StartNew();
        var items = await TranslateBatchAsync(sample, "Test", "YOASOBI", SongLanguage.Japanese, config, ct);
        sw.Stop();
        var first = items.FirstOrDefault();
        return first is not null
            ? $"连接成功 ({sw.ElapsedMilliseconds}ms)：{first.Zh} [{first.Kana}]"
            : $"连接成功 ({sw.ElapsedMilliseconds}ms)";
    }

    private sealed class NativeAliasResponse
    {
        public List<string>? Titles { get; set; }
        public List<string>? Artists { get; set; }
    }

    public static async Task<(List<string> Titles, List<string> Artists)> ResolveNativeAliasesAsync(
        string trackTitle,
        string artist,
        ProviderConfig config,
        CancellationToken ct = default)
    {
        if (config.Preset.RequiresApiKey() && string.IsNullOrWhiteSpace(config.ApiKey))
        {
            return (new List<string>(), new List<string>());
        }

        const string systemPrompt = """
            你是一位精通中日韩欧美流行音乐曲库的元数据专家。
            用户提供在 Apple Music/Spotify 中显示的歌名与歌手（可能是英文译名或罗马音），请推断该歌曲在原发行语种（日文/韩文/中文）以及网易云音乐中可能使用的官方歌名与歌手名。
            严格只输出一个 JSON 对象，不要包含任何解释：
            {"titles": ["原语种官方歌名", "常见中文译名(如有)"], "artists": ["原语种歌手名"]}
            若不确定或本身已是原语种英文歌，请返回空数组 {"titles": [], "artists": []}，切勿胡编。
            """;

        var userPrompt = $"歌名：{trackTitle}\n歌手：{artist}";

        try
        {
            string rawText = config.Preset switch
            {
                LLMProviderPreset.Gemini => await CallGeminiAsync(systemPrompt, userPrompt, config, ct),
                LLMProviderPreset.Ollama => await CallOllamaAsync(systemPrompt, userPrompt, config, ct),
                _ => await CallOpenAICompatibleAsync(systemPrompt, userPrompt, config, ct)
            };

            var cleaned = ExtractJsonObjectString(rawText);
            var parsed = JsonSerializer.Deserialize<NativeAliasResponse>(cleaned, JsonOpts);
            var titles = (parsed?.Titles ?? new List<string>())
                .Select(t => t.Trim())
                .Where(t => !string.IsNullOrEmpty(t))
                .ToList();
            var artists = (parsed?.Artists ?? new List<string>())
                .Select(a => a.Trim())
                .Where(a => !string.IsNullOrEmpty(a))
                .ToList();
            return (titles, artists);
        }
        catch
        {
            return (new List<string>(), new List<string>());
        }
    }

    private static string ExtractJsonObjectString(string raw)
    {
        var s = raw.Trim();
        if (s.StartsWith("```", StringComparison.Ordinal))
        {
            var firstNl = s.IndexOf('\n');
            if (firstNl >= 0) s = s[(firstNl + 1)..];
            var lastFence = s.LastIndexOf("```", StringComparison.Ordinal);
            if (lastFence >= 0) s = s[..lastFence];
            s = s.Trim();
        }
        var start = s.IndexOf('{');
        var end = s.LastIndexOf('}');
        if (start >= 0 && end >= start) return s[start..(end + 1)];
        return s;
    }

    private static async Task<List<TranslatedItem>> TranslateBatchAsync(
        List<LyricLine> lines,
        string trackTitle,
        string artist,
        SongLanguage language,
        ProviderConfig config,
        CancellationToken ct)
    {
        var numberedLines = string.Join("\n", lines.Select(l => $"{l.Id}: {l.Original}"));

        var systemPrompt = language == SongLanguage.Japanese
            ? """
              你是一位精通日语歌曲歌词意译与日汉语言学的专业翻译。
              请将给定的歌词逐行处理，并严格只输出一个 JSON 数组（不要输出任何解释或多余文本），每个元素格式如下：
              {"i": 行号整数, "zh": "自然流畅的简体中文歌词翻译", "kana": "汉字注音版原文（仅在汉字词后用括号标假名，如 交差点(こうさてん)の真(ま)ん中(なか)；纯假名或英文保持原样）", "romaji": "该行日语的平文式罗马音"}
              要求：
              1. 保持每行与原歌词的对应关系，不可合并或遗漏行号 i。
              2. 中文翻译需符合歌曲意境与中文歌词节奏，信达雅，避免机翻腔。
              3. 若某行本身是纯英文、音效词或人名，zh 可保留或给出恰当译法，kana 与 romaji 合理填写。
              4. 输出必须是合法的 JSON 数组。
              """
            : """
              你是一位精通多语种（英语、韩语、法语、西班牙语等）歌曲歌词意译的专业翻译。
              请将给定的歌词逐行翻译为自然流畅的简体中文，并严格只输出一个 JSON 数组（不要输出任何解释或多余文本），每个元素格式如下：
              {"i": 行号整数, "zh": "自然流畅的简体中文歌词翻译"}
              要求：
              1. 保持每行与原歌词的对应关系，不可合并或遗漏行号 i。
              2. 中文翻译需符合歌曲意境、押韵与节奏感，信达雅，避免生硬机翻腔。
              3. 若某行本身已是简体中文、纯语气词或人名，zh 保留原意或简洁处理。
              4. 输出必须是合法的 JSON 数组。
              """;

        var userPrompt = $"歌曲：{trackTitle} - {artist}\n语种：{language.ToDisplayName()}\n歌词列表：\n{numberedLines}";

        string rawText = config.Preset switch
        {
            LLMProviderPreset.Gemini => await CallGeminiAsync(systemPrompt, userPrompt, config, ct),
            LLMProviderPreset.Ollama => await CallOllamaAsync(systemPrompt, userPrompt, config, ct),
            _ => await CallOpenAICompatibleAsync(systemPrompt, userPrompt, config, ct)
        };

        var cleaned = ExtractJsonArrayString(rawText);
        var items = JsonSerializer.Deserialize<List<TranslatedItem>>(cleaned, JsonOpts);
        return items ?? throw new InvalidOperationException("解析模型返回的 JSON 失败");
    }

    private static async Task<string> CallGeminiAsync(string systemPrompt, string userPrompt, ProviderConfig config, CancellationToken ct)
    {
        var baseUrl = config.BaseUrl.Trim().TrimEnd('/');
        var model = config.Model.Trim();
        var url = $"{baseUrl}/models/{model}:generateContent?key={Uri.EscapeDataString(config.ApiKey.Trim())}";

        var payload = new
        {
            systemInstruction = new { parts = new[] { new { text = systemPrompt } } },
            contents = new[] { new { role = "user", parts = new[] { new { text = userPrompt } } } },
            generationConfig = new { temperature = 0.2, responseMimeType = "application/json" }
        };

        using var req = new HttpRequestMessage(HttpMethod.Post, url)
        {
            Content = new StringContent(JsonSerializer.Serialize(payload), Encoding.UTF8, "application/json")
        };
        using var resp = await Http.SendAsync(req, ct);
        var body = await resp.Content.ReadAsStringAsync(ct);
        if (!resp.IsSuccessStatusCode) throw new InvalidOperationException($"HTTP {(int)resp.StatusCode}: {body[..Math.Min(160, body.Length)]}");

        using var doc = JsonDocument.Parse(body);
        var text = doc.RootElement
            .GetProperty("candidates")[0]
            .GetProperty("content")
            .GetProperty("parts")[0]
            .GetProperty("text").GetString();

        if (string.IsNullOrWhiteSpace(text)) throw new InvalidOperationException("模型返回为空");
        return text;
    }

    private static async Task<string> CallOpenAICompatibleAsync(string systemPrompt, string userPrompt, ProviderConfig config, CancellationToken ct)
    {
        var baseUrl = config.BaseUrl.Trim().TrimEnd('/');
        var endpoint = baseUrl.EndsWith("/chat/completions", StringComparison.OrdinalIgnoreCase)
            ? baseUrl
            : $"{baseUrl}/chat/completions";

        var payload = new
        {
            model = config.Model.Trim(),
            temperature = 0.2,
            messages = new[]
            {
                new { role = "system", content = systemPrompt },
                new { role = "user", content = userPrompt }
            }
        };

        using var req = new HttpRequestMessage(HttpMethod.Post, endpoint)
        {
            Content = new StringContent(JsonSerializer.Serialize(payload), Encoding.UTF8, "application/json")
        };
        req.Headers.Authorization = new AuthenticationHeaderValue("Bearer", config.ApiKey.Trim());

        using var resp = await Http.SendAsync(req, ct);
        var body = await resp.Content.ReadAsStringAsync(ct);
        if (!resp.IsSuccessStatusCode) throw new InvalidOperationException($"HTTP {(int)resp.StatusCode}: {body[..Math.Min(160, body.Length)]}");

        using var doc = JsonDocument.Parse(body);
        var text = doc.RootElement
            .GetProperty("choices")[0]
            .GetProperty("message")
            .GetProperty("content").GetString();

        if (string.IsNullOrWhiteSpace(text)) throw new InvalidOperationException("模型返回为空");
        return text;
    }

    private static async Task<string> CallOllamaAsync(string systemPrompt, string userPrompt, ProviderConfig config, CancellationToken ct)
    {
        var baseUrl = config.BaseUrl.Trim().TrimEnd('/');
        var url = $"{baseUrl}/api/chat";

        var payload = new
        {
            model = config.Model.Trim(),
            stream = false,
            format = "json",
            messages = new[]
            {
                new { role = "system", content = systemPrompt },
                new { role = "user", content = userPrompt }
            }
        };

        using var req = new HttpRequestMessage(HttpMethod.Post, url)
        {
            Content = new StringContent(JsonSerializer.Serialize(payload), Encoding.UTF8, "application/json")
        };
        using var resp = await Http.SendAsync(req, ct);
        var body = await resp.Content.ReadAsStringAsync(ct);
        if (!resp.IsSuccessStatusCode) throw new InvalidOperationException($"HTTP {(int)resp.StatusCode}: {body[..Math.Min(160, body.Length)]}");

        using var doc = JsonDocument.Parse(body);
        var text = doc.RootElement
            .GetProperty("message")
            .GetProperty("content").GetString();

        if (string.IsNullOrWhiteSpace(text)) throw new InvalidOperationException("模型返回为空");
        return text;
    }

    private static string ExtractJsonArrayString(string raw)
    {
        var s = raw.Trim();
        if (s.StartsWith("```", StringComparison.Ordinal))
        {
            var firstNl = s.IndexOf('\n');
            if (firstNl >= 0) s = s[(firstNl + 1)..];
            var lastFence = s.LastIndexOf("```", StringComparison.Ordinal);
            if (lastFence >= 0) s = s[..lastFence];
            s = s.Trim();
        }
        var start = s.IndexOf('[');
        var end = s.LastIndexOf(']');
        if (start >= 0 && end >= start) return s[start..(end + 1)];
        return s;
    }
}
