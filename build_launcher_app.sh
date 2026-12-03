#!/bin/zsh
set -euo pipefail

# 构建 GA Boot.app。
#   ./build_launcher_app.sh                 只构建到 ./GA Boot.app
#   ./build_launcher_app.sh --install       构建并安装到桌面
#   ./build_launcher_app.sh --install DIR   构建并安装到指定 .app 路径
#
# 构建产物自带完整脚本（Contents/Resources/scripts），可单独拷给他人使用，
# 不再依赖源码目录的绝对路径。

BASE="${0:A:h}"
APP="$BASE/GA Boot.app"
SCRIPTS_DIR="$APP/Contents/Resources/scripts"

mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources" "$SCRIPTS_DIR"

# 1. 启动器可执行文件
cp "$BASE/gproxy_launcher.sh" "$APP/Contents/MacOS/gproxy-launcher"
chmod +x "$APP/Contents/MacOS/gproxy-launcher"

# 2. 内嵌运行脚本（自包含分发：拷走 .app 即可用）
# 先清空再拷：cp 覆盖已存在的文件时会沿用目标文件的旧权限，
# 只 chmod +x 无法纠正「上次产物是 711」这种情况，重建出来的包仍是 711。
rm -rf "$SCRIPTS_DIR"
mkdir -p "$SCRIPTS_DIR"
# gproxy_common.sh 必须在清单里：其余脚本第一件事就是 source 它，
# 少了它打包出来的 .app 每个动作都只报一行「缺少 gproxy_common.sh」。
for f in antigravity_proxy_launch.sh antigravity_proxy_on.sh antigravity_proxy_off.sh gproxy_doctor.sh gproxy_port.sh gproxy_common.sh; do
  cp "$BASE/$f" "$SCRIPTS_DIR/$f"
  chmod 755 "$SCRIPTS_DIR/$f"
done

# 3. 监控 App 一并内嵌，使启动器在任意位置都能找到它
if [[ -d "$BASE/GProxyMonitor.app" ]]; then
  rm -rf "$APP/Contents/Resources/GProxyMonitor.app"
  ditto "$BASE/GProxyMonitor.app" "$APP/Contents/Resources/GProxyMonitor.app"
fi

# 4. 图标与 Info.plist
cp "$BASE/GProxyLauncher-Info.plist" "$APP/Contents/Info.plist"
cp "$BASE/AntigravityProxy.icns" "$APP/Contents/Resources/GProxy.icns"

codesign --force --deep --sign - "$APP" >/dev/null 2>&1 || codesign --force --sign - "$APP"
print -r -- "GA Boot launcher built: $APP"

if [[ "${1:-}" == "--install" ]]; then
  if pgrep -f '[G]ProxyUI --monitor' >/dev/null 2>&1; then
    pkill -TERM -f '[G]ProxyUI --monitor' 2>/dev/null || true
    sleep 1
    pkill -9 -f '[G]ProxyUI --monitor' 2>/dev/null || true
    print -r -- "已结束旧版 GA Boot 监控进程"
  fi
  # DEST 默认桌面；可用第二参数指定其他 .app 路径
  DEST="${2:-$HOME/Desktop/GA Boot.app}"
  BACKUP_DIR="$BASE/backups"
  mkdir -p "$BACKUP_DIR"
  BACKUP=""
  if [[ -d "$DEST" ]]; then
    BACKUP="$BACKUP_DIR/$(basename "$DEST").$(date +%Y%m%d-%H%M%S)"
    mv "$DEST" "$BACKUP"
  fi
  if ! ditto "$APP" "$DEST"; then
    [[ -n "$BACKUP" ]] && mv "$BACKUP" "$DEST"
    print -u2 "安装失败，已恢复原 App。"
    exit 1
  fi
  # 可选：把本机源码目录钉进「已安装副本」，让开发期改脚本立即生效。
  # 只影响这台机器上的 .app，不影响仓库里的可移植产物。
  if [[ -n "${GPROXY_INSTALL_HOME:-}" ]]; then
    LAUNCHER="$DEST/Contents/MacOS/gproxy-launcher"
    # shebang 必须留在第一行，因此在第 2 行插入 export
    { sed -n '1p' "$LAUNCHER"; print -r -- "export GPROXY_HOME=\"$GPROXY_INSTALL_HOME\""; sed '1d' "$LAUNCHER"; } > "$LAUNCHER.new"
    mv "$LAUNCHER.new" "$LAUNCHER"
    chmod +x "$LAUNCHER"
  fi
  codesign --force --deep --sign - "$DEST" >/dev/null 2>&1 || codesign --force --sign - "$DEST"
  touch "$DEST"
  print -r -- "已安装：$DEST"
  if [[ -n "$BACKUP" ]]; then
    print -r -- "旧 App 备份：$BACKUP"
  fi
fi

exit 0
