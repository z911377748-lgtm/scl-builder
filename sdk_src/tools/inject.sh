#!/bin/bash
# ============================================================
# IPA 注入脚本（macOS）
#
# 用法：
#   ./inject.sh <原始.ipa> <动态库.dylib> <签名证书名> [输出.ipa]
#
# 动态库名称：
#   优先读取同目录 libname.conf（后台打包时自动生成）；
#   没有时用 DYLIB_NAME 环境变量；再没有则默认 SCLAlertView。
#   所有路径与 otool 检查都基于该名称，改库名不需要改脚本。
#
# 链接模式：
#   MODE=strong（默认）强链接 —— 删除 dylib 会导致 App 启动崩溃（防移除）
#   MODE=weak         弱链接 —— 删除 dylib 后 App 仍可启动（仅调试用）
#
# 环境变量： MODE / ENTITLEMENTS / DYLIB_NAME
# ============================================================
set -euo pipefail

IPA="${1:?用法: ./inject.sh <app.ipa> <动态库.dylib> <证书名> [out.ipa]}"
DYLIB="${2:?缺少 dylib 路径}"
IDENTITY="${3:?缺少签名证书名（security find-identity -v -p codesigning 查看）}"
OUT="${4:-injected.ipa}"
MODE="${MODE:-strong}"
ENTITLEMENTS="${ENTITLEMENTS:-}"

HERE="$(cd "$(dirname "$0")" && pwd)"

# 读取库名（后台打包自动生成 libname.conf）
if [ -f "$HERE/libname.conf" ]; then
  # shellcheck disable=SC1091
  . "$HERE/libname.conf"
fi
DYLIB_NAME="${DYLIB_NAME:-SCLAlertView}"
DYLIB_FILE="${DYLIB_FILE:-${DYLIB_NAME}.dylib}"
DYLIB_INSTALL_PATH="@executable_path/Frameworks/${DYLIB_FILE}"

say()  { printf '\n\033[1;36m%s\033[0m\n' "$*"; }
warn() { printf '\033[1;33m%s\033[0m\n' "$*"; }
die()  { printf '\033[1;31m错误: %s\033[0m\n' "$*" >&2; exit 1; }

[ -f "$IPA" ]   || die "找不到 IPA: $IPA"
[ -f "$DYLIB" ] || die "找不到 dylib: $DYLIB"
command -v insert_dylib >/dev/null || die "缺少 insert_dylib，请执行: brew install insert_dylib"

say "1/8 动态库名称"
echo "  库名: $DYLIB_NAME"
echo "  产物: $DYLIB_FILE"
echo "  加载路径: $DYLIB_INSTALL_PATH"

say "2/8 检查 dylib 架构"
INFO="$(file "$DYLIB")"
echo "  $INFO"
case "$INFO" in
  *simulator*|*Simulator*) die "这是模拟器版 dylib，真机不能用。请改用 iphoneos/$DYLIB_FILE" ;;
esac
case "$INFO" in
  *arm64*) : ;;
  *) die "dylib 不是 arm64，无法用于真机" ;;
esac

say "3/8 解压 IPA"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
unzip -q "$IPA" -d "$WORK"
APP="$(find "$WORK/Payload" -maxdepth 1 -name '*.app' | head -1)"
[ -n "$APP" ] || die "IPA 里没有 .app"

EXEC_NAME="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$APP/Info.plist")"
EXEC="$APP/$EXEC_NAME"
[ -f "$EXEC" ] || die "找不到可执行文件: $EXEC"
echo "  Bundle ID: $(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Info.plist")"

say "4/8 复制 dylib"
mkdir -p "$APP/Frameworks"
cp "$DYLIB" "$APP/Frameworks/$DYLIB_FILE"

say "5/8 写入加载指令（MODE=$MODE）"
cp "$EXEC" "$EXEC.orig"
if [ "$MODE" = "weak" ]; then
  insert_dylib --weak --inplace --all-yes "$DYLIB_INSTALL_PATH" "$EXEC.orig" >/dev/null
  warn "  弱链接：删除 dylib 后 App 仍能启动（不推荐用于发货）"
else
  insert_dylib --inplace --all-yes "$DYLIB_INSTALL_PATH" "$EXEC.orig" >/dev/null
  echo "  强链接：删除 dylib 会导致 App 启动崩溃（防移除保护生效）"
fi
mv "$EXEC.orig" "$EXEC"
chmod +x "$EXEC"

say "6/8 验证加载指令"
if otool -l "$EXEC" | grep -q "LC_LOAD_WEAK_DYLIB"; then
  echo "  当前为弱链接（LC_LOAD_WEAK_DYLIB）"
elif otool -l "$EXEC" | grep -q "LC_LOAD_DYLIB"; then
  echo "  ✅ 当前为强链接（LC_LOAD_DYLIB）：删除 dylib 即崩溃"
else
  die "注入失败：没有写入加载指令"
fi
otool -L "$EXEC" | grep -i "$DYLIB_NAME" | sed 's/^/  /' || die "注入失败：没有找到 $DYLIB_FILE 的加载指令"

say "7/8 重签（dylib 先，App 后）"
codesign -f -s "$IDENTITY" "$APP/Frameworks/$DYLIB_FILE"
if [ -n "$ENTITLEMENTS" ] && [ -f "$ENTITLEMENTS" ]; then
  codesign -f -s "$IDENTITY" --entitlements "$ENTITLEMENTS" "$APP"
else
  codesign -f -s "$IDENTITY" "$APP"
fi
codesign --verify --deep --strict "$APP" || warn "  校验有警告，装机失败时请检查证书与描述文件"

say "8/8 打包"
rm -f "$OUT"
(cd "$WORK" && zip -qry "$OUT" Payload)
echo "  输出: $(cd "$(dirname "$OUT")" && pwd)/$(basename "$OUT")"
ls -lh "$OUT"

say "完成"
cat <<EOF

发货前自检：
  ./check_protection.sh $OUT

行为（MODE=$MODE）：
  用户删除/替换 Frameworks/$DYLIB_FILE → App 启动即崩溃（防移除）
  内部剥离：./uninject.sh <ipa> "证书名" out.ipa
EOF
