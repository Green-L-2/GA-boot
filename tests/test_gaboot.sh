#!/bin/zsh
# tests/test_gaboot.sh — GA Boot 零依赖端到端回归测试（只读/隔离临时目录）
set -u

ROOT="${0:A:h:h}"
APP="$ROOT/GA Boot.app"
SCRIPTS="$APP/Contents/Resources/scripts"
UI_BIN="$APP/Contents/Resources/GProxyMonitor.app/Contents/MacOS/GProxyUI"

PASS=0
FAIL=0

pass() {
  (( PASS++ ))
  print -r -- "[PASS] $1"
}

fail() {
  (( FAIL++ ))
  print -r -- "[FAIL] $1${2:+ — $2}"
}

assert_eq() {
  local name="$1" got="$2" want="$3"
  if [[ "$got" == "$want" ]]; then
    pass "$name"
  else
    fail "$name" "got='$got' want='$want'"
  fi
}

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/gaboot_test.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

# ---------------------------------------------------------------------------
# 1. Bundle 完整性与签名
# ---------------------------------------------------------------------------
if [[ -x "$APP/Contents/MacOS/gproxy-launcher" && -x "$UI_BIN" && -f "$SCRIPTS/gproxy_common.sh" ]]; then
  pass "Bundle 结构完整"
else
  fail "Bundle 结构完整" "缺少可执行文件或内嵌脚本"
fi

if codesign --verify --deep --strict "$APP" >/dev/null 2>&1; then
  pass "codesign --verify --deep --strict 通过"
else
  fail "codesign --verify --deep --strict 通过" "签名校验失败"
fi

# ---------------------------------------------------------------------------
# 2. 安全静态断言与隐私残留扫描
# ---------------------------------------------------------------------------
if ! grep -q 'tell application "' "$SCRIPTS/antigravity_proxy_on.sh" "$SCRIPTS/antigravity_proxy_off.sh"; then
  pass "AppleScript 无字符串拼接注入"
else
  fail "AppleScript 无字符串拼接注入" "发现 tell application \""
fi

if grep -q '\[ ! -L "\$LOG" \]' "$SCRIPTS/antigravity_proxy_launch.sh" && ! grep -q '/tmp/antigravity_proxy_launch.log' "$SCRIPTS/antigravity_proxy_launch.sh"; then
  pass "启动日志无固定 /tmp 路径且有 symlink 防护"
else
  fail "启动日志无固定 /tmp 路径且有 symlink 防护" "检测到旧默认路径或缺少 -L 检查"
fi

bin_hits=$(strings "$UI_BIN" | grep -E '(/Users/|WorkBuddy|com\.example|10909)' | wc -l | tr -d ' ')
assert_eq "二进制无本机路径/占位串残留" "$bin_hits" "0"

txt_hits=$(grep -rnE '(com\.example|10909)' "$APP/Contents/Info.plist" "$APP/Contents/Resources/GProxyMonitor.app/Contents/Info.plist" "$SCRIPTS/antigravity_proxy_launch.sh" | wc -l | tr -d ' ')
assert_eq "Info.plist 与启动器无占位串残留" "$txt_hits" "0"

# ---------------------------------------------------------------------------
# 3. 端口边界校验（1..65535）
# ---------------------------------------------------------------------------
zsh "$SCRIPTS/gproxy_port.sh" --port 70000 >/dev/null 2>&1
assert_eq "gproxy_port.sh 拒绝越界端口 70000" "$?" "2"

zsh "$SCRIPTS/antigravity_proxy_on.sh" 70000 --json --dry-run >/dev/null 2>&1
assert_eq "antigravity_proxy_on.sh 拒绝越界端口 70000" "$?" "1"

zsh "$SCRIPTS/antigravity_proxy_on.sh" "http://127.0.0.1:0" --json --dry-run >/dev/null 2>&1
assert_eq "antigravity_proxy_on.sh 拒绝端口 0" "$?" "1"

# ---------------------------------------------------------------------------
# 4. 代理协议与非本机 host 解析（Mock scutil）
# ---------------------------------------------------------------------------
STATE_EMPTY="$TMP_DIR/state_empty"
mkdir -p "$STATE_EMPTY"

cat << 'EOF' > "$TMP_DIR/scutil_socks.sh"
#!/bin/zsh
print -r -- '<dictionary> {
  HTTPEnable : 0
  HTTPSEnable : 0
  SOCKSEnable : 1
  SOCKSProxy : 127.0.0.1
  SOCKSPort : 1080
}'
EOF
chmod +x "$TMP_DIR/scutil_socks.sh"

socks_json=$(GPROXY_STATE_DIR="$STATE_EMPTY" GPROXY_SCUTIL_BIN="$TMP_DIR/scutil_socks.sh" zsh "$SCRIPTS/gproxy_port.sh" --quick)
socks_check=$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(str(d.get("mode")) + "|" + str(d.get("proxy")))' "$socks_json")
assert_eq "纯 SOCKS5 系统代理识别" "$socks_check" "proxy|socks5h://127.0.0.1:1080"

cat << 'EOF' > "$TMP_DIR/scutil_https_lan.sh"
#!/bin/zsh
print -r -- '<dictionary> {
  HTTPEnable : 0
  HTTPSEnable : 1
  HTTPSProxy : 192.168.1.10
  HTTPSPort : 7890
  SOCKSEnable : 0
}'
EOF
chmod +x "$TMP_DIR/scutil_https_lan.sh"

https_json=$(GPROXY_STATE_DIR="$STATE_EMPTY" GPROXY_SCUTIL_BIN="$TMP_DIR/scutil_https_lan.sh" zsh "$SCRIPTS/gproxy_port.sh" --quick)
https_check=$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(str(d.get("mode")) + "|" + str(d.get("host")) + "|" + str(d.get("proxy")))' "$https_json")
assert_eq "仅 HTTPS + 局域网 host 识别" "$https_check" "proxy|192.168.1.10|http://192.168.1.10:7890"

doc_https=$(GPROXY_SCUTIL_BIN="$TMP_DIR/scutil_https_lan.sh" zsh "$SCRIPTS/gproxy_doctor.sh" --no-probe)
doc_https_proxy=$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(d["stage0_environment"]["system_proxy"]["probe_proxy"])' "$doc_https")
assert_eq "doctor 识别局域网 HTTPS probe_proxy" "$doc_https_proxy" "http://192.168.1.10:7890"

url_out=$(zsh "$SCRIPTS/antigravity_proxy_on.sh" "socks5h://127.0.0.1:19999" --json --dry-run || true)
url_proxy=$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(str(d.get("stage")) + "|" + str(d.get("proxy")))' "$url_out")
assert_eq "antigravity_proxy_on.sh 保留 socks5h:// URL" "$url_proxy" "verify_failed|socks5h://127.0.0.1:19999"

# ---------------------------------------------------------------------------
# 5. 纯 VPN / TUN 直连兜底（不可达断言）
# ---------------------------------------------------------------------------
cat << 'EOF' > "$TMP_DIR/scutil_empty.sh"
#!/bin/zsh
print -r -- '<dictionary> {
  HTTPEnable : 0
  HTTPSEnable : 0
  SOCKSEnable : 0
}'
EOF
chmod +x "$TMP_DIR/scutil_empty.sh"

none_out=$(GPROXY_STATE_DIR="$STATE_EMPTY" \
  GPROXY_SCUTIL_BIN="$TMP_DIR/scutil_empty.sh" \
  GPROXY_PORT_CANDIDATES="19998" \
  GPROXY_PORT_VERIFY_URL="https://127.0.0.1:19999/" \
  GPROXY_PORT_VERIFY_URL_2="https://127.0.0.1:19999/" \
  zsh "$SCRIPTS/gproxy_port.sh" --timeout 1)
none_rc=$?
none_mode=$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(str(d.get("mode")) + "|" + str(d.get("verified")))' "$none_out")
assert_eq "无代理且直连不可达退出码为 3" "$none_rc" "3"
assert_eq "无代理且直连不可达返回 mode=none" "$none_mode" "none|False"

direct_out=$(GPROXY_DIRECT_VERIFY_URL="https://127.0.0.1:19999/" \
  GPROXY_DIRECT_VERIFY_URL_2="https://127.0.0.1:19999/" \
  zsh "$SCRIPTS/antigravity_proxy_on.sh" --direct --json --dry-run || true)
direct_stage=$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(d.get("stage"))' "$direct_out")
assert_eq "antigravity_proxy_on.sh --direct 校验失败分支" "$direct_stage" "verify_failed"

STATE_STALE="$TMP_DIR/state_stale"
mkdir -p "$STATE_STALE"
print -r -- "{\"port\":19997,\"scheme\":\"http\",\"host\":\"127.0.0.1\",\"source\":\"system_proxy\",\"verified\":1,\"saved_at\":$(date +%s)}" > "$STATE_STALE/last_port.json"
chmod 600 "$STATE_STALE/last_port.json"
stale_out=$(GPROXY_STATE_DIR="$STATE_STALE" \
  GPROXY_SCUTIL_BIN="$TMP_DIR/scutil_empty.sh" \
  GPROXY_PORT_CANDIDATES="19998" \
  GPROXY_PORT_VERIFY_URL="https://127.0.0.1:19999/" \
  GPROXY_PORT_VERIFY_URL_2="https://127.0.0.1:19999/" \
  zsh "$SCRIPTS/gproxy_port.sh" --timeout 1)
stale_rc=$?
stale_mode=$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(str(d.get("mode")) + "|" + str(d.get("verified")))' "$stale_out")
assert_eq "陈旧缓存且直连不可达时完整探测不误报" "$stale_rc|$stale_mode" "3|none|False"

if grep -q 'elif \[\[ "\$found_mode" == "direct" \]\]' "$SCRIPTS/gproxy_port.sh"; then
  pass "direct 模式自动清理失效端口缓存"
else
  fail "direct 模式自动清理失效端口缓存" "未找到清理逻辑"
fi

if grep -q 'pkill -TERM -f' "$ROOT/build_launcher_app.sh"; then
  pass "install 模式自动结束旧版监控进程"
else
  fail "install 模式自动结束旧版监控进程" "build_launcher_app.sh 缺少清理逻辑"
fi

# dry-run 必须只读：用假 launchctl 记录调用，非 dry-run 作为对照（直连不可达，不会真的启动 Antigravity）
mkdir -p "$TMP_DIR/bin"
cat << 'EOF' > "$TMP_DIR/bin/launchctl"
#!/bin/zsh
print -r -- "$*" >> "$LAUNCHCTL_MARK"
EOF
chmod +x "$TMP_DIR/bin/launchctl"

export LAUNCHCTL_MARK="$TMP_DIR/launchctl.dry.mark"
PATH="$TMP_DIR/bin:$PATH" GPROXY_DIRECT_VERIFY_URL="https://127.0.0.1:19999/" \
  GPROXY_DIRECT_VERIFY_URL_2="https://127.0.0.1:19999/" \
  zsh "$SCRIPTS/antigravity_proxy_on.sh" --direct --json --dry-run >/dev/null 2>&1
if [[ ! -e "$LAUNCHCTL_MARK" ]]; then
  pass "dry-run 不调用 launchctl（保持只读）"
else
  fail "dry-run 不调用 launchctl（保持只读）" "检测到 launchctl 调用"
fi

export LAUNCHCTL_MARK="$TMP_DIR/launchctl.real.mark"
PATH="$TMP_DIR/bin:$PATH" GPROXY_DIRECT_VERIFY_URL="https://127.0.0.1:19999/" \
  GPROXY_DIRECT_VERIFY_URL_2="https://127.0.0.1:19999/" \
  zsh "$SCRIPTS/antigravity_proxy_on.sh" --direct --json >/dev/null 2>&1
if [[ -e "$LAUNCHCTL_MARK" ]]; then
  pass "非 dry-run 会执行遗留变量清理（对照组）"
else
  fail "非 dry-run 会执行遗留变量清理（对照组）" "未检测到 launchctl 调用"
fi

# ---------------------------------------------------------------------------
# 6. 全部脚本语法门禁（zsh -n）
# ---------------------------------------------------------------------------
syntax_bad=""
for f in "$SCRIPTS"/*.sh "$APP/Contents/MacOS/gproxy-launcher" "$ROOT"/build_*.sh "$ROOT"/tests/test_gaboot.sh; do
  zsh -n "$f" >/dev/null 2>&1 || syntax_bad="$syntax_bad ${f:t}"
done
if [[ -z "$syntax_bad" ]]; then
  pass "全部脚本 zsh -n 语法检查通过"
else
  fail "全部脚本 zsh -n 语法检查通过" "语法错误：$syntax_bad"
fi

# ---------------------------------------------------------------------------
# 7. GUI CLI 解码与离屏渲染
# ---------------------------------------------------------------------------
if "$UI_BIN" --diagnose --no-probe >/dev/null 2>&1; then
  pass "GProxyUI --diagnose --no-probe 解码通过"
else
  fail "GProxyUI --diagnose --no-probe 解码通过" "退出码非 0"
fi

if "$UI_BIN" --render-monitor "$TMP_DIR/mon.png" >/dev/null 2>&1 && [[ -s "$TMP_DIR/mon.png" ]]; then
  pass "GProxyUI --render-monitor 离屏渲染成功"
else
  fail "GProxyUI --render-monitor 离屏渲染成功" "渲染失败或文件为空"
fi

zsh "$SCRIPTS/gproxy_doctor.sh" --no-probe > "$TMP_DIR/doc.json"
if "$UI_BIN" --render-view "$TMP_DIR/doc.json" "$TMP_DIR/diag.png" >/dev/null 2>&1 && [[ -s "$TMP_DIR/diag.png" ]]; then
  pass "GProxyUI --render-view 离屏渲染成功"
else
  fail "GProxyUI --render-view 离屏渲染成功" "渲染失败或文件为空"
fi

print -r -- ""
print -r -- "测试完成：PASS=$PASS  FAIL=$FAIL"
(( FAIL == 0 )) && exit 0 || exit 1
