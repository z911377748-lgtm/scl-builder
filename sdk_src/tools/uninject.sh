#!/bin/bash
# ============================================================
# 安全移除注入（macOS）
#
# 只删 dylib 文件不够：主二进制里还留着 LC_LOAD_DYLIB，
# 启动时 dyld 找不到库会崩溃。本脚本同时删除加载指令与文件。
#
# 用法：
#   ./uninject.sh <已注入.ipa> <签名证书名> [输出.ipa]
#
# 库名优先读取同目录 libname.conf，也可 DYLIB_NAME 覆盖，默认 SCLAlertView。
# 依赖：optool（brew install optool）
# ============================================================
set -euo pipefail

IPA="${1:?用法: ./uninject.sh <已注入.ipa> <证书名> [out.ipa]}"
IDENTITY="${2:?缺少签名证书名（security find-identity -v -p codesigning 查看）}"
OUT="${3:-uninjected.ipa}"
ENTITLEMENTS="${ENTITLEMENTS:-}"

HERE="$(cd "$(dirname "$0")" && pwd)"
if [ -f "$HERE/libname.conf" ]; then
  # shellcheck disable=SC1091
  . "$HERE/libname.conf"
fi
DYLIB_NAME="${DYLIB_NAME:-SCLAlertView}"
DYLIB_FILE="${DYLIB_FILE:-${DYLIB_NAME}.dylib}"

say()  { printf '\n\033[1;36m%s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m%s\033[0m\n' "$*"; }
die()  { printf '\033[1;31m错误: %s\033[0m\n' "$*" >&2; exit 1; }

[ -f "$IPA" ] || die "找不到 IPA: $IPA"
command -v optool >/dev/null || die "缺少 optool，请先执行: brew install optool（用于删除主二进制里的 LC_LOAD_DYLIB 加载指令）"

say "1/7 库名"
echo "  $DYLIB_FILE"

say "2/7 解压 IPA"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
unzip -q "$IPA" -d "$WORK"
APP="$(find "$WORK/Payload" -maxdepth 1 -name '*.app' | head -1)"
[ -n "$APP" ] || die "IPA 里没有 .app"

EXEC_NAME="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$APP/Info.plist")"
EXEC="$APP/$EXEC_NAME"
[ -f "$EXEC" ] || die "找不到可执行文件: $EXEC"

say "3/7 当前加载指令"
otool -L "$EXEC" | grep -i "$DYLIB_NAME" | sed 's/^/  /' || warn "  没有找到 $DYLIB_NAME 加载指令（可能已移除过）"

say "4/7 删除加载指令"
for p in "@executable_path/Frameworks/${DYLIB_FILE}" \
         "@rpath/${DYLIB_FILE}" \
         "@loader_path/Frameworks/${DYLIB_FILE}" \
         "@loader_path/${DYLIB_FILE}"; do
  if otool -L "$EXEC" | grep -qF "$p"; then
    echo "  移除: $p"
    optool uninstall -p "$p" -t "$EXEC" || warn "  optool 处理 $p 时返回非 0"
  fi
done

say "5/7 删除 dylib 文件"
rm -f "$APP/Frameworks/$DYLIB_FILE"
if [ -d "$APP/Frameworks" ] && [ -z "$(ls -A "$APP/Frameworks" 2>/dev/null)" ]; then
  rmdir "$APP/Frameworks" 2>/dev/null || true
  echo "  已删除空的 Frameworks 目录"
fi

say "6/7 验证"
if otool -L "$EXEC" | grep -qi "$DYLIB_NAME"; then
  otool -L "$EXEC" | grep -i "$DYLIB_NAME" | sed 's/^/  残留: /'
  die "仍有加载指令残留，请手动用 optool uninstall 处理后重试"
fi
echo "  ✅ 已无 $DYLIB_NAME 加载指令"

say "7/7 重签打包"
if [ -n "$ENTITLEMENTS" ] && [ -f "$ENTITLEMENTS" ]; then
  codesign -f -s "$IDENTITY" --entitlements "$ENTITLEMENTS" "$APP"
else
  codesign -f -s "$IDENTITY" "$APP"
fi
codesign --verify --deep --strict "$APP" || warn "  校验有警告，装机失败时请检查证书"
rm -f "$OUT"
(cd "$WORK" && zip -qry "$OUT" Payload)
echo "  输出: $(cd "$(dirname "$OUT")" && pwd)/$(basename "$OUT")"
ls -lh "$OUT"

say "完成：重新安装该 IPA 即可，注入已彻底移除且不会崩溃"
