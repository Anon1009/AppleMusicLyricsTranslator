# Apple Music & Spotify 多语种歌词自动翻译浮窗

> **平台与播放器支持说明：**
> - **macOS（13.0+ 原生 Swift 版）**：仅支持 **Apple Music** 与 **Spotify** 桌面端。
> - **Windows（Windows 10/11 原生 WPF 单文件版）**：默认白名单支持 **Apple Music、Spotify、网易云音乐与 QQ 音乐**（可在设置中切换兼容全部 Windows 系统媒体播放器）。

一款轻量、简洁的桌面悬浮歌词伴侣应用：自动读取 **Apple Music** 与 **Spotify** 当前播放曲目与实时进度，**支持自动匹配与手动搜索网易云音乐 / LRCLIB 歌词**，支持**直接读取网易云自带中文译文**或**接入大语言模型 API** 将日语、英语、韩语等多语种外语歌词实时翻译为简体中文（日语支持假名注音 / 罗马音）。

## 目录结构

```text
AppleMusicLyricsTranslator/
├── AppleMusicLyricsTranslator.app   # macOS 软件本体（最外层，直接拖入「应用程序」或双击运行）
├── README.md                        # 使用说明
├── LICENSE                          # MIT 开源许可证
└── src/
    ├── Package.swift / Sources/     # macOS 原生 Swift / SwiftUI 源码与 build_app.sh
    └── windows/                     # Windows 原生 C# WPF (.NET 8 + SMTC) 源码
```

## 快速下载与使用

### macOS（Apple Silicon / macOS 13.0+，仅支持 Apple Music 与 Spotify）
1. 前往 [Releases](../../releases) 下载 `AppleMusicLyricsTranslator-macOS-v1.2.1.zip` 解压（或点击 `Code → Download ZIP` 解压，根目录直接可见 `AppleMusicLyricsTranslator.app`）。
2. 将 `AppleMusicLyricsTranslator.app` 拖入「应用程序」文件夹后双击打开。
   - 若系统提示“无法验证开发者”（未签名公证），请右键应用 →「打开」，或在 `系统设置 → 隐私与安全性` 点击「仍要打开」。
3. 首次读取 Apple Music 或 Spotify 时，在弹出的**自动化权限**请求中点击「允许」。

### Windows（Windows 10 19041+ / Windows 11 x64）
1. 前往 [Releases](../../releases) 下载 `AppleMusicLyricsTranslator-Windows-x64-v1.2.1.zip` 解压，里面仅包含单个独立的 `AppleMusicLyricsTranslator.exe`（无需额外安装 .NET 运行时）。
2. 双击运行后，右键右下角系统托盘图标 → **设置 / 搜词…** 配置翻译引擎即可。
   - 通过 Windows 系统媒体控制（SMTC）默认白名单兼容 **Apple Music**、**Spotify**、**网易云音乐** 与 **QQ 音乐**（也可在设置中切换兼容所有 Windows 系统媒体播放器）。
   - 全局快捷键为 `Ctrl+Shift+L`（显隐浮窗）与 `Ctrl+Shift+K`（切换鼠标穿透），四边/四角支持 Windows 原生缩放光标。

## 核心特性

- **双播放器支持（Apple Music + Spotify）**
  - macOS 端自动监听 Apple Music 与 Spotify，哪个正在播放自动切换哪个，并支持点击任意句歌词直接跳转播放进度。
  - Windows 端通过 WinRT SMTC 监听 Apple Music 与 Spotify（含封面直取、点击跳转与进度平滑插值）。
- **多语种自动识别与翻译**
  - 自动识别日语、英语、韩语、法语等外语歌词并翻译为简体中文，自动跳过纯中文歌曲（可在设置中切换「所有外语 / 仅日语 / 仅手动触发」）。
  - 支持接入 **Gemini**、**DeepSeek**、**OpenAI**、**自定义 OpenAI 兼容接口** 以及 **本地 Ollama**；API Key 保存在仅当前用户可读的本地凭据文件，无需每次输入密码。
  - **优先当前进度分块流式上屏**：优先翻译当前播放句所在分块，每完成一块立即刷新界面；配合本地 SHA-256 磁盘缓存，二次播放零延迟、零 Token 消耗。
- **歌词多源检索（支持网易云自带译文 / LRCLIB）**
  - 支持切换首选歌词源（`网易云音乐优先` / `LRCLIB 优先`），内置时长容差过滤防错配。
  - 支持**优先使用网易云音乐自带中文译文 (`tlyric`) 与罗马音 (`romalrc`)**，缺失时再自动调用 AI 翻译。
  - 支持手动搜索或粘贴 LRC 歌词，并**按歌曲持久化记住**自定义歌词与 `±0.2s` 时间轴偏移。
- **极简桌面悬浮窗**
  - 左侧自适应专辑封面缩略图 + 高斯模糊氛围背景，右侧平滑滚动双语歌词（3 行及以上带上下边缘柔和渐隐）。
  - 随意拖动摆放、四边/四角自由缩放（最小 `220×72`，重启完整记忆尺寸），根据高度自动显示 1–7 行歌词；支持暂停 5 秒自动隐藏、鼠标穿透锁定及全局快捷键。

## 本地源码编译

### macOS（Swift 5.9+）
```bash
git clone https://github.com/Anon1009/AppleMusicLyricsTranslator.git
cd AppleMusicLyricsTranslator/src
./build_app.sh
open ../AppleMusicLyricsTranslator.app
```

### Windows（.NET 8 SDK）
```powershell
dotnet publish src/windows/AppleMusicLyricsTranslator.csproj -c Release -r win-x64 --self-contained true -p:PublishSingleFile=true -o dist-win
```

## 开源许可证

本项目基于 [MIT License](LICENSE) 开源。
