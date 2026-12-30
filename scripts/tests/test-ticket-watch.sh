#!/usr/bin/env bash
# ticket-watch.sh 的自检：用夹具 + 桩程序验证路由、去重、抢锁、失败释放。
#
# 不碰真实 Orca、不碰真实项目、不发任何 automation —— `orca` 和 `scan-claim.sh`
# 都被替换成桩，只记录调用。
#
# 用法：
#   ./scripts/tests/test-ticket-watch.sh          # 跑全部用例
#   ./scripts/tests/test-ticket-watch.sh -v       # 额外打印每个用例的输出
#
# 退出码：0 全过；1 有失败。
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck disable=SC1091
. "$ROOT/scripts/tests/test_isolation_lib.sh"
PROD_HOME="$HOME"
WATCH="$ROOT/scripts/ticket-watch.sh"
VERBOSE=0
[ "${1:-}" = "-v" ] && VERBOSE=1

[ -x "$WATCH" ] || { echo "找不到可执行的 $WATCH" >&2; exit 2; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/tw-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
export HOME="$WORK/home"
mkdir -p "$HOME"
case "$HOME" in "$WORK"/*) ;; *) echo "测试隔离失败：HOME 不在临时目录：$HOME" >&2; exit 2 ;; esac
PROD_BEFORE="$(prod_state_snapshot "$PROD_HOME")"

STUB_BIN="$WORK/bin"
mkdir -p "$STUB_BIN"

# 桩：orca automations run <id>；worker-list 供 dev-precheck 读（空列表）。
cat > "$STUB_BIN/orca" <<'STUB'
#!/usr/bin/env bash
for v in ORCA_AGENT_SESSION_ID ORCA_SESSION_ID ORCA_TERMINAL_HANDLE; do
  [ -n "${!v:-}" ] && echo "orca:$v=${!v}" >> "$STUB_ENV_LOG"
done
case "${1:-} ${2:-}" in
  "automations run")
    echo "run $3" >> "$STUB_CALLS"
    exit "${STUB_ORCA_EXIT:-0}"
    ;;
  "orchestration worker-list")
    echo '{"ok":true,"result":{"workers":[]}}'
    exit 0
    ;;
esac
echo "stub orca: unexpected args: $*" >&2
exit 9
STUB

# 桩：dev-precheck 放行（默认；需要闸门拦截时按用例覆盖 DEV_PRECHECK_BIN）
cat > "$STUB_BIN/dev-precheck-ok.sh" <<'STUB'
#!/usr/bin/env bash
echo "gate-ok $*" >> "$STUB_GATE_CALLS"
exit 0
STUB

# 桩：scan-claim.sh claim|release <bot> ...
cat > "$STUB_BIN/scan-claim.sh" <<'STUB'
#!/usr/bin/env bash
for v in ORCA_AGENT_SESSION_ID ORCA_SESSION_ID ORCA_TERMINAL_HANDLE; do
  [ -n "${!v:-}" ] && echo "claim:$v=${!v}" >> "$STUB_ENV_LOG"
done
cmd="${1:-}"; bot="${2:-}"
[ -n "${SCAN_CLAIM_PREFIRE:-}" ] && echo "prefire=$SCAN_CLAIM_PREFIRE" >> "$STUB_PREFIRE_LOG"
echo "$cmd $bot" >> "$STUB_CALLS"
if [ "$cmd" = "claim" ]; then exit "${STUB_CLAIM_EXIT:-0}"; fi
exit 0
STUB

# 桩：ticket.sh next（dev-precheck 的 DAG 门禁）——exit 0 表示有可派票。
cat > "$STUB_BIN/ticket.sh" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB

# 桩：dev-precheck 拦截（模拟 plan dev_wip=0 这类闸门不放行）
cat > "$STUB_BIN/dev-precheck-blocked.sh" <<'STUB'
#!/usr/bin/env bash
echo "gate-blocked $*" >> "$STUB_GATE_CALLS"
echo "跳过：本项目 in-progress 0 ≥ dev_wip 0" >&2
exit 1
STUB

chmod +x "$STUB_BIN/orca" "$STUB_BIN/scan-claim.sh" "$STUB_BIN/ticket.sh" \
  "$STUB_BIN/dev-precheck-ok.sh" "$STUB_BIN/dev-precheck-blocked.sh"
export PATH="$STUB_BIN:$PATH"

PASS=0
FAIL=0
FAILED_NAMES=""

ok()  { PASS=$((PASS + 1)); printf '  \033[32m✓\033[0m %s\n' "$1"; }
note() { printf '  \033[36m·\033[0m %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); FAILED_NAMES="$FAILED_NAMES
  - $CASE: $1${2:+（$2）}"; printf '  \033[31m✗\033[0m %s\n' "$1"; [ -n "${2:-}" ] && printf '      %s\n' "$2"; }
section() { printf '\n\033[1m%s\033[0m\n' "$1"; }

CASE=""
new_case() {
  CASE="$1"
  local dir="$WORK/$CASE"
  P="$dir/proj"
  S="$dir/state"
  C="$dir/calls"
  mkdir -p "$P/.scratch/demo/issues" "$S"
  : > "$C"
  cat > "$dir/cfg" <<EOF
project=$P
dev=dev-auto
review=review-auto
qa=qa-auto
merge=merge-auto
spec=spec-auto
interval=1
log=$dir/watch.log
EOF
  CFG="$dir/cfg"
  export STUB_CALLS="$C" TICKET_WATCH_STATE="$S" SCAN_CLAIM_BIN="$STUB_BIN/scan-claim.sh"
  case "$TICKET_WATCH_STATE" in "$WORK"/*) ;; *) echo "测试隔离失败：TICKET_WATCH_STATE 不在临时目录：$TICKET_WATCH_STATE" >&2; exit 2 ;; esac
  export STUB_ENV_LOG="$dir/env-leak.log" STUB_PREFIRE_LOG="$dir/prefire.log"
  : > "$STUB_ENV_LOG"; : > "$STUB_PREFIRE_LOG"
  export DEV_PRECHECK_BIN="$STUB_BIN/dev-precheck-ok.sh" STUB_GATE_CALLS="$dir/gate-calls"
  : > "$STUB_GATE_CALLS"
  unset STUB_CLAIM_EXIT STUB_ORCA_EXIT PORTFOLIO_DIR PORTFOLIO_PLAN ORCA_BOT_PROJECTS TICKET_SH_BIN
  unset TICKET_WATCH_GATE_RETRY_SECONDS TICKET_WATCH_GATE_ALERT_SECONDS TICKET_DEFAULT_BRANCH
  [ "$VERBOSE" = 1 ] && printf '\n--- %s ---\n' "$CASE"
}

# ticket <文件名> <状态>
ticket() {
  printf '# %s\n\n**Status:** %s\n' "$1" "$2" > "$P/.scratch/demo/issues/$1.md"
}

run_once() {
  "$WATCH" --config "$CFG" --once "$@" 2>&1
}

calls() { tr '\n' ' ' < "$C"; }
expect_calls() { # <期望的调用序列> <说明>
  local got; got="$(calls)"
  if [ "$got" = "$1" ]; then ok "$2（$1）"; else bad "$2" "期望 [$1] 实际 [$got]"; fi
}
expect_no_calls() { expect_calls "" "$1"; }
expect_out() { # <grep 模式> <说明>
  if printf '%s' "$OUT" | grep -qE "$1"; then ok "$2"; else bad "$2" "输出里没有 /$1/：$(printf '%s' "$OUT" | tr '\n' '|')"; fi
}
expect_no_out() {
  if printf '%s' "$OUT" | grep -qE "$1"; then bad "$2" "输出里意外出现 /$1/：$(printf '%s' "$OUT" | tr '\n' '|')"; else ok "$2"; fi
}

printf 'ticket-watch 自检（夹具 + 桩）\n'

# ---------------------------------------------------------------------------
section '1. 首次运行只 seed，不触发历史票'
new_case 'seed'
ticket 01-a ready-for-agent
ticket 02-b in-review
ticket 03-c done
OUT="$(run_once --dry-run)"
expect_no_calls 'seed 不触发任何 automation'
expect_out 'seeded 3 张票' '报告 seed 了 3 张'
if [ -s "$S"/*/status.tsv ]; then ok '状态快照已落盘'; else bad '状态快照已落盘' 'status.tsv 为空或不存在'; fi

# ---------------------------------------------------------------------------
section '2. 六种状态各自路由到正确的 Bot（dry-run 不抢锁）'
for pair in \
  'ready-for-agent dev' \
  'changes-requested dev' \
  'in-review review' \
  'review-approved qa' \
  'ready-to-merge merge' \
  'needs-spec-rework spec'; do
  set -- $pair
  new_case "route-$1"
  ticket 01-a done
  run_once --dry-run >/dev/null
  ticket 01-a "$1"
  OUT="$(run_once --dry-run)"
  expect_out "would trigger $2 " "$1 → $2"
  expect_no_calls 'dry-run 不调用 claim / orca'
done

# ---------------------------------------------------------------------------
section '3. 非触发状态不动作'
for st in done hold needs-decision in-progress blocked; do
  new_case "quiet-$st"
  ticket 01-a ready-for-agent
  run_once --dry-run >/dev/null
  ticket 01-a "$st"
  OUT="$(run_once --dry-run)"
  expect_no_out 'would trigger' "$st 不触发"
  expect_no_calls "$st 不调用 automation"
done

# ---------------------------------------------------------------------------
section '3.1 非 main 默认分支：conf default_branch / env 放行，缺失时跳过'
new_case 'branch-default-conf'
git -C "$P" init -q -b sync/v0.4.2
git -C "$P" config user.email test@example.com
git -C "$P" config user.name "ticket-watch test"
git -C "$P" config commit.gpgsign false
ticket 01-a done
git -C "$P" add -A
git -C "$P" commit -q -m init
# 即使本地 origin/HEAD 指向 main、env 也设成 main，conf default_branch 仍优先放行
git -C "$P" update-ref refs/remotes/origin/main HEAD
git -C "$P" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
OUT="$(run_once --dry-run)"
expect_out '共享 checkout 在 sync/v0\.4\.2，不是 main；本轮跳过' '非默认分支且无 conf：跳过并提示当前/默认分支'
expect_no_out 'would trigger' '跳过时不触发'
expect_no_out 'seeded' '跳过时不 seed'
printf 'default_branch=sync/v0.4.2\n' >> "$CFG"
export TICKET_DEFAULT_BRANCH=main
OUT="$(run_once --dry-run)"
expect_out 'seeded 1 张票' 'conf default_branch（优先于 env）非 main：放行并 seed'
expect_no_out '本轮跳过' 'conf 优先于 env=main 和 origin/HEAD=main：不跳过'
ticket 01-a in-review
git -C "$P" add -A
git -C "$P" commit -q -m change
OUT="$(run_once --dry-run)"
expect_out 'would trigger review ' 'conf default_branch 非 main：状态变化放行触发'
expect_no_out '本轮跳过' 'conf 指定 default_branch 后不再跳过'
unset TICKET_DEFAULT_BRANCH

new_case 'branch-env-default'
git -C "$P" init -q -b sync/v0.4.2
git -C "$P" config user.email test@example.com
git -C "$P" config user.name "ticket-watch test"
git -C "$P" config commit.gpgsign false
ticket 01-a done
git -C "$P" add -A
git -C "$P" commit -q -m init
export TICKET_DEFAULT_BRANCH=sync/v0.4.2
OUT="$(run_once --dry-run)"
expect_out 'seeded 1 张票' 'TICKET_DEFAULT_BRANCH=sync/v0.4.2：放行并 seed（env > origin/HEAD）'
expect_no_out '本轮跳过' 'env 覆盖默认分支后不跳过'
unset TICKET_DEFAULT_BRANCH

# ---------------------------------------------------------------------------
section '4. 重复保存同一状态不重复触发'
new_case 'dedupe'
ticket 01-a in-review
run_once --dry-run >/dev/null
OUT="$(run_once --dry-run)"
expect_no_out 'would trigger' '状态未变不触发'
cp "$P/.scratch/demo/issues/01-a.md" "$P/.scratch/demo/issues/01-a.bak"
printf '\n正文改一下\n' >> "$P/.scratch/demo/issues/01-a.md"
OUT="$(run_once --dry-run)"
expect_no_out 'would trigger' '只改正文不改状态也不触发'

# ---------------------------------------------------------------------------
section '5. 真实触发：先 claim 再 run'
new_case 'fire'
ticket 01-a done
run_once >/dev/null
ticket 01-a in-review
OUT="$(run_once)"
expect_calls 'claim review run review-auto ' '触发顺序 claim → run'
expect_out 'triggered review' '日志记录 triggered'

# ---------------------------------------------------------------------------
section '5.1 watcher 清洗继承的 ORCA session/handle env（item 79）'
new_case 'clean-session-env'
ticket 01-a done
run_once >/dev/null
ticket 01-a in-review
: > "$STUB_ENV_LOG"; : > "$STUB_PREFIRE_LOG"
export ORCA_AGENT_SESSION_ID=ses-leak ORCA_SESSION_ID=ses-leak-2 ORCA_TERMINAL_HANDLE=term-leak
OUT="$(run_once)"
unset ORCA_AGENT_SESSION_ID ORCA_SESSION_ID ORCA_TERMINAL_HANDLE
expect_calls 'claim review run review-auto ' '仍正常 claim → run'
if [ ! -s "$STUB_ENV_LOG" ]; then ok 'claim/automations run 都看不到继承的 ORCA session/handle env'; else bad 'claim/automations run 都看不到继承的 ORCA session/handle env' "$(cat "$STUB_ENV_LOG")"; fi
if [ "$(cat "$STUB_PREFIRE_LOG" 2>/dev/null)" = "prefire=1" ]; then ok 'watcher 的 claim 带 SCAN_CLAIM_PREFIRE=1（预抢锁不写 session）'; else bad 'watcher 的 claim 带 SCAN_CLAIM_PREFIRE=1' "$(cat "$STUB_PREFIRE_LOG" 2>/dev/null)"; fi

# ---------------------------------------------------------------------------
section '6. 抢不到锁：不 run、不推进状态、下一轮重试'
new_case 'lock-busy'
ticket 01-a done
run_once >/dev/null
ticket 01-a in-review
export STUB_CLAIM_EXIT=1
OUT="$(run_once)"
unset STUB_CLAIM_EXIT
expect_calls 'claim review ' '只 claim，不 run'
expect_out 'defer demo/issues/01-a\.md.*锁在别人手里，下一轮重试' '日志写明锁被占用、下轮重试'

# 状态没有推进：锁一空出来，同一张票仍会被补触发（事件没被吞）
: > "$C"
OUT="$(run_once)"
expect_calls 'claim review run review-auto ' '锁释放后下一轮补触发'
expect_out 'triggered review' '补触发写成 triggered'

# 成功触发后 pending 记录被清掉
if [ -s "$S"/*/pending.tsv ]; then bad '触发成功后 pending 清空' "$(cat "$S"/*/pending.tsv)"; else ok '触发成功后 pending 清空'; fi

# ---------------------------------------------------------------------------
section '7. 锁被占超过 900s 记一次 ALERT（不反复刷）'
new_case 'lock-alert'
ticket 01-a done
run_once >/dev/null
ticket 01-a in-review
SDIR="$(dirname "$(ls "$S"/*/status.tsv | head -1)")"
NOW="$(date +%s)"
printf '.scratch/demo/issues/01-a.md\t3\t%s\t%s\t0\n' "$((NOW - 901))" "$((NOW - 901))" > "$SDIR/pending.tsv"
export STUB_CLAIM_EXIT=1
OUT="$(run_once)"
unset STUB_CLAIM_EXIT
expect_out 'ALERT demo/issues/01-a\.md.*锁被占已' '超过 900s 记 ALERT'
OUT="$(run_once)"
expect_no_out 'ALERT' '已告警后不重复刷 ALERT'

# ---------------------------------------------------------------------------
section '8. 触发失败立刻释放锁'
new_case 'fire-fail'
ticket 01-a review-approved
run_once >/dev/null
ticket 01-a ready-to-merge
export STUB_ORCA_EXIT=1
OUT="$(run_once)"
unset STUB_ORCA_EXIT
expect_calls 'claim merge run merge-auto release merge ' 'claim → run 失败 → release'
expect_out 'FAILED to trigger merge' '日志记录失败'

# ---------------------------------------------------------------------------
section '9. 配置缺 automation id 时只跳过'
new_case 'no-id'
grep -v '^review=' "$CFG" > "$CFG.tmp" && mv "$CFG.tmp" "$CFG"
ticket 01-a done
run_once >/dev/null
ticket 01-a in-review
OUT="$(run_once)"
expect_no_calls '缺 id 不 claim 不 run'
expect_out 'skip review.*没有 review= automation id' '日志写明缺配置'

# ---------------------------------------------------------------------------
section '10. 新建票直接落在触发状态也会触发'
new_case 'new-ticket'
ticket 01-a done
run_once --dry-run >/dev/null
ticket 02-b ready-for-agent
OUT="$(run_once --dry-run)"
expect_out 'would trigger dev ' '新票 → dev'

# ---------------------------------------------------------------------------
section '11. 一轮里多张票同时变化都处理'
new_case 'multi'
ticket 01-a done
ticket 02-b done
run_once >/dev/null
ticket 01-a in-review
ticket 02-b ready-to-merge
OUT="$(run_once)"
expect_calls 'claim review run review-auto claim merge run merge-auto ' '两张票各自 claim + run'
expect_out '本轮处理 2 个状态变化' '计数为 2'

# ---------------------------------------------------------------------------
section '12. 没有 Status 行的文件被忽略'
new_case 'no-status'
printf '# 01\n\n没有状态行\n' > "$P/.scratch/demo/issues/01-a.md"
OUT="$(run_once --dry-run)"
expect_no_calls '无状态文件不触发'
expect_out 'seeded 0 张票' 'seed 计数为 0'

# ---------------------------------------------------------------------------
section '13. 常驻模式：轮询中捕获变化，收到 TERM 干净退出'
new_case 'daemon'
ticket 01-a done
"$WATCH" --config "$CFG" --interval 1 > "$WORK/daemon.log" 2>&1 &
DPID=$!
sleep 1.5
ticket 01-a ready-to-merge
sleep 2
kill -TERM "$DPID" 2>/dev/null
wait "$DPID" 2>/dev/null
OUT="$(cat "$WORK/daemon.log")"
expect_out 'triggered merge' '常驻循环捕获到状态变化'
expect_out '收到退出信号，停止监听' 'TERM 后干净退出'

# ---------------------------------------------------------------------------
section '14. dev 闸门：precheck 放行时不再重复 claim，拦截时吞掉变化并记 gate-skip'
new_case 'gate-pass'
ticket 01-a done
run_once >/dev/null
ticket 01-a ready-for-agent
OUT="$(run_once)"
expect_calls 'run dev-auto ' '放行后只 run，不重复 claim（锁由 precheck 抢）'
expect_out 'triggered dev' '放行后写 triggered'
unset TICKET_WATCH_GATE_RETRY_SECONDS
if grep -q 'gate-ok' "$STUB_GATE_CALLS"; then ok 'precheck 被调用一次'; else bad 'precheck 被调用一次' '没有 gate 调用'; fi

new_case 'gate-block'
ticket 01-a done
run_once >/dev/null
ticket 01-a ready-for-agent
export DEV_PRECHECK_BIN="$STUB_BIN/dev-precheck-blocked.sh"
OUT="$(run_once)"
expect_no_calls '拦截时不 claim、不 run'
expect_out 'gate-skip dev for demo/issues/01-a\.md：跳过：本项目 in-progress 0 ≥ dev_wip 0' '日志带 precheck 原因'
OUT="$(run_once)"
expect_no_out 'gate-skip' '重试间隔内不重复 gate-skip（默认 60s 退避）'

# 闸门条件恢复后补触发：pending-gate 记录 + 下一轮重试
export TICKET_WATCH_GATE_RETRY_SECONDS=0
export DEV_PRECHECK_BIN="$STUB_BIN/dev-precheck-ok.sh"
: > "$C"
OUT="$(run_once)"
expect_out 'gate 恢复：补触发' '条件恢复后补触发'
expect_calls 'run dev-auto ' '补触发调用 automation'
if [ -s "$S"/*/pending-gate.tsv ]; then bad 'pending-gate 已清空' "$(cat "$S"/*/pending-gate.tsv)"; else ok 'pending-gate 已清空'; fi
unset TICKET_WATCH_GATE_RETRY_SECONDS
unset DEV_PRECHECK_BIN

# ---------------------------------------------------------------------------
section '14.1 pending-gate 年龄告警（ALERT，不停止重试；item 92）'
new_case 'gate-alert'
ticket 01-a done
run_once >/dev/null
ticket 01-a ready-for-agent
export DEV_PRECHECK_BIN="$STUB_BIN/dev-precheck-blocked.sh"
OUT="$(run_once)"
expect_out 'gate-skip dev for demo/issues/01-a\.md' '先记录 pending-gate'
SDIR="$(dirname "$(ls "$S"/*/status.tsv | head -1)")"
NOW="$(date +%s)"
printf '.scratch/demo/issues/01-a.md\tready-for-agent\t%s\t%s\t0\n' "$((NOW - 901))" "$((NOW - 901))" > "$SDIR/pending-gate.tsv"
OUT="$(run_once)"
expect_out 'ALERT demo/issues/01-a\.md.*pending-gate 已等' 'pending-gate 超过 900s 记 ALERT'
expect_out 'gate-skip dev for demo/issues/01-a\.md' '超时后仍按重试间隔重跑闸门（不影响重试）'
if [ "$(awk -F'\t' 'NR==1{print $5}' "$SDIR/pending-gate.tsv")" = 1 ]; then ok 'pending-gate 记录 alerted=1'; else bad 'pending-gate 记录 alerted=1' "$(cat "$SDIR/pending-gate.tsv")"; fi
OUT="$(run_once)"
expect_no_out 'ALERT' '已告警后不重复刷 ALERT'
# 条件恢复后仍能补触发并清掉 pending-gate
export TICKET_WATCH_GATE_RETRY_SECONDS=0
export DEV_PRECHECK_BIN="$STUB_BIN/dev-precheck-ok.sh"
: > "$C"
OUT="$(run_once)"
expect_out 'gate 恢复：补触发' '告警后闸门恢复仍补触发'
expect_calls 'run dev-auto ' '补触发调用 automation'
if [ -s "$S"/*/pending-gate.tsv ]; then bad 'pending-gate 已清空' "$(cat "$S"/*/pending-gate.tsv)"; else ok 'pending-gate 已清空'; fi
unset TICKET_WATCH_GATE_RETRY_SECONDS DEV_PRECHECK_BIN

new_case 'gate-alert-threshold'
ticket 01-a done
run_once >/dev/null
ticket 01-a ready-for-agent
export DEV_PRECHECK_BIN="$STUB_BIN/dev-precheck-blocked.sh"
OUT="$(run_once)"
SDIR="$(dirname "$(ls "$S"/*/status.tsv | head -1)")"
NOW="$(date +%s)"
printf '.scratch/demo/issues/01-a.md\tready-for-agent\t%s\t%s\t0\n' "$((NOW - 100))" "$((NOW - 100))" > "$SDIR/pending-gate.tsv"
OUT="$(run_once)"
expect_out 'gate-skip dev for demo/issues/01-a\.md' '到期重试仍跑闸门'
expect_no_out 'ALERT' '未超过默认 900s 不告警'
export TICKET_WATCH_GATE_ALERT_SECONDS=50
OUT="$(run_once)"
expect_out 'ALERT demo/issues/01-a\.md.*pending-gate 已等' 'TICKET_WATCH_GATE_ALERT_SECONDS 覆盖阈值生效'
unset TICKET_WATCH_GATE_ALERT_SECONDS DEV_PRECHECK_BIN

# ---------------------------------------------------------------------------
section '15. 真实 dev-precheck + 临时 plan：dev_wip=0 暂停 dev，review 不受影响'
new_case 'plan-pause'
GP="$WORK/$CASE"
ticket 01-a done
ticket 02-b done
ticket 03-c done
printf '| demo | %s | local | main | - |\n' "$P" > "$GP/registry.md"
NOWP="$(date +%s)"
PLANF="$GP/plan.md"
write_plan() { # <wip>
  {
    echo "# expires_epoch: $((NOWP + 3600))"
    echo
    echo '| rank | slug | wip |'
    echo '|---|---|---|'
    echo "| 1 | demo | $1 |"
  } > "$PLANF"
}
export DEV_PRECHECK_BIN="$ROOT/scripts/dev-precheck.sh"
export PORTFOLIO_DIR="$GP" PORTFOLIO_PLAN="$PLANF" ORCA_BOT_PROJECTS="$GP/registry.md"
export TICKET_SH_BIN="$STUB_BIN/ticket.sh"
write_plan 0
printf 'hold demo\n' > "$GP/override.md"
run_once --dry-run >/dev/null

ticket 01-a ready-for-agent
OUT="$(run_once)"
expect_no_calls 'hold：不触发 automation'
expect_out 'gate-skip dev for demo/issues/01-a\.md：.*hold' 'plan hold 写进 gate-skip'

# dev_wip=0 但 in-progress=0：不再自锁，按默认容量派工
# （上一轮 gate-skip 已消费状态：靠 pending-gate 重试接管，这里把退避设为 0）
rm -f "$GP/override.md"
export TICKET_WATCH_GATE_RETRY_SECONDS=0
: > "$C"
OUT="$(run_once)"
expect_calls 'claim dev run dev-auto ' 'dev_wip=0 且无在跑：放行派工'
expect_out 'triggered dev' '放行后写 triggered'
unset TICKET_WATCH_GATE_RETRY_SECONDS

: > "$C"
ticket 02-b ready-for-agent
write_plan 2
OUT="$(run_once)"
expect_calls 'claim dev run dev-auto ' 'dev_wip=2 且有 frontier：恰好 claim + run 一次'
expect_out 'triggered dev' '放行后写 triggered'

: > "$C"
ticket 03-c in-review
OUT="$(run_once)"
expect_calls 'claim review run review-auto ' 'review 路由不经 dev 闸门'
expect_out 'triggered review' 'review 照常触发'
unset DEV_PRECHECK_BIN PORTFOLIO_DIR PORTFOLIO_PLAN ORCA_BOT_PROJECTS TICKET_SH_BIN

# ---------------------------------------------------------------------------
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
