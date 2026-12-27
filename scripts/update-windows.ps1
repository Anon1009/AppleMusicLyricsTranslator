<#
.SYNOPSIS
  AppleMusicLyricsTranslator Windows 增量自动更新脚本
.DESCRIPTION
  自动从 GitHub Releases 拉取 update-manifest.json，优先下载 gzdelta-v1 增量包
  （通常仅 1-3 MB，相比 69 MB 完整包大幅提速），校验 SHA-256 后原子替换本地 exe 并重启。
.EXAMPLE
  powershell -ExecutionPolicy Bypass -File scripts\update-windows.ps1
  powershell -ExecutionPolicy Bypass -File scripts\update-windows.ps1 -CheckOnly
  irm https://raw.githubusercontent.com/Anon1009/AppleMusicLyricsTranslator/main/scripts/update-windows.ps1 | iex
#>
param(
    [string]$ExePath = "",
    [string]$Tag = "",
    [string]$Repo = "Anon1009/AppleMusicLyricsTranslator",
    [switch]$CheckOnly,
    [switch]$NoRelaunch
)

$ErrorActionPreference = "Stop"
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12

function Resolve-TargetExe {
    param([string]$ExplicitPath)
    if (-not [string]::IsNullOrWhiteSpace($ExplicitPath) -and (Test-Path -LiteralPath $ExplicitPath)) {
        return (Resolve-Path -LiteralPath $ExplicitPath).Path
    }
    $running = Get-Process -Name "AppleMusicLyricsTranslator" -ErrorAction SilentlyContinue | Select-Object -First 1
    if ($running -and $running.Path -and (Test-Path -LiteralPath $running.Path)) {
        return $running.Path
    }
    $candidates = @(
        (Join-Path (Get-Location).Path "AppleMusicLyricsTranslator.exe"),
        (Join-Path $PSScriptRoot "AppleMusicLyricsTranslator.exe"),
        (Join-Path $PSScriptRoot "..\AppleMusicLyricsTranslator.exe")
    )
    foreach ($c in $candidates) {
        if ($c -and (Test-Path -LiteralPath $c)) {
            return (Resolve-Path -LiteralPath $c).Path
        }
    }
    return ""
}

function Format-Bytes {
    param([long]$Bytes)
    if ($Bytes -ge 1048576) { return "{0:N2} MB" -f ($Bytes / 1048576.0) }
    if ($Bytes -ge 1024)    { return "{0:N1} KB" -f ($Bytes / 1024.0) }
    return "$Bytes B"
}

function Get-FileSha256Hex {
    param([string]$Path)
    return (Get-FileHash -LiteralPath $Path -Algorithm SHA256).Hash.ToLowerInvariant()
}

# Inline pure-.NET gzdelta-v1 patcher (zero external dependencies on Windows 10/11)
if (-not ("AmltGzDeltaPatcher" -as [type])) {
    Add-Type -TypeDefinition @"
using System;
using System.IO;
using System.IO.Compression;
using System.Security.Cryptography;

public static class AmltGzDeltaPatcher
{
    private static readonly byte[] Magic = new byte[] { 0x47, 0x5A, 0x44, 0x4C, 0x54, 0x41, 0x30, 0x31 }; // GZDLTA01

    private static void ReadExact(Stream s, byte[] buf, int count)
    {
        int read = 0;
        while (read < count)
        {
            int n = s.Read(buf, read, count - read);
            if (n <= 0) throw new EndOfStreamException("Unexpected EOF in gzdelta stream.");
            read += n;
        }
    }

    public static string Apply(string oldPath, string deltaPath, string outPath)
    {
        byte[] header = new byte[16];
        byte[] meta = new byte[12];
        byte[] ioBuf = new byte[1024 * 1024];

        using (var oldFs = new FileStream(oldPath, FileMode.Open, FileAccess.Read, FileShare.Read))
        using (var deltaFs = new FileStream(deltaPath, FileMode.Open, FileAccess.Read, FileShare.Read))
        using (var gz = new GZipStream(deltaFs, CompressionMode.Decompress))
        using (var outFs = new FileStream(outPath, FileMode.Create, FileAccess.Write, FileShare.None))
        using (var sha = SHA256.Create())
        {
            ReadExact(gz, header, 16);
            for (int i = 0; i < 8; i++)
            {
                if (header[i] != Magic[i]) throw new InvalidDataException("Invalid gzdelta magic.");
            }
            ulong expectedSize = BitConverter.ToUInt64(header, 8);
            ulong written = 0;

            while (true)
            {
                int op = gz.ReadByte();
                if (op < 0) throw new EndOfStreamException("Unexpected EOF awaiting opcode.");
                if (op == 0) break;
                else if (op == 1)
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
                        sha.TransformBlock(ioBuf, 0, chunk, null, 0);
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
                        sha.TransformBlock(ioBuf, 0, chunk, null, 0);
                        written += (ulong)chunk;
                        rem -= (uint)chunk;
                    }
                }
                else
                {
                    throw new InvalidDataException("Unknown gzdelta opcode: " + op);
                }
            }

            if (written != expectedSize)
            {
                throw new InvalidDataException("Output size mismatch: " + written + " != " + expectedSize);
            }
            sha.TransformFinalBlock(new byte[0], 0, 0);
            return BitConverter.ToString(sha.Hash).Replace("-", "").ToLowerInvariant();
        }
    }
}
"@
}

$targetExe = Resolve-TargetExe -ExplicitPath $ExePath
if ([string]::IsNullOrWhiteSpace($targetExe)) {
    Write-Error "未找到本地 AppleMusicLyricsTranslator.exe，请在程序目录运行或通过 -ExePath 指定路径。"
    exit 1
}

$localVer = (Get-Item -LiteralPath $targetExe).VersionInfo.ProductVersion
if ([string]::IsNullOrWhiteSpace($localVer)) { $localVer = "0.0.0" }
$localVer = ($localVer -split '\+')[0]
$localSha = Get-FileSha256Hex -Path $targetExe

Write-Host "本地程序: $targetExe (v$localVer)"

$tmpDir = Join-Path ([IO.Path]::GetTempPath()) ("amlt-update-" + [Guid]::NewGuid().ToString("N"))
New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null

try {
    $baseDlUrl = if ([string]::IsNullOrWhiteSpace($Tag)) {
        "https://github.com/$Repo/releases/latest/download"
    } else {
        "https://github.com/$Repo/releases/download/$Tag"
    }

    Write-Host "正在检查更新清单..."
    $manifestPath = Join-Path $tmpDir "update-manifest.json"
    Invoke-WebRequest -Uri "$baseDlUrl/update-manifest.json" -OutFile $manifestPath -UseBasicParsing
    $manifest = Get-Content -LiteralPath $manifestPath -Raw -Encoding UTF8 | ConvertFrom-Json

    $remoteVer = [string]$manifest.version
    $remoteTag = if ($manifest.tag) { [string]$manifest.tag } else { "v$remoteVer" }
    $win = $manifest.windows
    if (-not $win) {
        Write-Error "更新清单中未包含 Windows 版本信息。"
        exit 1
    }

    $targetSha = ([string]$win.targetSha256).ToLowerInvariant()
    if ($targetSha -and ($localSha -eq $targetSha)) {
        Write-Host "当前已是最新版本 v$remoteVer，无需更新。"
        exit 0
    }

    $matchedDelta = $null
    if ($win.deltas) {
        foreach ($d in $win.deltas) {
            if (([string]$d.fromSha256).ToLowerInvariant() -eq $localSha -and [string]$d.format -eq "gzdelta-v1") {
                $matchedDelta = $d
                break
            }
        }
    }

    $fullSize = [long]($win.fullSize)
    Write-Host "发现新版本: v$remoteVer (当前 v$localVer)"
    if ($matchedDelta) {
        $dSize = [long]($matchedDelta.size)
        Write-Host ("更新方式: 增量包 (gzdelta-v1, {0}，相比完整包 {1})" -f (Format-Bytes $dSize), (Format-Bytes $fullSize))
    } else {
        Write-Host ("更新方式: 完整包回退 ({0})" -f (Format-Bytes $fullSize))
    }

    if ($CheckOnly) {
        exit 0
    }

    $releaseDlUrl = "https://github.com/$Repo/releases/download/$remoteTag"
    $stagedExe = Join-Path $tmpDir "AppleMusicLyricsTranslator.exe.new"
    $stagedOk = $false

    if ($matchedDelta) {
        $deltaAsset = [string]$matchedDelta.asset
        $deltaPath = Join-Path $tmpDir $deltaAsset
        Write-Host "正在下载增量补丁: $deltaAsset ..."
        Invoke-WebRequest -Uri "$releaseDlUrl/$deltaAsset" -OutFile $deltaPath -UseBasicParsing
        $gotDeltaSha = Get-FileSha256Hex -Path $deltaPath
        $expectDeltaSha = ([string]$matchedDelta.sha256).ToLowerInvariant()
        if ($expectDeltaSha -and ($gotDeltaSha -ne $expectDeltaSha)) {
            Write-Warning "增量补丁校验失败，自动回退下载完整包。"
        } else {
            try {
                $gotTargetSha = [AmltGzDeltaPatcher]::Apply($targetExe, $deltaPath, $stagedExe)
                if (-not $targetSha -or ($gotTargetSha -eq $targetSha)) {
                    $stagedOk = $true
                } else {
                    Write-Warning "增量还原后 SHA-256 不匹配，自动回退下载完整包。"
                }
            } catch {
                Write-Warning "应用增量补丁失败 ($($_.Exception.Message))，自动回退下载完整包。"
            }
        }
    }

    if (-not $stagedOk) {
        $fullAsset = [string]$win.fullAsset
        if ([string]::IsNullOrWhiteSpace($fullAsset)) {
            Write-Error "更新清单缺少完整包名称，无法继续。"
            exit 1
        }
        $zipPath = Join-Path $tmpDir $fullAsset
        Write-Host "正在下载完整包: $fullAsset ..."
        Invoke-WebRequest -Uri "$releaseDlUrl/$fullAsset" -OutFile $zipPath -UseBasicParsing
        $gotZipSha = Get-FileSha256Hex -Path $zipPath
        $expectZipSha = ([string]$win.fullSha256).ToLowerInvariant()
        if ($expectZipSha -and ($gotZipSha -ne $expectZipSha)) {
            Write-Error "完整包 SHA-256 校验失败，已中止更新。"
            exit 1
        }
        $unpackDir = Join-Path $tmpDir "unpack"
        Expand-Archive -LiteralPath $zipPath -DestinationPath $unpackDir -Force
        $extracted = Get-ChildItem -Path $unpackDir -Filter "AppleMusicLyricsTranslator.exe" -Recurse | Select-Object -First 1
        if (-not $extracted) {
            Write-Error "完整压缩包内未找到 AppleMusicLyricsTranslator.exe。"
            exit 1
        }
        Copy-Item -LiteralPath $extracted.FullName -Destination $stagedExe -Force
    }

    Write-Host "校验通过，正在原子替换本地程序..."
    $wasRunning = $false
    $procs = Get-Process -Name "AppleMusicLyricsTranslator" -ErrorAction SilentlyContinue
    if ($procs) {
        $wasRunning = $true
        foreach ($p in $procs) {
            try { $p.CloseMainWindow() | Out-Null } catch {}
        }
        Start-Sleep -Milliseconds 600
        $still = Get-Process -Name "AppleMusicLyricsTranslator" -ErrorAction SilentlyContinue
        if ($still) {
            $still | Stop-Process -Force -ErrorAction SilentlyContinue
            Start-Sleep -Milliseconds 400
        }
    }

    $backupExe = "$targetExe.bak"
    if (Test-Path -LiteralPath $backupExe) { Remove-Item -LiteralPath $backupExe -Force }

    Move-Item -LiteralPath $targetExe -Destination $backupExe -Force
    try {
        Move-Item -LiteralPath $stagedExe -Destination $targetExe -Force
        Remove-Item -LiteralPath $backupExe -Force -ErrorAction SilentlyContinue
    } catch {
        Write-Warning "替换失败，正在回滚旧版本..."
        if (Test-Path -LiteralPath $backupExe) {
            Move-Item -LiteralPath $backupExe -Destination $targetExe -Force -ErrorAction SilentlyContinue
        }
        throw
    }

    Write-Host "已成功更新至 v$remoteVer！"
    if (-not $NoRelaunch -and $wasRunning) {
        Start-Process -FilePath $targetExe
        Write-Host "已重新启动 AppleMusicLyricsTranslator。"
    }
} finally {
    Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
}
