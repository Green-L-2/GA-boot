#!/bin/zsh
set -euo pipefail

# 构建 GProxyMonitor.app（原生 SwiftUI 监控窗口）。
#
# 关键：必须显式指定 -target，否则 swiftc 会把「当前系统版本」写进
# LC_BUILD_VERSION 的 minos，导致产物在别人的旧 Mac 上直接起不来。
#
#   ./build_gproxy_ui.sh                    默认 arm64 + macOS 13.0
#   ARCH=x86_64 ./build_gproxy_ui.sh        指定架构（需在 Intel 机器或有完整 Xcode 的机器上跑）
#   MACOS_MIN=12.0 ./build_gproxy_ui.sh     指定最低系统版本

BASE="${0:A:h}"
APP="$BASE/GProxyMonitor.app"
ARCH="${ARCH:-arm64}"
MACOS_MIN="${MACOS_MIN:-13.0}"
TARGET="${ARCH}-apple-macos${MACOS_MIN}"

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

swiftc -O -parse-as-library -swift-version 5 \
  -target "$TARGET" \
  -framework AppKit -framework SwiftUI -framework CFNetwork \
  -o "$APP/Contents/MacOS/GProxyUI" "$BASE/GProxyUI.swift"

# 剥掉本地符号表：__LINKEDIT 占原二进制 63%，strip -x 后 1.34M -> 0.58M。
# 顺序不能反：必须在 codesign 之前，签完再 strip 会让签名失效，运行直接 Killed: 9。
strip -x "$APP/Contents/MacOS/GProxyUI"

cp "$BASE/GProxyMonitor-Info.plist" "$APP/Contents/Info.plist"
cp "$BASE/AntigravityProxy.icns" "$APP/Contents/Resources/GProxy.icns"

# Info.plist 的最低系统版本与二进制保持一致，避免声明与实际不符
/usr/libexec/PlistBuddy -c "Set :LSMinimumSystemVersion $MACOS_MIN" "$APP/Contents/Info.plist"

codesign --force --sign - "$APP"
print -r -- "GA Boot UI built: $APP (target $TARGET)"

# 自检：打印实际写进二进制的 minos，与 plist 对照
actual=$(otool -l "$APP/Contents/MacOS/GProxyUI" | awk '/minos/{print $2; exit}')
print -r -- "二进制 minos=$actual  plist LSMinimumSystemVersion=$MACOS_MIN  架构=$(lipo -archs "$APP/Contents/MacOS/GProxyUI")"
print -r -- "二进制体积=$(stat -f %z "$APP/Contents/MacOS/GProxyUI") 字节（已 strip）"
