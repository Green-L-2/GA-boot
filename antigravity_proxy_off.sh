#!/bin/zsh
# Antigravity 代理关闭（方案 A：单应用作用域，2026-11-22 改造）
# 方案 A 下代理变量只存在于 Antigravity 进程内部，全局环境无变量可清；
# "关闭代理" = 退出 Antigravity。若检测到旧方案遗留的全局变量，一并清除兜底。
#
# 用法：
#   zsh antigravity_proxy_off.sh    # 清理历史遗留全局变量 + 退出 Antigravity

set -u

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
if pgrep -f 'Antigravity.app/Contents/MacOS/Antigravity' >/dev/null 2>&1; then
  echo ""
  echo "退出 Antigravity..."
  osascript -e 'tell application "Antigravity" to quit' 2>/dev/null
  sleep 3
  pkill -9 -f 'Antigravity.app/Contents/MacOS/Antigravity' 2>/dev/null || true
  # 必须带完整路径匹配：只写 'language_server --standalone' 会命中任意目录下的同名进程，
  # 在别人机器上可能顺手杀掉无关程序。口径与 antigravity_proxy_on.sh 的 LS_PATTERN 保持一致。
  pkill -9 -f 'Antigravity.app/Contents/Resources/bin/language_server' 2>/dev/null || true
  echo "Antigravity 已退出。"
else
  echo ""
  echo "Antigravity 未在运行。"
fi

echo ""
echo "下次需要代理时：先开启系统代理 → zsh antigravity_proxy_on.sh"
echo "===================================================="
