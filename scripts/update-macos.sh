#!/usr/bin/env bash
set -euo pipefail

# AppleMusicLyricsTranslator macOS 增量自动更新脚本
# 用法：
#   bash scripts/update-macos.sh
#   bash scripts/update-macos.sh --check
#   bash scripts/update-macos.sh --app "/Applications/AppleMusicLyricsTranslator.app" --tag v1.5.0
# 远程一行更新：
#   curl -fsSL https://raw.githubusercontent.com/Anon1009/AppleMusicLyricsTranslator/main/scripts/update-macos.sh | bash

REPO="${AMLT_REPO:-Anon1009/AppleMusicLyricsTranslator}"
APP_PATH=""
TARGET_TAG=""
CHECK_ONLY=0
NO_RELAUNCH=0

while [[ $# -gt 0 ]]; do
  case "$1" in
    --app)
      APP_PATH="${2:-}"
      shift 2
      ;;
    --tag)
      TARGET_TAG="${2:-}"
      shift 2
      ;;
    --check)
      CHECK_ONLY=1
      shift
      ;;
    --no-relaunch)
      NO_RELAUNCH=1
      shift
      ;;
    -h|--help)
      cat <<'HELP'
用法: update-macos.sh [选项]
  --app <path>     指定本地 AppleMusicLyricsTranslator.app 路径
  --tag <vX.Y.Z>   更新到指定 Release 标签（默认 latest）
  --check          仅检查是否有可用更新，不执行安装
  --no-relaunch    更新完成后不自动重启应用
HELP
      exit 0
      ;;
    *)
      echo "未知参数: $1" >&2
      exit 1
      ;;
  esac
done

find_app_path() {
  if [[ -n "$APP_PATH" ]]; then
    echo "$APP_PATH"
    return
  fi
  local candidates=(
    "/Applications/AppleMusicLyricsTranslator.app"
    "$HOME/Applications/AppleMusicLyricsTranslator.app"
    "$PWD/AppleMusicLyricsTranslator.app"
  )
  local running_bin
  running_bin="$(pgrep -fl "AppleMusicLyricsTranslator.app/Contents/MacOS/AppleMusicLyricsTranslator" 2>/dev/null | head -n1 | sed -E 's/^[0-9]+[[:space:]]+//' || true)"
  if [[ -n "$running_bin" ]]; then
    local running_app="${running_bin%/Contents/MacOS/AppleMusicLyricsTranslator}"
    if [[ -d "$running_app" ]]; then
      echo "$running_app"
      return
    fi
  fi
  for c in "${candidates[@]}"; do
    if [[ -d "$c" ]]; then
      echo "$c"
      return
    fi
  done
  echo ""
}

APP_PATH="$(find_app_path)"
if [[ -z "$APP_PATH" || ! -d "$APP_PATH" ]]; then
  echo "未找到已安装的 AppleMusicLyricsTranslator.app，请使用 --app 指定路径。" >&2
  exit 1
fi

BIN_PATH="$APP_PATH/Contents/MacOS/AppleMusicLyricsTranslator"
PLIST_PATH="$APP_PATH/Contents/Info.plist"
ICON_PATH="$APP_PATH/Contents/Resources/AppIcon.icns"

if [[ ! -f "$BIN_PATH" ]]; then
  echo "无效的应用包，缺少可执行文件: $BIN_PATH" >&2
  exit 1
fi

LOCAL_VER="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$PLIST_PATH" 2>/dev/null || echo "0.0.0")"
LOCAL_BIN_SHA="$(shasum -a 256 "$BIN_PATH" | awk '{print $1}')"
LOCAL_ICON_SHA=""
if [[ -f "$ICON_PATH" ]]; then
  LOCAL_ICON_SHA="$(shasum -a 256 "$ICON_PATH" | awk '{print $1}')"
fi

echo "本地应用: $APP_PATH (v$LOCAL_VER)"

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/amlt-update.XXXXXX")"
cleanup() { rm -rf "$TMP_DIR"; }
trap cleanup EXIT

if [[ -n "$TARGET_TAG" ]]; then
  BASE_DL_URL="https://github.com/$REPO/releases/download/$TARGET_TAG"
else
  BASE_DL_URL="https://github.com/$REPO/releases/latest/download"
fi

# Auto-detect macOS system proxy when shell proxy env vars are unset
CURL_PROXY_ARGS=()
if [[ -z "${https_proxy:-}${HTTPS_PROXY:-}${all_proxy:-}${ALL_PROXY:-}" ]] && command -v scutil >/dev/null 2>&1; then
  SYS_PROXY_URL="$(scutil --proxy 2>/dev/null | awk '
    /HTTPSEnable[[:space:]]*:/ { he = $3 }
    /HTTPSProxy[[:space:]]*:/  { hp = $3 }
    /HTTPSPort[[:space:]]*:/   { hport = $3 }
    /HTTPEnable[[:space:]]*:/  { e = $3 }
    /HTTPProxy[[:space:]]*:/   { p = $3 }
    /HTTPPort[[:space:]]*:/    { port = $3 }
    END {
      if (he == 1 && hp != "" && hport != "") printf "http://%s:%s", hp, hport
      else if (e == 1 && p != "" && port != "") printf "http://%s:%s", p, port
    }
  ')"
  if [[ -n "$SYS_PROXY_URL" ]]; then
    CURL_PROXY_ARGS=(--proxy "$SYS_PROXY_URL")
  fi
fi

curl_fetch() {
  local url="$1"
  local out="$2"
  local conn_timeout="$3"
  local max_time="$4"
  local show_progress="${5:-0}"
  local progress_flag=(-sS)
  if [[ "$show_progress" == "1" ]]; then
    progress_flag=(--progress-bar)
  fi
  local rc=0
  if (( ${#CURL_PROXY_ARGS[@]} > 0 )); then
    curl -fL "${progress_flag[@]}" "${CURL_PROXY_ARGS[@]}" --connect-timeout "$conn_timeout" --max-time "$max_time" "$url" -o "$out" || rc=$?
    if (( rc == 0 )) && [[ -s "$out" ]]; then
      return 0
    fi
    # Only fall back to direct if proxy itself failed to connect (curl exit 7/5/28/56/97)
    if (( rc == 5 || rc == 7 || rc == 28 || rc == 56 || rc == 97 )); then
      rm -f "$out"
      rc=0
      curl -fL "${progress_flag[@]}" --noproxy '*' --connect-timeout "$conn_timeout" --max-time "$max_time" "$url" -o "$out" || rc=$?
    fi
  else
    curl -fL "${progress_flag[@]}" --connect-timeout "$conn_timeout" --max-time "$max_time" "$url" -o "$out" || rc=$?
  fi
  if (( rc == 0 )) && [[ ! -s "$out" ]]; then
    return 22
  fi
  return "$rc"
}

MANIFEST_PATH="$TMP_DIR/update-manifest.json"
echo "正在检查更新清单..."
if ! curl_fetch "$BASE_DL_URL/update-manifest.json" "$MANIFEST_PATH" 8 20 0; then
  echo "未获取到增量更新清单 update-manifest.json（可能该 Release 尚未生成清单，或网络无法访问 GitHub）。" >&2
  exit 1
fi

# Parse manifest & select best strategy (delta vs full) via built-in python3
PLAN_FILE="$TMP_DIR/plan.env"
python3 - "$MANIFEST_PATH" "$LOCAL_VER" "$LOCAL_BIN_SHA" "$LOCAL_ICON_SHA" > "$PLAN_FILE" <<'PY'
import json, shlex, sys

manifest_path, local_ver, local_bin_sha, local_icon_sha = sys.argv[1:5]
with open(manifest_path, "r", encoding="utf-8") as f:
    m = json.load(f)

mac = m.get("macos") or {}
remote_ver = str(m.get("version", ""))
remote_tag = str(m.get("tag", f"v{remote_ver}"))
target_sha = str(mac.get("targetSha256", "")).lower()
icon_sha = str(mac.get("iconSha256", "")).lower()
full_asset = str(mac.get("fullAsset", ""))
full_sha = str(mac.get("fullSha256", "")).lower()
full_size = int(mac.get("fullSize", 0) or 0)

def version_parts(value):
    parts = value.split(".")
    if not 1 <= len(parts) <= 3 or not all(x.isascii() and x.isdigit() for x in parts):
        raise SystemExit("无法识别更新版本号")
    return tuple(map(int, parts)) + (0,) * (3 - len(parts))

up_to_date = version_parts(remote_ver) <= version_parts(local_ver) or (target_sha and local_bin_sha.lower() == target_sha)
mode = "none" if up_to_date else "full"
delta_asset = ""
delta_sha = ""
delta_fmt = ""
delta_size = 0
reuse_icon = False

if not up_to_date:
    for d in mac.get("deltas") or []:
        if not local_bin_sha or str(d.get("fromSha256", "")).lower() != local_bin_sha.lower():
            continue
        fmt = str(d.get("format", ""))
        if fmt not in ("bundle-v1+bsdiff40", "bundle-v1+gzdelta-v1"):
            continue
        reuse_icon = d.get("reuseIcon") is True
        if reuse_icon and (not icon_sha or local_icon_sha.lower() != icon_sha):
            continue
        mode = "delta"
        delta_asset = str(d.get("asset", ""))
        delta_sha = str(d.get("sha256", "")).lower()
        delta_fmt = fmt
        delta_size = int(d.get("size", 0) or 0)
        break

vals = {
    "REMOTE_VER": remote_ver,
    "REMOTE_TAG": remote_tag,
    "TARGET_SHA": target_sha,
    "REUSE_ICON": "1" if reuse_icon else "0",
    "FULL_ASSET": full_asset,
    "FULL_SHA": full_sha,
    "FULL_SIZE": str(full_size),
    "MODE": mode,
    "DELTA_ASSET": delta_asset,
    "DELTA_SHA": delta_sha,
    "DELTA_FMT": delta_fmt,
    "DELTA_SIZE": str(delta_size),
}
for k, v in vals.items():
    print(f"{k}={shlex.quote(v)}")
PY

# shellcheck disable=SC1090
source "$PLAN_FILE"

if [[ "$MODE" == "none" ]]; then
  echo "本机 v${LOCAL_VER} 无需更新。"
  exit 0
fi

RELEASE_DL_URL="https://github.com/$REPO/releases/download/$REMOTE_TAG"

format_bytes() {
  local b="$1"
  if (( b >= 1048576 )); then
    awk -v n="$b" 'BEGIN{printf "%.2f MB", n/1048576}'
  elif (( b >= 1024 )); then
    awk -v n="$b" 'BEGIN{printf "%.1f KB", n/1024}'
  else
    echo "${b} B"
  fi
}

echo "发现新版本: v$REMOTE_VER (当前 v$LOCAL_VER)"
if [[ "$MODE" == "delta" ]]; then
  echo "更新方式: 增量包 ($DELTA_FMT, $(format_bytes "$DELTA_SIZE")，相比完整包 $(format_bytes "$FULL_SIZE"))"
else
  echo "更新方式: 完整包回退 ($(format_bytes "$FULL_SIZE"))"
fi

if (( CHECK_ONLY == 1 )); then
  exit 0
fi

STAGED_APP="$TMP_DIR/AppleMusicLyricsTranslator.app"

apply_gzdelta() {
  local old_file="$1"
  local delta_file="$2"
  local out_file="$3"
  python3 - "$old_file" "$delta_file" "$out_file" <<'PY'
import gzip, struct, sys

old_path, delta_path, out_path = sys.argv[1:4]
with open(old_path, "rb") as old_f, gzip.open(delta_path, "rb") as gz, open(out_path, "wb") as out_f:
    magic = gz.read(8)
    if magic != b"GZDLTA01":
        raise SystemExit(f"Invalid gzdelta magic: {magic!r}")
    expected_size = struct.unpack("<Q", gz.read(8))[0]
    written = 0
    while True:
        op_b = gz.read(1)
        if not op_b:
            raise SystemExit("Unexpected EOF in gzdelta")
        op = op_b[0]
        if op == 0:
            break
        elif op == 1:
            off, length = struct.unpack("<QI", gz.read(12))
            old_f.seek(off)
            rem = length
            while rem > 0:
                buf = old_f.read(min(rem, 1048576))
                if not buf:
                    raise SystemExit("COPY out of bounds")
                out_f.write(buf)
                written += len(buf)
                rem -= len(buf)
        elif op == 2:
            (length,) = struct.unpack("<I", gz.read(4))
            rem = length
            while rem > 0:
                buf = gz.read(min(rem, 1048576))
                if not buf:
                    raise SystemExit("LITERAL truncated")
                out_f.write(buf)
                written += len(buf)
                rem -= len(buf)
        else:
            raise SystemExit(f"Unknown opcode: {op}")
    if written != expected_size:
        raise SystemExit(f"Size mismatch: {written} != {expected_size}")
PY
}

verify_staged_app() {
  local bin="$STAGED_APP/Contents/MacOS/AppleMusicLyricsTranslator"
  local sha
  [[ -x "$bin" ]] || return 1
  sha="$(shasum -a 256 "$bin" | awk '{print $1}')" || return 1
  [[ -n "$TARGET_SHA" && "$sha" == "$TARGET_SHA" ]] || return 1
  /usr/bin/codesign --verify --deep --strict "$STAGED_APP"
}

stage_delta() {
  # Called inside "if !", where Bash disables errexit. Check every operation.
  local patch_file="$TMP_DIR/delta.zip"
  local unpack="$TMP_DIR/delta"
  local staged_bin="$STAGED_APP/Contents/MacOS/AppleMusicLyricsTranslator"
  local got_patch_sha
  echo "正在下载增量补丁: $DELTA_ASSET ..."
  curl_fetch "$RELEASE_DL_URL/$DELTA_ASSET" "$patch_file" 10 120 1 || return 1
  got_patch_sha="$(shasum -a 256 "$patch_file" | awk '{print $1}')" || return 1
  [[ -n "$DELTA_SHA" && "$got_patch_sha" == "$DELTA_SHA" ]] || return 1
  [[ "$(shasum -a 256 "$BIN_PATH" | awk '{print $1}')" == "$LOCAL_BIN_SHA" ]] || return 1

  mkdir "$unpack" || return 1
  ditto -x -k "$patch_file" "$unpack" || return 1
  mv "$unpack/AppleMusicLyricsTranslator.app" "$STAGED_APP" || return 1
  mkdir -p "$STAGED_APP/Contents/MacOS" || return 1
  if [[ "$REUSE_ICON" == "1" ]]; then
    mkdir -p "$STAGED_APP/Contents/Resources" || return 1
    cp "$ICON_PATH" "$STAGED_APP/Contents/Resources/AppIcon.icns" || return 1
  fi
  case "$DELTA_FMT" in
    bundle-v1+bsdiff40)
      /usr/bin/bspatch "$BIN_PATH" "$staged_bin" "$unpack/binary.patch" || return 1 ;;
    bundle-v1+gzdelta-v1)
      apply_gzdelta "$BIN_PATH" "$unpack/binary.patch" "$staged_bin" || return 1 ;;
    *) return 1 ;;
  esac
  chmod 755 "$staged_bin" || return 1
  verify_staged_app
}

stage_full() {
  if [[ -z "$FULL_ASSET" ]]; then
    echo "更新清单缺少完整包文件名，无法继续。" >&2
    exit 1
  fi
  local zip_file="$TMP_DIR/full.zip"
  echo "正在下载完整包: $FULL_ASSET ..."
  curl_fetch "$RELEASE_DL_URL/$FULL_ASSET" "$zip_file" 10 180 1
  local got_zip_sha
  got_zip_sha="$(shasum -a 256 "$zip_file" | awk '{print $1}')"
  if [[ -z "$FULL_SHA" || "$got_zip_sha" != "$FULL_SHA" ]]; then
    echo "完整包 SHA-256 校验失败，已中止更新。" >&2
    exit 1
  fi
  local unpack_dir="$TMP_DIR/unpack"
  mkdir -p "$unpack_dir"
  ditto -x -k "$zip_file" "$unpack_dir"
  local extracted_app
  extracted_app="$(find "$unpack_dir" -maxdepth 2 -name "AppleMusicLyricsTranslator.app" -type d | head -n1)"
  if [[ -z "$extracted_app" ]]; then
    echo "压缩包内未找到 AppleMusicLyricsTranslator.app。" >&2
    exit 1
  fi
  rm -rf "$STAGED_APP"
  mv "$extracted_app" "$STAGED_APP"
  if ! verify_staged_app; then
    echo "完整包可执行文件或签名校验失败，已中止更新。" >&2
    exit 1
  fi
}

if [[ "$MODE" == "delta" ]]; then
  if ! stage_delta; then
    echo "增量更新失败，将回退完整包。" >&2
    stage_full
  fi
else
  stage_full
fi

echo "校验通过，正在原子替换本地应用..."
WAS_RUNNING=0
if pgrep -x AppleMusicLyricsTranslator >/dev/null 2>&1; then
  WAS_RUNNING=1
  pkill -x AppleMusicLyricsTranslator || true
  for _ in 1 2 3 4 5 6 7 8 9 10; do
    pgrep -x AppleMusicLyricsTranslator >/dev/null 2>&1 || break
    sleep 0.25
  done
fi

PARENT_DIR="$(dirname "$APP_PATH")"
BACKUP_APP="$PARENT_DIR/.AppleMusicLyricsTranslator.app.bak.$$"
rm -rf "$BACKUP_APP"

if mv "$APP_PATH" "$BACKUP_APP"; then
  if mv "$STAGED_APP" "$APP_PATH"; then
    touch "$APP_PATH"
  else
    echo "替换失败，正在回滚到旧版本..." >&2
    mv "$BACKUP_APP" "$APP_PATH" || true
    exit 1
  fi
else
  echo "无法移动目标应用（可能需要管理员权限写入 ${PARENT_DIR}）。" >&2
  exit 1
fi

echo "已成功更新至 v${REMOTE_VER}！"
if (( NO_RELAUNCH == 0 )) && (( WAS_RUNNING == 1 )); then
  if ! open "$APP_PATH"; then
    mv "$APP_PATH" "$STAGED_APP" && mv "$BACKUP_APP" "$APP_PATH" && open "$APP_PATH"
    exit 1
  fi
  echo "已重新启动 AppleMusicLyricsTranslator。"
fi

rm -rf "$BACKUP_APP"
