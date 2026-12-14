# AppleMusicLyricsTranslator

轻量桌面悬浮歌词与多语种翻译工具，提供 macOS 原生 Swift 版与 Windows 原生 WPF 单文件版。

- **macOS 13.0+**：支持 Apple Music、Spotify、QQ 音乐（macOS 配合 Apple Music 食用最佳哦）
- **Windows 10/11 x64**：默认支持 Apple Music、Spotify、网易云音乐、QQ 音乐，可在设置中开启全部系统媒体播放器

## 下载与使用

前往 [Releases](../../releases) 下载最新版本压缩包：

### macOS
1. 下载 `AppleMusicLyricsTranslator-macOS-v1.2.4.zip` 解压，将 `AppleMusicLyricsTranslator.app` 拖入「应用程序」并打开。
2. 如遇未公证提示，右键应用选择「打开」，或在 `系统设置 → 隐私与安全性` 中允许运行。
3. 首次读取播放信息时，同意系统弹出的自动化权限请求即可。

### Windows
1. 下载 `AppleMusicLyricsTranslator-Windows-x64-v1.2.4.zip` 解压，直接运行独立单文件 `AppleMusicLyricsTranslator.exe`，无需安装 .NET 运行时。
2. 右键右下角托盘图标打开设置，按需配置翻译模型 API。

## 核心特性

- **多源歌词检索**：支持网易云音乐与 LRCLIB 自动匹配、手动搜词及粘贴 LRC；优先使用网易云自带中文译文与罗马音，并按歌曲记住自定义歌词与时间轴偏移。
- **多语种 AI 翻译与注音**：自动识别日、英、韩、法等外语歌词并翻译为简体中文，日语支持假名与罗马音；支持 Gemini、DeepSeek、OpenAI 兼容接口及本地 Ollama，优先翻译当前进度分块并本地缓存。
- **Apple Music 风格悬浮窗**：预渲染封面环境光背景、高刷平滑滚动与景深模糊；左侧随窗口尺寸自适应展示封面、播放控制、歌曲信息与可拖拽进度条，支持点击歌词跳转、自由缩放、鼠标穿透与全局快捷键。

## 本地编译

### macOS
```bash
git clone https://github.com/Anon1009/AppleMusicLyricsTranslator.git
cd AppleMusicLyricsTranslator/src
./build_app.sh
open ../AppleMusicLyricsTranslator.app
```

### Windows
```powershell
dotnet publish src/windows/AppleMusicLyricsTranslator.csproj -c Release -r win-x64 --self-contained true -p:PublishSingleFile=true -o dist-win
```

## 许可证

基于 [MIT License](LICENSE) 开源。
