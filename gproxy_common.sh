#!/bin/zsh
# gproxy_common.sh — 各脚本共用的纯工具函数（不执行任何动作）
#
# 为什么单独一个文件：以下三块逻辑原先在 5 个脚本里各抄了一份，
#   1) regex_escape —— pgrep/pkill -f 走扩展正则，路径里的 "." 会当通配符，
#      带括号/方括号时整个模式失配，判出来的是「没在运行」；
#   2) JSON 字符串转义与 null 输出；
#   3) scutil --proxy 解析（HTTP/HTTPS/SOCKS 三组开关与端口）。
# 抄多份的后果是修一处漏一处：2026-12-02 审查发现 on.sh 的 json_escape 缺 \r，
# off.sh 的 pkill 模式与 on.sh 不一致，都是复制时走样。
#
# 用法（必须用 zsh source，不要用 sh 执行）：
#   source "${0:A:h}/gproxy_common.sh" || { print -u2 -- "缺少 gproxy_common.sh"; exit 1; }
#
# 约定：本文件只定义函数；gp_read_proxy 会写下面这几个变量到调用者作用域，
# 名字固定，调用方不要再自己起别名，否则「统一」就没意义了：
#   GP_PROXY_RAW  http_enable  http_port  http_on
#   https_enable  https_port
#   socks_enable  socks_port  socks_on   any_proxy_on

# 未读之前先给空值，避免 set -u 下被引用时报未定义
GP_PROXY_RAW=""
http_enable="";  http_host="";  http_port="";  http_on=0
https_enable=""; https_host=""; https_port=""; https_on=0
socks_enable=""; socks_host=""; socks_port=""; socks_on=0
any_proxy_on=0

# 逐字符转义扩展正则元字符。其余脚本共用这一份实现。
regex_escape() {
  local s="$1" out="" ch i
  for (( i = 1; i <= ${#s}; i++ )); do
    ch="${s[i]}"
    case "$ch" in
      '\\'|'.'|'['|']'|'('|')'|'{'|'}'|'*'|'+'|'?'|'|'|'^'|'$') out="$out\\$ch" ;;
      *) out="$out$ch" ;;
    esac
  done
  print -rn -- "$out"
}

# JSON 字符串内容转义（不含外层引号）
json_str() {
  local s="$1"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  s="${s//$'\n'/\\n}"
  s="${s//$'\t'/\\t}"
  s="${s//$'\r'/\\r}"
  print -rn -- "$s"
}

# 空值输出 JSON null（不加引号），有值输出带引号的字符串
jstr()  { local v="$1"; if [[ -z "$v" ]]; then print -rn -- "null"; else print -rn -- "\"$(json_str "$v")\""; fi }
# 空值输出 JSON null，有值原样输出（数字、布尔字面量）
jnum()  { local v="$1"; if [[ -z "$v" ]]; then print -rn -- "null"; else print -rn -- "$v"; fi }
jbool() { if [[ "${1:-0}" == "1" ]]; then print -rn -- "true"; else print -rn -- "false"; fi }

# ---------------------------------------------------------------------------
# 状态目录
# 快照与端口缓存都落在 ~/Library/Application Support/<产品名>/ 下。
# 产品更名（G Proxy → GA Boot）时目录名跟着变，所以这里集中一处，
# 并附带一次性迁移：老目录还在、新目录还没有时，整体搬过去。
# 用 mv 而不是 cp：同一卷内是原子改名，权限与时间戳原样保留；
# 竞争时后到的一方看不到老目录，自然跳过，不需要加锁。
# ---------------------------------------------------------------------------
GP_STATE_DIR_NAME="GA Boot"
GP_STATE_DIR_LEGACY="GProxy"

# 状态根目录。GPROXY_STATE_DIR 可整体覆盖（测试与高级用户用），
# 覆盖时不迁移，因为调用方已经明确指定了位置。
gp_state_root() {
  if [[ -n "${GPROXY_STATE_DIR:-}" ]]; then
    print -rn -- "${GPROXY_STATE_DIR}"
    return
  fi
  local base="$HOME/Library/Application Support"
  local new="$base/$GP_STATE_DIR_NAME"
  local old="$base/$GP_STATE_DIR_LEGACY"
  if [[ -d "$old" && ! -e "$new" ]]; then
    local parent="$base"
    [[ -d "$parent" ]] || mkdir -p "$parent" 2>/dev/null || true
    # 迁移失败不是致命错误：新目录建不出来时下面的 mkdir -p 会再报一次，
    # 但绝不能因为迁移失败就让脚本整体退出——数据还在老位置，只是没搬成功。
    if mv "$old" "$new" 2>/dev/null; then
      chmod 700 "$new" 2>/dev/null || true
    fi
  fi
  print -rn -- "$new"
}

# 确保状态根目录存在且权限收紧，打印它的路径
gp_state_root_ready() {
  local d="$(gp_state_root)"
  mkdir -p "$d" 2>/dev/null || true
  chmod 700 "$d" 2>/dev/null || true
  print -rn -- "$d"
}

# ---------------------------------------------------------------------------
# 直连探测（纯 VPN / TUN 判定）
# 不带代理对两个域名各 curl 一次，两者都 rc==0 且 HTTP 码非 000 才算「系统路由已通」。
# 不加 -k：保留 TLS 证书校验，避免 Captive Portal 之类的劫持页造成假通。
# 用法：gp_probe_direct <url1> <url2> [建连超时秒=2] [总超时秒=3]
# 结果：返回 0/1；GP_DIRECT_CODE / GP_DIRECT_CODE2 为两次 HTTP 码，GP_DIRECT_TIME 为第一次耗时。
# ---------------------------------------------------------------------------
GP_DIRECT_CODE=""; GP_DIRECT_CODE2=""; GP_DIRECT_TIME=""

gp_probe_direct() {
  local u1="$1" u2="$2" ct="${3:-2}" mt="${4:-3}" out1 rc1 out2 rc2
  GP_DIRECT_CODE=""; GP_DIRECT_CODE2=""; GP_DIRECT_TIME=""
  out1=$(curl -s -o /dev/null -w '%{http_code} %{time_total}' \
         --connect-timeout "$ct" --max-time "$mt" "$u1" 2>/dev/null)
  rc1=$?
  GP_DIRECT_CODE="${out1%% *}"
  [[ "$out1" == *" "* ]] && GP_DIRECT_TIME="${out1#* }"
  [[ "$rc1" -eq 0 && -n "$GP_DIRECT_CODE" && "$GP_DIRECT_CODE" != "000" ]] || return 1
  out2=$(curl -s -o /dev/null -w '%{http_code} %{time_total}' \
         --connect-timeout "$ct" --max-time "$mt" "$u2" 2>/dev/null)
  rc2=$?
  GP_DIRECT_CODE2="${out2%% *}"
  [[ "$rc2" -eq 0 && -n "$GP_DIRECT_CODE2" && "$GP_DIRECT_CODE2" != "000" ]] || return 1
  return 0
}

# ---------------------------------------------------------------------------
# 系统代理
# 现实问题：只开 SOCKS 的客户端（Clash/Surge 的纯 socks 模式）HTTPEnable=0，
# 只看 HTTP 会把它判成「没开代理」。所以这里两组都读，任一组开着就算开。
# GPROXY_SCUTIL_BIN 仅用于测试：换成固定输出的假 scutil。
# ---------------------------------------------------------------------------
gp_proxy_field() {  # key —— 取 scutil --proxy 输出里某一行的第 3 列
  print -r -- "${GP_PROXY_RAW:-}" | awk -v k="$1" '$1==k {print $3; exit}'
}

gp_read_proxy() {
  local sc="${GPROXY_SCUTIL_BIN:-scutil}"
  GP_PROXY_RAW="$("$sc" --proxy 2>/dev/null || true)"

  http_enable="$(gp_proxy_field HTTPEnable)";   http_host="$(gp_proxy_field HTTPProxy)";   http_port="$(gp_proxy_field HTTPPort)"
  https_enable="$(gp_proxy_field HTTPSEnable)"; https_host="$(gp_proxy_field HTTPSProxy)"; https_port="$(gp_proxy_field HTTPSPort)"
  socks_enable="$(gp_proxy_field SOCKSEnable)"; socks_host="$(gp_proxy_field SOCKSProxy)"; socks_port="$(gp_proxy_field SOCKSPort)"

  http_on=0;  [[ "$http_enable" == "1" && -n "$http_port" ]] && http_on=1
  https_on=0; [[ "$https_enable" == "1" && -n "$https_port" ]] && https_on=1
  socks_on=0; [[ "$socks_enable" == "1" && -n "$socks_port" ]] && socks_on=1
  any_proxy_on=0; (( http_on == 1 || https_on == 1 || socks_on == 1 )) && any_proxy_on=1
}
