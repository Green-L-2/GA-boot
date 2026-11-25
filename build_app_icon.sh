#!/bin/zsh
set -euo pipefail

BASE="${0:A:h}"
BUILD_DIR=$(mktemp -d "${TMPDIR:-/tmp}/antigravity-proxy-icon.XXXXXX")
trap 'rm -r "$BUILD_DIR"' EXIT

swift "$BASE/make_app_icon.swift" "$BUILD_DIR/AppIcon.iconset"
iconutil -c icns "$BUILD_DIR/AppIcon.iconset" -o "$BASE/AntigravityProxy.icns"

if [[ "${1:-}" == "--install" ]]; then
  APP="$HOME/Desktop/Antigravity 代理启动.app"
  [[ -d "$APP/Contents/Resources" ]] || {
    print -u2 "未找到桌面 App：$APP"
    exit 1
  }
  cp "$BASE/AntigravityProxy.icns" "$APP/Contents/Resources/GProxy.icns"
  codesign --force --sign - "$APP"
  touch "$APP"
  print -r -- "已安装并签名：$APP"
fi
