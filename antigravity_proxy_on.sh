#!/bin/zsh
# Antigravity 代理启动（方案 A：单应用作用域，2026-11-22 改造）
# 原理：不再用 launchctl setenv 写全局环境，改用 open --env 只给 Antigravity
#       进程树注入代理变量。其它 GUI 应用与系统代理彻底无关，
#       代理端口的死活不再影响任何其它应用的登录和网络。
#
# 用法：
#   zsh antigravity_proxy_on.sh                       # 读系统代理端口并启动
#   zsh antigravity_proxy_on.sh 10909                 # 手动指定端口（系统代理关闭时）
#   zsh antigravity_proxy_on.sh 10909 --restart       # 已在运行则先退出再带代理重启
#   zsh antigravity_proxy_on.sh 10909 --json          # 输出一行 JSON，供 GUI 调用
#   zsh antigravity_proxy_on.sh 10909 --json --selfcheck-wait=0
#   zsh antigravity_proxy_on.sh 10909 --json --dry-run # 只校验端口，不启动
#
# --json 模式：不打印人读文本，所有提示进 JSON 的 messages 数组；自检等待
#   默认 0 秒（GUI 不能被阻塞），文本模式仍为 10 秒。
# --dry-run：走到「校验端口」为止，不退出已有实例、不启动 Antigravity。
#
# 退出码：0 成功；1 失败（参数错 / 端口不可用 / 已在运行 / 启动失败）
#
# 注意：
#   1. 变量只在"启动瞬间"注入 → 今后必须始终用本脚本启动 Antigravity；
#      从 Dock 点开 = 无代理实例（直连 Google 会超时）。
#   2. 若 Antigravity 已在运行，open 只会激活旧实例、不会注入变量，
#      此时脚本会拒绝并提示加 --restart。

set -u

# 应用路径必须和诊断脚本、界面用同一条来源：都认 GPROXY_ANTIGRAVITY_APP。
# 以前这里用 -a Antigravity 按名字启动，装了两份时 LaunchServices 选哪份不由我们决定，
# 而 doctor 报的是另一份，结果「检查说没跑，其实跑了」或反过来。
# pgrep / pkill 的 -f 走的是扩展正则，不是字面匹配。直接把路径塞进去有两个坑：
#   'Antigravity.app' 里的 '.' 会当通配符，也能匹配 AntigravityXapp；
#   路径里带 '(' '[' '+' 时（例如 /Users/x/App (beta)/Antigravity.app）整个模式失配，
#   结果是「正在运行也说没运行」，on.sh 会重复拉起、off.sh 说没在运行直接跳过。
# 转义实现与其余脚本共用同一份：gproxy_common.sh。
# 共用函数（regex_escape / JSON 转义 / scutil 解析）集中在 gproxy_common.sh。
# 缺了它父进程只会看到一行中文报错，而不是半截 JSON。
for _common_dir in "${0:A:h}" "${GPROXY_HOME:-}"; do
  if [[ -n "$_common_dir" && -r "$_common_dir/gproxy_common.sh" ]]; then
    source "$_common_dir/gproxy_common.sh"
    break
  fi
done
if ! (( ${+functions[gp_read_proxy]} )); then
  print -u2 -- "缺少 gproxy_common.sh（应与本脚本放在同一目录）"
  exit 1
fi
unset _common_dir

APP_PATH="${GPROXY_ANTIGRAVITY_APP:-/Applications/Antigravity.app}"
MAIN_PATTERN="$(regex_escape "$APP_PATH/Contents/MacOS/Antigravity")"
LS_PATTERN="$(regex_escape "$APP_PATH/Contents/Resources/bin/language_server")"

PORT=""
PROXY_SCHEME="http"
PROXY_HOST="127.0.0.1"
MANUAL_PROXY=""
DIRECT_MODE=0
RESTART=0
JSON=0
DRY_RUN=0
SELFCHECK_WAIT=""
for arg in "$@"; do
  case "$arg" in
    --direct)           DIRECT_MODE=1 ;;
    --restart)          RESTART=1 ;;
    --json)             JSON=1 ;;
    --dry-run)          DRY_RUN=1 ;;
    --selfcheck-wait=*) SELFCHECK_WAIT="${arg#*=}"
                        # 就地校验：放到后面会被「端口未定」等更早的 exit 挡掉，等于没校验。
                        if [[ "$SELFCHECK_WAIT" != <-> ]]; then
                          print -u2 -- "参数错误：--selfcheck-wait 必须是 0-60 的整数（收到：$SELFCHECK_WAIT）"
                          exit 1
                        fi
                        if (( SELFCHECK_WAIT > 60 )); then SELFCHECK_WAIT=60; fi ;;
    --*)                print -u2 -- "参数错误：未知选项 $arg"; exit 1 ;;
    <->)                PORT="$arg"; MANUAL_PROXY=""
                        if (( PORT < 1 || PORT > 65535 )); then
                          print -u2 -- "参数错误：端口必须在 1..65535 之间（收到：$PORT）"
                          exit 1
                        fi ;;
    *)                  if [[ "$arg" =~ '^(http|https|socks5|socks5h)://([^/:[:space:]]+):([0-9]+)$' ]]; then
                          PROXY_SCHEME="${match[1]}"
                          PROXY_HOST="${match[2]}"
                          PORT="${match[3]}"
                          if (( PORT < 1 || PORT > 65535 )); then
                            print -u2 -- "参数错误：端口必须在 1..65535 之间（收到：$PORT）"
                            exit 1
                          fi
                          MANUAL_PROXY="$arg"
                        else
                          print -u2 -- "参数错误：端口必须是数字或完整代理 URL（例如 10909 或 socks5h://127.0.0.1:1080）。"
                          exit 1
                        fi ;;
  esac
done

typeset -a MSGS
STAGE="init"
STATUS="error"
PORT_SOURCE=""
LEGACY_CLEANED=0
SELF_RAN=0; SELF_PID=""; SELF_VIA=0; SELF_DIRECT=0; SELF_PASS=0

log() {
  if (( JSON == 1 )); then MSGS+=("$1"); else print -r -- "$1"; fi
}

# JSON 转义与 jnum 来自 gproxy_common.sh。原先这里的 json_escape 少了 \r，
# 提示文本里一旦带回车就会输出非法 JSON，四处抄写导致修一处漏一处。

emit_json() {   # status stage message
  # 注意：status/stage 是 zsh 的特殊只读参数，必须换名
  local jstatus="$1" jstage="$2" jmessage="$3" first=1 m
  (( JSON == 1 )) || return 0
  print -rn -- "{\"status\":\"$(json_str "$jstatus")\""
  print -rn -- ",\"stage\":\"$(json_str "$jstage")\""
  print -rn -- ",\"message\":\"$(json_str "$jmessage")\""
  print -rn -- ",\"port\":$(jnum "$PORT")"
  print -rn -- ",\"port_source\":\"$(json_str "$PORT_SOURCE")\""
  print -rn -- ",\"proxy\":\"$(json_str "${PROXY_URL:-}")\""
  print -rn -- ",\"restarted\":$(jbool "$RESTART")"
  print -rn -- ",\"legacy_cleaned\":$(jbool "$LEGACY_CLEANED")"
  print -rn -- ",\"selfcheck\":{\"ran\":$(jbool "$SELF_RAN")"
  print -rn -- ",\"language_server_pid\":$(jnum "$SELF_PID")"
  print -rn -- ",\"connections_via_proxy\":$SELF_VIA"
  print -rn -- ",\"connections_direct\":$SELF_DIRECT"
  print -rn -- ",\"pass\":$(jbool "$SELF_PASS")}"
  print -rn -- ",\"messages\":["
  for m in "${MSGS[@]}"; do
    (( first == 1 )) || print -rn -- ","
    first=0
    print -rn -- "\"$(json_str "$m")\""
  done
  print -rn -- "]"
  print -r -- "}"
}

fail() {  # stage message
  STAGE="$1"
  local msg="$2"
  log "$msg"
  emit_json error "$1" "$msg"
  exit 1
}

# 优雅退出必须带超时。osascript 的 quit 是同步等待目标应用应答 Apple Event，
# 应用如果卡死（转菊花 / 无响应），这个调用也一起卡死，脚本再也走不到后面的
# pkill —— 表现就是「点重启后一直转圈，什么都没发生」。
# 这里把 osascript 扔到后台，最多等 5 秒，超时就杀掉继续走强杀分支。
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
  log "优雅退出超时（5 秒无响应），改为强制结束"
  return 1
}

log "========== Antigravity 代理启动（单应用作用域） =========="

# 1. 迁移清理：清掉旧版 launchctl 方案可能遗留的全局代理变量（dry-run 必须保持只读，跳过）
if (( DRY_RUN == 0 )); then
  for k in HTTP_PROXY HTTPS_PROXY http_proxy https_proxy NO_PROXY no_proxy; do
    if [ -n "$(launchctl getenv "$k" 2>/dev/null)" ]; then
      launchctl unsetenv "$k"
      log "已清理历史遗留全局变量: $k"
      LEGACY_CLEANED=1
    fi
  done
  (( LEGACY_CLEANED == 1 )) && log ""
fi

# 2. 确定代理模式：直连（VPN/TUN）、手动指定或系统代理
if (( DIRECT_MODE == 1 )); then
  PORT=""
  PORT_SOURCE="direct"
  PROXY_URL=""
  log "代理模式：VPN / TUN 直连（不注入代理环境变量）"

  direct_u1="${GPROXY_DIRECT_VERIFY_URL:-https://oauth2.googleapis.com/}"
  direct_u2="${GPROXY_DIRECT_VERIFY_URL_2:-https://generativelanguage.googleapis.com/}"
  c1=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 6 "$direct_u1" 2>/dev/null)
  rc1=$?
  c2=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 2 --max-time 6 "$direct_u2" 2>/dev/null)
  rc2=$?
  if (( rc1 != 0 )) || [ -z "$c1" ] || [ "$c1" = "000" ] || (( rc2 != 0 )) || [ -z "$c2" ] || [ "$c2" = "000" ]; then
    fail "verify_failed" "直连 Google API 不可达，请确认 VPN / TUN 或代理客户端已开启"
  fi
  log "直连验证：可用 (HTTP $c1 / $c2)"

  if (( DRY_RUN == 1 )); then
    log "预检模式：直连可用，不启动 Antigravity"
    emit_json ok dry_run "直连可用（VPN / TUN，预检未启动）"
    exit 0
  fi
else
  if [ -n "$MANUAL_PROXY" ]; then
    PORT_SOURCE="manual"
    log "代理来源：手动指定 ($PROXY_SCHEME://$PROXY_HOST:$PORT)"
  elif [ -n "$PORT" ]; then
    PROXY_SCHEME="http"
    PROXY_HOST="127.0.0.1"
    PORT_SOURCE="manual"
    log "端口来源：手动指定 ($PORT)"
  else
    # 系统代理统一由 gproxy_common.sh 解析：HTTP/HTTPS/SOCKS 三组一次读全，
    # 只开 SOCKS 的客户端不会被误判成「未开启」。
    gp_read_proxy

    # 先认 HTTP，其次 HTTPS，最后认 SOCKS
    if (( http_on == 1 )); then
      PORT="$http_port"; PROXY_SCHEME="http"; PROXY_HOST="${http_host:-127.0.0.1}"; PORT_SOURCE="system_proxy_http"
      log "代理来源：系统代理 HTTP ($PROXY_HOST:$PORT)"
    elif (( https_on == 1 )); then
      PORT="$https_port"; PROXY_SCHEME="http"; PROXY_HOST="${https_host:-127.0.0.1}"; PORT_SOURCE="system_proxy_https"
      log "代理来源：系统代理 HTTPS ($PROXY_HOST:$PORT)"
    elif (( socks_on == 1 )); then
      PORT="$socks_port"; PROXY_SCHEME="socks5h"; PROXY_HOST="${socks_host:-127.0.0.1}"; PORT_SOURCE="system_proxy_socks"
      log "代理来源：系统代理 SOCKS ($PROXY_HOST:$PORT)"
    else
      log "系统代理当前未开启（HTTPEnable=${http_enable:-空} HTTPPort=${http_port:-空} HTTPSEnable=${https_enable:-空} HTTPSPort=${https_port:-空} SOCKSEnable=${socks_enable:-空} SOCKSPort=${socks_port:-空}）。"
      log "请先在代理客户端里开启系统代理，或手动指定端口："
      log "  zsh $0 <端口>      例如：zsh $0 10909"
      PORT=""
      fail "no_system_proxy" "系统代理未开启，且没有手动指定端口"
    fi
  fi

  # 3. 验证端口可用（404 = 域名可达，属正常）
  PROXY_URL="$PROXY_SCHEME://$PROXY_HOST:$PORT"
  code=$(curl -x "$PROXY_URL" -s -o /dev/null -w '%{http_code}' --max-time 8 https://oauth2.googleapis.com/ 2>/dev/null)
  curl_rc=$?
  if [ "$curl_rc" -ne 0 ] || [ -z "$code" ] || [ "$code" = "000" ]; then
    fail "verify_failed" "代理 $PROXY_URL 无响应（curl rc=$curl_rc）。请确认代理客户端正在运行、端口正确"
  fi
  log "代理验证：可用 (HTTP $code)"

  if (( DRY_RUN == 1 )); then
    log "预检模式：端口可用，不启动 Antigravity"
    emit_json ok dry_run "端口 $PORT 可用（预检未启动）"
    exit 0
  fi
fi

# 4. 已在运行的处理：open 对已运行实例只激活、不注入变量
if pgrep -f "$MAIN_PATTERN" >/dev/null 2>&1; then
  if [ "$RESTART" = "1" ]; then
    log "Antigravity 正在运行，先退出..."
    # 同样按 APP_PATH 退出：装了两份时只退我们启动的那一份。
    graceful_quit "${APP_PATH:t:r}"
    sleep 3
    pkill -9 -f "$MAIN_PATTERN" 2>/dev/null
    pkill -9 -f "$LS_PATTERN" 2>/dev/null
    sleep 2
  else
    if (( DIRECT_MODE == 1 )); then
      fail "already_running" "Antigravity 已在运行，需要带 --restart 才会重新启动"
    else
      fail "already_running" "Antigravity 已在运行（当前实例没有代理变量），需要带 --restart 才会重启并注入"
    fi
  fi
elif pgrep -f "$LS_PATTERN" >/dev/null 2>&1; then
  log "发现残留 language_server，正在清理旧进程..."
  pkill -9 -f "$LS_PATTERN" 2>/dev/null
  sleep 1
fi

# 5. open 启动：直连模式不注入代理环境变量；代理模式仅注入本应用进程树
if (( DIRECT_MODE == 1 )); then
  if ! open -a "$APP_PATH"; then
    fail "open_failed" "无法启动 Antigravity（$APP_PATH），请检查应用是否已安装"
  fi
  log "已按系统路由（VPN / TUN）启动 Antigravity"
  log "=========================================================="
  emit_json ok launched "已按系统路由（VPN / TUN）启动 Antigravity"
  exit 0
fi

proxy="$PROXY_URL"
if ! open --env HTTP_PROXY="$proxy" \
     --env HTTPS_PROXY="$proxy" \
     --env http_proxy="$proxy" \
     --env https_proxy="$proxy" \
     --env NO_PROXY="localhost,127.0.0.1,::1" \
     --env no_proxy="localhost,127.0.0.1,::1" \
     -a "$APP_PATH"; then
  fail "open_failed" "无法启动 Antigravity（$APP_PATH），请检查应用是否已安装"
fi
log "已启动 Antigravity（代理 $proxy，仅本应用生效）"

# 6. 自检：language_server 应连代理端口，且无外部直连
if [ -z "$SELFCHECK_WAIT" ]; then
  if (( JSON == 1 )); then SELFCHECK_WAIT=0; else SELFCHECK_WAIT=10; fi
fi
if (( SELFCHECK_WAIT > 0 )); then
  log "等待约 $SELFCHECK_WAIT 秒后自检..."
  sleep "$SELFCHECK_WAIT"
fi

ls_pid=$(pgrep -f "$LS_PATTERN --standalone" | head -1)
if [ -n "$ls_pid" ]; then
  SELF_RAN=1
  SELF_PID="$ls_pid"
  lsof_out=$(lsof -nP -a -p "$ls_pid" -iTCP 2>/dev/null || true)
  via_proxy=$(print -r -- "$lsof_out" | grep ESTABLISHED | grep -c -E ":$PORT([[:space:]]|$)" || true)
  # 排除环回要同时含 [::1]（lsof -nP 对 v6 环回显示为 "TCP [::1]:x->[::1]:y"），
  # 若代理在局域网/远程主机上，也排除该代理目标以免被误算成外部直连。
  direct_lines=$(print -r -- "$lsof_out" | grep ESTABLISHED | grep -v -e '127\.0\.0\.1' -e '\[::1\]' || true)
  if [[ "$PROXY_HOST" != "127.0.0.1" && "$PROXY_HOST" != "localhost" && "$PROXY_HOST" != "::1" ]]; then
    proxy_pat="$(regex_escape "$PROXY_HOST"):$PORT([[:space:]]|$)"
    direct_lines=$(print -r -- "$direct_lines" | grep -v -E "$proxy_pat" || true)
  fi
  direct=$(print -r -- "$direct_lines" | grep -c . || true)
  SELF_VIA=${via_proxy:-0}; SELF_DIRECT=${direct:-0}
  log "language_server PID: $ls_pid"
  log "到代理 $PORT 的连接数: $SELF_VIA"
  log "外部直连数（应为 0）: $SELF_DIRECT"
  if (( SELF_VIA > 0 && SELF_DIRECT == 0 )); then
    SELF_PASS=1
    log "自检：PASS —— 代理注入生效"
  else
    log "自检：FAIL —— 代理注入疑似未生效，请把以上输出发给排查"
  fi
else
  log "警告：language_server 未启动（可能仍在初始化，稍后可手动复查）"
fi
log "提醒：今后请始终通过本脚本启动 Antigravity；Dock 直接点开 = 无代理直连。"
log "=========================================================="

emit_json ok launched "已用代理 $proxy 启动 Antigravity"
exit 0