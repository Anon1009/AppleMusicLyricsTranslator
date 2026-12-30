# AppleMusicLyricsTranslator

轻量桌面悬浮歌词与多语种翻译工具，提供 macOS 原生 Swift 版与 Windows 原生 WPF 单文件版。

- **macOS 13.0+**：支持 Apple Music、Spotify、QQ 音乐（macOS 配合 Apple Music 食用最佳哦）
- **Windows 10/11 x64**：默认支持 Apple Music、Spotify、网易云音乐、QQ 音乐，可在设置中开启全部系统媒体播放器

## 下载与使用

前往 [Releases](../../releases) 下载最新版本压缩包：

### macOS
1. 下载 `AppleMusicLyricsTranslator-macOS-v1.4.3.zip` 解压，将 `AppleMusicLyricsTranslator.app` 拖入「应用程序」并打开。
2. 如遇未公证提示，右键应用选择「打开」，或在 `系统设置 → 隐私与安全性` 中允许运行。
3. 首次读取播放信息时，同意系统弹出的自动化权限请求即可。

### Windows
1. 下载 `AppleMusicLyricsTranslator-Windows-x64-v1.4.3.zip` 解压，直接运行独立单文件 `AppleMusicLyricsTranslator.exe`，无需安装 .NET 运行时。
2. 右键右下角托盘图标打开设置，按需配置翻译模型 API。

### 增量更新

应用内可直接点击菜单栏 / 托盘中的「检查更新」一键增量更新，也可通过脚本原地更新并保留所有本地配置与缓存（支持自动回退完整包）：

- **macOS**：
```bash
curl -fsSL https://raw.githubusercontent.com/Anon1009/AppleMusicLyricsTranslator/main/scripts/update-macos.sh | bash
```
- **Windows (PowerShell)**：
```powershell
irm https://raw.githubusercontent.com/Anon1009/AppleMusicLyricsTranslator/main/scripts/update-windows.ps1 | iex
```

### 发布 macOS 增量包

用 `src/build_app.sh` 构建并签名后，将 `AppleMusicLyricsTranslator.app` 放在完整 ZIP 的根目录。使用已发布的原始 ZIP 作为增量基准，例如：

```bash
python3 scripts/build_release_manifest.py --tag v1.4.2 \
  --macos-zip AppleMusicLyricsTranslator-macOS-v1.4.2.zip \
  --macos-prev v1.4.1=AppleMusicLyricsTranslator-macOS-v1.4.1.zip \
  --manifest dist/update-manifest.json --out-dir dist
```

上传完整 ZIP、清单和清单中列出的 `*.delta.zip`。补丁携带原始签名、plist 和资源，仅复用哈希一致的图标。大于或等于完整包 85% 的补丁会被省略。旧版更新器会选择完整包，旧版安装时若改写了签名，下一次升级可能还需下载一次完整包。

在 macOS 上运行 `python3 -B -m unittest discover -s tests -v` 可测试 Swift 和命令行更新器。测试使用临时应用副本，不会安装或启动应用。

## 核心特性

- **多源歌词与逐字流光**：支持 Apple Music 官方 TTML、AMLL 社区逐字库、网易云音乐、QQ 音乐与 LRCLIB 多源匹配，支持手动搜词、粘贴 LRC、快捷键微调时间轴与导出校准后的双语 LRC 文件。
- **流式 AI 翻译与注音**：自动识别日、英、韩、法等外语歌词并逐句流式翻译为简体中文，日语支持本地离线假名与罗马音；支持 Gemini、DeepSeek、OpenAI 兼容接口及本地 Ollama，支持下一首静默预拉取与多级本地缓存。
- **Apple Music 风格悬浮窗**：适配 ProMotion 120Hz 高刷平滑滚动、逐字柔和流光与前奏长间奏三点呼吸提示，内置预渲染封面环境光背景、景深模糊、竖版自适应、纯封面模式与顶部菜单栏实时迷你歌词；支持点击跳转、自由缩放、鼠标穿透与全局快捷键。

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
