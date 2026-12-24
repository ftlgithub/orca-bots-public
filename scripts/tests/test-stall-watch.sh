#!/usr/bin/env bash
# stall-watch.sh 自检：只读巡检的六项验收（item 74）。
#   1 in-progress 无活 worker 超阈值 → 告警一行（票号/状态/持续秒）
#   2 有活 worker（liveness != exited 且 workspace 对应本票）→ 不告警
#   3 review-approved 无 QA 锁 → 告警；有活跃 QA 锁 → 不告警
#   4 同一停滞多轮只告警一次；状态变化/恢复后清记录
#   5 CLI 失败/缺字段 → 降级只按 mtime，不崩
#   6 只读：运行后票文件与锁目录无改动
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
  chmod +x "$B/notify-ok.sh" "$B/notify-fail.sh" "$B/notify-hang.sh"
  export ORCA_CLI="$B/orca" SCAN_CLAIM_DIR="$L" STALL_STATE_DIR="$S" STALL_LOG="$d/stall.log"
  export STALL_ALERTS_FILE="$S/stall-alerts.tsv"
  case "$STALL_STATE_DIR" in "$WORK"/*) ;; *) echo "测试隔离失败：STALL_STATE_DIR 不在临时目录：$STALL_STATE_DIR" >&2; exit 2 ;; esac
  case "$STALL_LOG" in "$WORK"/*) ;; *) echo "测试隔离失败：STALL_LOG 不在临时目录：$STALL_LOG" >&2; exit 2 ;; esac
  case "$STALL_ALERTS_FILE" in "$WORK"/*) ;; *) echo "测试隔离失败：STALL_ALERTS_FILE 不在临时目录：$STALL_ALERTS_FILE" >&2; exit 2 ;; esac
  export STUB_NOTIFY_LOG="$d/notify-calls.log"
  export STALL_PROGRESS_SECONDS=60 STALL_REVIEW_SECONDS=60 STALL_QA_SECONDS=60 STALL_DEV_SECONDS=60 STALL_MERGE_SECONDS=60
  unset STUB_ORCA_FAIL STUB_WORKERS_JSON STALL_NOTIFY_CMD STALL_NOTIFY_TIMEOUT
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
has() { case "$OUT" in *"$1"*) ok "$2" ;; *) bad "$2" "输出没有：$1（${OUT}）" ;; esac; }
hasnt() { case "$OUT" in *"$1"*) bad "$2" "不该出现：$1" ;; *) ok "$2" ;; esac; }

lock_key() { printf '%s-%s' "$(basename "$P")" "$(printf '%s' "$P" | cksum | awk '{print $1}')"; }
fresh_lock() { # <bot>
  local l="$L/$(lock_key)/$1.lock"
  mkdir -p "$l"
  date +%s >"$l/started"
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
has 'RECOVERED' '恢复后记 RECOVERED'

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

if [ "$(prod_state_snapshot "$PROD_HOME")" = "$PROD_BEFORE" ]; then
  ok '测试隔离：生产 ~/.orca 关键 state sha256 前后一致'
else
  bad '测试隔离：生产 ~/.orca 关键 state sha256 前后一致' '关键 state 被测试改动'
fi

printf '\n\033[1m结果：%d 通过，%d 失败\033[0m\n' "$PASS" "$FAIL"
if [ "$FAIL" -gt 0 ]; then
  printf '%s\n' "$FAILED_NAMES"
  exit 1
fi
