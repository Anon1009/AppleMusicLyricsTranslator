#!/usr/bin/env bash
set -euo pipefail

SRC_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SRC_DIR/.." && pwd)"
cd "$SRC_DIR"

APP_NAME="AppleMusicLyricsTranslator"
BUNDLE_ID="com.local.AppleMusicLyricsTranslator"
APP_DIR="$ROOT_DIR/${APP_NAME}.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"

echo "[1/4] Building release binary with Swift..."
swift build -c release

BIN_PATH="$(swift build -c release --show-bin-path)/${APP_NAME}"
if [[ ! -f "$BIN_PATH" ]]; then
  echo "Error: Binary not found at $BIN_PATH"
  exit 1
fi

echo "[2/4] Checking AppIcon.icns..."
ICON_CACHE_DIR="$SRC_DIR/Resources"
ICON_ICNS="$ICON_CACHE_DIR/AppIcon.icns"
if [[ ! -f "$ICON_ICNS" ]]; then
  mkdir -p "$ICON_CACHE_DIR"
  TMP_ICONSET="$SRC_DIR/.build/AppIcon.iconset"
  TMP_PNG="$SRC_DIR/.build/AppIcon.png"
  rm -rf "$TMP_ICONSET"
  mkdir -p "$TMP_ICONSET"
  swift "$SRC_DIR/generate_icon.swift" "$TMP_PNG" "$ICON_CACHE_DIR/AppIconSource.jpg"
  sips -z 16 16     "$TMP_PNG" --out "$TMP_ICONSET/icon_16x16.png"      >/dev/null
  sips -z 32 32     "$TMP_PNG" --out "$TMP_ICONSET/icon_16x16@2x.png"   >/dev/null
  sips -z 32 32     "$TMP_PNG" --out "$TMP_ICONSET/icon_32x32.png"      >/dev/null
  sips -z 64 64     "$TMP_PNG" --out "$TMP_ICONSET/icon_32x32@2x.png"   >/dev/null
  sips -z 128 128   "$TMP_PNG" --out "$TMP_ICONSET/icon_128x128.png"    >/dev/null
  sips -z 256 256   "$TMP_PNG" --out "$TMP_ICONSET/icon_128x128@2x.png" >/dev/null
  sips -z 256 256   "$TMP_PNG" --out "$TMP_ICONSET/icon_256x256.png"    >/dev/null
  sips -z 512 512   "$TMP_PNG" --out "$TMP_ICONSET/icon_256x256@2x.png" >/dev/null
  sips -z 512 512   "$TMP_PNG" --out "$TMP_ICONSET/icon_512x512.png"    >/dev/null
  cp "$TMP_PNG" "$TMP_ICONSET/icon_512x512@2x.png"
  iconutil -c icns "$TMP_ICONSET" -o "$ICON_ICNS"
fi

echo "[3/4] Assembling .app bundle at $APP_DIR..."
rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR"
cp "$BIN_PATH" "$MACOS_DIR/$APP_NAME"
chmod +x "$MACOS_DIR/$APP_NAME"
cp "$ICON_ICNS" "$RESOURCES_DIR/AppIcon.icns"

cat > "$CONTENTS_DIR/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleDevelopmentRegion</key>
    <string>zh_CN</string>
    <key>CFBundleExecutable</key>
    <string>${APP_NAME}</string>
    <key>CFBundleIconFile</key>
    <string>AppIcon</string>
    <key>CFBundleIdentifier</key>
    <string>${BUNDLE_ID}</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleName</key>
    <string>Apple Music 歌词翻译</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleShortVersionString</key>
    <string>1.2.0</string>
    <key>CFBundleVersion</key>
    <string>3</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>LSUIElement</key>
    <true/>
    <key>NSAppleEventsUsageDescription</key>
    <string>需要读取 Apple Music 或 Spotify 当前播放的曲目名称、歌手及播放进度，以同步显示并翻译歌词。</string>
</dict>
</plist>
EOF

echo "[4/4] Cleaning extended attributes & signing bundle (ad-hoc)..."
xattr -cr "$APP_DIR" 2>/dev/null || true
codesign --force --deep --sign - "$APP_DIR"
touch "$APP_DIR"

echo "Done! App built at:"
echo "  $APP_DIR"
echo "Run with: open \"$APP_DIR\""
