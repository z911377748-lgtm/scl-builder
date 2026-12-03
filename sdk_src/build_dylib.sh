#!/bin/bash
# ============================================================
# SCLAlertView 成品 .dylib 构建脚本（macOS + Xcode，直接编译，不用 SwiftPM）
#
# 为什么不用 SwiftPM：SwiftPM 不支持同一 target 混用 Swift 与 Objective-C。
# 本脚本分别用 clang 编 Objective-C（constructor 入口）、swiftc 编 Swift，
# 再链接成一个 Mach-O 动态库。
#
# 产物：
#   output/iphoneos/SCLAlertView.dylib   真机 arm64
#   output/simulator/SCLAlertView.dylib  模拟器 arm64
#
# 用法：
#   ./build_dylib.sh "客户名" "配置URL" "激活URL" "app_id" "密钥" 300
# ============================================================
set -euo pipefail

CUSTOMER="${1:?缺少客户名}"
CONFIG_URL="${2:?缺少配置接口地址}"
ACTIVATE_URL="${3:-}"
APP_ID="${4:?缺少 app_id}"
SECRET="${5:?缺少 HMAC 密钥}"
POLL="${6:-15}"

HERE="$(cd "$(dirname "$0")" && pwd)"
SRC="$HERE/SCLAlertView"
CONFIG_FILE="$SRC/BackendControl/SCLCustomerConfig.swift"
OBJC_FILE="$SRC/BackendControl/SCLDylibEntry.m"
OUT="$HERE/output"
BUILD="$HERE/.dylibbuild"

echo "==> 客户: $CUSTOMER / $APP_ID"

command -v xcrun  >/dev/null || { echo "!! 需要 macOS + Xcode"; exit 2; }
command -v swiftc >/dev/null || { echo "!! 需要 swiftc"; exit 2; }
command -v python3 >/dev/null || { echo "!! 需要 python3"; exit 2; }

# ---------- 1) 固化客户配置 ----------
python3 - "$CONFIG_FILE" "$CONFIG_URL" "$ACTIVATE_URL" "$APP_ID" "$SECRET" "$POLL" <<'PY'
import sys
path, cfg, act, appid, secret, poll = sys.argv[1:7]
s = open(path, encoding='utf-8').read()
for k, v in {
    '__SCL_CONFIG_URL__': cfg,
    '__SCL_ACTIVATE_URL__': act,
    '__SCL_APP_ID__': appid,
    '__SCL_SECRET__': secret,
    '__SCL_POLL__': poll,
}.items():
    s = s.replace(k, v)
open(path, 'w', encoding='utf-8').write(s)
print('==> 客户配置已固化')
PY

# ---------- 2) 清理 ----------
rm -rf "$OUT" "$BUILD"
mkdir -p "$OUT/iphoneos" "$OUT/simulator" "$BUILD"

# 用数组保存，兼容路径中含空格
SWIFT_ARR=()
while IFS= read -r f; do
  SWIFT_ARR+=("$f")
done < <(find "$SRC" -name '*.swift' | sort)

echo "==> Swift 源文件数: ${#SWIFT_ARR[@]}"
[ "${#SWIFT_ARR[@]}" -gt 0 ] || { echo "!! 未找到 Swift 源文件"; exit 3; }
[ -f "$OBJC_FILE" ] || { echo "!! 缺少 $OBJC_FILE"; exit 3; }

# ---------- 3) 编译函数 ----------
build_one() {
  local SDK_NAME="$1" TRIPLE="$2" ARCH="$3" DEST="$4" TAG="$5"
  local SDK
  SDK=$(xcrun --sdk "$SDK_NAME" --show-sdk-path)
  echo "==> 编译 $TAG (arch=$ARCH, sdk=$SDK_NAME)"

  # 3a) Objective-C（constructor 入口）-> 对象文件
  xcrun --sdk "$SDK_NAME" clang \
    -arch "$ARCH" -isysroot "$SDK" -fobjc-arc -O2 \
    -c "$OBJC_FILE" -o "$BUILD/entry_${TAG}.o"

  # 3b) Swift + ObjC 对象 -> 动态库
  #     直接把 .o 传给 swiftc，链接器会保留它（constructor 不会丢）
  swiftc -emit-library -O -parse-as-library -module-name SCLAlertView \
    -target "$TRIPLE" -sdk "$SDK" \
    -framework UIKit -framework Foundation \
    -Xlinker -install_name -Xlinker @rpath/SCLAlertView.dylib \
    -Xlinker -rpath -Xlinker /usr/lib/swift \
    "${SWIFT_ARR[@]}" "$BUILD/entry_${TAG}.o" \
    -o "$DEST"

  echo "==> 产出: $DEST"
}

# ---------- 4) 真机 / 模拟器 ----------
build_one iphoneos        arm64-apple-ios13.0            arm64 "$OUT/iphoneos/SCLAlertView.dylib"  ios
build_one iphonesimulator arm64-apple-ios13.0-simulator arm64 "$OUT/simulator/SCLAlertView.dylib" sim

# ---------- 5) ad-hoc 签名 ----------
echo "==> ad-hoc 签名"
codesign -f -s - "$OUT/iphoneos/SCLAlertView.dylib" 2>/dev/null || true
codesign -f -s - "$OUT/simulator/SCLAlertView.dylib" 2>/dev/null || true

# ---------- 6) 校验 ----------
echo "==> Mach-O 校验："
file "$OUT/iphoneos/SCLAlertView.dylib" "$OUT/simulator/SCLAlertView.dylib"

# ---------- 7) 说明 + 打包 ----------
cat > "$OUT/README.txt" <<EOF
SCLAlertView 成品动态库 (dylib)
================================
客户: $CUSTOMER
App ID: $APP_ID
生成时间: $(date '+%Y-%m-%d %H:%M:%S')

文件：
  iphoneos/SCLAlertView.dylib     真机 arm64
  simulator/SCLAlertView.dylib    模拟器

域名/AppID/密钥已固化进二进制。dylib 被加载时 constructor 自动连接后台并弹窗，
客户无需写任何代码。

使用方式：
  真机（重签名/注入）：把 dylib 放入 App 的 Frameworks 目录，
    用 insert_dylib 添加 LC_LOAD_DYLIB：
      insert_dylib @executable_path/Frameworks/SCLAlertView.dylib <App二进制> --all-yes --weak
    然后 codesign --force --sign <证书> 重签整个 App。
  模拟器：DYLD_INSERT_LIBRARIES=...dylib 启动。
  Frida：Module.load('...dylib') 后自动触发。

配置接口: $CONFIG_URL
激活接口: $ACTIVATE_URL
EOF

cat > "$OUT/config.json" <<EOF
{
  "customer": "$CUSTOMER",
  "app_id": "$APP_ID",
  "config_url": "$CONFIG_URL",
  "activate_url": "$ACTIVATE_URL"
}
EOF

PKG="$HERE/SCLAlertView_${CUSTOMER}_${APP_ID}_dylib.zip"
rm -f "$PKG"
(cd "$OUT" && zip -rq "$PKG" . 2>/dev/null || zip -rq "$(basename "$PKG")" .)
echo "==> 完成: $PKG"
ls -lh "$PKG"
