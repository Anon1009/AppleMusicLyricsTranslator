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

    private const int MaxMemLyricsCount = 32;
    private const int MaxMemPrefsCount = 64;

    private readonly string _cacheDir;
    private readonly string _prefsDir;
    private readonly object _lock = new();
    private readonly Dictionary<string, CachedTrackLyrics> _memLyrics = new(StringComparer.Ordinal);
    private readonly Queue<string> _memLyricsOrder = new();
    private readonly Dictionary<string, TrackPreferences> _memPrefs = new(StringComparer.Ordinal);
    private readonly Queue<string> _memPrefsOrder = new();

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

    private string CacheKey(string trackKey, string rawHash) =>
        HashText($"{trackKey}|{rawHash}");

    private string CacheFilePathByKey(string key) =>
        Path.Combine(_cacheDir, $"{key}.json");

    private string PrefsFilePathByKey(string key) =>
        Path.Combine(_prefsDir, $"{key}.json");

    private static CachedTrackLyrics CloneEntry(CachedTrackLyrics src) => new()
    {
        TrackKey = src.TrackKey,
        RawLyricsHash = src.RawLyricsHash,
        Source = src.Source,
        IsSynced = src.IsSynced,
        Language = src.Language,
        Lines = src.Lines.Select(l => l.Clone()).ToList(),
        UpdatedAt = src.UpdatedAt
    };

    private static TrackPreferences ClonePrefs(TrackPreferences src) => new()
    {
        TimeOffset = src.TimeOffset,
        ManualRawLyrics = src.ManualRawLyrics,
        ManualTranslatedLyrics = src.ManualTranslatedLyrics,
        ManualRomajiLyrics = src.ManualRomajiLyrics,
        ManualYrcLyrics = src.ManualYrcLyrics,
        ManualSource = src.ManualSource
    };

    private void RememberLyricsLocked(string key, CachedTrackLyrics entry)
    {
        if (!_memLyrics.ContainsKey(key))
        {
            if (_memLyricsOrder.Count >= MaxMemLyricsCount)
            {
                var evicted = _memLyricsOrder.Dequeue();
                _memLyrics.Remove(evicted);
            }
            _memLyricsOrder.Enqueue(key);
        }
        _memLyrics[key] = CloneEntry(entry);
    }

    private void RememberPrefsLocked(string key, TrackPreferences prefs)
    {
        if (!_memPrefs.ContainsKey(key))
        {
            if (_memPrefsOrder.Count >= MaxMemPrefsCount)
            {
                var evicted = _memPrefsOrder.Dequeue();
                _memPrefs.Remove(evicted);
            }
            _memPrefsOrder.Enqueue(key);
        }
        _memPrefs[key] = ClonePrefs(prefs);
    }

    public CachedTrackLyrics? Load(string trackKey, string rawHash)
    {
        lock (_lock)
        {
            var key = CacheKey(trackKey, rawHash);
            if (_memLyrics.TryGetValue(key, out var hit))
            {
                return CloneEntry(hit);
            }
            var path = CacheFilePathByKey(key);
            if (!File.Exists(path)) return null;
            try
            {
                var decoded = JsonSerializer.Deserialize<CachedTrackLyrics>(File.ReadAllText(path), JsonOpts);
                if (decoded is not null)
                {
                    RememberLyricsLocked(key, decoded);
                    return CloneEntry(decoded);
                }
                return null;
            }
            catch
            {
                return null;
            }
        }
    }

    private static void WriteFileAtomically(string path, string content)
    {
        var tmpPath = $"{path}.{Guid.NewGuid():N}.tmp";
        try
        {
            File.WriteAllText(tmpPath, content);
            File.Move(tmpPath, path, overwrite: true);
        }
        finally
        {
            if (File.Exists(tmpPath))
            {
                try { File.Delete(tmpPath); } catch { }
            }
        }
    }

    public void Save(CachedTrackLyrics entry)
    {
        lock (_lock)
        {
            var key = CacheKey(entry.TrackKey, entry.RawLyricsHash);
            RememberLyricsLocked(key, entry);
            try
            {
                var path = CacheFilePathByKey(key);
                WriteFileAtomically(path, JsonSerializer.Serialize(entry, JsonOpts));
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
            var key = HashText(trackKey);
            if (_memPrefs.TryGetValue(key, out var hit))
            {
                return ClonePrefs(hit);
            }
            var path = PrefsFilePathByKey(key);
            if (!File.Exists(path))
            {
                var empty = new TrackPreferences();
                RememberPrefsLocked(key, empty);
                return empty;
            }
            try
            {
                var prefs = JsonSerializer.Deserialize<TrackPreferences>(File.ReadAllText(path), JsonOpts)
                            ?? new TrackPreferences();
                RememberPrefsLocked(key, prefs);
                return ClonePrefs(prefs);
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
            var key = HashText(trackKey);
            RememberPrefsLocked(key, prefs);
            var path = PrefsFilePathByKey(key);
            try
            {
                bool isEmpty = Math.Abs(prefs.TimeOffset) < 0.001 && string.IsNullOrEmpty(prefs.ManualRawLyrics);
                if (isEmpty)
                {
                    if (File.Exists(path)) File.Delete(path);
                    return;
                }
                WriteFileAtomically(path, JsonSerializer.Serialize(prefs, JsonOpts));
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
            _memLyrics.Clear();
            _memLyricsOrder.Clear();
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

    private sealed class ApiHttpException : InvalidOperationException
    {
        public int StatusCode { get; }
        public ApiHttpException(int statusCode, string message) : base(message)
        {
            StatusCode = statusCode;
        }
    }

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

    private sealed class IncrementalTranslatedItemScanner
    {
        private readonly List<byte> _buffer = new();
        private int _cursor;
        private bool _inString;
        private bool _escaped;
        private int? _lastOpenBrace;

        public List<TranslatedItem> Feed(string delta)
        {
            var extracted = new List<TranslatedItem>();
            if (string.IsNullOrEmpty(delta)) return extracted;

            _buffer.AddRange(Encoding.UTF8.GetBytes(delta));
            int count = _buffer.Count;

            while (_cursor < count)
            {
                byte b = _buffer[_cursor];
                if (_inString)
                {
                    if (_escaped)
                    {
                        _escaped = false;
                    }
                    else if (b == (byte)'\\')
                    {
                        _escaped = true;
                    }
                    else if (b == (byte)'"')
                    {
                        _inString = false;
                    }
                }
                else
                {
                    if (b == (byte)'"')
                    {
                        _inString = true;
                    }
                    else if (b == (byte)'{')
                    {
                        // TranslatedItem has only flat scalar fields, so the most recent `{` always starts a candidate item
                        _lastOpenBrace = _cursor;
                    }
                    else if (b == (byte)'}')
                    {
                        if (_lastOpenBrace.HasValue)
                        {
                            int objStart = _lastOpenBrace.Value;
                            int len = _cursor - objStart + 1;
                            var slice = _buffer.GetRange(objStart, len).ToArray();
                            try
                            {
                                var item = JsonSerializer.Deserialize<TranslatedItem>(slice, JsonOpts);
                                if (item is not null &&
                                    (!string.IsNullOrWhiteSpace(item.Zh) ||
                                     !string.IsNullOrWhiteSpace(item.Kana) ||
                                     !string.IsNullOrWhiteSpace(item.Romaji)))
                                {
                                    extracted.Add(item);
                                }
                            }
                            catch
                            {
                                // Skip malformed item
                            }
                            _lastOpenBrace = null;
                        }
                    }
                }
                _cursor++;
            }

            if (_lastOpenBrace.HasValue)
            {
                int openStart = _lastOpenBrace.Value;
                if (openStart > 4096)
                {
                    _buffer.RemoveRange(0, openStart);
                    _cursor -= openStart;
                    _lastOpenBrace = 0;
                }
            }
            else if (_cursor > 0)
            {
                _buffer.Clear();
                _cursor = 0;
            }

            return extracted;
        }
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

            onProgress(totalChunks > 1 ? $"AI 流式翻译中 ({step + 1}/{totalChunks})…" : "AI 流式翻译中…");

            var streamLookup = new Dictionary<int, TranslatedItem>();
            long lastEmitTicks = 0;

            var items = await TranslateBatchAsync(
                slice,
                trackTitle,
                artist,
                language,
                config,
                ct,
                newItems =>
                {
                    foreach (var it in newItems) streamLookup[it.I] = it;
                    long now = Stopwatch.GetTimestamp();
                    if ((now - lastEmitTicks) / (double)Stopwatch.Frequency < 0.075) return;
                    lastEmitTicks = now;
                    ApplyLookup(streamLookup, result, start, count);
                    onPartialUpdate(result.Select(l => l.Clone()).ToList());
                });

            foreach (var item in items) streamLookup[item.I] = item;
            ApplyLookup(streamLookup, result, start, count);
            onPartialUpdate(result.Select(l => l.Clone()).ToList());
        }

        return result;
    }

    private static void ApplyLookup(Dictionary<int, TranslatedItem> lookup, List<LyricLine> lines, int start, int count)
    {
        for (int idx = start; idx < start + count; idx++)
        {
            if (lookup.TryGetValue(lines[idx].Id, out var t))
            {
                if (!string.IsNullOrWhiteSpace(t.Zh)) lines[idx].Translation = t.Zh.Trim();
                if (!string.IsNullOrWhiteSpace(t.Kana)) lines[idx].Kana = t.Kana.Trim();
                if (!string.IsNullOrWhiteSpace(t.Romaji)) lines[idx].Romaji = t.Romaji.Trim();
            }
        }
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
        CancellationToken ct,
        Action<List<TranslatedItem>>? onIncrementalItems = null)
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

        var scanner = new IncrementalTranslatedItemScanner();
        var streamedItems = new List<TranslatedItem>();
        void HandleDelta(string delta)
        {
            if (onIncrementalItems is null) return;
            var found = scanner.Feed(delta);
            if (found.Count > 0)
            {
                streamedItems.AddRange(found);
                onIncrementalItems(found);
            }
        }

        string rawText;
        if (onIncrementalItems is not null)
        {
            try
            {
                rawText = config.Preset switch
                {
                    LLMProviderPreset.Gemini => await CallGeminiStreamingAsync(systemPrompt, userPrompt, config, HandleDelta, ct),
                    LLMProviderPreset.Ollama => await CallOllamaStreamingAsync(systemPrompt, userPrompt, config, HandleDelta, ct),
                    _ => await CallOpenAICompatibleStreamingAsync(systemPrompt, userPrompt, config, HandleDelta, ct)
                };
            }
            catch (Exception ex) when (
                !ct.IsCancellationRequested &&
                streamedItems.Count == 0 &&
                ex is not OperationCanceledException &&
                ex is not ApiHttpException { StatusCode: 401 or 403 or 429 })
            {
                // Graceful fallback to non-streaming endpoint when a proxy/gateway doesn't support SSE
                rawText = config.Preset switch
                {
                    LLMProviderPreset.Gemini => await CallGeminiAsync(systemPrompt, userPrompt, config, ct),
                    LLMProviderPreset.Ollama => await CallOllamaAsync(systemPrompt, userPrompt, config, ct),
                    _ => await CallOpenAICompatibleAsync(systemPrompt, userPrompt, config, ct)
                };
            }
        }
        else
        {
            rawText = config.Preset switch
            {
                LLMProviderPreset.Gemini => await CallGeminiAsync(systemPrompt, userPrompt, config, ct),
                LLMProviderPreset.Ollama => await CallOllamaAsync(systemPrompt, userPrompt, config, ct),
                _ => await CallOpenAICompatibleAsync(systemPrompt, userPrompt, config, ct)
            };
        }

        var cleaned = ExtractJsonArrayString(rawText);
        try
        {
            var items = JsonSerializer.Deserialize<List<TranslatedItem>>(cleaned, JsonOpts);
            if (items is { Count: > 0 }) return items;
        }
        catch
        {
            if (streamedItems.Count > 0) return streamedItems;
            throw;
        }

        if (streamedItems.Count > 0) return streamedItems;
        throw new InvalidOperationException("解析模型返回的 JSON 失败");
    }

    private static string? ExtractGeminiText(JsonElement root)
    {
        var sb = new StringBuilder();
        static void AppendFromObject(JsonElement obj, StringBuilder target)
        {
            if (obj.ValueKind != JsonValueKind.Object) return;
            if (!obj.TryGetProperty("candidates", out var cands) || cands.ValueKind != JsonValueKind.Array || cands.GetArrayLength() == 0)
                return;
            var first = cands[0];
            if (!first.TryGetProperty("content", out var content) || content.ValueKind != JsonValueKind.Object)
                return;
            if (!content.TryGetProperty("parts", out var parts) || parts.ValueKind != JsonValueKind.Array)
                return;
            foreach (var part in parts.EnumerateArray())
            {
                if (part.ValueKind != JsonValueKind.Object) continue;
                if (part.TryGetProperty("thought", out var thoughtEl) &&
                    thoughtEl.ValueKind == JsonValueKind.True)
                {
                    continue;
                }
                if (part.TryGetProperty("text", out var txtEl) && txtEl.ValueKind == JsonValueKind.String)
                {
                    var piece = txtEl.GetString();
                    if (!string.IsNullOrEmpty(piece)) target.Append(piece);
                }
            }
        }

        if (root.ValueKind == JsonValueKind.Array)
        {
            foreach (var item in root.EnumerateArray())
            {
                AppendFromObject(item, sb);
            }
        }
        else
        {
            AppendFromObject(root, sb);
        }
        return sb.Length > 0 ? sb.ToString() : null;
    }

    private static bool IsSseControlOrCommentLine(string trimmed)
    {
        return trimmed.StartsWith(':')
            || trimmed.StartsWith("event:", StringComparison.OrdinalIgnoreCase)
            || trimmed.StartsWith("id:", StringComparison.OrdinalIgnoreCase)
            || trimmed.StartsWith("retry:", StringComparison.OrdinalIgnoreCase);
    }

    private static async Task<string> CallGeminiStreamingAsync(
        string systemPrompt,
        string userPrompt,
        ProviderConfig config,
        Action<string> onDelta,
        CancellationToken ct)
    {
        var baseUrl = config.BaseUrl.Trim().TrimEnd('/');
        var model = config.Model.Trim();
        var url = $"{baseUrl}/models/{model}:streamGenerateContent?alt=sse&key={Uri.EscapeDataString(config.ApiKey.Trim())}";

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
        using var resp = await Http.SendAsync(req, HttpCompletionOption.ResponseHeadersRead, ct);
        if (!resp.IsSuccessStatusCode)
        {
            var errBody = await resp.Content.ReadAsStringAsync(ct);
            int code = (int)resp.StatusCode;
            throw new ApiHttpException(code, $"HTTP {code}: {errBody[..Math.Min(160, errBody.Length)]}");
        }

        using var stream = await resp.Content.ReadAsStreamAsync(ct);
        using var reader = new StreamReader(stream, Encoding.UTF8);
        var accumulated = new StringBuilder();
        var nonSse = new StringBuilder();

        string? line;
        while ((line = await reader.ReadLineAsync(ct)) is not null)
        {
            ct.ThrowIfCancellationRequested();
            var trimmed = line.Trim();
            if (trimmed.Length == 0 || IsSseControlOrCommentLine(trimmed)) continue;
            if (trimmed.StartsWith("data:", StringComparison.Ordinal))
            {
                var jsonStr = trimmed[5..].Trim();
                if (jsonStr == "[DONE]") break;
                try
                {
                    using var doc = JsonDocument.Parse(jsonStr);
                    var text = ExtractGeminiText(doc.RootElement);
                    if (!string.IsNullOrEmpty(text))
                    {
                        accumulated.Append(text);
                        onDelta(text);
                    }
                }
                catch { }
            }
            else
            {
                nonSse.AppendLine(line);
            }
        }

        if (accumulated.Length == 0 && nonSse.Length > 0)
        {
            try
            {
                using var doc = JsonDocument.Parse(nonSse.ToString());
                var text = ExtractGeminiText(doc.RootElement);
                if (!string.IsNullOrEmpty(text))
                {
                    onDelta(text);
                    return text;
                }
            }
            catch { }
        }

        if (accumulated.Length == 0) throw new InvalidOperationException("模型返回为空");
        return accumulated.ToString();
    }

    private static async Task<string> CallOpenAICompatibleStreamingAsync(
        string systemPrompt,
        string userPrompt,
        ProviderConfig config,
        Action<string> onDelta,
        CancellationToken ct)
    {
        var baseUrl = config.BaseUrl.Trim().TrimEnd('/');
        var endpoint = baseUrl.EndsWith("/chat/completions", StringComparison.OrdinalIgnoreCase)
            ? baseUrl
            : $"{baseUrl}/chat/completions";

        var payload = new
        {
            model = config.Model.Trim(),
            temperature = 0.2,
            stream = true,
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

        using var resp = await Http.SendAsync(req, HttpCompletionOption.ResponseHeadersRead, ct);
        if (!resp.IsSuccessStatusCode)
        {
            var errBody = await resp.Content.ReadAsStringAsync(ct);
            int code = (int)resp.StatusCode;
            throw new ApiHttpException(code, $"HTTP {code}: {errBody[..Math.Min(160, errBody.Length)]}");
        }

        using var stream = await resp.Content.ReadAsStreamAsync(ct);
        using var reader = new StreamReader(stream, Encoding.UTF8);
        var accumulated = new StringBuilder();
        var nonSse = new StringBuilder();

        string? line;
        while ((line = await reader.ReadLineAsync(ct)) is not null)
        {
            ct.ThrowIfCancellationRequested();
            var trimmed = line.Trim();
            if (trimmed.Length == 0 || IsSseControlOrCommentLine(trimmed)) continue;
            if (trimmed.StartsWith("data:", StringComparison.Ordinal))
            {
                var jsonStr = trimmed[5..].Trim();
                if (jsonStr == "[DONE]") break;
                try
                {
                    using var doc = JsonDocument.Parse(jsonStr);
                    if (doc.RootElement.TryGetProperty("choices", out var choices) &&
                        choices.ValueKind == JsonValueKind.Array &&
                        choices.GetArrayLength() > 0)
                    {
                        var ch = choices[0];
                        string? text = null;
                        if (ch.TryGetProperty("delta", out var delta) &&
                            delta.ValueKind == JsonValueKind.Object &&
                            delta.TryGetProperty("content", out var dc) &&
                            dc.ValueKind == JsonValueKind.String)
                        {
                            text = dc.GetString();
                        }
                        else if (ch.TryGetProperty("message", out var msg) &&
                                 msg.ValueKind == JsonValueKind.Object &&
                                 msg.TryGetProperty("content", out var mc) &&
                                 mc.ValueKind == JsonValueKind.String)
                        {
                            text = mc.GetString();
                        }

                        if (!string.IsNullOrEmpty(text))
                        {
                            accumulated.Append(text);
                            onDelta(text);
                        }
                    }
                }
                catch { }
            }
            else
            {
                nonSse.AppendLine(line);
            }
        }

        if (accumulated.Length == 0 && nonSse.Length > 0)
        {
            try
            {
                using var doc = JsonDocument.Parse(nonSse.ToString());
                if (doc.RootElement.TryGetProperty("choices", out var choices) &&
                    choices.ValueKind == JsonValueKind.Array &&
                    choices.GetArrayLength() > 0 &&
                    choices[0].TryGetProperty("message", out var msg) &&
                    msg.ValueKind == JsonValueKind.Object &&
                    msg.TryGetProperty("content", out var mc) &&
                    mc.ValueKind == JsonValueKind.String)
                {
                    var text = mc.GetString();
                    if (!string.IsNullOrEmpty(text))
                    {
                        onDelta(text);
                        return text;
                    }
                }
            }
            catch { }
        }

        if (accumulated.Length == 0) throw new InvalidOperationException("模型返回为空");
        return accumulated.ToString();
    }

    private static async Task<string> CallOllamaStreamingAsync(
        string systemPrompt,
        string userPrompt,
        ProviderConfig config,
        Action<string> onDelta,
        CancellationToken ct)
    {
        var baseUrl = config.BaseUrl.Trim().TrimEnd('/');
        var url = $"{baseUrl}/api/chat";

        var payload = new
        {
            model = config.Model.Trim(),
            stream = true,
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
        using var resp = await Http.SendAsync(req, HttpCompletionOption.ResponseHeadersRead, ct);
        if (!resp.IsSuccessStatusCode)
        {
            var errBody = await resp.Content.ReadAsStringAsync(ct);
            int code = (int)resp.StatusCode;
            throw new ApiHttpException(code, $"HTTP {code}: {errBody[..Math.Min(160, errBody.Length)]}");
        }

        using var stream = await resp.Content.ReadAsStreamAsync(ct);
        using var reader = new StreamReader(stream, Encoding.UTF8);
        var accumulated = new StringBuilder();

        string? line;
        while ((line = await reader.ReadLineAsync(ct)) is not null)
        {
            ct.ThrowIfCancellationRequested();
            var trimmed = line.Trim();
            if (trimmed.Length == 0) continue;
            try
            {
                using var doc = JsonDocument.Parse(trimmed);
                if (doc.RootElement.TryGetProperty("message", out var msg) &&
                    msg.ValueKind == JsonValueKind.Object &&
                    msg.TryGetProperty("content", out var mc) &&
                    mc.ValueKind == JsonValueKind.String)
                {
                    var text = mc.GetString();
                    if (!string.IsNullOrEmpty(text))
                    {
                        accumulated.Append(text);
                        onDelta(text);
                    }
                }
            }
            catch { }
        }

        if (accumulated.Length == 0) throw new InvalidOperationException("模型返回为空");
        return accumulated.ToString();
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
        if (!resp.IsSuccessStatusCode)
        {
            int code = (int)resp.StatusCode;
            throw new ApiHttpException(code, $"HTTP {code}: {body[..Math.Min(160, body.Length)]}");
        }

        using var doc = JsonDocument.Parse(body);
        var text = ExtractGeminiText(doc.RootElement);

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
