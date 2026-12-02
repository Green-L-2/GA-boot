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
http_enable="";  http_port="";  http_on=0
https_enable=""; https_port=""
socks_enable=""; socks_port=""; socks_on=0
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

  http_enable="$(gp_proxy_field HTTPEnable)";   http_port="$(gp_proxy_field HTTPPort)"
  https_enable="$(gp_proxy_field HTTPSEnable)"; https_port="$(gp_proxy_field HTTPSPort)"
  socks_enable="$(gp_proxy_field SOCKSEnable)"; socks_port="$(gp_proxy_field SOCKSPort)"

  http_on=0;  [[ "$http_enable" == "1" && -n "$http_port" ]] && http_on=1
  socks_on=0; [[ "$socks_enable" == "1" && -n "$socks_port" ]] && socks_on=1
  any_proxy_on=0; (( http_on == 1 || socks_on == 1 )) && any_proxy_on=1
}
