# Apple Music 多语种歌词自动翻译浮窗

> **运行平台说明：本项目目前仅支持 macOS（macOS 13.0 及以上，Apple Silicon / Swift 原生应用），需配合 macOS 系统自带「音乐 (Apple Music)」桌面端使用。**

一款轻量、简洁的 macOS 菜单栏 + 桌面悬浮歌词伴侣应用：自动读取 Apple Music 当前播放曲目与实时进度，**支持自动匹配与手动搜索网易云音乐 / LRCLIB 歌词**，支持**直接读取网易云自带中文译文**或**接入大语言模型 API** 将日语、英语、韩语等多语种外语歌词实时翻译为简体中文（日语支持假名注音 / 罗马音）。

## 目录结构

```text
AppleMusicLyricsTranslator/
├── AppleMusicLyricsTranslator.app   # 软件本体（直接拖入「应用程序」或双击即可运行）
├── README.md                        # 使用说明
├── LICENSE                          # MIT 开源许可证
└── src/                             # 源码、图标素材与构建脚本
```

## 快速下载与使用

1. **方式一（推荐）**：前往 [Releases](../../releases) 页面下载最新的 `AppleMusicLyricsTranslator-macOS-v1.1.0.zip` 并解压，直接看到 `AppleMusicLyricsTranslator.app`。
   - **方式二**：点击页面右上角 `Code → Download ZIP` 解压后，同样可在最外层直接看到 `AppleMusicLyricsTranslator.app`。
2. 将 `AppleMusicLyricsTranslator.app` 拖入「应用程序」文件夹后双击打开。
   - 若系统提示“无法验证开发者”（未签名公证），请右键点击应用 → 选择「打开」，或在 `系统设置 → 隐私与安全性` 中点击「仍要打开」。
3. 首次读取 Apple Music 时，请在弹出的**自动化权限**请求中点击「允许」。
4. 点击屏幕顶部菜单栏音符图标 → **设置 / 搜词…**：
   - 在「翻译引擎」中选择模型服务商（如 DeepSeek / Gemini / OpenAI / 自定义兼容接口 / 本地 Ollama），填入 API Key 后点击「测试连接」。
   - 随后在 Apple Music 中播放外语歌曲即可自动显示双语滚动歌词。

## 核心特性

- **多语种自动识别与翻译**
  - 自动识别日语、英语、韩语、法语等外语歌词并翻译为简体中文，自动跳过纯中文歌曲（亦可在设置中切换为「仅日语」或「仅手动触发」）。
  - 支持接入 **Gemini**、**DeepSeek**、**OpenAI**、**自定义 OpenAI 兼容接口** 以及 **本地 Ollama**；API Key 独立保存于 `0600` 仅当前用户可读的本地凭据文件，无需每次输入钥匙串密码。
  - **优先当前进度分块流式上屏**：优先翻译当前播放句所在分块，每完成一块立即刷新界面；配合本地 SHA-256 磁盘缓存，二次播放零延迟、零 Token 消耗。
- **歌词多源检索（支持网易云自带译文 / LRCLIB）**
  - 支持自选首选歌词源（`网易云音乐优先` / `LRCLIB 优先`），内置时长容差过滤，降低错配 Live/Remix 版本的概率。
  - 支持**优先使用网易云音乐自带中文译文 (`tlyric`) 与罗马音 (`romalrc`)**，缺失时再自动调用 AI 翻译。
  - 支持在「设置 → 搜词 / 导入」中手动搜索或粘贴 LRC 歌词，并**按歌曲持久化记住**自定义歌词与 `±0.2s` 时间轴偏移。
- **简洁桌面悬浮窗与高效交互**
  - 左侧展示自适应大小的专辑封面缩略图与柔和切换的高斯模糊氛围背景，右侧平滑滚动双语歌词（多行模式带上下边缘柔和渐隐）。
  - 随意拖动摆放位置、拖动四边/四角自由缩放（支持四边/四角悬停视觉高亮提示，最小 `220×72`，重启完整保留尺寸），并根据窗口高度自动适配显示 1–7 行歌词。
  - **点击任意一句歌词直接跳转播放进度**；支持暂停/退出音乐 5 秒后自动淡出隐藏、动态节能轮询、鼠标穿透锁定以及全局快捷键（`⌘⇧L` 显隐浮窗 / `⌘⇧K` 切换穿透）。

## 本地源码编译

需要 macOS 与 Swift 5.9+（Xcode 或 Command Line Tools）：

```bash
git clone https://github.com/Anon1009/AppleMusicLyricsTranslator.git
cd AppleMusicLyricsTranslator/src
./build_app.sh
open ../AppleMusicLyricsTranslator.app
```

## 开源许可证

本项目基于 [MIT License](LICENSE) 开源。
