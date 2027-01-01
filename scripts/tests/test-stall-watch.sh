#!/usr/bin/env bash
# stall-watch.sh 自检：只读巡检的六项验收（item 74）。
#   1 in-progress 无活 worker 超阈值 → 告警一行（票号/状态/持续秒）
#   2 有活 worker（liveness != exited 且 workspace 对应本票）→ 不告警
#   3 review-approved 无 QA 锁 → 告警；有活跃 QA 锁 → 不告警
#   4 同一停滞多轮只告警一次；状态变化/恢复后清记录
#   5 CLI 失败/缺字段 → 降级只按 mtime，不崩
#   6 只读：运行后票文件与锁目录无改动
#   7 同票冷却账本 stall-cooldown.tsv：冷却内抑制/到期重报/状态变化立即告警/轮换/非法行
#   8 PAUSED / RECOVERED 状态机：接手方在场只记 PAUSED；票消失/出巡检才清账本
#   9 升级兼容：账本缺失但 alerts 已有 key → 补账本不补通知
#  10 数据卫生：注册表不存在的路径跳过、注册表缺失 ERROR/exit 2、idle 钳制、自身错误落 stall.log
#  11 扫描 automation 未启用/未找到/列表失败带进 STALL reason；reason 变化替换 alerts key
#  12 单实例守卫：残锁并发接管/pid 不可读按占锁/无主锁不可建 fail-open/写锁失败清理
#  13 anomalous_idle 每票每 episode 限频与重置（stall-anomalies.tsv）
#
# 用法：./scripts/tests/test-stall-watch.sh
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck disable=SC1091
. "$ROOT/scripts/tests/test_isolation_lib.sh"
PROD_HOME="$HOME"
STALL="$ROOT/scripts/stall-watch.sh"
[ -x "$STALL" ] || { echo "找不到可执行的 $STALL" >&2; exit 2; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/stall-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
export HOME="$WORK/home"
mkdir -p "$HOME"
case "$HOME" in "$WORK"/*) ;; *) echo "测试隔离失败：HOME 不在临时目录：$HOME" >&2; exit 2 ;; esac
PROD_BEFORE="$(prod_state_snapshot "$PROD_HOME")"
PASS=0
FAIL=0
FAILED_NAMES=""
CASE=""
OUT=""

ok() { PASS=$((PASS + 1)); printf '  \033[32m✓\033[0m %s\n' "$1"; }
bad() {
  FAIL=$((FAIL + 1))
  FAILED_NAMES="$FAILED_NAMES
  - $CASE: $1${2:+（$2）}"
  printf '  \033[31m✗\033[0m %s\n' "$1"
}
note() { printf '  \033[36m·\033[0m %s\n' "$1"; }
section() { printf '\n\033[1m%s\033[0m\n' "$1"; }

new_case() {
  CASE="$1"
  local d="$WORK/$CASE"
  P="$d/proj"
  L="$d/locks"
  S="$d/state"
  B="$d/bin"
  mkdir -p "$P/.scratch/demo/issues" "$L" "$S" "$B"
  cat >"$B/orca" <<'STUB'
#!/usr/bin/env bash
if [ "${1:-}" = orchestration ] && [ "${2:-}" = worker-list ]; then
  [ "${STUB_ORCA_FAIL:-0}" = 1 ] && { echo "boom" >&2; exit 1; }
  json="${STUB_WORKERS_JSON:-}"
  [ -n "$json" ] || json='{"result":{"workers":[]}}'
  printf '%s\n' "$json"
  exit 0
fi
if [ "${1:-}" = automations ] && [ "${2:-}" = list ]; then
  [ "${STUB_AUTOMATIONS_FAIL:-0}" = 1 ] && { echo "boom" >&2; exit 1; }
  json="${STUB_AUTOMATIONS_JSON:-}"
  [ -n "$json" ] || json='{"result":{"automations":[{"name":"待评审扫描 · proj","enabled":true},{"name":"待验收扫描 · proj","enabled":true},{"name":"待合并扫描 · proj","enabled":true}]}}'
  printf '%s\n' "$json"
  exit 0
fi
exit 9
STUB
  chmod +x "$B/orca"
  cat >"$B/notify-ok.sh" <<'SH'
#!/usr/bin/env bash
{
  echo "call"
  printf 'project=%s ticket=%s status=%s idle=%s reason=%s hint=%s\n' \
    "$STALL_PROJECT" "$STALL_TICKET" "$STALL_STATUS" "$STALL_IDLE" "$STALL_REASON" "$STALL_HINT"
} >>"$STUB_NOTIFY_LOG"
exit 0
SH
  cat >"$B/notify-fail.sh" <<'SH'
#!/usr/bin/env bash
echo "call" >>"$STUB_NOTIFY_LOG"
exit 7
SH
  cat >"$B/notify-hang.sh" <<'SH'
#!/usr/bin/env bash
echo "call" >>"$STUB_NOTIFY_LOG"
sleep 5
exit 0
SH
  cat >"$B/notify-slow.sh" <<'SH'
#!/usr/bin/env bash
echo "call" >>"$STUB_NOTIFY_LOG"
sleep 0.3
exit 0
SH
  chmod +x "$B/notify-ok.sh" "$B/notify-fail.sh" "$B/notify-hang.sh" "$B/notify-slow.sh"
  export ORCA_CLI="$B/orca" SCAN_CLAIM_DIR="$L" STALL_STATE_DIR="$S" STALL_LOG="$d/stall.log"
  export STALL_ALERTS_FILE="$S/stall-alerts.tsv"
  export STALL_COOLDOWN_FILE="$S/stall-cooldown.tsv"
  export STALL_ANOMALIES_FILE="$S/stall-anomalies.tsv"
  case "$STALL_STATE_DIR" in "$WORK"/*) ;; *) echo "测试隔离失败：STALL_STATE_DIR 不在临时目录：$STALL_STATE_DIR" >&2; exit 2 ;; esac
  case "$STALL_LOG" in "$WORK"/*) ;; *) echo "测试隔离失败：STALL_LOG 不在临时目录：$STALL_LOG" >&2; exit 2 ;; esac
  case "$STALL_ALERTS_FILE" in "$WORK"/*) ;; *) echo "测试隔离失败：STALL_ALERTS_FILE 不在临时目录：$STALL_ALERTS_FILE" >&2; exit 2 ;; esac
  case "$STALL_COOLDOWN_FILE" in "$WORK"/*) ;; *) echo "测试隔离失败：STALL_COOLDOWN_FILE 不在临时目录：$STALL_COOLDOWN_FILE" >&2; exit 2 ;; esac
  case "$STALL_ANOMALIES_FILE" in "$WORK"/*) ;; *) echo "测试隔离失败：STALL_ANOMALIES_FILE 不在临时目录：$STALL_ANOMALIES_FILE" >&2; exit 2 ;; esac
  export STUB_NOTIFY_LOG="$d/notify-calls.log"
  export STALL_PROGRESS_SECONDS=60 STALL_REVIEW_SECONDS=60 STALL_QA_SECONDS=60 STALL_DEV_SECONDS=60 STALL_MERGE_SECONDS=60
  unset STUB_ORCA_FAIL STUB_WORKERS_JSON STUB_AUTOMATIONS_FAIL STUB_AUTOMATIONS_JSON STALL_NOTIFY_CMD STALL_NOTIFY_TIMEOUT STALL_NOW STALL_RENOTIFY_SECONDS STALL_CONF STALL_LOCK_DIR STALL_ANOMALIES_FILE
  export STALL_ANOMALIES_FILE="$S/stall-anomalies.tsv"
  printf '\n--- %s ---\n' "$CASE"
}

ticket() { # <name> <status> [old=1]
  local f="$P/.scratch/demo/issues/$1.md"
  printf '# %s\n\n**Status:** %s\n' "$1" "$2" >"$f"
  if [ "${3:-1}" = 1 ]; then
    python3 - "$f" <<'PY'
import os, sys
os.utime(sys.argv[1], (0, 0))
PY
  fi
}

run_once() {
  OUT="$(bash "$STALL" --once --project "$P" "$@" 2>&1)"
  RC=$?
}
# 默认扫描（走注册表，不带 --project）。
run_registry() { # <registry-file> [额外参数]
  local reg="$1"
  shift
  OUT="$(bash "$STALL" --once --registry "$reg" "$@" 2>&1)"
  RC=$?
}
# 不带 --project 也不带 --registry：走默认 $HOME/.orca/bot-projects.md。
run_no_project() { OUT="$(bash "$STALL" --once 2>&1)"; RC=$?; }
has() { case "$OUT" in *"$1"*) ok "$2" ;; *) bad "$2" "输出没有：$1（${OUT}）" ;; esac; }
hasnt() { case "$OUT" in *"$1"*) bad "$2" "不该出现：$1" ;; *) ok "$2" ;; esac; }

lock_key() { printf '%s-%s' "$(basename "$P")" "$(printf '%s' "$P" | cksum | awk '{print $1}')"; }
fresh_lock() { # <bot>
  local l="$L/$(lock_key)/$1.lock"
  mkdir -p "$l"
  printf '%s\n' "${STALL_NOW:-$(date +%s)}" >"$l/started"
}

# 固定本轮「现在」（STALL_NOW），用于跳过真实冷却；配合 ticket()/set_mtime 精确摆位置。
run_at() { export STALL_NOW="$1"; run_once; }
set_mtime() { # <file> <epoch>
  python3 - "$1" "$2" <<'PY'
import os, sys
os.utime(sys.argv[1], (int(sys.argv[2]), int(sys.argv[2])))
PY
}

# 冷却账本断言（读 $STALL_COOLDOWN_FILE）。
cool_row() { # <ticket-name>
  awk -F'\t' -v p="$P" -v r=".scratch/demo/issues/$1.md" \
    '$1==p && $2==r {print $3"|"$4"|"$5"|"$6; exit}' "$STALL_COOLDOWN_FILE" 2>/dev/null
}
cool_has() { [ -n "$(cool_row "$1")" ]; }
cool_field() { cool_row "$1" | cut -d'|' -f"$2"; }
alerts_field() { # <ticket-name> -> first epoch（无则空）
  awk -F'\t' -v p="$P" -v r=".scratch/demo/issues/$1.md" \
    '{split($1,a,"|"); if (a[1]==p && a[2]==r) print $2}' "$STALL_ALERTS_FILE" 2>/dev/null | head -1
}
alerts_has_ticket() { [ -n "$(alerts_field "$1")" ]; }
stall_count() { local n; n="$(grep -c 'STALL project=' "$STALL_LOG" 2>/dev/null || true)"; printf '%s' "${n:-0}"; }
anom_warn_count() { local n; n="$(grep -c 'WARN anomalous_idle' "$STALL_LOG" 2>/dev/null || true)"; printf '%s' "${n:-0}"; }

# ---- 单实例守卫（票 05）辅助 ----
log_lines() { if [ -f "$STALL_LOG" ]; then wc -l <"$STALL_LOG" | tr -d ' '; else printf 0; fi; }
notify_calls() {
  local n
  n="$(grep -c '^call' "$STUB_NOTIFY_LOG" 2>/dev/null || true)"
  printf '%s' "${n:-0}"
}
# 手搓锁（模拟「另一个实例正在持锁」）：pid 写什么就是什么。
lock_hold() { # <pid> [started]
  mkdir -p "$S/.stall-watch.lock"
  printf '%s\n' "$1" >"$S/.stall-watch.lock/pid"
  printf '%s\n' "${2:-$(date +%s)}" >"$S/.stall-watch.lock/started"
}
# 取一个确定已退出的 PID（用作残锁里的死者）。
dead_pid() {
  local p
  ( exit 0 ) &
  p=$!
  wait "$p" 2>/dev/null
  printf '%s' "$p"
}

printf 'stall-watch.sh 自检\n'

section '1. in-progress 无活 worker 超阈值 → 告警'
new_case 'progress-no-worker'
ticket 01-a in-progress
run_once
has 'STALL project=proj' '告警含项目'
has 'ticket=.scratch/demo/issues/01-a.md' '告警含票'
has 'status=in-progress' '告警含状态'
has 'idle=' '告警含持续秒数'
has '无活跃 worker' '原因=无活跃 worker'

section '2. 有活 worker 对应本票 → 不告警'
new_case 'progress-live-worker'
ticket 01-a in-progress
export STUB_WORKERS_JSON="{\"result\":{\"workers\":[{\"liveness\":\"live\",\"workspace\":\"u::$WORK/$CASE/ws/proj/01-x\"}]}}"
run_once
hasnt 'STALL' '活 worker 时不告警'

section '3. review-approved：无 QA 锁 → 告警；有活跃 QA 锁 → 不告警'
new_case 'qa-lock'
ticket 01-a review-approved
run_once
has 'status=review-approved' '无 QA 锁时告警'
has '无活跃 QA 锁' '原因=无活跃 QA 锁'
fresh_lock qa
run_once
hasnt 'STALL' 'QA 锁活跃时不告警'
has 'PAUSED' '接手方出现时记 PAUSED'
hasnt 'RECOVERED' '锁短暂出现不记 RECOVERED'
alerts_has_ticket 01-a && bad 'PAUSED 后从 stall-alerts 删 key' || ok 'PAUSED 后从 stall-alerts 删 key'

section '4. 去重：多轮一次；状态变化后清记录'
new_case 'dedupe'
ticket 01-a in-progress
run_once
run_once
N="$(grep -c 'STALL project=' "$STALL_LOG")"
[ "$N" = "1" ] && ok '同一停滞只告警一次' || bad '同一停滞只告警一次' "实际 $N 行"
ticket 01-a done
run_once
has 'RECOVERED' '状态变化后清记录'
grep -q '01-a.md' "$S/stall-alerts.tsv" 2>/dev/null && bad 'alerts 文件已清' || ok 'alerts 文件已清'

section '5. CLI 失败 → 降级 mtime，不崩'
new_case 'degrade'
ticket 01-a in-progress
export STUB_ORCA_FAIL=1
run_once
[ "$RC" = 0 ] && ok '退出码 0（不崩）' || bad '退出码 0（不崩）' "rc=$RC"
has 'worker-list 不可用' '原因写明降级'
has 'STALL' '仍按 mtime 告警'

section '7. STALL_NOTIFY_CMD：新 STALL 恰调用一次（env 正确）；同 key 不再调；RECOVERED 不调'
new_case 'notify-new-once'
ticket 01-a in-progress
export STALL_NOTIFY_CMD="$B/notify-ok.sh"
run_once
[ "$(grep -c '^call' "$STUB_NOTIFY_LOG")" = 1 ] && ok '新 STALL 调 notify 1 次' || bad '新 STALL 调 notify 1 次' "$(cat "$STUB_NOTIFY_LOG" 2>/dev/null)"
grep -q '^project=proj ticket=.scratch/demo/issues/01-a.md status=in-progress idle=.* reason=无活跃 worker hint=唤醒 dev worker 或收口$' "$STUB_NOTIFY_LOG" \
  && ok '传参 env 正确（project/ticket/status/idle/reason/hint）' || bad '传参 env 正确' "$(tail -1 "$STUB_NOTIFY_LOG" 2>/dev/null)"
has 'NOTIFY ok project=proj ticket=.scratch/demo/issues/01-a.md status=in-progress' 'stall.log 记 NOTIFY ok'
run_once
[ "$(grep -c '^call' "$STUB_NOTIFY_LOG")" = 1 ] && ok '同 key 连续 tick 不再调 notify' || bad '同 key 连续 tick 不再调 notify' "$(cat "$STUB_NOTIFY_LOG")"
ticket 01-a done
run_once
[ "$(grep -c '^call' "$STUB_NOTIFY_LOG")" = 1 ] && ok 'RECOVERED 不调 notify' || bad 'RECOVERED 不调 notify' "$(cat "$STUB_NOTIFY_LOG")"

section '8. notify 返回非 0：本轮仍完成、不崩、日志有 NOTIFY fail；不循环重试'
new_case 'notify-fail'
ticket 01-a in-progress
export STALL_NOTIFY_CMD="$B/notify-fail.sh"
run_once
[ "$RC" = 0 ] && ok '退出码 0（不崩）' || bad '退出码 0（不崩）' "rc=$RC"
has 'STALL project=proj' '本轮 STALL 仍正常输出'
has 'NOTIFY fail rc=7 project=proj ticket=.scratch/demo/issues/01-a.md status=in-progress' '输出含 NOTIFY fail rc=7'
grep -q 'NOTIFY fail rc=7 project=proj' "$STALL_LOG" && ok 'stall.log 记了 NOTIFY fail 行' || bad 'stall.log 记了 NOTIFY fail 行' "$(tail -2 "$STALL_LOG" 2>/dev/null)"
run_once
[ "$(grep -c '^call' "$STUB_NOTIFY_LOG")" = 1 ] && ok '失败后同 key 不重试' || bad '失败后同 key 不重试' "$(wc -l < "$STUB_NOTIFY_LOG")"
hasnt 'NOTIFY fail rc=7' '第二轮不重复报失败'

section '9. notify 超时：按 STALL_NOTIFY_TIMEOUT 截断并记 rc=124'
new_case 'notify-timeout'
ticket 01-a in-progress
export STALL_NOTIFY_CMD="$B/notify-hang.sh" STALL_NOTIFY_TIMEOUT=1
T0="$(date +%s)"
run_once
T1="$(date +%s)"
[ "$RC" = 0 ] && ok '超时也不崩（rc=0）' || bad '超时也不崩（rc=0）' "rc=$RC"
has 'NOTIFY fail rc=124' '超时记 rc=124'
[ $((T1 - T0)) -lt 4 ] && ok "按超时截断（${T0}→${T1}）" || bad '按超时截断' "耗时 $((T1 - T0))s"
unset STALL_NOTIFY_TIMEOUT

section '6. 只读：票文件与锁目录无改动（含 notify 启用）'
new_case 'read-only'
ticket 01-a in-progress
ticket 02-b review-approved
fresh_lock qa
export STALL_NOTIFY_CMD="$B/notify-ok.sh"
BEFORE="$(cat "$P"/.scratch/demo/issues/*.md | shasum | awk '{print $1}')"
LOCKS_BEFORE="$(find "$L" | sort)"
LMT_BEFORE="$(stat -f %m "$P/.scratch/demo/issues/01-a.md")"
run_once
AFTER="$(cat "$P"/.scratch/demo/issues/*.md | shasum | awk '{print $1}')"
LOCKS_AFTER="$(find "$L" | sort)"
LMT_AFTER="$(stat -f %m "$P/.scratch/demo/issues/01-a.md")"
[ "$BEFORE" = "$AFTER" ] && ok '票文件内容未变' || bad '票文件内容未变'
[ "$LOCKS_BEFORE" = "$LOCKS_AFTER" ] && ok '锁目录未变' || bad '锁目录未变'
[ "$LMT_BEFORE" = "$LMT_AFTER" ] && ok '票 mtime 未变' || bad '票 mtime 未变'

section '10. STALL_ALERTS_FILE 可隔离：写指定路径，不碰默认 state 路径'
new_case 'alerts-env-isolated'
export STALL_ALERTS_FILE="$S/isolated-alerts.tsv"
ticket 01-a in-progress
run_once
grep -q '01-a.md' "$STALL_ALERTS_FILE" 2>/dev/null && ok '去重记录写到 STALL_ALERTS_FILE' || bad '去重记录写到 STALL_ALERTS_FILE'
[ ! -f "$S/stall-alerts.tsv" ] && ok '默认 STATE_DIR 下未写 stall-alerts.tsv' || bad '默认 STATE_DIR 下未写 stall-alerts.tsv'

section '11. 同票冷却：冷却内抑制、冷却外重报、first 保持'
new_case 'cooldown'
export STALL_NOTIFY_CMD="$B/notify-ok.sh"
ticket 01-a changes-requested
T=1800000
run_at "$T"
[ "$(stall_count)" = 1 ] && ok '首次超阈值写 1 行 STALL' || bad '首次超阈值写 1 行 STALL' "$(stall_count)"
[ "$(grep -c '^call' "$STUB_NOTIFY_LOG" 2>/dev/null)" = 1 ] && ok '首次调 notify 1 次' || bad '首次调 notify 1 次'
[ "$(cool_field 01-a 1)" = changes-requested ] && ok '账本记 status' || bad '账本记 status' "$(cool_row 01-a)"
[ "$(cool_field 01-a 2)" = "$T" ] && ok '账本 first_seen=首次告警' || bad '账本 first_seen=首次告警' "$(cool_row 01-a)"
[ "$(alerts_field 01-a)" = "$T" ] && ok 'alerts first=首次告警' || bad 'alerts first=首次告警' "$(alerts_field 01-a)"
run_at $((T + 120))
[ "$(stall_count)" = 1 ] && ok '冷却内不写 STALL' || bad '冷却内不写 STALL' "$(stall_count)"
[ "$(grep -c '^call' "$STUB_NOTIFY_LOG" 2>/dev/null)" = 1 ] && ok '冷却内不调 notify' || bad '冷却内不调 notify'
has 'DEFER' '冷却内 stderr 记 DEFER 诊断'
grep -q 'DEFER' "$STALL_LOG" && bad 'DEFER 不进 stall.log' || ok 'DEFER 不进 stall.log'
[ "$(alerts_field 01-a)" = "$T" ] && ok '冷却内 alerts first 仍是 first_seen' || bad '冷却内 alerts first 仍是 first_seen' "$(alerts_field 01-a)"
[ "$(cool_field 01-a 3)" = "$T" ] && ok '冷却内 last_notify 不前移' || bad '冷却内 last_notify 不前移' "$(cool_row 01-a)"
[ "$(cool_field 01-a 4)" = $((T + 120)) ] && ok '冷却内更新 last_idle' || bad '冷却内更新 last_idle' "$(cool_row 01-a)"
run_at $((T + 901))
[ "$(stall_count)" = 2 ] && ok '冷却到期再写一行 STALL' || bad '冷却到期再写一行 STALL' "$(stall_count)"
[ "$(grep -c '^call' "$STUB_NOTIFY_LOG" 2>/dev/null)" = 2 ] && ok '冷却到期再调 notify 1 次' || bad '冷却到期再调 notify 1 次'
[ "$(cool_field 01-a 2)" = "$T" ] && ok '重报后 first_seen 不变' || bad '重报后 first_seen 不变' "$(cool_row 01-a)"
[ "$(cool_field 01-a 3)" = $((T + 901)) ] && ok '重报后 last_notify 前移' || bad '重报后 last_notify 前移' "$(cool_row 01-a)"
[ "$(alerts_field 01-a)" = "$T" ] && ok '重报后 alerts first 不变' || bad '重报后 alerts first 不变' "$(alerts_field 01-a)"

section '12. 状态变化：不受冷却限制，立即 STALL + notify，first/last 一起前移'
new_case 'status-change'
export STALL_NOTIFY_CMD="$B/notify-ok.sh"
ticket 01-a changes-requested
T=1900000
run_at "$T"
[ "$(stall_count)" = 1 ] && ok 'changes-requested 先告警一次' || bad 'changes-requested 先告警一次'
ticket 01-a ready-to-merge
run_at $((T + 60))
has 'status=ready-to-merge' '状态变化立即写 STALL（新状态）'
[ "$(stall_count)" = 2 ] && ok '状态变化不冷却' || bad '状态变化不冷却' "$(stall_count)"
[ "$(grep -c '^call' "$STUB_NOTIFY_LOG" 2>/dev/null)" = 2 ] && ok '状态变化再调 notify' || bad '状态变化再调 notify'
[ "$(cool_field 01-a 1)" = ready-to-merge ] && ok '账本 status 更新' || bad '账本 status 更新' "$(cool_row 01-a)"
[ "$(cool_field 01-a 2)" = $((T + 60)) ] && ok '状态变化重置 first_seen' || bad '状态变化重置 first_seen' "$(cool_row 01-a)"
[ "$(cool_field 01-a 3)" = $((T + 60)) ] && ok '状态变化重置 last_notify' || bad '状态变化重置 last_notify' "$(cool_row 01-a)"
[ "$(grep -c '01-a.md' "$STALL_ALERTS_FILE")" = 1 ] && ok '旧状态 alerts key 被替换' || bad '旧状态 alerts key 被替换' "$(cat "$STALL_ALERTS_FILE" 2>/dev/null)"

section '13. PAUSED：删 alerts key、保留冷却账本；锁再消失冷却内不报'
new_case 'paused'
export STALL_NOTIFY_CMD="$B/notify-ok.sh"
ticket 01-a changes-requested
T=2000000
run_at "$T"
fresh_lock dev
run_at $((T + 60))
has 'PAUSED project=proj' '接手方出现记 PAUSED'
alerts_has_ticket 01-a && bad 'PAUSED 删 alerts key' || ok 'PAUSED 删 alerts key'
[ "$(cool_field 01-a 2)" = "$T" ] && ok 'PAUSED 保留 first_seen' || bad 'PAUSED 保留 first_seen' "$(cool_row 01-a)"
[ "$(cool_field 01-a 3)" = "$T" ] && ok 'PAUSED 保留 last_notify' || bad 'PAUSED 保留 last_notify' "$(cool_row 01-a)"
[ "$(stall_count)" = 1 ] && ok 'PAUSED 不写 STALL' || bad 'PAUSED 不写 STALL' "$(stall_count)"
[ "$(grep -c '^call' "$STUB_NOTIFY_LOG" 2>/dev/null)" = 1 ] && ok 'PAUSED 不调 notify' || bad 'PAUSED 不调 notify'
rm -rf "$L/$(lock_key)/dev.lock"
run_at $((T + 120))
[ "$(stall_count)" = 1 ] && ok '锁再消失且冷却内不写 STALL' || bad '锁再消失且冷却内不写 STALL' "$(stall_count)"
[ "$(grep -c '^call' "$STUB_NOTIFY_LOG" 2>/dev/null)" = 1 ] && ok '锁再消失且冷却内不调 notify' || bad '锁再消失且冷却内不调 notify'
alerts_has_ticket 01-a && ok '冷却内复发把 key 留在 alerts' || bad '冷却内复发把 key 留在 alerts'
[ "$(alerts_field 01-a)" = "$T" ] && ok '复发后 alerts first = first_seen' || bad '复发后 alerts first = first_seen' "$(alerts_field 01-a)"

section '14a. RECOVERED（idle 回落）：删 key、保留冷却账本；再超阈值冷却内不报'
new_case 'recovered-idle'
export STALL_NOTIFY_CMD="$B/notify-ok.sh"
ticket 01-a changes-requested
T=2100000
run_at "$T"
set_mtime "$P/.scratch/demo/issues/01-a.md" $((T - 30))
run_at "$T"
has 'RECOVERED' 'idle 回落后记 RECOVERED'
alerts_has_ticket 01-a && bad 'idle 回落删 alerts key' || ok 'idle 回落删 alerts key'
cool_has 01-a && ok 'idle 回落保留冷却账本' || bad 'idle 回落保留冷却账本'
[ "$(cool_field 01-a 2)" = "$T" ] && ok 'idle 回落 first_seen 不变' || bad 'idle 回落 first_seen 不变' "$(cool_row 01-a)"
set_mtime "$P/.scratch/demo/issues/01-a.md" 0
run_at $((T + 60))
[ "$(stall_count)" = 1 ] && ok '再超阈值冷却内不报 STALL' || bad '再超阈值冷却内不报 STALL' "$(stall_count)"

section '14b. RECOVERED（票文件消失）：删 key、删冷却账本行'
new_case 'recovered-gone'
export STALL_NOTIFY_CMD="$B/notify-ok.sh"
ticket 01-a changes-requested
T=2200000
run_at "$T"
rm -f "$P/.scratch/demo/issues/01-a.md"
run_at "$T"
has 'RECOVERED' '票文件消失记 RECOVERED'
alerts_has_ticket 01-a && bad '票消失删 alerts key' || ok '票消失删 alerts key'
cool_has 01-a && bad '票消失删冷却账本行' || ok '票消失删冷却账本行'

section '14c. RECOVERED（出巡检状态）：删 key、删账本；再回到巡检状态立即报'
new_case 'recovered-status'
export STALL_NOTIFY_CMD="$B/notify-ok.sh"
ticket 01-a changes-requested
T=2300000
run_at "$T"
ticket 01-a done
run_at $((T + 60))
has 'RECOVERED' '状态变 done 记 RECOVERED'
alerts_has_ticket 01-a && bad '出巡检状态删 alerts key' || ok '出巡检状态删 alerts key'
cool_has 01-a && bad '出巡检状态删冷却账本行' || ok '出巡检状态删冷却账本行'
ticket 01-a changes-requested
run_at $((T + 120))
[ "$(stall_count)" = 2 ] && ok '回到巡检状态立即 STALL' || bad '回到巡检状态立即 STALL' "$(stall_count)"

section '15. 升级兼容：账本缺失但 alerts 已有同 key → 补账本、不补通知'
new_case 'upgrade-backfill'
export STALL_NOTIFY_CMD="$B/notify-ok.sh"
ticket 01-a changes-requested
printf '%s\t%s\n' "$P|.scratch/demo/issues/01-a.md|changes-requested|无活跃 dev 锁" 500 >"$STALL_ALERTS_FILE"
T=2400000
run_at "$T"
[ "$(stall_count)" = 0 ] && ok '升级首轮不补 STALL' || bad '升级首轮不补 STALL' "$(stall_count)"
[ ! -s "$STUB_NOTIFY_LOG" ] && ok '升级首轮不补通知' || bad '升级首轮不补通知' "$(cat "$STUB_NOTIFY_LOG" 2>/dev/null)"
[ "$(cool_field 01-a 2)" = 500 ] && ok '补账本 first_seen=alerts.first' || bad '补账本 first_seen=alerts.first' "$(cool_row 01-a)"
[ "$(cool_field 01-a 3)" = 500 ] && ok '补账本 last_notify=alerts.first' || bad '补账本 last_notify=alerts.first' "$(cool_row 01-a)"
run_at "$T"
[ "$(stall_count)" = 1 ] && ok '补账本后冷却到期正常重报' || bad '补账本后冷却到期正常重报' "$(stall_count)"

section '16. STALL_RENOTIFY_SECONDS 非法值回落 900'
new_case 'renotify-invalid'
export STALL_NOTIFY_CMD="$B/notify-ok.sh" STALL_RENOTIFY_SECONDS=abc
ticket 01-a changes-requested
T=2500000
run_at "$T"
run_at $((T + 899))
[ "$(stall_count)" = 1 ] && ok 'abc：899s 内不重报（回落 900）' || bad 'abc：899s 内不重报（回落 900）' "$(stall_count)"
run_at $((T + 901))
[ "$(stall_count)" = 2 ] && ok 'abc：901s 重报' || bad 'abc：901s 重报' "$(stall_count)"
new_case 'renotify-negative'
export STALL_NOTIFY_CMD="$B/notify-ok.sh" STALL_RENOTIFY_SECONDS=-5
ticket 01-a changes-requested
T=2600000
run_at "$T"
run_at $((T + 899))
[ "$(stall_count)" = 1 ] && ok '负数：899s 内不重报（回落 900）' || bad '负数：899s 内不重报（回落 900）' "$(stall_count)"
run_at $((T + 901))
[ "$(stall_count)" = 2 ] && ok '负数：901s 重报' || bad '负数：901s 重报' "$(stall_count)"

section '17. STALL_COOLDOWN_FILE 可隔离：写指定路径，不碰默认 state 路径'
new_case 'cooldown-env-isolated'
export STALL_COOLDOWN_FILE="$S/custom-cool.tsv"
ticket 01-a in-progress
run_at 2700000
grep -q '01-a.md' "$STALL_COOLDOWN_FILE" 2>/dev/null && ok '账本写到 STALL_COOLDOWN_FILE' || bad '账本写到 STALL_COOLDOWN_FILE'
[ ! -f "$S/stall-cooldown.tsv" ] && ok '默认 STATE_DIR 下未写 stall-cooldown.tsv' || bad '默认 STATE_DIR 下未写 stall-cooldown.tsv'

section '18. 非法账本行：跳过 + WARN cooldown_row_invalid，不影响本轮告警'
new_case 'cooldown-invalid-row'
ticket 01-a changes-requested
printf 'garbage\trow\n' >"$STALL_COOLDOWN_FILE"
run_at 2800000
has 'STALL project=proj' '非法行不挡本轮 STALL'
grep -q 'WARN cooldown_row_invalid' "$STALL_LOG" && ok '记 WARN cooldown_row_invalid' || bad '记 WARN cooldown_row_invalid' "$(tail -2 "$STALL_LOG" 2>/dev/null)"
grep -q '^garbage' "$STALL_COOLDOWN_FILE" && bad '非法行被丢弃' || ok '非法行被丢弃'

# ---- 分状态阈值 + stall.conf 覆盖（票 02） ----
unset_thresholds() { unset STALL_PROGRESS_SECONDS STALL_REVIEW_SECONDS STALL_QA_SECONDS STALL_DEV_SECONDS STALL_MERGE_SECONDS; }

# 默认阈值边界：阈值前一秒不报，恰好在阈值那一秒报。
boundary_case() { # <status> <threshold>
  new_case "threshold-$1"
  unset_thresholds
  ticket 01-a "$1" 0
  local T=3000000
  set_mtime "$P/.scratch/demo/issues/01-a.md" $((T - $2 + 1))
  run_at "$T"
  [ "$(stall_count)" = 0 ] && ok "$1：$(( $2 - 1 ))s 未到阈值不报" || bad "$1：$(( $2 - 1 ))s 未到阈值不报" "$(stall_count)"
  set_mtime "$P/.scratch/demo/issues/01-a.md" $((T - $2))
  run_at "$T"
  [ "$(stall_count)" = 1 ] && ok "$1：$(( $2 ))s 到阈值即报" || bad "$1：$(( $2 ))s 到阈值即报" "$(stall_count)"
}

section '25. 默认分状态阈值 600/600/900/600/900（599/600、899/900 边界）'
boundary_case in-progress 600
boundary_case in-review 600
boundary_case review-approved 900
boundary_case changes-requested 600
boundary_case ready-to-merge 900

section '26. stall.conf 的 progress_seconds 覆盖默认（含空白/注释/双引号解析）'
new_case 'conf-override'
unset_thresholds
export STALL_CONF="$S/stall.conf"
printf '# 阈值配置\n\n  progress_seconds = "123"  \n' >"$STALL_CONF"
ticket 01-a in-progress 0
T=3100000
set_mtime "$P/.scratch/demo/issues/01-a.md" $((T - 122))
run_at "$T"
[ "$(stall_count)" = 0 ] && ok 'conf progress=123：122s 不报' || bad 'conf progress=123：122s 不报' "$(stall_count)"
set_mtime "$P/.scratch/demo/issues/01-a.md" $((T - 123))
run_at "$T"
[ "$(stall_count)" = 1 ] && ok 'conf progress=123：123s 报' || bad 'conf progress=123：123s 报' "$(stall_count)"

section '27. env 压过 conf'
new_case 'env-over-conf'
export STALL_CONF="$S/stall.conf" STALL_PROGRESS_SECONDS=200
printf 'progress_seconds=100\n' >"$STALL_CONF"
ticket 01-a in-progress 0
T=3200000
set_mtime "$P/.scratch/demo/issues/01-a.md" $((T - 150))
run_at "$T"
[ "$(stall_count)" = 0 ] && ok 'env=200 压过 conf=100（150s 不报）' || bad 'env=200 压过 conf=100（150s 不报）' "$(stall_count)"
set_mtime "$P/.scratch/demo/issues/01-a.md" $((T - 200))
run_at "$T"
[ "$(stall_count)" = 1 ] && ok 'env=200 生效（200s 报）' || bad 'env=200 生效（200s 报）' "$(stall_count)"

section '28. 非法阈值回落默认 + WARN conf_invalid（启动一次）'
new_case 'conf-invalid'
unset_thresholds
export STALL_CONF="$S/stall.conf"
printf 'progress_seconds=abc\nqa_seconds=0\ndev_seconds=-5\n' >"$STALL_CONF"
ticket 01-a in-progress 0
T=3300000
set_mtime "$P/.scratch/demo/issues/01-a.md" $((T - 599))
run_at "$T"
[ "$(stall_count)" = 0 ] && ok 'abc 回落默认 600（599s 不报）' || bad 'abc 回落默认 600（599s 不报）' "$(stall_count)"
[ "$(grep -c 'WARN conf_invalid key=progress_seconds value=abc using=600' "$STALL_LOG" 2>/dev/null)" = 1 ] \
  && ok 'WARN progress_seconds=abc using=600 仅一次' || bad 'WARN progress_seconds=abc using=600 仅一次' "$(grep 'WARN conf_invalid' "$STALL_LOG" 2>/dev/null | tr '\n' ';')"
grep -q 'WARN conf_invalid key=qa_seconds value=0 using=900' "$STALL_LOG" 2>/dev/null && ok 'WARN qa_seconds=0 using=900' || bad 'WARN qa_seconds=0 using=900' "$(grep 'qa_seconds' "$STALL_LOG" 2>/dev/null)"
grep -q 'WARN conf_invalid key=dev_seconds value=-5 using=600' "$STALL_LOG" 2>/dev/null && ok 'WARN dev_seconds=-5 using=600' || bad 'WARN dev_seconds=-5 using=600' "$(grep 'dev_seconds' "$STALL_LOG" 2>/dev/null)"
set_mtime "$P/.scratch/demo/issues/01-a.md" $((T - 600))
run_at "$T"
[ "$(stall_count)" = 1 ] && ok '非法值回落默认后 600s 正常报' || bad '非法值回落默认后 600s 正常报' "$(stall_count)"

section '29. conf 含 notify/未知键：静默忽略，不报未知键、不影响巡检'
new_case 'conf-notify-keys'
unset_thresholds
export STALL_CONF="$S/stall.conf"
cat >"$STALL_CONF" <<'CONF'
automation=auto-test-123
min_interval=30
progress_seconds=600
some_future_key=42
CONF
ticket 01-a changes-requested 0
T=3400000
set_mtime "$P/.scratch/demo/issues/01-a.md" $((T - 599))
run_at "$T"
[ "$(stall_count)" = 0 ] && ok '含 notify 键：599s 不报' || bad '含 notify 键：599s 不报' "$(stall_count)"
hasnt '未知' '不输出“未知键”'
hasnt 'WARN conf_invalid' '不误报 conf_invalid'
set_mtime "$P/.scratch/demo/issues/01-a.md" $((T - 600))
run_at "$T"
[ "$(stall_count)" = 1 ] && ok '含 notify 键：600s 正常报' || bad '含 notify 键：600s 正常报' "$(stall_count)"

section '30. stall.conf 的 renotify_seconds 生效；env 压过 conf'
new_case 'conf-renotify'
unset_thresholds
export STALL_CONF="$S/stall.conf"
printf 'renotify_seconds=30\n' >"$STALL_CONF"
ticket 01-a changes-requested
T=3500000
run_at "$T"
[ "$(stall_count)" = 1 ] && ok 'conf renotify=30：首次告警' || bad 'conf renotify=30：首次告警' "$(stall_count)"
run_at $((T + 29))
[ "$(stall_count)" = 1 ] && ok 'conf renotify=30：29s 内不重报' || bad 'conf renotify=30：29s 内不重报' "$(stall_count)"
run_at $((T + 30))
[ "$(stall_count)" = 2 ] && ok 'conf renotify=30：30s 重报' || bad 'conf renotify=30：30s 重报' "$(stall_count)"
new_case 'conf-renotify-env'
unset_thresholds
export STALL_CONF="$S/stall.conf" STALL_RENOTIFY_SECONDS=45
printf 'renotify_seconds=30\n' >"$STALL_CONF"
ticket 01-a changes-requested
T=3600000
run_at "$T"
run_at $((T + 44))
[ "$(stall_count)" = 1 ] && ok 'env=45 压过 conf=30：44s 内不重报' || bad 'env=45 压过 conf=30：44s 内不重报' "$(stall_count)"
run_at $((T + 45))
[ "$(stall_count)" = 2 ] && ok 'env=45 生效：45s 重报' || bad 'env=45 生效：45s 重报' "$(stall_count)"

# ---- 数据卫生 + automation 原因（票 03） ----
section '31. 默认扫描（注册表）：不存在的路径跳过；显式 --project 未登记仍巡检'
new_case 'registry-skip-missing-dir'
ticket 01-a in-progress
REG="$WORK/$CASE/registry.md"
{
  printf '| slug | path | remote | default_branch |\n'
  printf '|---|---|---|---|\n'
  printf '| proj | %s | r | main |\n' "$P"
  printf '| ghost | %s | r | main |\n' "$WORK/$CASE/no-such-dir"
} >"$REG"
run_registry "$REG"
[ "$RC" = 0 ] && ok '注册表含不存在路径不崩（rc=0）' || bad '注册表含不存在路径不崩（rc=0）' "rc=$RC"
has 'STALL project=proj' '注册表里的真实项目照常巡检'
run_registry "$REG" --dry-run
has 'SKIP registry_path_missing project=ghost' '--dry-run 在 stderr 说明跳过一行'
rm -f "$STALL_ALERTS_FILE" "$STALL_COOLDOWN_FILE" "$STALL_LOG"
run_once
has 'STALL project=proj' '显式 --project 未登记仍巡检'

section '32. 注册表缺失且未带 --project：ERROR registry_missing，--once exit 2'
new_case 'registry-missing'
ticket 01-a in-progress
run_no_project
[ "$RC" = 2 ] && ok '--once 退出码 2' || bad '--once 退出码 2' "rc=$RC"
has 'ERROR registry_missing path=' 'stderr 含 ERROR registry_missing path='
grep -q 'ERROR registry_missing path=.*bot-projects.md' "$STALL_LOG" 2>/dev/null \
  && ok 'stall.log 落了 ERROR registry_missing' || bad 'stall.log 落了 ERROR registry_missing' "$(tail -2 "$STALL_LOG" 2>/dev/null)"
hasnt 'STALL project=' '注册表缺失时不巡检出 STALL'

section '33. 未来 mtime：按 0 记、不 STALL、WARN anomalous_idle 每 episode 一次'
new_case 'age-future'
ticket 01-a in-progress
set_mtime "$P/.scratch/demo/issues/01-a.md" $(( $(date +%s) + 3600 ))
run_once
hasnt 'STALL project=' '未来 mtime 不 STALL'
grep -qE 'WARN anomalous_idle project=proj ticket=\.scratch/demo/issues/01-a\.md raw=-[0-9]+s clamped=0s' "$STALL_LOG" 2>/dev/null \
  && ok 'WARN 记 raw 负值与 clamped=0s' || bad 'WARN 记 raw 负值与 clamped=0s' "$(tail -2 "$STALL_LOG" 2>/dev/null)"
run_once
[ "$(anom_warn_count)" = 1 ] && ok '同一异常 episode 两轮只记 1 行 WARN' || bad '同一异常 episode 两轮只记 1 行 WARN' "实际 $(anom_warn_count) 行"

section '34. mtime=0：钳到 2592000s、仍 STALL、WARN 记原始值且同 episode 只记一次'
new_case 'age-clamp-max'
ticket 01-a in-progress
run_once
has 'STALL project=proj ticket=.scratch/demo/issues/01-a.md status=in-progress idle=2592000s' 'STALL 行用钳制后的 idle'
grep -qE 'WARN anomalous_idle project=proj ticket=\.scratch/demo/issues/01-a\.md raw=[0-9]+s clamped=2592000s' "$STALL_LOG" 2>/dev/null \
  && ok 'WARN 记 raw 与 clamped=2592000s' || bad 'WARN 记 raw 与 clamped=2592000s' "$(tail -2 "$STALL_LOG" 2>/dev/null)"
run_once
[ "$(anom_warn_count)" = 1 ] && ok '同一异常 episode 两轮只记 1 行 WARN' || bad '同一异常 episode 两轮只记 1 行 WARN' "实际 $(anom_warn_count) 行"

section '35. 不可写 STALL_ALERTS_FILE：stall.log 有 ERROR、--once 退出码非 0'
new_case 'alerts-unwritable'
ticket 01-a in-progress
mkdir -p "$WORK/$CASE/ro"
chmod a-w "$WORK/$CASE/ro"
export STALL_ALERTS_FILE="$WORK/$CASE/ro/stall-alerts.tsv"
run_once
[ "$RC" -ne 0 ] && ok '退出码非 0' || bad '退出码非 0' "rc=$RC"
grep -q 'ERROR alerts_unwritable' "$STALL_LOG" 2>/dev/null \
  && ok 'stall.log 有 ERROR alerts_unwritable' || bad 'stall.log 有 ERROR alerts_unwritable' "$(tail -2 "$STALL_LOG" 2>/dev/null)"
chmod u+w "$WORK/$CASE/ro"

section '36. worker-list 失败：每轮最多一条 WARN workers_unavailable'
new_case 'workers-warn-once'
ticket 01-a in-progress
ticket 02-b in-progress
export STUB_ORCA_FAIL=1
run_once
WARN_N="$(grep -c 'WARN workers_unavailable' "$STALL_LOG" 2>/dev/null || true)"
[ "${WARN_N:-0}" = 1 ] && ok '每轮只 1 条 WARN（两张票）' || bad '每轮只 1 条 WARN（两张票）' "实际 ${WARN_N:-0} 行"
[ "$(stall_count)" = 2 ] && ok '两张票仍按 mtime 告警' || bad '两张票仍按 mtime 告警' "$(stall_count)"
has 'reason=worker-list 不可用，仅按 mtime' '票级原因不变'

section '37. 扫描 automation 未启用：reason / alerts key / notify 带上（review/QA/merge）'
new_case 'automation-disabled-review'
export STALL_NOTIFY_CMD="$B/notify-ok.sh"
export STUB_AUTOMATIONS_JSON='{"result":{"automations":[{"name":"待评审扫描 · proj","enabled":false},{"name":"待验收扫描 · proj","enabled":true},{"name":"待合并扫描 · proj","enabled":true}]}}'
ticket 01-a in-review
run_once
has 'reason=无活跃 review 锁（待评审扫描 · proj 未启用）' 'review STALL reason 带未启用'
grep -q '无活跃 review 锁（待评审扫描 · proj 未启用）' "$STALL_ALERTS_FILE" 2>/dev/null \
  && ok 'alerts key 带未启用' || bad 'alerts key 带未启用' "$(cat "$STALL_ALERTS_FILE" 2>/dev/null)"
grep -q 'reason=无活跃 review 锁（待评审扫描 · proj 未启用）' "$STUB_NOTIFY_LOG" 2>/dev/null \
  && ok 'notify STALL_REASON 带未启用' || bad 'notify STALL_REASON 带未启用' "$(cat "$STUB_NOTIFY_LOG" 2>/dev/null)"

new_case 'automation-disabled-qa'
export STUB_AUTOMATIONS_JSON='{"result":{"automations":[{"name":"待评审扫描 · proj","enabled":true},{"name":"待验收扫描 · proj","enabled":false},{"name":"待合并扫描 · proj","enabled":true}]}}'
ticket 01-a review-approved
run_once
has 'reason=无活跃 QA 锁（待验收扫描 · proj 未启用）' 'QA STALL reason 带未启用'

new_case 'automation-disabled-merge'
export STUB_AUTOMATIONS_JSON='{"result":{"automations":[{"name":"待评审扫描 · proj","enabled":true},{"name":"待验收扫描 · proj","enabled":true},{"name":"待合并扫描 · proj","enabled":false}]}}'
ticket 01-a ready-to-merge
run_once
has 'reason=无活跃 merge 锁（待合并扫描 · proj 未启用）' 'merge STALL reason 带未启用'

section '38. 扫描 automation 启用或未找到：启用不加后缀，找不到标注未找到'
new_case 'automation-enabled'
ticket 01-a review-approved
run_once
has 'reason=无活跃 QA 锁 hint=' '启用时 reason 保持原样'
hasnt '未启用' '启用时不带未启用'
new_case 'automation-missing'
export STUB_AUTOMATIONS_JSON='{"result":{"automations":[]}}'
ticket 01-a in-review
run_once
has 'reason=无活跃 review 锁（待评审扫描 · proj 未找到）' '未找到时 reason 标注未找到'

section '39. automations list 失败：WARN 一次、降级原 reason、不崩'
new_case 'automations-unavailable'
ticket 01-a in-review
ticket 02-b review-approved
export STUB_AUTOMATIONS_FAIL=1
run_once
[ "$RC" = 0 ] && ok '退出码 0（不崩）' || bad '退出码 0（不崩）' "rc=$RC"
[ "$(grep -c 'WARN automations_unavailable' "$STALL_LOG" 2>/dev/null || true)" = 1 ] \
  && ok '每轮只 1 条 WARN automations_unavailable' || bad '每轮只 1 条 WARN automations_unavailable' "$(grep -c 'WARN automations_unavailable' "$STALL_LOG" 2>/dev/null)"
has 'reason=无活跃 review 锁 hint=' 'review 降级为原 reason'
has 'reason=无活跃 QA 锁 hint=' 'QA 降级为原 reason'
hasnt '未启用' '失败时不带未启用'

section '40. reason 变化（automation 被禁用）：冷却到期替换旧 alerts key，不双挂'
new_case 'automation-reason-changes-key'
export STALL_NOTIFY_CMD="$B/notify-ok.sh"
ticket 01-a in-review
T=3500000
run_at "$T"
[ "$(grep -c '01-a.md' "$STALL_ALERTS_FILE" 2>/dev/null)" = 1 ] && ok '初始只有 1 条 alerts key' || bad '初始只有 1 条 alerts key' "$(cat "$STALL_ALERTS_FILE" 2>/dev/null)"
export STUB_AUTOMATIONS_JSON='{"result":{"automations":[{"name":"待评审扫描 · proj","enabled":false}]}}'
run_at $((T + 60))
[ "$(grep -c '01-a.md' "$STALL_ALERTS_FILE" 2>/dev/null)" = 1 ] && ok 'reason 变化后冷却内仍只有 1 条 key' || bad 'reason 变化后冷却内仍只有 1 条 key' "$(cat "$STALL_ALERTS_FILE" 2>/dev/null)"
grep -q '未启用' "$STALL_ALERTS_FILE" 2>/dev/null && ok 'key 已更新为带未启用' || bad 'key 已更新为带未启用' "$(cat "$STALL_ALERTS_FILE" 2>/dev/null)"
[ "$(alerts_field 01-a)" = "$T" ] && ok 'key 更新后 first 保持' || bad 'key 更新后 first 保持' "$(alerts_field 01-a)"
run_at $((T + 960))
[ "$(grep -c '01-a.md' "$STALL_ALERTS_FILE" 2>/dev/null)" = 1 ] && ok '冷却到期重报后仍只有 1 条 key' || bad '冷却到期重报后仍只有 1 条 key' "$(cat "$STALL_ALERTS_FILE" 2>/dev/null)"
has 'reason=无活跃 review 锁（待评审扫描 · proj 未启用）' '重报 reason 带未启用'

new_case 'automation-reason-changes-key-no-ledger'
ticket 01-a in-review
T=3600000
run_at "$T"
export STUB_AUTOMATIONS_JSON='{"result":{"automations":[{"name":"待评审扫描 · proj","enabled":false}]}}'
rm -f "$STALL_COOLDOWN_FILE"
run_at $((T + 60))
[ "$(grep -c '01-a.md' "$STALL_ALERTS_FILE" 2>/dev/null)" = 1 ] && ok '账本缺失且 reason 变化仍只有 1 条 key' || bad '账本缺失且 reason 变化仍只有 1 条 key' "$(cat "$STALL_ALERTS_FILE" 2>/dev/null)"
grep -q '未启用' "$STALL_ALERTS_FILE" 2>/dev/null && ok '账本缺失时 key 也更新为带未启用' || bad '账本缺失时 key 也更新为带未启用' "$(cat "$STALL_ALERTS_FILE" 2>/dev/null)"

# ---- 单实例守卫（票 05） ----
section '41. 单实例守卫：并发双 --once 只有一个真跑（1 行 STALL、notify 1 次，另一个 rc=2）'
new_case 'single-instance-concurrent'
export STALL_NOTIFY_CMD="$B/notify-ok.sh"
ticket 01-a in-progress
O1="$WORK/$CASE/out1"
O2="$WORK/$CASE/out2"
bash "$STALL" --once --project "$P" >"$O1" 2>&1 &
C1=$!
bash "$STALL" --once --project "$P" >"$O2" 2>&1 &
C2=$!
wait "$C1"
R1=$?
wait "$C2"
R2=$?
OUT="$(cat "$O1" "$O2")"
if { [ "$R1" = 0 ] && [ "$R2" = 2 ]; } || { [ "$R1" = 2 ] && [ "$R2" = 0 ]; }; then
  ok '一个真跑（rc=0）、另一个启动即退（rc=2）'
else
  bad '一个真跑（rc=0）、另一个启动即退（rc=2）' "rc=$R1/$R2"
fi
has 'stall-watch: another instance holds ' '落选实例 stderr 指认持锁'
[ "$(stall_count)" = 1 ] && ok '并发双实例只写 1 行 STALL' || bad '并发双实例只写 1 行 STALL' "$(stall_count)"
[ "$(notify_calls)" = 1 ] && ok '并发双实例只 notify 1 次' || bad '并发双实例只 notify 1 次' "$(notify_calls)"
[ ! -d "$S/.stall-watch.lock" ] && ok '跑完释放锁目录' || bad '跑完释放锁目录' "$(ls -A "$S/.stall-watch.lock" 2>/dev/null)"

section '42. 持锁（PID 仍活、锁目录 mtime 很旧）：第二实例 rc=2、stall.log 与 state 零新增'
new_case 'single-instance-held'
export STALL_NOTIFY_CMD="$B/notify-ok.sh"
ticket 01-a in-progress
lock_hold "$$"
set_mtime "$S/.stall-watch.lock" 0
BEFORE_LOG="$(log_lines)"
run_once
[ "$RC" = 2 ] && ok '第二实例退出码 2' || bad '第二实例退出码 2' "rc=$RC"
has "stall-watch: another instance holds $S/.stall-watch.lock (pid=$$)" 'stderr 一行指认锁路径与 PID'
[ "$(log_lines)" = "$BEFORE_LOG" ] && ok 'stall.log 零新增' || bad 'stall.log 零新增' "$(tail -2 "$STALL_LOG" 2>/dev/null)"
[ ! -f "$STALL_ALERTS_FILE" ] && ok '不写 stall-alerts.tsv' || bad '不写 stall-alerts.tsv' "$(cat "$STALL_ALERTS_FILE" 2>/dev/null)"
[ ! -f "$STALL_COOLDOWN_FILE" ] && ok '不写 stall-cooldown.tsv' || bad '不写 stall-cooldown.tsv' "$(cat "$STALL_COOLDOWN_FILE" 2>/dev/null)"
[ "$(notify_calls)" = 0 ] && ok '不调 notify' || bad '不调 notify' "$(cat "$STUB_NOTIFY_LOG" 2>/dev/null)"
hasnt 'STALL project=' '不产出 STALL'
[ -f "$S/.stall-watch.lock/pid" ] && ok '失败实例不删别人的锁' || bad '失败实例不删别人的锁'

section '43. 残锁（PID 已死）：WARN stale_lock 后接管，巡检继续'
new_case 'single-instance-stale'
export STALL_NOTIFY_CMD="$B/notify-ok.sh"
ticket 01-a in-progress
DP="$(dead_pid)"
lock_hold "$DP" 0
run_once
[ "$RC" = 0 ] && ok '接管后正常退出 0' || bad '接管后正常退出 0' "rc=$RC"
grep -q "WARN stale_lock lock=$S/.stall-watch.lock pid=$DP" "$STALL_LOG" 2>/dev/null \
  && ok 'stall.log 记 WARN stale_lock' || bad 'stall.log 记 WARN stale_lock' "$(grep stale_lock "$STALL_LOG" 2>/dev/null)"
[ "$(stall_count)" = 1 ] && ok '残锁不挡巡检（STALL 照常）' || bad '残锁不挡巡检（STALL 照常）' "$(stall_count)"
[ ! -d "$S/.stall-watch.lock" ] && ok '跑完释放接管来的锁' || bad '跑完释放接管来的锁' "$(ls -A "$S/.stall-watch.lock" 2>/dev/null)"

section '44. --dry-run 同样受锁约束（持锁时 rc=2、不产出判定）'
new_case 'single-instance-dry-run'
ticket 01-a in-progress
lock_hold "$$"
run_once --dry-run
[ "$RC" = 2 ] && ok '--dry-run 在持锁时退出码 2' || bad '--dry-run 在持锁时退出码 2' "rc=$RC"
has 'another instance holds' 'stderr 指认持锁'
hasnt 'STALL project=' '不产出 STALL'
[ ! -f "$STALL_ALERTS_FILE" ] && ok '--dry-run 不写 alerts' || bad '--dry-run 不写 alerts'

section '45. 锁存在但 pid 不可读/半写：有界等待后按占锁退出 rc=2，不写 state、不 notify'
for variant in empty garbage nopid; do
  new_case "single-instance-unreadable-$variant"
  export STALL_NOTIFY_CMD="$B/notify-ok.sh"
  ticket 01-a in-progress
  mkdir -p "$S/.stall-watch.lock"
  case "$variant" in
    empty) : >"$S/.stall-watch.lock/pid" ;;
    garbage) printf 'garbage\n' >"$S/.stall-watch.lock/pid" ;;
    nopid) ;;
  esac
  run_once
  [ "$RC" = 2 ] && ok "${variant}：按占锁退出码 2" || bad "${variant}：按占锁退出码 2" "rc=$RC"
  has 'another instance holds' "${variant}：stderr 指认占锁"
  hasnt 'lock_unavailable' "${variant}：不 WARN lock_unavailable"
  [ ! -f "$STALL_ALERTS_FILE" ] && ok "${variant}：不写 stall-alerts.tsv" || bad "${variant}：不写 stall-alerts.tsv"
  [ ! -f "$STALL_COOLDOWN_FILE" ] && ok "${variant}：不写 stall-cooldown.tsv" || bad "${variant}：不写 stall-cooldown.tsv"
  [ ! -f "$STALL_ANOMALIES_FILE" ] && ok "${variant}：不写 stall-anomalies.tsv" || bad "${variant}：不写 stall-anomalies.tsv"
  [ "$(notify_calls)" = 0 ] && ok "${variant}：不调 notify" || bad "${variant}：不调 notify" "$(cat "$STUB_NOTIFY_LOG" 2>/dev/null)"
  [ "$(log_lines)" = 0 ] && ok "${variant}：不写 stall.log" || bad "${variant}：不写 stall.log" "$(cat "$STALL_LOG" 2>/dev/null)"
  hasnt 'STALL project=' "${variant}：不产出 STALL"
  [ -d "$S/.stall-watch.lock" ] && ok "${variant}：不删别人的锁目录" || bad "${variant}：不删别人的锁目录"
done

section '45b. 锁目录明确不可建（无主）：WARN lock_unavailable 后继续巡检'
new_case 'single-instance-lock-uncreatable'
export STALL_NOTIFY_CMD="$B/notify-ok.sh"
ticket 01-a in-progress
mkdir -p "$WORK/$CASE/ro"
chmod a-w "$WORK/$CASE/ro"
export STALL_LOCK_DIR="$WORK/$CASE/ro/lock"
run_once
[ "$RC" = 0 ] && ok '锁不可建不挡巡检（rc=0）' || bad '锁不可建不挡巡检（rc=0）' "rc=$RC"
grep -q 'WARN lock_unavailable' "$STALL_LOG" 2>/dev/null \
  && ok 'stall.log 记 WARN lock_unavailable' || bad 'stall.log 记 WARN lock_unavailable' "$(tail -2 "$STALL_LOG" 2>/dev/null)"
[ "$(stall_count)" = 1 ] && ok '照常写 STALL（不静默）' || bad '照常写 STALL（不静默）' "$(stall_count)"
[ "$(notify_calls)" = 1 ] && ok '照常调 notify 1 次' || bad '照常调 notify 1 次' "$(notify_calls)"
chmod u+w "$WORK/$CASE/ro"

section '46. STALL_LOCK_DIR 可覆盖：锁落在指定目录、跑完释放'
new_case 'single-instance-lock-dir'
export STALL_LOCK_DIR="$WORK/$CASE/mylock"
ticket 01-a in-progress
mkdir -p "$STALL_LOCK_DIR"
printf '%s\n' "$$" >"$STALL_LOCK_DIR/pid"
run_once
[ "$RC" = 2 ] && ok '自定义锁目录同样拦第二实例' || bad '自定义锁目录同样拦第二实例' "rc=$RC"
has "another instance holds $STALL_LOCK_DIR (pid=$$)" 'stderr 指认自定义锁路径'
rm -rf "$STALL_LOCK_DIR"
run_once
[ "$RC" = 0 ] && ok '锁释放后正常跑（rc=0）' || bad '锁释放后正常跑（rc=0）' "rc=$RC"
[ ! -d "$STALL_LOCK_DIR" ] && ok '跑完释放自定义锁目录' || bad '跑完释放自定义锁目录' "$(ls -A "$STALL_LOCK_DIR" 2>/dev/null)"
[ ! -d "$S/.stall-watch.lock" ] && ok '默认锁位置未被使用' || bad '默认锁位置未被使用'

section '47. 常驻实例：启动即持锁，SIGTERM 退出释放'
new_case 'single-instance-daemon-exit'
ticket 01-a in-progress
bash "$STALL" --project "$P" --interval 1 >"$WORK/$CASE/daemon.out" 2>&1 &
DPID=$!
i=0
while [ "$i" -lt 50 ] && [ ! -f "$S/.stall-watch.lock/pid" ]; do
  sleep 0.1
  i=$((i + 1))
done
[ "$(cat "$S/.stall-watch.lock/pid" 2>/dev/null)" = "$DPID" ] \
  && ok '常驻启动后锁里 pid = 自身' || bad '常驻启动后锁里 pid = 自身' "$(cat "$S/.stall-watch.lock/pid" 2>/dev/null) vs $DPID"
kill -TERM "$DPID" 2>/dev/null
wait "$DPID" 2>/dev/null
[ ! -d "$S/.stall-watch.lock" ] && ok 'SIGTERM 后释放锁' || bad 'SIGTERM 后释放锁' "$(ls -A "$S/.stall-watch.lock" 2>/dev/null)"

section '48. anomalous_idle 限频：连续两轮同一异常票只 1 行 WARN，每票独立 episode，状态落独立文件'
new_case 'anomalous-dedupe'
ticket 01-a in-progress
ticket 02-b in-progress
T=4000000
set_mtime "$P/.scratch/demo/issues/01-a.md" $((T + 3600))
set_mtime "$P/.scratch/demo/issues/02-b.md" 0
run_at "$T"
run_at "$T"
[ "$(anom_warn_count)" = 2 ] && ok '两轮两张异常票共 2 行 WARN（每票每 episode 一行）' || bad '两轮两张异常票共 2 行 WARN' "实际 $(anom_warn_count) 行"
[ "$(grep -c 'WARN anomalous_idle.*ticket=\.scratch/demo/issues/01-a\.md' "$STALL_LOG" 2>/dev/null || true)" = 1 ] \
  && ok '01-a 两轮只记 1 行 WARN' || bad '01-a 两轮只记 1 行 WARN'
[ "$(grep -c 'WARN anomalous_idle.*ticket=\.scratch/demo/issues/02-b\.md' "$STALL_LOG" 2>/dev/null || true)" = 1 ] \
  && ok '02-b 两轮只记 1 行 WARN' || bad '02-b 两轮只记 1 行 WARN'
grep -qE 'WARN anomalous_idle project=proj ticket=\.scratch/demo/issues/02-b\.md raw=[0-9]+s clamped=2592000s' "$STALL_LOG" 2>/dev/null \
  && ok 'WARN 字段仍含 project/ticket/raw/clamped' || bad 'WARN 字段仍含 project/ticket/raw/clamped' "$(grep anomalous_idle "$STALL_LOG" 2>/dev/null | tail -1)"
[ -f "$STALL_ANOMALIES_FILE" ] && ok '异常 episode 状态写到独立文件' || bad '异常 episode 状态写到独立文件'
[ "$(awk -F'\t' -v p="$P" -v r=".scratch/demo/issues/02-b.md" '$1==p && $2==r && $3 ~ /^[0-9]+$/ && $4=="2592000" {n++} END{print n+0}' "$STALL_ANOMALIES_FILE" 2>/dev/null)" = 1 ] \
  && ok '状态文件四列 project<TAB>rel<TAB>raw<TAB>clamped' || bad '状态文件四列 project<TAB>rel<TAB>raw<TAB>clamped' "$(cat "$STALL_ANOMALIES_FILE" 2>/dev/null)"
grep -q '01-a.md' "$STALL_ANOMALIES_FILE" 2>/dev/null && grep -q '02-b.md' "$STALL_ANOMALIES_FILE" 2>/dev/null \
  && ok '状态文件含两张异常票' || bad '状态文件含两张异常票' "$(cat "$STALL_ANOMALIES_FILE" 2>/dev/null)"

section '49. anomalous_idle 重置：age 回正常区间后清 episode，再异常重新记一次'
new_case 'anomalous-reset-normal'
ticket 01-a in-progress
T=4100000
set_mtime "$P/.scratch/demo/issues/01-a.md" $((T + 3600))
run_at "$T"
[ "$(anom_warn_count)" = 1 ] && ok '首次异常记 1 行 WARN' || bad '首次异常记 1 行 WARN' "$(anom_warn_count)"
grep -q '01-a.md' "$STALL_ANOMALIES_FILE" 2>/dev/null && ok '首次异常记录状态行' || bad '首次异常记录状态行'
set_mtime "$P/.scratch/demo/issues/01-a.md" $((T - 30))
run_at "$T"
grep -q '01-a.md' "$STALL_ANOMALIES_FILE" 2>/dev/null && bad '恢复正常后清异常状态行' || ok '恢复正常后清异常状态行'
[ "$(anom_warn_count)" = 1 ] && ok '正常轮不记 WARN' || bad '正常轮不记 WARN' "实际 $(anom_warn_count) 行"
set_mtime "$P/.scratch/demo/issues/01-a.md" $((T + 3600))
run_at "$T"
[ "$(anom_warn_count)" = 2 ] && ok '再异常重新记 1 行 WARN' || bad '再异常重新记 1 行 WARN' "实际 $(anom_warn_count) 行"

section '50. anomalous_idle 重置：票消失后清 episode，重建再异常重新记一次'
new_case 'anomalous-reset-gone'
ticket 01-a in-progress
T=4200000
set_mtime "$P/.scratch/demo/issues/01-a.md" $((T + 3600))
run_at "$T"
[ "$(anom_warn_count)" = 1 ] && ok '首次异常记 1 行 WARN' || bad '首次异常记 1 行 WARN' "$(anom_warn_count)"
rm -f "$P/.scratch/demo/issues/01-a.md"
run_at "$T"
grep -q '01-a.md' "$STALL_ANOMALIES_FILE" 2>/dev/null && bad '票消失后清异常状态行' || ok '票消失后清异常状态行'
ticket 01-a in-progress
set_mtime "$P/.scratch/demo/issues/01-a.md" $((T + 3600))
run_at "$T"
[ "$(anom_warn_count)" = 2 ] && ok '重建再异常重新记 1 行 WARN' || bad '重建再异常重新记 1 行 WARN' "实际 $(anom_warn_count) 行"

section '51. anomalous_idle 状态文件路径：默认 STATE_DIR，STALL_ANOMALIES_FILE 与 --state-dir 可覆盖'
new_case 'anomalous-path-default'
unset STALL_ANOMALIES_FILE
ticket 01-a in-progress
set_mtime "$P/.scratch/demo/issues/01-a.md" $(( $(date +%s) + 3600 ))
run_once
[ -f "$S/stall-anomalies.tsv" ] && ok '默认写 $STALL_STATE_DIR/stall-anomalies.tsv' || bad '默认写 $STALL_STATE_DIR/stall-anomalies.tsv'
new_case 'anomalous-path-env'
export STALL_ANOMALIES_FILE="$S/custom-anom.tsv"
ticket 01-a in-progress
set_mtime "$P/.scratch/demo/issues/01-a.md" $(( $(date +%s) + 3600 ))
run_once
grep -q '01-a.md' "$STALL_ANOMALIES_FILE" 2>/dev/null && ok '状态写到 STALL_ANOMALIES_FILE' || bad '状态写到 STALL_ANOMALIES_FILE'
[ ! -f "$S/stall-anomalies.tsv" ] && ok '默认 STATE_DIR 下未写 stall-anomalies.tsv' || bad '默认 STATE_DIR 下未写 stall-anomalies.tsv'
new_case 'anomalous-path-state-dir'
unset STALL_ANOMALIES_FILE
ALT="$WORK/$CASE/altstate"
mkdir -p "$ALT"
ticket 01-a in-progress
set_mtime "$P/.scratch/demo/issues/01-a.md" $(( $(date +%s) + 3600 ))
OUT="$(bash "$STALL" --once --project "$P" --state-dir "$ALT" 2>&1)"
RC=$?
grep -q '01-a.md' "$ALT/stall-anomalies.tsv" 2>/dev/null && ok '--state-dir 改写到 <alt>/stall-anomalies.tsv' || bad '--state-dir 改写到 <alt>/stall-anomalies.tsv'
[ ! -f "$S/stall-anomalies.tsv" ] && ok '默认 STATE_DIR 未写 stall-anomalies.tsv' || bad '默认 STATE_DIR 未写 stall-anomalies.tsv'

section '52. anomalous_idle 状态写失败：ERROR anomalies_write，--once 退出码非 0'
new_case 'anomalous-write-fail'
ticket 01-a in-progress
mkdir -p "$WORK/$CASE/ro"
chmod a-w "$WORK/$CASE/ro"
export STALL_ANOMALIES_FILE="$WORK/$CASE/ro/stall-anomalies.tsv"
set_mtime "$P/.scratch/demo/issues/01-a.md" $(( $(date +%s) + 3600 ))
run_once
[ "$RC" -ne 0 ] && ok '退出码非 0' || bad '退出码非 0' "rc=$RC"
grep -q 'ERROR anomalies_write' "$STALL_LOG" 2>/dev/null \
  && ok 'stall.log 有 ERROR anomalies_write' || bad 'stall.log 有 ERROR anomalies_write' "$(tail -2 "$STALL_LOG" 2>/dev/null)"
chmod u+w "$WORK/$CASE/ro"

section '53. 并发残锁接管：多轮双 --once 只有一个真跑、不互删锁、无 lock_unavailable'
new_case 'single-instance-stale-concurrent'
export STALL_NOTIFY_CMD="$B/notify-slow.sh"
ticket 01-a in-progress
ROUNDS=10
ROUND_FAIL=""
round=1
while [ "$round" -le "$ROUNDS" ]; do
  rm -f "$STALL_LOG" "$STALL_ALERTS_FILE" "$STALL_COOLDOWN_FILE" "$STALL_ANOMALIES_FILE" "$STUB_NOTIFY_LOG"
  rm -rf "$S/.stall-watch.lock" "$S/.stall-watch.lock.takeover"
  DP="$(dead_pid)"
  lock_hold "$DP" 0
  O1="$WORK/$CASE/out1"
  O2="$WORK/$CASE/out2"
  bash "$STALL" --once --project "$P" >"$O1" 2>&1 &
  C1=$!
  bash "$STALL" --once --project "$P" >"$O2" 2>&1 &
  C2=$!
  wait "$C1"
  R1=$?
  wait "$C2"
  R2=$?
  if ! { { [ "$R1" = 0 ] && [ "$R2" = 2 ]; } || { [ "$R1" = 2 ] && [ "$R2" = 0 ]; }; }; then
    ROUND_FAIL="$ROUND_FAIL r$round:rc=$R1/$R2"
  fi
  [ "$(stall_count)" = 1 ] || ROUND_FAIL="$ROUND_FAIL r$round:stall=$(stall_count)"
  [ "$(notify_calls)" = 1 ] || ROUND_FAIL="$ROUND_FAIL r$round:notify=$(notify_calls)"
  if [ "$R1" = 2 ]; then LOSER="$O1"; else LOSER="$O2"; fi
  grep -q 'another instance holds' "$LOSER" || ROUND_FAIL="$ROUND_FAIL r$round:loser-stderr"
  grep -q 'lock_unavailable' "$STALL_LOG" 2>/dev/null && ROUND_FAIL="$ROUND_FAIL r$round:lock_unavailable"
  [ "$(grep -c 'WARN stale_lock' "$STALL_LOG" 2>/dev/null || true)" = 1 ] || ROUND_FAIL="$ROUND_FAIL r$round:stale_warn=$(grep -c 'WARN stale_lock' "$STALL_LOG" 2>/dev/null || true)"
  [ -e "$S/.stall-watch.lock" ] && ROUND_FAIL="$ROUND_FAIL r$round:lock-left"
  [ -e "$S/.stall-watch.lock.takeover" ] && ROUND_FAIL="$ROUND_FAIL r$round:takeover-left"
  if [ -n "$(find "$S" -maxdepth 1 -name '.stall-watch.lock.stale.*' 2>/dev/null)" ]; then
    ROUND_FAIL="$ROUND_FAIL r$round:stale-dir-left"
  fi
  round=$((round + 1))
done
[ -z "$ROUND_FAIL" ] && ok "并发残锁接管 $ROUNDS 轮：每轮一个 rc=0、一个 rc=2，STALL/notify 各 1，无 lock_unavailable，锁清理干净" \
  || bad "并发残锁接管 $ROUNDS 轮" "$ROUND_FAIL"

section '54. lock_take 写 pid/started 失败：清理锁目录、返回失败、不 fail-open'
new_case 'single-instance-take-write-fail'
ticket 01-a in-progress
OUT="$(bash -c 'trap "" XFSZ; ulimit -f 0; exec bash "$1" --once --project "$2"' _ "$STALL" "$P" 2>&1)"
RC=$?
[ "$RC" = 2 ] && ok '写锁失败按失败退出 rc=2' || bad '写锁失败按失败退出 rc=2' "rc=$RC"
hasnt 'lock_unavailable' '不 fail-open（无 WARN lock_unavailable）'
hasnt 'STALL project=' '不产出 STALL'
[ ! -e "$S/.stall-watch.lock" ] && ok '写锁失败后清理锁目录' || bad '写锁失败后清理锁目录' "$(ls -A "$S/.stall-watch.lock" 2>/dev/null)"

PROD_VERDICT="$(prod_state_verdict "$PROD_HOME" "$PROD_BEFORE" "$WORK")"
PROD_RC=$?
case "$PROD_RC" in
  0) ok '测试隔离：生产 ~/.orca 关键 state sha256 前后一致' ;;
  3)
    ok '测试隔离：生产 ~/.orca 关键 state sha256 前后一致（sha 变动只在常驻 watcher 的 live 写面，且无测试临时路径）'
    note "$(printf '%s' "$PROD_VERDICT" | head -1)"
    ;;
  *) bad '测试隔离：生产 ~/.orca 关键 state sha256 前后一致' "$(printf '%s' "$PROD_VERDICT" | head -4)" ;;
esac

printf '\n\033[1m结果：%d 通过，%d 失败\033[0m\n' "$PASS" "$FAIL"
if [ "$FAIL" -gt 0 ]; then
  printf '%s\n' "$FAILED_NAMES"
  exit 1
fi
