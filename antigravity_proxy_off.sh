#!/bin/zsh
# Antigravity 代理关闭（方案 A：单应用作用域，2026-11-22 改造）
# 方案 A 下代理变量只存在于 Antigravity 进程内部，全局环境无变量可清；
# "关闭代理" = 退出 Antigravity。若检测到旧方案遗留的全局变量，一并清除兜底。
#
# 用法：
#   zsh antigravity_proxy_off.sh    # 清理历史遗留全局变量 + 退出 Antigravity

set -u

# 应用路径与 on.sh / doctor / 界面同一来源：都认 GPROXY_ANTIGRAVITY_APP。
# 以前这里写的是不带前缀的 'Antigravity.app/...'，会命中任意目录下的同名应用；
# 现在收敛到具体那一份，避免误杀另一处安装的实例。
# pgrep / pkill 的 -f 走扩展正则，不是字面匹配：路径里的 "." 会当通配符，
# 带括号或方括号时整个模式会失配。转义实现与其余脚本共用 gproxy_common.sh。
for _common_dir in "${0:A:h}" "${GPROXY_HOME:-}"; do
  if [[ -n "$_common_dir" && -r "$_common_dir/gproxy_common.sh" ]]; then
    source "$_common_dir/gproxy_common.sh"
    break
  fi
done
if ! (( ${+functions[regex_escape]} )); then
  print -u2 -- "缺少 gproxy_common.sh（应与本脚本放在同一目录）"
  exit 1
fi
unset _common_dir

APP_PATH="${GPROXY_ANTIGRAVITY_APP:-/Applications/Antigravity.app}"
MAIN_PATTERN="$(regex_escape "$APP_PATH/Contents/MacOS/Antigravity")"
LS_PATTERN="$(regex_escape "$APP_PATH/Contents/Resources/bin/language_server")"
APP_NAME="${APP_PATH:t:r}"

# 优雅退出带 5 秒上限：osascript 会同步等应用应答 Apple Event，
# 应用卡死时它也一起卡死，脚本就走不到后面的 pkill，表现为「关闭代理没反应」。
graceful_quit() {  # app_name
  local name="$1" pid i=0
  osascript -e 'on run argv' -e 'tell application (item 1 of argv) to quit' -e 'end run' -- "$name" >/dev/null 2>&1 &
  pid=$!
  while (( i < 50 )); do
    kill -0 "$pid" 2>/dev/null || return 0
    sleep 0.1
    (( i++ ))
  done
  kill -9 "$pid" 2>/dev/null
  echo "优雅退出超时（5 秒无响应），改为强制结束"
  return 1
}

echo "========== 关闭 Antigravity 代理（方案 A） =========="

# 1. 清理旧版 launchctl 方案遗留的全局代理变量（方案 A 下正常应为空）
FOUND=0
for k in HTTP_PROXY HTTPS_PROXY http_proxy https_proxy NO_PROXY no_proxy; do
  if [ -n "$(launchctl getenv "$k" 2>/dev/null)" ]; then
    launchctl unsetenv "$k"
    echo "已清除历史遗留全局变量: $k"
    FOUND=1
  fi
done
[ "$FOUND" = "0" ] && echo "全局环境干净：无遗留代理变量（方案 A 不写全局变量，符合预期）"

# 2. 退出 Antigravity（其进程内的代理变量随进程消失）
if pgrep -f "$MAIN_PATTERN" >/dev/null 2>&1; then
  echo ""
  echo "退出 Antigravity..."
  graceful_quit "$APP_NAME"
  sleep 3
  pkill -9 -f "$MAIN_PATTERN" 2>/dev/null || true
  # 必须带完整路径匹配：只写 'language_server --standalone' 会命中任意目录下的同名进程，
  # 在别人机器上可能顺手杀掉无关程序。口径与 antigravity_proxy_on.sh 的 LS_PATTERN 保持一致。
  pkill -9 -f "$LS_PATTERN" 2>/dev/null || true
  echo "Antigravity 已退出。"
else
  echo ""
  echo "Antigravity 未在运行。"
fi

echo ""
echo "下次需要代理时：先开启系统代理 → zsh antigravity_proxy_on.sh"
echo "===================================================="
