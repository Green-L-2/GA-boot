#!/bin/zsh
set -u

# 脚本自定位：BASE 默认取本脚本所在目录，可用 GPROXY_HOME 覆盖。
# 目录可整体移动（含打包进 .app 的 Resources/scripts），无需改脚本。
BASE="${GPROXY_HOME:-${0:A:h}}"
PORT_SH="$BASE/gproxy_port.sh"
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
if [[ -r "$BASE/gproxy_common.sh" ]]; then
  source "$BASE/gproxy_common.sh"
fi
if [[ -n "${ANTIGRAVITY_PROXY_LOG:-}" ]]; then
  LOG="$ANTIGRAVITY_PROXY_LOG"
elif (( ${+functions[gp_state_root_ready]} )); then
  LOG="$(gp_state_root_ready)/launch.log"
else
  LOG="${TMPDIR:-/tmp}/gaboot_launch_$(id -u).log"
fi
MONITOR_LOCK="${TMPDIR:-/tmp}/gproxy_monitor_launch.lock"

show_error() {
  [[ -x "$UI_BIN" ]] && "$UI_BIN" --error --message "$1" >/dev/null 2>&1 || true
}

# 界面优先：所有「检测 → 注入 → 启动 → 重试」都收敛到 GProxyUI 里，
# 这个脚本只负责把窗口拉起来，然后让它自己决定要不要自动启动。
# 理由：代理没开时 shell 的唯一出路是弹错误框并 exit，用户开完代理
# 回来没有任何可点的东西，只能退掉重开——这正是要修的行为。
if pgrep -f '[G]ProxyUI --monitor' >/dev/null 2>&1; then
  # 已经在跑：唤起已有主窗口，不重复拉起新实例。
  open "$UI_APP" >/dev/null 2>&1 || true
  exit 0
fi

if [[ ! -x "$UI_BIN" ]]; then
  show_error "GA Boot 界面组件缺失，请运行 build_gproxy_ui.sh 重新构建。"
  exit 1
fi

# 初始端口只用于界面首屏显示，真正的端口在点击/自动启动时由
# gproxy_port.sh 现场判定，所以这里取不到也不影响后续。
json_proxy() {
  local raw="$1" value
  if command -v jq >/dev/null 2>&1; then
    value=$(print -r -- "$raw" | jq -r '.proxy // ""' 2>/dev/null)
  else
    value=$(print -r -- "$raw" | sed -n 's/.*"proxy":\([^,}]*\).*/\1/p' | tr -d '"')
  fi
  [[ "$value" = "null" ]] && value=""
  print -r -- "$value"
}

MONITOR_PROXY=""
if [[ -x "$PORT_SH" ]]; then
  MONITOR_PROXY=$(json_proxy "$(zsh "$PORT_SH" --quick 2>/dev/null)")
fi
if [[ -z "$MONITOR_PROXY" ]] && source "$BASE/gproxy_common.sh" 2>/dev/null; then
  gp_read_proxy
  if (( http_on == 1 )); then
    MONITOR_PROXY="http://${http_host:-127.0.0.1}:$http_port"
  elif (( https_on == 1 )); then
    MONITOR_PROXY="http://${https_host:-127.0.0.1}:$https_port"
  elif (( socks_on == 1 )); then
    MONITOR_PROXY="socks5h://${socks_host:-127.0.0.1}:$socks_port"
  fi
fi

if [[ ! -L "$LOG" ]]; then
  print -r -- "$(date '+%F %T') 打开监控界面 proxy=${MONITOR_PROXY:-none}" > "$LOG" 2>/dev/null || true
  chmod 600 "$LOG" 2>/dev/null || true
fi
# 锁只用来避免同时开出两个窗口。以前是纯 mkdir 锁：进程被强杀或
# 上一次 open 卡住时锁目录会残留，之后每次双击都静默 exit 0——
# 用户看到的现象就是「点了没反应」。所以锁里写 PID，发现持有者已死就接管。
if ! mkdir "$MONITOR_LOCK" 2>/dev/null; then
  lock_pid=$(cat "$MONITOR_LOCK/pid" 2>/dev/null || true)
  if [[ -n "$lock_pid" ]] && kill -0 "$lock_pid" 2>/dev/null; then
    exit 0
  fi
  rm -rf "$MONITOR_LOCK" 2>/dev/null || true
  if ! mkdir "$MONITOR_LOCK" 2>/dev/null; then
    exit 0
  fi
fi
print -r -- "$$" > "$MONITOR_LOCK/pid" 2>/dev/null || true
trap 'rm -rf "$MONITOR_LOCK" 2>/dev/null || true' EXIT
typeset -a launch_args
launch_args=(--monitor --interval 2 --auto-launch)
if [[ -n "$MONITOR_PROXY" ]]; then
  launch_args+=(--proxy "$MONITOR_PROXY")
fi
if ! open -n "$UI_APP" --args "${launch_args[@]}" >/dev/null 2>&1; then
  show_error "未能打开 GA Boot 监控卡片，请检查 GProxyMonitor.app 是否完整。"
  exit 1
fi
rm -rf "$MONITOR_LOCK" 2>/dev/null || true
trap - EXIT
exit 0
