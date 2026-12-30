using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Linq;
using System.Net;
using System.Net.Http;
using System.Reflection;
using System.Security.Cryptography;
using System.Text.Json;
using System.Text.Json.Serialization;
using System.Threading;
using System.Threading.Tasks;

namespace AppleMusicLyricsTranslator;

public sealed class UpdateManifest
{
    [JsonPropertyName("version")]
    public string Version { get; set; } = "";

    [JsonPropertyName("tag")]
    public string? Tag { get; set; }

    [JsonPropertyName("notes")]
    public string? Notes { get; set; }

    [JsonPropertyName("windows")]
    public PlatformSection? Windows { get; set; }

    public sealed class PlatformSection
    {
        [JsonPropertyName("targetSha256")]
        public string? TargetSha256 { get; set; }

        [JsonPropertyName("fullAsset")]
        public string FullAsset { get; set; } = "";

        [JsonPropertyName("fullSha256")]
        public string? FullSha256 { get; set; }

        [JsonPropertyName("fullSize")]
        public long FullSize { get; set; }

        [JsonPropertyName("deltas")]
        public List<DeltaEntry>? Deltas { get; set; }
    }

    public sealed class DeltaEntry
    {
        [JsonPropertyName("fromVersion")]
        public string? FromVersion { get; set; }

        [JsonPropertyName("fromSha256")]
        public string FromSha256 { get; set; } = "";

        [JsonPropertyName("asset")]
        public string Asset { get; set; } = "";

        [JsonPropertyName("sha256")]
        public string? Sha256 { get; set; }

        [JsonPropertyName("size")]
        public long Size { get; set; }

        [JsonPropertyName("format")]
        public string Format { get; set; } = "";
    }
}

public sealed record UpdatePlan(
    string RemoteVersion,
    string RemoteTag,
    bool IsDelta,
    string DeltaAsset,
    string DeltaSha256,
    long DeltaSize,
    string FullAsset,
    string FullSha256,
    long FullSize,
    string TargetSha256)
{
    public string SummaryBadge =>
        IsDelta && DeltaSize > 0
            ? $"增量包 {FormatBytes(DeltaSize)}"
            : (FullSize > 0 ? $"完整包 {FormatBytes(FullSize)}" : "完整包");

    public static string FormatBytes(long bytes)
    {
        if (bytes >= 1_048_576) return $"{bytes / 1_048_576.0:F2} MB";
        if (bytes >= 1024) return $"{bytes / 1024.0:F1} KB";
        return $"{bytes} B";
    }
}

public enum UpdaterPhase
{
    Idle,
    Checking,
    UpToDate,
    Available,
    Working,
    Error
}

public sealed class AppUpdater
{
    public const string RepoSlug = "Anon1009/AppleMusicLyricsTranslator";

    private static readonly HttpClient Http = new(new SocketsHttpHandler
    {
        AutomaticDecompression = DecompressionMethods.GZip | DecompressionMethods.Deflate,
        PooledConnectionLifetime = TimeSpan.FromMinutes(2)
    })
    {
        Timeout = TimeSpan.FromMinutes(5)
    };

    private static readonly byte[] GzDeltaMagic = new byte[] { 0x47, 0x5A, 0x44, 0x4C, 0x54, 0x41, 0x30, 0x31 }; // GZDLTA01

    private readonly Action _onRequestShutdown;

    public UpdaterPhase Phase { get; private set; } = UpdaterPhase.Idle;
    public string StatusText { get; private set; } = "支持从 GitHub Releases 自动拉取增量补丁并原地替换重启";
    public UpdatePlan? AvailablePlan { get; private set; }
    public bool IsBusy => Phase is UpdaterPhase.Checking or UpdaterPhase.Working;

    public event Action? StateChanged;

    public AppUpdater(Action onRequestShutdown)
    {
        _onRequestShutdown = onRequestShutdown;
    }

    public string CurrentVersion
    {
        get
        {
            var info = Assembly.GetExecutingAssembly()
                .GetCustomAttribute<AssemblyInformationalVersionAttribute>()?.InformationalVersion;
            if (!string.IsNullOrWhiteSpace(info))
            {
                return info.Split('+')[0];
            }
            var v = Assembly.GetExecutingAssembly().GetName().Version;
            return v is not null ? $"{v.Major}.{v.Minor}.{v.Build}" : "1.4.3";
        }
    }

    private void SetState(UpdaterPhase phase, string text, UpdatePlan? plan = null)
    {
        Phase = phase;
        StatusText = text;
        AvailablePlan = plan;
        StateChanged?.Invoke();
    }

    public async Task CheckForUpdatesAsync(CancellationToken ct = default)
    {
        if (IsBusy) return;
        SetState(UpdaterPhase.Checking, "正在检查 GitHub 最新版本…");

        try
        {
            var url = $"https://github.com/{RepoSlug}/releases/latest/download/update-manifest.json";
            using var resp = await Http.GetAsync(url, ct).ConfigureAwait(false);
            if (resp.StatusCode == HttpStatusCode.NotFound)
            {
                SetState(UpdaterPhase.UpToDate, $"已是最新版本 v{CurrentVersion}");
                return;
            }
            resp.EnsureSuccessStatusCode();
            var json = await resp.Content.ReadAsStringAsync(ct).ConfigureAwait(false);
            var manifest = JsonSerializer.Deserialize<UpdateManifest>(json);
            if (manifest?.Windows is null)
            {
                SetState(UpdaterPhase.Error, "更新清单缺少 Windows 配置");
                return;
            }

            var win = manifest.Windows;
            var remoteVer = manifest.Version;
            var remoteTag = string.IsNullOrWhiteSpace(manifest.Tag) ? $"v{remoteVer}" : manifest.Tag;
            var targetSha = (win.TargetSha256 ?? "").ToLowerInvariant();

            var exePath = Environment.ProcessPath ?? "";
            var localSha = !string.IsNullOrEmpty(exePath) && File.Exists(exePath)
                ? await Task.Run(() => ComputeSha256Hex(exePath), ct).ConfigureAwait(false)
                : "";

            bool isSame = (!string.IsNullOrEmpty(targetSha) && localSha == targetSha)
                || (string.IsNullOrEmpty(targetSha) && remoteVer == CurrentVersion);
            if (isSame)
            {
                SetState(UpdaterPhase.UpToDate, $"已是最新版本 v{remoteVer}");
                return;
            }

            var matchedDelta = win.Deltas?.FirstOrDefault(d =>
                string.Equals(d.FromSha256, localSha, StringComparison.OrdinalIgnoreCase) &&
                string.Equals(d.Format, "gzdelta-v1", StringComparison.OrdinalIgnoreCase));

            var plan = new UpdatePlan(
                RemoteVersion: remoteVer,
                RemoteTag: remoteTag,
                IsDelta: matchedDelta is not null,
                DeltaAsset: matchedDelta?.Asset ?? "",
                DeltaSha256: (matchedDelta?.Sha256 ?? "").ToLowerInvariant(),
                DeltaSize: matchedDelta?.Size ?? 0,
                FullAsset: win.FullAsset,
                FullSha256: (win.FullSha256 ?? "").ToLowerInvariant(),
                FullSize: win.FullSize,
                TargetSha256: targetSha);

            SetState(UpdaterPhase.Available, $"发现新版本 v{plan.RemoteVersion}（{plan.SummaryBadge}）", plan);
        }
        catch (OperationCanceledException)
        {
            SetState(UpdaterPhase.Idle, "已取消检查更新");
        }
        catch (Exception ex)
        {
            SetState(UpdaterPhase.Error, $"检查更新失败：{ex.Message}");
        }
    }

    public async Task InstallAvailableUpdateAsync(CancellationToken ct = default)
    {
        var plan = AvailablePlan;
        if (plan is null || IsBusy) return;

        var exePath = Environment.ProcessPath;
        if (string.IsNullOrWhiteSpace(exePath) || !File.Exists(exePath))
        {
            SetState(UpdaterPhase.Error, "无法定位当前程序路径，请使用更新脚本", plan);
            return;
        }

        var tmpDir = Path.Combine(Path.GetTempPath(), "amlt-updater-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(tmpDir);

        try
        {
            var releaseBase = $"https://github.com/{RepoSlug}/releases/download/{plan.RemoteTag}";
            var stagedExe = Path.Combine(tmpDir, "AppleMusicLyricsTranslator.exe.new");
            bool stagedOk = false;

            if (plan.IsDelta && !string.IsNullOrWhiteSpace(plan.DeltaAsset))
            {
                try
                {
                    SetState(UpdaterPhase.Working, $"正在下载{plan.SummaryBadge}…", plan);
                    var deltaPath = Path.Combine(tmpDir, plan.DeltaAsset);
                    await DownloadFileAsync($"{releaseBase}/{plan.DeltaAsset}", deltaPath, ct).ConfigureAwait(false);

                    SetState(UpdaterPhase.Working, "正在校验并应用增量补丁…", plan);
                    stagedOk = await Task.Run(() =>
                    {
                        if (!string.IsNullOrEmpty(plan.DeltaSha256) &&
                            ComputeSha256Hex(deltaPath) != plan.DeltaSha256)
                        {
                            return false;
                        }
                        var gotSha = ApplyGzDelta(exePath, deltaPath, stagedExe);
                        return string.IsNullOrEmpty(plan.TargetSha256) || gotSha == plan.TargetSha256;
                    }, ct).ConfigureAwait(false);
                }
                catch
                {
                    stagedOk = false;
                }
            }

            if (!stagedOk)
            {
                if (string.IsNullOrWhiteSpace(plan.FullAsset))
                {
                    throw new InvalidOperationException("更新清单缺少完整包名称");
                }
                SetState(UpdaterPhase.Working, $"正在下载完整包 ({UpdatePlan.FormatBytes(plan.FullSize)})…", plan);
                var zipPath = Path.Combine(tmpDir, plan.FullAsset);
                await DownloadFileAsync($"{releaseBase}/{plan.FullAsset}", zipPath, ct).ConfigureAwait(false);

                SetState(UpdaterPhase.Working, "正在校验并解压完整包…", plan);
                await Task.Run(() =>
                {
                    if (!string.IsNullOrEmpty(plan.FullSha256) &&
                        ComputeSha256Hex(zipPath) != plan.FullSha256)
                    {
                        throw new InvalidDataException("完整包 SHA-256 校验失败");
                    }
                    var unpackDir = Path.Combine(tmpDir, "unpack");
                    ZipFile.ExtractToDirectory(zipPath, unpackDir, overwriteFiles: true);
                    var extracted = Directory.GetFiles(unpackDir, "AppleMusicLyricsTranslator.exe", SearchOption.AllDirectories)
                        .FirstOrDefault() ?? throw new FileNotFoundException("压缩包中未找到主程序");
                    File.Copy(extracted, stagedExe, overwrite: true);
                }, ct).ConfigureAwait(false);
            }

            SetState(UpdaterPhase.Working, "校验通过，正在替换并重启…", plan);
            LaunchSwapHelper(exePath, stagedExe, tmpDir);
            _onRequestShutdown();
        }
        catch (Exception ex)
        {
            try { Directory.Delete(tmpDir, recursive: true); } catch { }
            SetState(UpdaterPhase.Error, $"更新失败：{ex.Message}", plan);
        }
    }

    private static async Task DownloadFileAsync(string url, string destPath, CancellationToken ct)
    {
        using var resp = await Http.GetAsync(url, HttpCompletionOption.ResponseHeadersRead, ct).ConfigureAwait(false);
        resp.EnsureSuccessStatusCode();
        await using var src = await resp.Content.ReadAsStreamAsync(ct).ConfigureAwait(false);
        await using var dst = new FileStream(destPath, FileMode.Create, FileAccess.Write, FileShare.None, 65536, useAsync: true);
        await src.CopyToAsync(dst, ct).ConfigureAwait(false);
    }

    private static string ComputeSha256Hex(string filePath)
    {
        using var fs = new FileStream(filePath, FileMode.Open, FileAccess.Read, FileShare.Read);
        var hash = SHA256.HashData(fs);
        return Convert.ToHexString(hash).ToLowerInvariant();
    }

    private static void ReadExact(Stream s, byte[] buf, int count)
    {
        int read = 0;
        while (read < count)
        {
            int n = s.Read(buf, read, count - read);
            if (n <= 0) throw new EndOfStreamException("gzdelta 流提前结束");
            read += n;
        }
    }

    private static string ApplyGzDelta(string oldPath, string deltaPath, string outPath)
    {
        var header = new byte[16];
        var meta = new byte[12];
        var ioBuf = new byte[1024 * 1024];

        using var oldFs = new FileStream(oldPath, FileMode.Open, FileAccess.Read, FileShare.Read);
        using var deltaFs = new FileStream(deltaPath, FileMode.Open, FileAccess.Read, FileShare.Read);
        using var gz = new GZipStream(deltaFs, CompressionMode.Decompress);
        using var outFs = new FileStream(outPath, FileMode.Create, FileAccess.Write, FileShare.None);
        using var sha = IncrementalHash.CreateHash(HashAlgorithmName.SHA256);

        ReadExact(gz, header, 16);
        for (int i = 0; i < 8; i++)
        {
            if (header[i] != GzDeltaMagic[i]) throw new InvalidDataException("无效的 gzdelta 文件头");
        }
        ulong expectedSize = BitConverter.ToUInt64(header, 8);
        ulong written = 0;

        while (true)
        {
            int op = gz.ReadByte();
            if (op < 0) throw new EndOfStreamException("gzdelta 缺少结束标记");
            if (op == 0) break;
            if (op == 1)
            {
                ReadExact(gz, meta, 12);
                long oldOff = (long)BitConverter.ToUInt64(meta, 0);
                uint len = BitConverter.ToUInt32(meta, 8);
                oldFs.Seek(oldOff, SeekOrigin.Begin);
                uint rem = len;
                while (rem > 0)
                {
                    int chunk = (int)Math.Min(rem, (uint)ioBuf.Length);
                    ReadExact(oldFs, ioBuf, chunk);
                    outFs.Write(ioBuf, 0, chunk);
                    sha.AppendData(ioBuf, 0, chunk);
                    written += (ulong)chunk;
                    rem -= (uint)chunk;
                }
            }
            else if (op == 2)
            {
                ReadExact(gz, meta, 4);
                uint len = BitConverter.ToUInt32(meta, 0);
                uint rem = len;
                while (rem > 0)
                {
                    int chunk = (int)Math.Min(rem, (uint)ioBuf.Length);
                    ReadExact(gz, ioBuf, chunk);
                    outFs.Write(ioBuf, 0, chunk);
                    sha.AppendData(ioBuf, 0, chunk);
                    written += (ulong)chunk;
                    rem -= (uint)chunk;
                }
            }
            else
            {
                throw new InvalidDataException($"未知 gzdelta 指令: {op}");
            }
        }

        if (written != expectedSize)
        {
            throw new InvalidDataException($"输出大小不匹配: {written} != {expectedSize}");
        }
        return Convert.ToHexString(sha.GetHashAndReset()).ToLowerInvariant();
    }

    private static void LaunchSwapHelper(string targetExe, string stagedExe, string cleanupDir)
    {
        var pid = Environment.ProcessId;
        var scriptPath = Path.Combine(cleanupDir, "swap.ps1");
        var psScript = """
            param([int]$OldPid, [string]$TargetExe, [string]$StagedExe, [string]$CleanupDir)
            for ($i = 0; $i -lt 40; $i++) {
                if (-not (Get-Process -Id $OldPid -ErrorAction SilentlyContinue)) { break }
                Start-Sleep -Milliseconds 200
            }
            $bak = "$TargetExe.bak"
            if (Test-Path -LiteralPath $bak) { Remove-Item -LiteralPath $bak -Force -ErrorAction SilentlyContinue }
            try {
                Move-Item -LiteralPath $TargetExe -Destination $bak -Force
                Move-Item -LiteralPath $StagedExe -Destination $TargetExe -Force
                Remove-Item -LiteralPath $bak -Force -ErrorAction SilentlyContinue
            } catch {
                if ((Test-Path -LiteralPath $bak) -and -not (Test-Path -LiteralPath $TargetExe)) {
                    Move-Item -LiteralPath $bak -Destination $TargetExe -Force -ErrorAction SilentlyContinue
                }
            }
            Start-Process -FilePath $TargetExe
            Start-Sleep -Milliseconds 500
            Remove-Item -LiteralPath $CleanupDir -Recurse -Force -ErrorAction SilentlyContinue
            """;
        File.WriteAllText(scriptPath, psScript);

        var psi = new ProcessStartInfo
        {
            FileName = "powershell.exe",
            UseShellExecute = false,
            CreateNoWindow = true,
            WindowStyle = ProcessWindowStyle.Hidden
        };
        psi.ArgumentList.Add("-NoProfile");
        psi.ArgumentList.Add("-ExecutionPolicy");
        psi.ArgumentList.Add("Bypass");
        psi.ArgumentList.Add("-File");
        psi.ArgumentList.Add(scriptPath);
        psi.ArgumentList.Add(pid.ToString());
        psi.ArgumentList.Add(targetExe);
        psi.ArgumentList.Add(stagedExe);
        psi.ArgumentList.Add(cleanupDir);
        Process.Start(psi);
    }
}
