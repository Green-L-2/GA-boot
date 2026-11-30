#!/bin/zsh
# Antigravity 代理启动（方案 A：单应用作用域，2026-11-22 改造）
# 原理：不再用 launchctl setenv 写全局环境，改用 open --env 只给 Antigravity
#       进程树注入代理变量。其它 GUI 应用与系统代理彻底无关，
#       代理端口的死活不再影响任何其它应用的登录和网络。
#
# 用法：
#   zsh antigravity_proxy_on.sh                    # 自动读取系统代理当前端口并启动
#   zsh antigravity_proxy_on.sh 10909              # 手动指定端口（系统代理关闭时）
#   zsh antigravity_proxy_on.sh 10909 --restart    # Antigravity 已在运行时，先退出再带代理重启
#
# 注意：
#   1. 变量只在"启动瞬间"注入 → 今后必须始终用本脚本启动 Antigravity；
#      从 Dock 点开 = 无代理实例（直连 Google 会超时）。
#   2. 若 Antigravity 已在运行，open 只会激活旧实例、不会注入变量，
#      此时脚本会拒绝并提示加 --restart。

set -u

MAIN_PATTERN='Antigravity.app/Contents/MacOS/Antigravity'
LS_PATTERN='Antigravity.app/Contents/Resources/bin/language_server'

PORT=""
RESTART=0
for arg in "$@"; do
  case "$arg" in
    --restart) RESTART=1 ;;
    *[!0-9]*)  echo "参数错误：端口必须是数字。"; exit 1 ;;
    *)         PORT="$arg" ;;
  esac
done

echo "========== Antigravity 代理启动（单应用作用域） =========="

# 1. 迁移清理：清掉旧版 launchctl 方案可能遗留的全局代理变量
LEGACY=0
for k in HTTP_PROXY HTTPS_PROXY http_proxy https_proxy NO_PROXY no_proxy; do
  if [ -n "$(launchctl getenv "$k" 2>/dev/null)" ]; then
    launchctl unsetenv "$k"
    echo "已清理历史遗留全局变量: $k"
    LEGACY=1
  fi
done
[ "$LEGACY" = "1" ] && echo ""

# 2. 确定端口：优先手动指定，否则读系统代理
if [ -n "$PORT" ]; then
  echo "端口来源：手动指定 ($PORT)"
else
  sysport=$(scutil --proxy 2>/dev/null | awk '/HTTPPort/{print $3}')
  enable=$(scutil --proxy 2>/dev/null | awk '/HTTPEnable/{print $3}')
  if [ "$enable" != "1" ] || [ -z "$sysport" ]; then
    echo "系统代理当前未开启（HTTPEnable=${enable:-空}, Port=${sysport:-空}）。"
    echo "请先在代理客户端里开启系统代理，或手动指定端口："
    echo "  zsh $0 <端口>      例如：zsh $0 10909"
    exit 1
  fi
  PORT="$sysport"
  echo "端口来源：系统代理 ($PORT)"
fi

# 3. 验证端口可用（404 = 域名可达，属正常）
code=$(curl -x "http://127.0.0.1:$PORT" -s -o /dev/null -w '%{http_code}' --max-time 8 https://oauth2.googleapis.com/ 2>/dev/null)
curl_rc=$?
if [ "$curl_rc" -ne 0 ] || [ -z "$code" ] || [ "$code" = "000" ]; then
  echo "错误：端口 $PORT 无响应。请确认代理客户端正在运行、端口正确。"
  exit 1
fi
echo "端口验证：可用 (HTTP $code)"

# 4. 已在运行的处理：open 对已运行实例只激活、不注入变量
if pgrep -f "$MAIN_PATTERN" >/dev/null 2>&1; then
  if [ "$RESTART" = "1" ]; then
    echo "Antigravity 正在运行，先退出..."
    osascript -e 'tell application "Antigravity" to quit' 2>/dev/null
    sleep 3
    pkill -9 -f "$MAIN_PATTERN" 2>/dev/null
    pkill -9 -f "$LS_PATTERN" 2>/dev/null
    sleep 2
  else
    echo "错误：Antigravity 已在运行（当前实例没有代理变量）。"
    echo "  带代理重启：zsh $0 $PORT --restart"
    exit 1
  fi
elif pgrep -f "$LS_PATTERN" >/dev/null 2>&1; then
  echo "发现残留 language_server，正在清理旧进程..."
  pkill -9 -f "$LS_PATTERN" 2>/dev/null
  sleep 1
fi

# 5. open --env 启动：变量只进入 Antigravity 进程树，不碰全局
proxy="http://127.0.0.1:$PORT"
if ! open --env HTTP_PROXY="$proxy" \
     --env HTTPS_PROXY="$proxy" \
     --env http_proxy="$proxy" \
     --env https_proxy="$proxy" \
     --env NO_PROXY="localhost,127.0.0.1,::1" \
     --env no_proxy="localhost,127.0.0.1,::1" \
     -a Antigravity; then
  echo "错误：无法启动 Antigravity，请检查应用是否已安装。"
  exit 1
fi
echo "已启动 Antigravity（代理 $proxy，仅本应用生效）"

# 6. 自检：language_server 应连代理端口，且无外部直连
echo "等待约 10 秒后自检..."
sleep 10
ls_pid=$(pgrep -f "$LS_PATTERN --standalone" | head -1)
if [ -n "$ls_pid" ]; then
  via_proxy=$(lsof -nP -a -p "$ls_pid" -iTCP:$PORT 2>/dev/null | grep -c ESTABLISHED)
  direct=$(lsof -nP -a -p "$ls_pid" -iTCP 2>/dev/null | grep -v 127.0.0.1 | grep -c ESTABLISHED)
  echo "language_server PID: $ls_pid"
  echo "到代理 $PORT 的连接数: $via_proxy"
  echo "外部直连数（应为 0）: $direct"
  if [ "$via_proxy" -gt 0 ] && [ "$direct" -eq 0 ]; then
    echo "自检：PASS —— 代理注入生效"
  else
    echo "自检：FAIL —— 代理注入疑似未生效，请把以上输出发给排查"
  fi
else
  echo "警告：language_server 未启动（可能仍在初始化，稍后可手动复查）"
fi
echo "提醒：今后请始终通过本脚本启动 Antigravity；Dock 直接点开 = 无代理直连。"
echo "=========================================================="
