#!/bin/zsh
# gproxy_port.sh — 解析「当前可用的本地代理端口」，输出 JSON
#
# 为什么单独一个脚本：端口原先在两处各自取值（监控窗启动瞬间的 scutil 值 +
# 注入时再读一次），两边可能不一致。这里做成唯一实现，两边都调它。
#
# 用法：
#   ./gproxy_port.sh                 完整解析（校验 + 兜底扫描），输出 JSON
#   ./gproxy_port.sh --quick         只读系统代理/缓存，不发网络请求
#   ./gproxy_port.sh --port 10910    指定端口，只校验这一个
#   ./gproxy_port.sh --timeout 2     单个探测超时（秒，默认 3）
#   ./gproxy_port.sh --pretty        JSON 缩进
#   ./gproxy_port.sh --human         人类可读一行
#
# 解析顺序（先命中先用）：
#   manual > 系统代理 HTTP/HTTPS/SOCKS > VPN/TUN 直连探测 > 上次校验通过的缓存 > 并行扫描候选
# 「校验」= 拿该端口当代理访问 VERIFY_URL，curl rc=0 且 HTTP 码非 000。
#
# 退出码：0 找到可用端口；3 没找到；2 参数错误。
# --quick 不校验，端口可能已失效，只适合 UI 做「值有没有变化」的轮询。

set -u
zmodload zsh/datetime 2>/dev/null || true

SCRIPT_PATH="${0:A}"
VERIFY_URL="${GPROXY_PORT_VERIFY_URL:-https://oauth2.googleapis.com/}"
VERIFY_URL_2="${GPROXY_PORT_VERIFY_URL_2:-https://generativelanguage.googleapis.com/}"
TIMEOUT=3
QUICK=0
MANUAL=""
PRETTY=0
HUMAN=0

# 常见本地代理端口，仅作兜底扫描。本机 loopback 常年几十个端口在监听，
# 光看监听列表猜不出哪个是代理，必须真拿它当代理发一次请求才算数。
DEFAULT_CANDIDATES=(7890 7891 7897 1080 1087 2080 4780 8080 8888 8889 9090 10809 10909 10910 12334 20171 33210 6152 6153)
# GPROXY_PORT_CANDIDATES="1234 5678" 可整体替换候选表（自建客户端端口不常见时需要）
if [[ -n "${GPROXY_PORT_CANDIDATES:-}" ]]; then
  DEFAULT_CANDIDATES=(${=GPROXY_PORT_CANDIDATES})
fi
# 共用函数（JSON 转义 / scutil 解析）集中在 gproxy_common.sh。
# 找不到就直说并退出：缺了它 JSON 会退化成非法串，界面拿不到端口只能干等。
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

# 状态目录统一由 gproxy_common.sh 决定（产品改名后跟着变，并自动迁移老目录）。
# 必须放在 source 之后：gp_state_root_ready 是 common 里的函数，
# 提前求值只会得到 command not found，然后 CACHE_DIR 变空串，脚本继续往下跑。
CACHE_DIR="$(gp_state_root_ready)"
CACHE="$CACHE_DIR/last_port.json"

# 帮助文本只打印文件头注释：范围必须止于最后一行注释，越过一行就会把代码当帮助打出来。
usage() { sed -n '2,20p' "$SCRIPT_PATH" | sed 's/^# \{0,1\}//' }

while (( $# > 0 )); do
  case "$1" in
    --quick)   QUICK=1; shift ;;
    --pretty)  PRETTY=1; shift ;;
    --human)   HUMAN=1; shift ;;
    --port)    [[ $# -ge 2 ]] || { print -u2 -- "--port 缺取值"; exit 2 }; MANUAL="$2"; shift 2 ;;
    --timeout) [[ $# -ge 2 ]] || { print -u2 -- "--timeout 缺取值"; exit 2 }; TIMEOUT="$2"; shift 2 ;;
    --verify-url) [[ $# -ge 2 ]] || { print -u2 -- "--verify-url 缺取值"; exit 2 }; VERIFY_URL="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *) print -u2 -- "未知参数：$1（--help 查看用法）"; exit 2 ;;
  esac
done

if ! [[ "$TIMEOUT" =~ '^[0-9]+$' ]] || (( TIMEOUT < 1 || TIMEOUT > 30 )); then
  print -u2 -- "--timeout 必须是 1..30 的整数"; exit 2
fi
if [[ -n "$MANUAL" ]] && { ! [[ "$MANUAL" =~ '^[0-9]+$' ]] || (( MANUAL < 1 || MANUAL > 65535 )); }; then
  print -u2 -- "--port 必须是 1..65535 的整数"; exit 2
fi

# ---------- 系统代理 ----------
# json_str / jstr / jnum / jbool 与 scutil 解析都在 gproxy_common.sh。
# GPROXY_SCUTIL_BIN 测试钩子也一并搬过去，这里直接调。
gp_read_proxy
sysproxy_on=$any_proxy_on

# ---------- 缓存（上次校验通过的端口） ----------
# 超过 CACHE_TTL 的缓存不再采信：它只在「完整解析」里当兜底线索（本来还要重新校验），
# 但 --quick 是不校验就直接采纳的，陈旧端口会让界面首屏显示一个早就不存在的代理。
CACHE_TTL=86400
cache_port=""
cache_age=""
cache_scheme="http"
cache_host="127.0.0.1"
if [[ -f "$CACHE" ]]; then
  # 旧版本写盘时不设权限，历史文件可能还是 644。写盘路径（下面 chmod 600）只管新写的，
  # 读的时候补一次，否则老用户手上的文件永远不会被纠正。
  if [[ "$(stat -f '%Lp' "$CACHE" 2>/dev/null || echo '')" != "600" ]]; then
    chmod 600 "$CACHE" 2>/dev/null || true
  fi
  cache_parsed=$(python3 -c 'import json,sys,time
try:
    d=json.load(open(sys.argv[1]))
except Exception:
    sys.exit(0)
p=d.get("port")
if not isinstance(p,int):
    sys.exit(0)
s=d.get("saved_at")
age="" if not isinstance(s,(int,float)) else str(int(time.time()-s))
sch=d.get("scheme")
sch=sch if isinstance(sch,str) and sch else "http"
h=d.get("host")
h=h if isinstance(h,str) and h else "127.0.0.1"
print(f"{p}|{age}|{sch}|{h}")' "$CACHE" 2>/dev/null || true)
  if [[ -n "$cache_parsed" ]]; then
    IFS='|' read -r cache_port cache_age cache_scheme cache_host <<< "$cache_parsed"
    [[ -n "$cache_scheme" ]] || cache_scheme="http"
    [[ -n "$cache_host" ]] || cache_host="127.0.0.1"
  fi
fi
# 没有 saved_at（旧格式缓存）或超过 TTL 一律不采信：证明不了新鲜就当它已经失效，
# 代价只是少一条兜底线索（完整解析里的缓存本来也要重新校验）。
if [[ -z "$cache_age" ]] || (( cache_age > CACHE_TTL )); then
  cache_port=""
fi

# ---------- 校验 ----------
v_code=""; v_time=""
verify_proxy() {
  local scheme="$1" host="${2:-127.0.0.1}" port="$3" out rc
  out=$(curl -x "$scheme://$host:$port" -s -o /dev/null -w '%{http_code} %{time_total}' \
        --max-time "$TIMEOUT" "$VERIFY_URL" 2>/dev/null)
  rc=$?
  v_code="${out%% *}"
  if [[ "$out" == *" "* ]]; then v_time="${out#* }"; else v_time=""; fi
  [[ "$rc" -eq 0 && -n "$v_code" && "$v_code" != "000" ]]
}

found_port=""; found_scheme=""; found_host=""; found_source=""; found_verified=0
found_mode="none"
found_code=""; found_time=""
set_found() { found_port="$1"; found_scheme="$2"; found_source="$3"; found_verified="$4"
              found_host="${5:-127.0.0.1}"
              found_mode="proxy"
              found_code="$v_code"; found_time="$v_time" }

try_hint() {
  local port="$1" src="$2" host="${3:-127.0.0.1}"
  [[ -n "$port" ]] || return 1
  if verify_proxy http "$host" "$port"; then set_found "$port" http "$src" 1 "$host"; return 0; fi
  if verify_proxy socks5h "$host" "$port"; then set_found "$port" socks5h "$src" 1 "$host"; return 0; fi
  return 1
}

t_start=$EPOCHREALTIME
scanned=0

if [[ -n "$MANUAL" ]]; then
  try_hint "$MANUAL" manual 127.0.0.1 || true
elif (( QUICK == 1 )); then
  if (( http_on == 1 )); then
    set_found "$http_port" http system_proxy 0 "${http_host:-127.0.0.1}"
  elif (( https_on == 1 )); then
    set_found "$https_port" http system_proxy_https 0 "${https_host:-127.0.0.1}"
  elif (( socks_on == 1 )); then
    set_found "$socks_port" socks5h system_proxy 0 "${socks_host:-127.0.0.1}"
  elif [[ -n "$cache_port" ]]; then
    # scheme 也必须沿用缓存里的：代理只开 SOCKS 时写死 http 会让界面拿到的
    # 代理地址从第一次轮询起就不可用。
    set_found "$cache_port" "${cache_scheme:-http}" cache 0 "${cache_host:-127.0.0.1}"
  fi
else
  if (( http_on == 1 )); then try_hint "$http_port" system_proxy "${http_host:-127.0.0.1}" || true; fi
  if [[ -z "$found_port" ]] && (( https_on == 1 )); then try_hint "$https_port" system_proxy_https "${https_host:-127.0.0.1}" || true; fi
  if [[ -z "$found_port" ]] && (( socks_on == 1 )); then try_hint "$socks_port" system_proxy "${socks_host:-127.0.0.1}" || true; fi

  # 系统代理未开启/未命中时，先检测是否已由纯 VPN / TUN 接管系统路由，避免被后台残留监听端口抢占
  if [[ -z "$found_port" ]]; then
    verify_direct() {
      local out1 rc1 code1 time1 out2 rc2 code2
      out1=$(curl -s -o /dev/null -w '%{http_code} %{time_total}' \
             --connect-timeout 2 --max-time "$TIMEOUT" "$VERIFY_URL" 2>/dev/null)
      rc1=$?
      code1="${out1%% *}"
      [[ "$rc1" -eq 0 && -n "$code1" && "$code1" != "000" ]] || return 1
      out2=$(curl -s -o /dev/null -w '%{http_code} %{time_total}' \
             --connect-timeout 2 --max-time "$TIMEOUT" "$VERIFY_URL_2" 2>/dev/null)
      rc2=$?
      code2="${out2%% *}"
      [[ "$rc2" -eq 0 && -n "$code2" && "$code2" != "000" ]] || return 1
      time1=""; [[ "$out1" == *" "* ]] && time1="${out1#* }"
      found_mode="direct"
      found_source="direct"
      found_verified=1
      found_code="$code1"
      found_time="$time1"
      return 0
    }
    verify_direct || true
  fi

  if [[ -z "$found_port" && "$found_mode" != "direct" && -n "$cache_port" ]]; then
    try_hint "$cache_port" cache "${cache_host:-127.0.0.1}" || true
  fi

  if [[ -z "$found_port" && "$found_mode" != "direct" ]]; then
    typeset -A seen; typeset -a cands
    add_cand() { [[ -n "$1" ]] || return 0; [[ -n "${seen[$1]:-}" ]] && return 0; seen[$1]=1; cands+=("$1") }
    add_cand "$http_port"; add_cand "$https_port"; add_cand "$socks_port"; add_cand "$cache_port"
    for c in ${DEFAULT_CANDIDATES[@]}; do add_cand "$c"; done
    scanned=${#cands[@]}
    probe_one() {
      local p="$1" out
      out=$(curl -x "http://127.0.0.1:$p" -s -o /dev/null -w '%{http_code} %{time_total}' \
            --max-time "$TIMEOUT" "$VERIFY_URL" 2>/dev/null)
      print -r -- "$?|$out" >| "$tmpd/h_$p"
    }
    probe_socks() {
      local p="$1" out
      out=$(curl -x "socks5h://127.0.0.1:$p" -s -o /dev/null -w '%{http_code} %{time_total}' \
            --max-time "$TIMEOUT" "$VERIFY_URL" 2>/dev/null)
      print -r -- "$?|$out" >| "$tmpd/s_$p"
    }
    tmpd=$(mktemp -d "${TMPDIR:-/tmp}/gproxy_port.XXXXXX")
    # 同 doctor：正常路径会自行清理，但被外层超时杀掉时要靠 trap 兜底。
    # 信号 trap 里必须 exit，否则 zsh 清完目录会继续往下跑，被杀的进程照旧干活。
    cleanup_tmpd() { rm -rf "$tmpd" 2>/dev/null || true }
    trap cleanup_tmpd EXIT
    trap 'cleanup_tmpd; exit 143' INT TERM HUP
    for p in ${cands[@]}; do probe_one "$p" & done
    wait
    typeset -a socks_retry
    for p in ${cands[@]}; do
      line=$(cat "$tmpd/h_$p" 2>/dev/null || true)
      rc="${line%%|*}"; rest="${line#*|}"
      code="${rest%% *}"
      # 连接被拒（curl rc=7）= 该端口没在监听，不必再按 socks 试
      if [[ "$rc" == "0" && -n "$code" && "$code" != "000" ]]; then
        v_code="$code"; v_time=""
        [[ "$rest" == *" "* ]] && v_time="${rest#* }"
        set_found "$p" http scan 1
        break
      elif [[ "$rc" != "7" ]]; then
        socks_retry+=("$p")
      fi
    done
    if [[ -z "$found_port" ]] && (( ${#socks_retry[@]} > 0 )); then
      for p in ${socks_retry[@]}; do probe_socks "$p" & done
      wait
      for p in ${socks_retry[@]}; do
        line=$(cat "$tmpd/s_$p" 2>/dev/null || true)
        rc="${line%%|*}"; rest="${line#*|}"
        code="${rest%% *}"
        if [[ "$rc" == "0" && -n "$code" && "$code" != "000" ]]; then
          v_code="$code"; v_time=""
          [[ "$rest" == *" "* ]] && v_time="${rest#* }"
          set_found "$p" socks5h scan 1
          break
        fi
      done
    fi
    rm -rf "$tmpd"
  fi
fi

t_end=$EPOCHREALTIME
elapsed=$(printf '%.2f' $(( t_end - t_start )))

if [[ -n "$found_port" && "$found_verified" == "1" ]]; then
  mkdir -p "$CACHE_DIR" 2>/dev/null && chmod 700 "$CACHE_DIR" 2>/dev/null || true
  # 带上时间戳与校验结果：没有这两项时缓存永不过期，代理关了半年也照样被当真。
  print -r -- "{\"port\":$found_port,\"scheme\":\"$(json_str "$found_scheme")\",\"host\":\"$(json_str "${found_host:-127.0.0.1}")\",\"source\":\"$(json_str "$found_source")\",\"verified\":1,\"saved_at\":$(date +%s)}" >| "$CACHE" 2>/dev/null || true
  chmod 600 "$CACHE" 2>/dev/null || true
elif [[ "$found_mode" == "direct" ]]; then
  rm -f "$CACHE" 2>/dev/null || true
fi

proxy_url=""
[[ -n "$found_port" ]] && proxy_url="$found_scheme://${found_host:-127.0.0.1}:$found_port"

if (( HUMAN == 1 )); then
  if [[ -n "$found_port" ]]; then
    if [[ "$found_verified" == "1" ]]; then vs="通过"; else vs="未校验"; fi
    print -r -- "端口 $found_port（$found_scheme://${found_host:-127.0.0.1}:$found_port，来源：$found_source，校验：$vs）"
    exit 0
  elif [[ "$found_mode" == "direct" ]]; then
    print -r -- "直连可用（VPN / TUN 系统路由，校验：通过）"
    exit 0
  fi
  print -r -- "未找到可用代理端口（系统代理未开启，候选端口全部不通）"
  exit 3
fi

out="{\"schema\":1"
out="$out,\"generated_at\":\"$(date +%Y-%m-%dT%H:%M:%S%z)\""
out="$out,\"mode\":$(jstr "$found_mode")"
out="$out,\"port\":$(jnum "$found_port")"
out="$out,\"scheme\":$(jstr "$found_scheme")"
out="$out,\"host\":$(jstr "$found_host")"
out="$out,\"proxy\":$(jstr "$proxy_url")"
out="$out,\"source\":$(jstr "$found_source")"
out="$out,\"verified\":$(jbool "$found_verified")"
out="$out,\"code\":$(jstr "$found_code")"
out="$out,\"time_s\":$(jnum "$found_time")"
out="$out,\"quick\":$(jbool $QUICK)"
out="$out,\"timeout_s\":$TIMEOUT"
out="$out,\"elapsed_s\":$(jnum "$elapsed")"
out="$out,\"scanned\":$scanned"
out="$out,\"system_proxy\":{\"http_enable\":$(jnum "$http_enable"),\"http_host\":$(jstr "$http_host"),\"http_port\":$(jnum "$http_port")"
out="$out,\"https_enable\":$(jnum "$https_enable"),\"https_host\":$(jstr "$https_host"),\"https_port\":$(jnum "$https_port")"
out="$out,\"socks_enable\":$(jnum "$socks_enable"),\"socks_host\":$(jstr "$socks_host"),\"socks_port\":$(jnum "$socks_port")"
out="$out,\"any_enabled\":$(jbool $sysproxy_on)}"
out="$out,\"cached_port\":$(jnum "$cache_port")"
out="$out}"

if [ "$PRETTY" = "1" ]; then
  print -r -- "$out" | python3 -m json.tool 2>/dev/null || print -r -- "$out"
else
  print -r -- "$out"
fi

[[ -n "$found_port" || "$found_mode" == "direct" ]] && exit 0 || exit 3
