#!/bin/zsh
set -u

# 脚本自定位：BASE 默认取本脚本所在目录，可用 GPROXY_HOME 覆盖。
# 目录可整体移动（含打包进 .app 的 Resources/scripts），无需改脚本。
BASE="${GPROXY_HOME:-${0:A:h}}"
ON="$BASE/antigravity_proxy_on.sh"
# 监控 App 查找顺序：显式环境变量 → 同级目录 → 上层目录（.app/Contents/Resources 形态）
if [ -n "${GPROXY_MONITOR_APP:-}" ]; then
  UI_APP="$GPROXY_MONITOR_APP"
elif [ -d "$BASE/GProxyMonitor.app" ]; then
  UI_APP="$BASE/GProxyMonitor.app"
elif [ -d "${BASE:h}/GProxyMonitor.app" ]; then
  UI_APP="${BASE:h}/GProxyMonitor.app"
else
  UI_APP="$BASE/GProxyMonitor.app"
fi
UI_BIN="$UI_APP/Contents/MacOS/GProxyUI"
LOG="${ANTIGRAVITY_PROXY_LOG:-/tmp/antigravity_proxy_launch.log}"
MONITOR_LOCK="${TMPDIR:-/tmp}/gproxy_monitor_launch.lock"

show_error() {
  [[ -x "$UI_BIN" ]] && "$UI_BIN" --error --message "$1" >/dev/null 2>&1 || true
}

# 读系统代理：先认 HTTP，再认 SOCKS（只开 SOCKS 的客户端也要能取到端口）。
# 精确匹配键名，避免 HTTPPort 与 SOCKSPort 互相误匹配。
proxy_raw=$(scutil --proxy 2>/dev/null || true)
pv() { print -r -- "$proxy_raw" | awk -v k="$1" '$1==k {print $3; exit}' }
HTTP_EN=$(pv HTTPEnable); HTTP_PT=$(pv HTTPPort)
SOCKS_EN=$(pv SOCKSEnable); SOCKS_PT=$(pv SOCKSPort)
if [ "$HTTP_EN" = "1" ] && [ -n "$HTTP_PT" ]; then
  MONITOR_PROXY="http://127.0.0.1:$HTTP_PT"
elif [ "$SOCKS_EN" = "1" ] && [ -n "$SOCKS_PT" ]; then
  MONITOR_PROXY="socks5h://127.0.0.1:$SOCKS_PT"
else
  MONITOR_PROXY="http://127.0.0.1:10909"
fi

if ! pgrep -f '[G]ProxyUI --monitor' >/dev/null 2>&1; then
  if mkdir "$MONITOR_LOCK" 2>/dev/null; then
    trap 'rmdir "$MONITOR_LOCK" 2>/dev/null || true' EXIT
    if ! pgrep -f '[G]ProxyUI --monitor' >/dev/null 2>&1; then
      if [[ ! -x "$UI_BIN" ]]; then
        show_error "G Proxy 界面组件缺失，请运行 build_gproxy_ui.sh 重新构建；Antigravity 仍将继续启动。"
      elif ! open -n "$UI_APP" --args --monitor --proxy "$MONITOR_PROXY" --interval 2 >/dev/null 2>&1; then
        show_error "未能打开 G Proxy 监控卡片；Antigravity 仍将继续启动。"
      fi
    fi
    rmdir "$MONITOR_LOCK" 2>/dev/null || true
    trap - EXIT
  fi
fi

ARGS=()
if pgrep -f 'Antigravity.app/Contents/MacOS/Antigravity' >/dev/null 2>&1; then
  btn=$("$UI_BIN" --confirm-restart 2>/dev/null) || exit 0
  [ "$btn" = "restart" ] || exit 0
  ARGS+=(--restart)
fi

OUT=$(zsh "$ON" "${ARGS[@]}" 2>&1)
RC=$?
print -r -- "$OUT" > "$LOG"

if [ "$RC" -ne 0 ]; then
  show_error "$OUT"
fi
exit 0
