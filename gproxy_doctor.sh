#!/bin/zsh
# gproxy_doctor.sh — GA Boot 环境检测脚本
#
# 唯一职责：把「Antigravity 能不能用」拆成可分别验证的检查项，输出 JSON。
# 只读不写：不修改系统设置、不启动 Antigravity、不读 keychain。
#
# 用法：
#   ./gproxy_doctor.sh                      输出 JSON（默认单行）
#   ./gproxy_doctor.sh --pretty             JSON 缩进
#   ./gproxy_doctor.sh --save               额外写一份快照到 diagnostics 目录
#   ./gproxy_doctor.sh --region supported   记录用户对「账号地区」的自述结论
#   ./gproxy_doctor.sh --no-probe           只做本地自检，不联网
#   ./gproxy_doctor.sh --timeout 6          单个探测超时（秒，默认 4）
#   ./gproxy_doctor.sh --app /path/X.app    指定 Antigravity.app 路径
#   ./gproxy_doctor.sh --version            打印脚本版本
#
# 退出码：0 正常输出；2 参数错误。诊断结论不写进退出码。
#
# 证据分级（输出里必须可区分）：
#   measured      — 本脚本实测（读 plist、scutil、curl、lsof）
#   user_attested — 用户点选，不是程序验证
# 「账号地区」只有 user_attested 级别，不得与实测项混排。

set -u
zmodload zsh/datetime 2>/dev/null || true

# 共用函数（regex_escape / JSON 转义 / scutil 解析）集中在 gproxy_common.sh。
# 找不到就直说并退出：缺了它所有 JSON 输出都会退化成非法串，静默降级更难查。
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
TIMEOUT=4
# 连接预算：TCP SYN 等待要单独设闸。本机 Google 不可达时，curl 的 4 秒全部耗在
# "Trying 74.125.142.95:443..."（DNS 只要 0.06s），--max-time 只有到点才收手。
# 单独限制 connect 阶段后，失败路径从 4.2s 降到 2.2s；能连通的链路不受影响。
CONNECT_TIMEOUT="${GPROXY_CONNECT_TIMEOUT:-2}"
DO_SAVE=0
REGION=""
NO_PROBE=0
PRETTY=0
DOCTOR_VERSION="1.1.0"

# 脚本自身路径：必须在函数外固化，zsh 函数内的 $0 是函数名不是脚本路径
SCRIPT_PATH="${0:A}"
usage() { sed -n '2,22p' "$SCRIPT_PATH" | sed 's/^# \{0,1\}//' }

while (( $# > 0 )); do
  case "$1" in
    --save)     DO_SAVE=1; shift ;;
    --no-probe) NO_PROBE=1; shift ;;
    --pretty)   PRETTY=1; shift ;;
    --timeout)  [[ $# -ge 2 ]] || { print -u2 -- "--timeout 缺取值"; exit 2 }; TIMEOUT="$2"; shift 2 ;;
    --region)   [[ $# -ge 2 ]] || { print -u2 -- "--region 缺取值"; exit 2 }; REGION="$2"; shift 2 ;;
    --app)      [[ $# -ge 2 ]] || { print -u2 -- "--app 缺取值"; exit 2 }; APP_PATH="$2"; shift 2 ;;
    --version)  print -r -- "$DOCTOR_VERSION"; exit 0 ;;
    -h|--help)  usage; exit 0 ;;
    *)          print -u2 -- "未知参数：$1（--help 查看用法）"; exit 2 ;;
  esac
done

if ! [[ "$TIMEOUT" =~ '^[0-9]+$' ]] || (( TIMEOUT < 1 || TIMEOUT > 30 )); then
  print -u2 -- "--timeout 必须是 1..30 的整数"; exit 2
fi

# connect 闸必须小于总闸，否则永远轮不到它，等于没设。
if ! [[ "$CONNECT_TIMEOUT" =~ '^[0-9]+$' ]] || (( CONNECT_TIMEOUT < 1 || CONNECT_TIMEOUT > TIMEOUT )); then
  print -u2 -- "GPROXY_CONNECT_TIMEOUT 必须是 1..$TIMEOUT 的整数（不能超过 --timeout）"; exit 2
fi

case "$REGION" in
  ""|supported|unsupported|skipped) ;;
  *) print -u2 -- "--region 只接受 supported / unsupported / skipped"; exit 2 ;;
esac

# ---------- JSON 工具 ----------
# json_str / jstr / jnum / jbool 来自 gproxy_common.sh，不在这里重复定义。

# ---------- 阶段 0：环境自检（不联网） ----------

installed=0; main_bin=0; ls_bin=0; version=""
[[ -d "$APP_PATH" ]] && installed=1
[[ -x "$APP_PATH/Contents/MacOS/Antigravity" ]] && main_bin=1
[[ -f "$APP_PATH/Contents/Resources/bin/language_server" ]] && ls_bin=1
if [[ -f "$APP_PATH/Contents/Info.plist" ]]; then
  version=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" \
    "$APP_PATH/Contents/Info.plist" 2>/dev/null || true)
fi

# 进程模式跟着 --app 走：写死 'Contents/MacOS/Antigravity' 时，--app 指到别的
# 安装位置也照样会命中任意同名进程，判出来的 PID 可能不是这台机器上真正在跑的那个。
MAIN_PATTERN="$(regex_escape "$APP_PATH/Contents/MacOS/Antigravity")"
LS_PATTERN="$(regex_escape "$APP_PATH/Contents/Resources/bin/language_server")"
main_pid=$(pgrep -f "$MAIN_PATTERN" 2>/dev/null | head -1 || true)
ls_pid=$(pgrep -f "$LS_PATTERN" 2>/dev/null | head -1 || true)

# 系统代理：交给 gproxy_common.sh 统一解析（HTTP/HTTPS/SOCKS 三组、只开 SOCKS 也算开）。
gp_read_proxy
proxy_on=$any_proxy_on

probe_proxy=""
if (( http_on == 1 )); then probe_proxy="http://${http_host:-127.0.0.1}:$http_port"
elif (( https_on == 1 )); then probe_proxy="http://${https_host:-127.0.0.1}:$https_port"
elif (( socks_on == 1 )); then probe_proxy="socks5h://${socks_host:-127.0.0.1}:$socks_port"; fi

# ---------- 阶段 1：分流连通性 ----------

# zsh 数组下标从 1 开始；下面各分组的索引区间也据此为 1-based。
hosts=(oauth2.googleapis.com accounts.google.com policies.google.com \
       daily-cloudcode-pa.googleapis.com generativelanguage.googleapis.com antigravity.google)

typeset -A D_RC D_CODE D_TIME X_RC X_CODE X_TIME
for h in ${hosts[@]}; do
  D_RC[$h]=""; D_CODE[$h]=""; D_TIME[$h]=""
  X_RC[$h]=""; X_CODE[$h]=""; X_TIME[$h]=""
done

stage1_ran=0
stage1_elapsed=""

probe_round() {
  local prefix="$1" px="$2" tmpd="$3" h out
  for h in ${hosts[@]}; do
    out="$tmpd/${prefix}__${h}"
    (
      if [[ -n "$px" ]]; then
        curl -x "$px" -s -o /dev/null -w '%{http_code} %{time_total}' \
          --connect-timeout "$CONNECT_TIMEOUT" --max-time "$TIMEOUT" \
          "https://${h}/" >| "$out.raw" 2>/dev/null
      else
        curl -s -o /dev/null -w '%{http_code} %{time_total}' \
          --connect-timeout "$CONNECT_TIMEOUT" --max-time "$TIMEOUT" \
          "https://${h}/" >| "$out.raw" 2>/dev/null
      fi
      print -r -- "$? $(head -c 64 "$out.raw" 2>/dev/null)" >| "$out"
    ) &
  done
  wait
}

load_round() {
  local prefix="$1" tmpd="$2" h line rc rest code tm
  for h in ${hosts[@]}; do
    line=$(cat "$tmpd/${prefix}__${h}" 2>/dev/null || true)
    rc=""; code=""; tm=""
    if [[ -n "$line" ]]; then
      rc="${line%% *}"
      rest="${line#* }"
      code="${rest%% *}"
      if [[ "$rest" == *" "* ]]; then tm="${rest#* }"; fi
    fi
    if [[ "$prefix" == "d" ]]; then
      D_RC[$h]="$rc"; D_CODE[$h]="$code"; D_TIME[$h]="$tm"
    else
      X_RC[$h]="$rc"; X_CODE[$h]="$code"; X_TIME[$h]="$tm"
    fi
  done
}

ok_of() {
  if [[ "$1" == "0" && -n "$2" && "$2" != "000" ]]; then print -rn -- 1; else print -rn -- 0; fi
}

if (( NO_PROBE == 0 )); then
  stage1_ran=1
  tmpd=$(mktemp -d "${TMPDIR:-/tmp}/gproxy_doctor.XXXXXX")
  # 正常路径末尾会 rm -rf；但被界面 45 秒超时 TERM 掉时走不到那里，
  # 每超时一次就留一个空目录。挂到 EXIT 上兜住所有退出路径。
  # 注意信号 trap 必须显式 exit：zsh 里 trap 处理完会接着执行下一行，
  # 只清目录不退出的话，超时 TERM 之后整段诊断还会继续跑完。
  cleanup_tmpd() { rm -rf "$tmpd" 2>/dev/null || true }
  trap cleanup_tmpd EXIT
  trap 'cleanup_tmpd; exit 143' INT TERM HUP
  t0=$EPOCHREALTIME
  probe_round d "" "$tmpd"
  if [[ -n "$probe_proxy" ]]; then probe_round x "$probe_proxy" "$tmpd"; fi
  t1=$EPOCHREALTIME
  load_round d "$tmpd"
  if [[ -n "$probe_proxy" ]]; then load_round x "$tmpd"; fi
  rm -rf "$tmpd"
  stage1_elapsed=$(printf '%.2f' $(( t1 - t0 )))
fi

emit_target() {
  local h="$1"
  print -rn -- "{\"host\":\"$(json_str "$h")\""
  if (( stage1_ran == 1 )); then
    print -rn -- ",\"direct\":{\"reachable\":$(jbool $(ok_of "$D_RC[$h]" "$D_CODE[$h]"))"
    print -rn -- ",\"code\":$(jstr "$D_CODE[$h]"),\"time_s\":$(jnum "$D_TIME[$h]"),\"curl_rc\":$(jnum "$D_RC[$h]")}"
    if [[ -n "$probe_proxy" ]]; then
      print -rn -- ",\"via_proxy\":{\"reachable\":$(jbool $(ok_of "$X_RC[$h]" "$X_CODE[$h]"))"
      print -rn -- ",\"code\":$(jstr "$X_CODE[$h]"),\"time_s\":$(jnum "$X_TIME[$h]"),\"curl_rc\":$(jnum "$X_RC[$h]")}"
    else
      print -rn -- ",\"via_proxy\":null"
    fi
  fi
  print -rn -- "}"
}

group_reachable() {
  local -a idxs; idxs=(${=1})
  local i
  for i in ${idxs[@]}; do
    if [[ "$(ok_of "$D_RC[${hosts[i]}]" "$D_CODE[${hosts[i]}]")" == "1" ]]; then print -rn -- 1; return; fi
  done
  if [[ -n "$probe_proxy" ]]; then
    for i in ${idxs[@]}; do
      if [[ "$(ok_of "$X_RC[${hosts[i]}]" "$X_CODE[${hosts[i]}]")" == "1" ]]; then print -rn -- 1; return; fi
    done
  fi
  print -rn -- 0
}

emit_group() {
  local -a idxs; idxs=(${=1})
  local i first=1
  print -rn -- "{\"targets\":["
  for i in ${idxs[@]}; do
    if (( first == 0 )); then print -rn -- ","; fi
    first=0
    emit_target "${hosts[i]}"
  done
  print -rn -- "]"
  if (( stage1_ran == 1 )); then
    print -rn -- ",\"any_reachable\":$(jbool $(group_reachable "${idxs[*]}"))"
  fi
  print -rn -- "}"
}

# ---------- 阶段 4：是否需要单独注入代理 ----------

inj_verdict="undetermined"; inj_basis=""; inj_detail=""
inj_requires_port=0; inj_via=0; inj_direct=0; inj_lsof=""

if (( installed == 0 )); then
  inj_verdict="not_installed"; inj_basis="app_missing"
  inj_detail="未找到 $APP_PATH，第 5 项无意义"
elif [[ -z "$ls_pid" ]]; then
  inj_verdict="undetermined"; inj_basis="ls_not_running"
  inj_detail="language_server 未运行，无法观察实际出口；启动后重测"
elif (( proxy_on == 0 )); then
  if (( stage1_ran == 1 )) && \
     [[ "$(ok_of "${D_RC[oauth2.googleapis.com]}" "${D_CODE[oauth2.googleapis.com]}")" == "1" ]] && \
     [[ "$(ok_of "${D_RC[generativelanguage.googleapis.com]}" "${D_CODE[generativelanguage.googleapis.com]}")" == "1" ]]; then
    inj_verdict="not_needed"; inj_basis="direct_reachable"
    inj_detail="系统代理未开启，但直连 Google API 可达（已由 VPN / TUN 或系统路由接管），无需单独注入"
    inj_requires_port=0
  else
    inj_verdict="needed"; inj_basis="system_proxy_off"
    inj_detail="系统代理未开启，必须手动指定端口注入"
    inj_requires_port=1
  fi
else
  match_port="$http_port"; match_host="${http_host:-127.0.0.1}"
  if (( http_on == 0 )); then
    if (( https_on == 1 )); then
      match_port="$https_port"; match_host="${https_host:-127.0.0.1}"
    else
      match_port="$socks_port"; match_host="${socks_host:-127.0.0.1}"
    fi
  fi
  lt0=$EPOCHREALTIME
  lsof_out=$(lsof -nP -a -p "$ls_pid" -iTCP 2>/dev/null || true)
  lt1=$EPOCHREALTIME
  inj_lsof=$(printf '%.2f' $(( lt1 - lt0 )))
  if [[ -n "$lsof_out" ]]; then
    # 端口号必须整段匹配：":1090" 是 ":10909" 的前缀，不加边界会把 10909 的连接
    # 算进 1090 的账上（候选表里 1080/10809、7890/7897 这类同前缀端口很常见）。
    inj_via=$(print -r -- "$lsof_out" | grep ESTABLISHED | grep -c -E ":$match_port([[:space:]]|$)" || true)
    # 环回必须同时排除 127.0.0.1 与 [::1]；若代理在局域网/远程主机上，也排除该代理目标。
    inj_direct_lines=$(print -r -- "$lsof_out" | grep ESTABLISHED | grep ':443' | grep -v -e '127\.0\.0\.1' -e '\[::1\]' || true)
    if [[ "$match_host" != "127.0.0.1" && "$match_host" != "localhost" && "$match_host" != "::1" ]]; then
      match_pat="$(regex_escape "$match_host"):$match_port([[:space:]]|$)"
      inj_direct_lines=$(print -r -- "$inj_direct_lines" | grep -v -E "$match_pat" || true)
    fi
    inj_direct=$(print -r -- "$inj_direct_lines" | grep -c . || true)
  fi
  inj_via=${inj_via:-0}; inj_direct=${inj_direct:-0}
  if (( inj_via > 0 && inj_direct == 0 )); then
    inj_verdict="not_needed"; inj_basis="lsof_via_proxy"
    inj_detail="language_server 有 $inj_via 条连接指向代理端口 $match_port，无外部直连"
  elif (( inj_via == 0 && inj_direct > 0 )); then
    inj_verdict="needed"; inj_basis="lsof_direct_only"
    inj_detail="language_server 全部 $inj_direct 条连接为外部直连 443，未经代理"
  elif (( inj_via > 0 && inj_direct > 0 )); then
    inj_verdict="mixed"; inj_basis="lsof_mixed"
    inj_detail="部分走代理（$inj_via），部分直连（$inj_direct）"
  else
    inj_verdict="undetermined"; inj_basis="no_connections"
    inj_detail="language_server 在运行但当前无 TCP 连接，稍后重测"
  fi
fi

# ---------- 派生结论 ----------

generated_at=$(date +%Y-%m-%dT%H:%M:%S%z)

conn="unknown"
if (( stage1_ran == 1 )); then
  biz_ok=$(group_reachable "4 5")
  login_ok=$(group_reachable "1 2")
  if (( biz_ok == 1 && login_ok == 1 )); then conn="ok"
  elif (( biz_ok == 1 || login_ok == 1 )); then conn="partial"
  else conn="blocked"; fi
fi

region_reachable=0
if (( stage1_ran == 1 )); then region_reachable=$(group_reachable "3"); fi

region_status="not_checked"
region_evidence="none"
region_recorded="null"
region_note="null"
if [[ -n "$REGION" ]]; then
  region_status="user_attested_$REGION"
  region_evidence="user_attested"
  region_recorded="\"$generated_at\""
  if [[ "$REGION" == "supported" ]] && (( stage1_ran == 1 && region_reachable == 0 )); then
    region_note="\"条款页所在域探测不通，用户可能未实际打开页面就确认了\""
  elif [[ "$REGION" == "unsupported" ]]; then
    region_note="\"用户自述地区不受支持，应先提交地区更正并重新登录，再看连接性\""
  fi
fi

# ---------- 组装 ----------

out="{\"schema\":1"
out="$out,\"doctor_version\":\"$DOCTOR_VERSION\""
out="$out,\"generated_at\":\"$generated_at\""

out="$out,\"stage0_environment\":{"
out="$out\"app_path\":\"$(json_str "$APP_PATH")\""
out="$out,\"installed\":$(jbool $installed)"
out="$out,\"version\":$(jstr "$version")"
out="$out,\"main_binary\":$(jbool $main_bin)"
out="$out,\"language_server_binary\":$(jbool $ls_bin)"
out="$out,\"processes\":{\"main_pid\":$(jnum "$main_pid"),\"language_server_pid\":$(jnum "$ls_pid")}"
out="$out,\"system_proxy\":{\"http_enable\":$(jnum "$http_enable"),\"http_port\":$(jnum "$http_port")"
out="$out,\"https_enable\":$(jnum "$https_enable"),\"https_port\":$(jnum "$https_port")"
out="$out,\"socks_enable\":$(jnum "$socks_enable"),\"socks_port\":$(jnum "$socks_port")"
out="$out,\"any_enabled\":$(jbool $proxy_on),\"probe_proxy\":$(jstr "$probe_proxy")}"
out="$out}"

if (( stage1_ran == 1 )); then
  out="$out,\"stage1_connectivity\":{\"elapsed_s\":$(jnum "$stage1_elapsed")"
  out="$out,\"timeout_s\":$TIMEOUT"
  out="$out,\"connect_timeout_s\":$CONNECT_TIMEOUT"
  out="$out,\"groups\":{"
  out="$out\"login\":$(emit_group "1 2")"
  out="$out,\"region\":$(emit_group "3")"
  out="$out,\"business\":$(emit_group "4 5")"
  out="$out,\"app\":$(emit_group "6")"
  out="$out}}"
else
  out="$out,\"stage1_connectivity\":null"
fi

out="$out,\"region_check\":{\"status\":\"$region_status\""
out="$out,\"evidence\":\"$region_evidence\""
out="$out,\"recorded_at\":$region_recorded"
out="$out,\"region_group_reachable\":$(jbool $region_reachable)"
out="$out,\"note\":$region_note}"

out="$out,\"proxy_injection\":{\"verdict\":\"$(json_str "$inj_verdict")\""
out="$out,\"basis\":\"$(json_str "$inj_basis")\""
out="$out,\"detail\":\"$(json_str "$inj_detail")\""
out="$out,\"evidence\":\"measured\""
out="$out,\"requires_port\":$(jbool $inj_requires_port)"
out="$out,\"connections_via_proxy\":$inj_via"
out="$out,\"connections_direct\":$inj_direct"
out="$out,\"lsof_elapsed_s\":$(jnum "$inj_lsof")}"

out="$out,\"summary\":{\"installed\":$(jbool $installed)"
out="$out,\"system_proxy_on\":$(jbool $proxy_on)"
out="$out,\"connectivity\":\"$conn\""
out="$out,\"region\":\"$region_status\""
out="$out,\"injection\":\"$(json_str "$inj_verdict")\"}"

out="$out}"

if (( PRETTY == 1 )); then
  print -r -- "$out" | python3 -m json.tool 2>/dev/null || print -r -- "$out"
else
  print -r -- "$out"
fi

# ---------- 快照 ----------

if (( DO_SAVE == 1 )); then
  # 状态目录统一由 gproxy_common.sh 决定（产品改名后跟着变，并自动迁移老目录）
  snap_dir="$(gp_state_root_ready)/diagnostics"
  # 快照里有 PID、App 路径、代理端口与逐 host 探测结果，属本机诊断数据，
  # 不需要让同机其他用户读。默认 mkdir 给的是 755。
  mkdir -p "$snap_dir" && chmod 700 "$snap_dir" "${snap_dir:h}" 2>/dev/null || true
  base=$(date +%Y%m%d-%H%M%S)
  snap="$snap_dir/$base.json"
  n=2
  while [[ -e "$snap" ]]; do snap="$snap_dir/$base-$n.json"; n=$((n+1)); done
  if print -r -- "$out" | python3 -m json.tool >| "$snap" 2>/dev/null; then
    chmod 600 "$snap" 2>/dev/null || true
    print -u2 -- "快照已保存：$snap"
  else
    print -r -- "$out" >| "$snap"
    chmod 600 "$snap" 2>/dev/null || true
    print -u2 -- "快照已保存（未格式化）：$snap"
  fi
fi
