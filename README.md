# Apple Music 日语歌词自动翻译浮窗

> **运行平台说明：本项目目前仅支持 macOS（macOS 13.0 及以上，Apple Silicon / Swift 原生应用），需配合 macOS 系统自带「音乐 (Apple Music)」桌面端使用。**

一款轻量、简洁的 macOS 菜单栏 + 桌面悬浮歌词伴侣应用：自动读取 Apple Music 当前播放曲目与实时进度，**支持自动匹配与手动搜索网易云音乐 / LRCLIB 歌词**，并通过**接入大语言模型 API** 将日语歌词实时翻译为简体中文（可选假名注音 / 罗马音）。

## 核心特性

- **歌词多源检索（支持网易云 / LRCLIB）**
  - 优先读取内嵌歌词，自动按 `LRCLIB → 网易云音乐` 匹配时间轴歌词。
  - 支持在「设置 → 搜词 / 导入」中**手动搜索网易云音乐与 LRCLIB 歌词**，或直接粘贴 LRC 文本应用。
- **灵活接入翻译 API**
  - 支持接入 **Gemini**、**DeepSeek**、**OpenAI**、**自定义 OpenAI 兼容接口** 以及 **本地 Ollama**。
  - 一次请求同步生成 **简体中文意译 + 汉字假名注音 + 罗马音**，支持在菜单栏实时切换显示。
  - 本地 SHA-256 磁盘缓存（`~/Library/Application Support/AppleMusicLyricsTranslator/cache/`），已翻译歌曲二次播放零延迟、零 API 消耗。
- **简洁桌面悬浮窗**
  - 左侧展示自适应大小的专辑封面缩略图与高斯模糊氛围背景，右侧平滑滚动双语歌词。
  - 支持随意拖动摆放位置、拖动边框/四角自由缩放，并根据窗口高度自动适应显示歌词行数（1–7 行）。
  - 支持鼠标穿透锁定、时间轴偏移微调（`±0.2s`）、右上角一键隐藏悬浮窗或退出程序。

## 下载与使用（Release）

1. 前往本仓库 [Releases](../../releases) 页面下载最新的 `AppleMusicLyricsTranslator-macOS-v1.0.0.zip` 并解压。
2. 将 `AppleMusicLyricsTranslator.app` 拖入「应用程序」文件夹后双击打开。
   - 若系统提示“无法验证开发者”（未签名公证），请右键点击应用 → 选择「打开」，或在 `系统设置 → 隐私与安全性` 中点击「仍要打开」。
3. 首次读取 Apple Music 时，请在弹出的**自动化权限**请求中点击「允许」。
4. 点击屏幕顶部菜单栏音符图标 → **设置 / 搜词…**：
   - 在「翻译引擎」中选择模型服务商（如 DeepSeek / Gemini / OpenAI / 自定义兼容接口 / 本地 Ollama），填入 API Key 后点击「测试连接」。
   - 随后在 Apple Music 中播放日语歌曲即可自动显示双语滚动歌词。

## 本地源码编译

需要 macOS 与 Swift 5.9+（Xcode 或 Command Line Tools）：

```bash
git clone https://github.com/Anon1009/AppleMusicLyricsTranslator.git
cd AppleMusicLyricsTranslator
./build_app.sh
open dist/AppleMusicLyricsTranslator.app
```

## 开源许可证

本项目基于 [MIT License](LICENSE) 开源。
