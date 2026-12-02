#!/bin/zsh
# 启动器入口。本文件被复制进 .app 的 Contents/MacOS/，因此必须自定位，
# 不能写死绝对路径。查找顺序：
#   1. 环境变量 GPROXY_HOME 指定的目录
#   2. .app 内嵌 Resources/scripts（自包含分发形态）
#   3. 与本文件同级的构建目录（开发期直接运行）
set -u
SELF="${0:A:h}"                      # .app/Contents/MacOS
APP_CONTENTS="${SELF:h}"             # .app/Contents

if [[ -n "${GPROXY_HOME:-}" && -x "${GPROXY_HOME}/antigravity_proxy_launch.sh" ]]; then
  TARGET="${GPROXY_HOME}/antigravity_proxy_launch.sh"
elif [[ -x "${APP_CONTENTS}/Resources/scripts/antigravity_proxy_launch.sh" ]]; then
  TARGET="${APP_CONTENTS}/Resources/scripts/antigravity_proxy_launch.sh"
elif [[ -x "${SELF}/antigravity_proxy_launch.sh" ]]; then
  TARGET="${SELF}/antigravity_proxy_launch.sh"
else
  osascript -e 'display alert "GA Boot 启动失败" message "未找到 antigravity_proxy_launch.sh。请重新运行 build_launcher_app.sh 构建入口。"' >/dev/null 2>&1 || true
  exit 1
fi

exec "${TARGET}" "$@"
