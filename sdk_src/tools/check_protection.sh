#!/bin/bash
# ============================================================
# 发货前自检：确认 IPA 已按"删除 dylib 即崩溃"的方式注入
#
# 用法：
#   ./check_protection.sh <injected.ipa>
#
# 库名优先读取同目录 libname.conf（后台打包时自动生成），
# 也可用 DYLIB_NAME 环境变量覆盖，默认 SCLAlertView。
# ============================================================
set -uo pipefail

IPA="${1:?用法: ./check_protection.sh <injected.ipa>}"
HERE="$(cd "$(dirname "$0")" && pwd)"
if [ -f "$HERE/libname.conf" ]; then
  # shellcheck disable=SC1091
  . "$HERE/libname.conf"
fi
DYLIB_NAME="${DYLIB_NAME:-SCLAlertView}"
DYLIB_FILE="${DYLIB_FILE:-${DYLIB_NAME}.dylib}"

ok()   { printf '  \033[1;32m✅ %s\033[0m\n' "$*"; }
bad()  { printf '  \033[1;31m❌ %s\033[0m\n' "$*"; }
info() { printf '  \033[1;36m•\033[0m %s\n' "$*"; }

[ -f "$IPA" ] || { echo "找不到 IPA: $IPA"; exit 1; }

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
unzip -q "$IPA" -d "$WORK" || { echo "解压失败"; exit 1; }

APP="$(find "$WORK/Payload" -maxdepth 1 -name '*.app' | head -1)"
if [ -z "$APP" ]; then echo "IPA 里没有 .app"; exit 1; fi

EXEC_NAME="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$APP/Info.plist" 2>/dev/null)"
EXEC="$APP/$EXEC_NAME"

echo
echo "IPA: $IPA"
info "Bundle: $(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Info.plist" 2>/dev/null)"
info "库名: $DYLIB_NAME ($DYLIB_FILE)"
echo

FAIL=0

DY="$APP/Frameworks/$DYLIB_FILE"
if [ -f "$DY" ]; then
  ok "dylib 已放入 Frameworks/ ($(du -h "$DY" | cut -f1))"
else
  bad "缺少 Frameworks/$DYLIB_FILE"
  FAIL=1
fi

if otool -l "$EXEC" 2>/dev/null | grep -q "LC_LOAD_WEAK_DYLIB"; then
  bad "弱链接（LC_LOAD_WEAK_DYLIB）：删除 dylib 后 App 仍能启动，保护不生效"
  FAIL=1
elif otool -l "$EXEC" 2>/dev/null | grep -q "LC_LOAD_DYLIB"; then
  if otool -L "$EXEC" | grep -qi "$DYLIB_NAME"; then
    ok "强链接（LC_LOAD_DYLIB）：删除 dylib 后 App 启动即崩溃"
  else
    bad "有 LC_LOAD_DYLIB 但没有 $DYLIB_NAME 引用"
    FAIL=1
  fi
else
  bad "主二进制里没有加载指令，注入未生效"
  FAIL=1
fi

if [ -f "$DY" ]; then
  if codesign -v "$DY" 2>/dev/null; then
    ok "dylib 签名有效"
  else
    bad "dylib 签名无效（用户侧加载会被系统拒绝）"
    FAIL=1
  fi

  ARCH="$(file "$DY")"
  case "$ARCH" in
    *arm64*) ok "dylib 架构 arm64（真机）" ;;
    *) bad "dylib 架构不对：$ARCH"; FAIL=1 ;;
  esac

  if strings "$DY" 2>/dev/null | grep -q "__SCL_CONFIG_URL__"; then
    bad "dylib 内仍是占位符，客户配置未固化"
    FAIL=1
  else
    URL="$(strings "$DY" 2>/dev/null | grep -m1 'https://' | head -1)"
    if [ -n "$URL" ]; then ok "客户配置已固化（$URL）"; fi
  fi
fi

if codesign --verify --deep --strict "$APP" 2>/dev/null; then
  ok "App 整体签名有效"
else
  bad "App 签名校验失败"
  FAIL=1
fi

echo
if [ "$FAIL" -eq 0 ]; then
  printf '\033[1;32m保护已生效：删除 %s 会导致 App 启动崩溃。可以发货。\033[0m\n\n' "$DYLIB_FILE"
  exit 0
fi
printf '\033[1;31m存在问题，按上面 ❌ 项修复（通常是 MODE=weak 或漏签）。\033[0m\n\n'
exit 1
