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
  "bot item")
    echo '{"ok":true,"result":{"items":[]}}'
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

# 桩：ticket.sh next（done 解阻塞候选扫描）——按环境变量输出候选路径/退出码并记录调用。
cat > "$STUB_BIN/ticket-next.sh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_TICKET_NEXT_CALLS"
rc="${STUB_TICKET_NEXT_EXIT:-3}"
if [ "$rc" -eq 0 ]; then
  printf 'ticket: 02\ntitle: candidate\nsource: local\npath: %s\n' "$STUB_TICKET_NEXT_PATH"
fi
exit "$rc"
STUB

# 桩：post-merge-followup.sh（评估器）——记录子命令/参数，按环境变量控制结果/失败。
cat > "$STUB_BIN/pmf-stub.sh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_PMF_CALLS"
case "${1:-}" in
  notify)
    if [ "${STUB_PMF_NOTIFY_FAIL:-0}" = 1 ]; then echo "notify boom" >&2; exit 1; fi
    printf 'followup=%s\nreason=-\nproject=demo\n' "${STUB_PMF_NOTIFY_RESULT:-noop}"
    exit 0
    ;;
  retry-pending)
    if [ "${STUB_PMF_RETRY_FAIL:-0}" = 1 ]; then echo "retry boom" >&2; exit 1; fi
    case "${STUB_PMF_RETRY_MODE:-noop}" in
      due) printf 'followup=sent\nreason=-\nproject=demo\nprocessed=1\n' ;;
      pending) printf 'followup=pending\nreason=send-failed\nwarn=WARN: send failed\n' ;;
      noop) printf 'followup=noop\nreason=no-due\nproject=demo\nprocessed=0\n' ;;
    esac
    exit 0
    ;;
esac
exit 9
STUB

# 桩：dev-precheck 拦截（模拟 plan dev_wip=0 这类闸门不放行）
cat > "$STUB_BIN/dev-precheck-blocked.sh" <<'STUB'
#!/usr/bin/env bash
echo "gate-blocked $*" >> "$STUB_GATE_CALLS"
echo "跳过：本项目 in-progress 0 ≥ dev_wip 0" >&2
exit 1
STUB

cat > "$STUB_BIN/dev-precheck-lock-busy.sh" <<'STUB'
#!/usr/bin/env bash
echo "gate-lock-busy $*" >> "$STUB_GATE_CALLS"
echo "跳过：锁在别人手里" >&2
exit 1
STUB

chmod +x "$STUB_BIN/orca" "$STUB_BIN/scan-claim.sh" "$STUB_BIN/ticket.sh" \
  "$STUB_BIN/ticket-next.sh" "$STUB_BIN/pmf-stub.sh" \
  "$STUB_BIN/dev-precheck-ok.sh" "$STUB_BIN/dev-precheck-blocked.sh" \
  "$STUB_BIN/dev-precheck-lock-busy.sh"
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
  export STUB_PMF_CALLS="$dir/pmf-calls" STUB_TICKET_NEXT_CALLS="$dir/ticket-next-calls"
  : > "$STUB_PMF_CALLS"; : > "$STUB_TICKET_NEXT_CALLS"
  export POST_MERGE_FOLLOWUP_BIN="$STUB_BIN/pmf-stub.sh" TICKET_SH_BIN="$STUB_BIN/ticket-next.sh"
  unset STUB_CLAIM_EXIT STUB_ORCA_EXIT PORTFOLIO_DIR PORTFOLIO_PLAN ORCA_BOT_PROJECTS
  unset STUB_PMF_NOTIFY_FAIL STUB_PMF_NOTIFY_RESULT STUB_PMF_RETRY_FAIL STUB_PMF_RETRY_MODE
  unset STUB_TICKET_NEXT_EXIT STUB_TICKET_NEXT_PATH TICKET_WATCH_DONE_UNBLOCK
  unset TICKET_WATCH_GATE_RETRY_SECONDS TICKET_WATCH_GATE_ALERT_SECONDS TICKET_DEFAULT_BRANCH
  [ "$VERBOSE" = 1 ] && printf '\n--- %s ---\n' "$CASE"
}

# ticket <文件名> <状态>
ticket() {
  printf '# %s\n\n**Status:** %s\n' "$1" "$2" > "$P/.scratch/demo/issues/$1.md"
}

# ticket_mr <文件名> <状态> <MR 行值>
ticket_mr() {
  {
    printf '# %s\n\n**Status:** %s\n' "$1" "$2"
    [ -n "${3:-}" ] && printf '**MR:** %s\n' "$3"
  } > "$P/.scratch/demo/issues/$1.md"
}

# 在夹具项目里建 git 仓库（main 分支），用于已提交票/拿 done 提交 sha。
init_git_main() {
  git -C "$P" init -q -b main
  git -C "$P" config user.email test@example.com
  git -C "$P" config user.name "ticket-watch test"
  git -C "$P" config commit.gpgsign false
  git -C "$P" commit --allow-empty -q -m init
}

commit_all() {
  git -C "$P" add -A
  git -C "$P" commit -q -m "$1"
}

pmf_calls() { tr '\n' '|' < "$STUB_PMF_CALLS"; }
pmf_notify_count() { grep -c '^notify ' "$STUB_PMF_CALLS" 2>/dev/null || true; }
pmf_retry_count() { grep -c '^retry-pending ' "$STUB_PMF_CALLS" 2>/dev/null || true; }
ticket_next_calls() { tr '\n' '|' < "$STUB_TICKET_NEXT_CALLS"; }

expect_pmf() { # <期望包含的子串> <说明>
  if printf '%s' "$(pmf_calls)" | grep -qF -- "$1"; then ok "$2"; else bad "$2" "评估器调用里没有 [$1]：$(pmf_calls)"; fi
}
expect_no_pmf() {
  if printf '%s' "$(pmf_calls)" | grep -qF -- "$1"; then bad "$2" "评估器调用里意外出现 [$1]：$(pmf_calls)"; else ok "$2"; fi
}
expect_status() { # <rel> <status> <说明>
  if awk -F'\t' -v k="$1" -v s="$2" '$1==k && $2==s{f=1} END{exit !f}' "$S"/*/status.tsv 2>/dev/null; then ok "$3"; else bad "$3" "$(cat "$S"/*/status.tsv 2>/dev/null)"; fi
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
section '16. done 兜底回流：notify --trigger watch + retry-pending 每轮'
new_case 'done-followup-mr'
init_git_main
ticket_mr 01-a ready-to-merge 'https://github.com/example/demo/pull/42'
commit_all 'ready'
OUT="$(run_once)"
expect_no_pmf 'notify ' 'seed 不调 notify'
expect_pmf "retry-pending --project $P" '每轮 pass 调 retry-pending'
expect_no_out 'FOLLOWUP' 'no-due 时无额外 FOLLOWUP 日志'
ticket_mr 01-a done 'https://github.com/example/demo/pull/42'
commit_all 'done'
DONE_SHA="$(git -C "$P" rev-parse HEAD)"
OUT="$(run_once)"
expect_out 'FOLLOWUP notify ' 'done 事件写 FOLLOWUP 日志'
expect_pmf "notify --trigger watch --project $P --ticket 01 --mr 42 --commit $DONE_SHA" '票面 MR 链接取 iid；notify 带 --trigger watch/--mr/--commit done sha'
expect_status '.scratch/demo/issues/01-a.md' done 'status.tsv 落盘为 done'
if [ "$(pmf_notify_count)" = 1 ]; then ok 'notify 只调用一次'; else bad 'notify 只调用一次' "$(pmf_calls)"; fi
OUT="$(run_once)"
if [ "$(pmf_notify_count)" = 1 ]; then ok '重复轮次不重复处理同一 done'; else bad '重复轮次不重复处理同一 done' "$(pmf_calls)"; fi

new_case 'done-followup-commit'
init_git_main
ticket 01-a ready-to-merge
commit_all 'ready'
run_once >/dev/null
ticket 01-a done
commit_all 'done'
DONE_SHA="$(git -C "$P" rev-parse HEAD)"
OUT="$(run_once)"
expect_pmf "notify --trigger watch --project $P --ticket 01 --commit $DONE_SHA" '票面无 MR 链接时用 done 提交 sha 作 --commit'
expect_no_pmf '--mr ' '票面无 MR 链接时不传 --mr'

new_case 'done-followup-same-ticket-cross-feature'
init_git_main
mkdir -p "$P/.scratch/other/issues"
# 另一张同票号 01-*.md：mtime 更新、无 **Post-merge:** 标记，且带 MR 链接（选错会解析出错误 mr_token）
cat > "$P/.scratch/other/issues/01-other.md" <<'EOF'
# 01: other

**Status:** done

**MR:** https://github.com/example/demo/pull/99
EOF
ticket 01-real ready-to-merge
commit_all 'ready'
run_once >/dev/null
: > "$STUB_PMF_CALLS"
cat > "$P/.scratch/demo/issues/01-real.md" <<'EOF'
# 01: real

**Status:** done

**Post-merge:** 按票面验收清单执行
EOF
commit_all 'done'
DONE_SHA="$(git -C "$P" rev-parse HEAD)"
touch -t 203001010000 "$P/.scratch/other/issues/01-other.md"
REAL_TICKET_RAW="$P/.scratch/demo/issues/01-real.md"
REAL_TICKET="$(cd "$P/.scratch/demo/issues" && pwd)/01-real.md"
OTHER_TICKET="$(cd "$P/.scratch/other/issues" && pwd)/01-other.md"
OUT="$(run_once)"
expect_pmf "notify --trigger watch --project $P --ticket 01 --commit $DONE_SHA --ticket-file $REAL_TICKET_RAW" '同票号跨目录：notify 带 --ticket-file 指向真实 done 票'
expect_no_pmf '--mr ' '手工合并路径（无 **MR:**）不传 --mr'
# 用 watcher 实际记录的 notify 参数换成 evaluate 跑真实评估器：命中真实 done 票 + mr_token=commit:<sha>
mkdir -p "$P/scripts"
printf '#!/usr/bin/env bash\necho "汇总：更新 0，一致 1，缺失 0，不一致 0"\nexit 0\n' > "$P/scripts/sync-runtime.sh"
EVAL_ARGS="$(grep '^notify ' "$STUB_PMF_CALLS" | head -1 | sed 's/^notify //')"
OUT_REAL="$(eval "bash \"$ROOT/scripts/post-merge-followup.sh\" evaluate $EVAL_ARGS" 2>&1)"
if printf '%s\n' "$OUT_REAL" | grep -Fqx -- "ticket_file=$REAL_TICKET"; then ok '评估器命中真实 done 票（不是 mtime 更新的同名票）'; else bad '评估器命中真实 done 票（不是 mtime 更新的同名票）' "$OUT_REAL"; fi
if printf '%s\n' "$OUT_REAL" | grep -Fqx -- "mr_token=commit:$DONE_SHA"; then ok '手工合并路径 mr_token=commit:<done sha>'; else bad '手工合并路径 mr_token=commit:<done sha>' "$OUT_REAL"; fi
if printf '%s\n' "$OUT_REAL" | grep -Fqx -- 'hit_b=true'; then ok '真实 done 票判据 B 命中'; else bad '真实 done 票判据 B 命中' "$OUT_REAL"; fi
# 反证：不传 --ticket-file 时评估器按 mtime 选中另一张 01-*.md，hit_b=false
OUT_WRONG="$(bash "$ROOT/scripts/post-merge-followup.sh" evaluate --project "$P" --ticket 01 --commit "$DONE_SHA" 2>&1)"
if printf '%s\n' "$OUT_WRONG" | grep -Fqx -- "ticket_file=$OTHER_TICKET" && printf '%s\n' "$OUT_WRONG" | grep -Fqx -- 'hit_b=false'; then ok '反证：不传 --ticket-file 会选中 mtime 更新的同名票并误判 hit_b'; else bad '反证：不传 --ticket-file 会选中 mtime 更新的同名票并误判 hit_b' "$OUT_WRONG"; fi

new_case 'seed-done'
ticket_mr 01-a done 'https://github.com/example/demo/pull/42'
ticket 02-b ready-for-agent
export STUB_TICKET_NEXT_EXIT=0 STUB_TICKET_NEXT_PATH="$P/.scratch/demo/issues/02-b.md"
OUT="$(run_once)"
expect_no_pmf 'notify ' '首次 seed 已是 done：不调评估器 notify'
expect_no_out 'DONE-UNBLOCK' '首次 seed 已是 done：不触发候选扫描'
if [ ! -s "$STUB_TICKET_NEXT_CALLS" ]; then ok 'seed done 不调 ticket.sh next'; else bad 'seed done 不调 ticket.sh next' "$(ticket_next_calls)"; fi
expect_no_calls 'seed done 不触发 dev'
OUT="$(run_once)"
if [ "$(pmf_notify_count)" = 0 ]; then ok 'seed done 后续轮也不补 notify'; else bad 'seed done 后续轮也不补 notify' "$(pmf_calls)"; fi

new_case 'done-followup-fail-isolation'
init_git_main
ticket_mr 01-a ready-to-merge 'https://github.com/example/demo/pull/42'
ticket 02-b ready-for-agent
commit_all 'ready'
run_once >/dev/null
ticket_mr 01-a done 'https://github.com/example/demo/pull/42'
commit_all 'done'
export STUB_PMF_NOTIFY_FAIL=1 STUB_TICKET_NEXT_EXIT=0 STUB_TICKET_NEXT_PATH="$P/.scratch/demo/issues/02-b.md"
OUT="$(run_once)"
expect_out 'FOLLOWUP-WARN notify ' '评估器失败记 FOLLOWUP-WARN'
expect_out 'DONE-UNBLOCK ' '兜底失败不阻止候选扫描'
expect_calls 'run dev-auto ' '候选扫描仍触发 dev'
expect_status '.scratch/demo/issues/01-a.md' done '评估器失败仍落盘 done'
: > "$C"
OUT="$(run_once)"
if [ "$(pmf_notify_count)" = 1 ]; then ok '失败后下一轮不重复该 done 事件'; else bad '失败后下一轮不重复该 done 事件' "$(pmf_calls)"; fi
expect_no_out 'DONE-UNBLOCK' '后续轮不重复候选扫描'

new_case 'done-unblock-fail-isolation'
ticket_mr 01-a ready-to-merge 'https://github.com/example/demo/pull/42'
run_once >/dev/null
ticket_mr 01-a done 'https://github.com/example/demo/pull/42'
export STUB_PMF_NOTIFY_RESULT=sent STUB_TICKET_NEXT_EXIT=2
OUT="$(run_once)"
expect_out 'FOLLOWUP notify .*followup=sent' '候选扫描失败不阻止兜底'
expect_out 'DONE-UNBLOCK-WARN ' '候选扫描失败记 DONE-UNBLOCK-WARN'
expect_no_calls '候选扫描失败不触发 dev'
expect_status '.scratch/demo/issues/01-a.md' done '候选扫描失败仍落盘 done'

new_case 'retry-pending-due'
ticket 01-a in-review
export STUB_PMF_RETRY_MODE=due
OUT="$(run_once)"
expect_pmf "retry-pending --project $P" '每轮调 retry-pending'
expect_out 'FOLLOWUP retry-pending' '到期行重试写 FOLLOWUP 日志'
OUT="$(run_once)"
if [ "$(pmf_retry_count)" = 2 ]; then ok '每轮各调一次 retry-pending'; else bad '每轮各调一次 retry-pending' "$(pmf_calls)"; fi

new_case 'retry-pending-fail'
ticket 01-a in-review
export STUB_PMF_RETRY_FAIL=1
OUT="$(run_once)"
expect_out 'FOLLOWUP-WARN retry-pending' 'retry-pending 失败记 FOLLOWUP-WARN'
expect_status '.scratch/demo/issues/01-a.md' in-review 'retry-pending 失败不影响 status.tsv 落盘'

# ---------------------------------------------------------------------------
section '17. done 解阻塞候选扫描'
new_case 'done-unblock-basic'
ticket 01-a ready-to-merge
ticket 02-b ready-for-agent
run_once >/dev/null
ticket 01-a done
export STUB_TICKET_NEXT_EXIT=0 STUB_TICKET_NEXT_PATH="$P/.scratch/demo/issues/02-b.md"
OUT="$(run_once)"
expect_out 'DONE-UNBLOCK ' 'done 轮触发候选扫描'
expect_out 'triggered dev' '候选走 dev_gate + fire dev'
expect_calls 'run dev-auto ' '候选触发 dev automation'
if printf '%s' "$(ticket_next_calls)" | grep -qF "next --local $P/.scratch/demo/issues"; then ok '用 ticket.sh next --local 扫描'; else bad '用 ticket.sh next --local 扫描' "$(ticket_next_calls)"; fi
expect_pmf "notify --trigger watch --project $P --ticket 01" 'done 轮同时调回流兜底'
expect_status '.scratch/demo/issues/01-a.md' done 'done 事件 status 落盘'
: > "$C"; : > "$STUB_TICKET_NEXT_CALLS"
OUT="$(run_once)"
expect_no_out 'DONE-UNBLOCK' '后续轮不重复候选扫描'
if [ ! -s "$STUB_TICKET_NEXT_CALLS" ]; then ok '后续轮不调 ticket.sh next'; else bad '后续轮不调 ticket.sh next' "$(ticket_next_calls)"; fi
expect_no_calls '后续轮不重复触发'

new_case 'done-unblock-off'
ticket 01-a ready-to-merge
ticket 02-b ready-for-agent
run_once >/dev/null
ticket 01-a done
export TICKET_WATCH_DONE_UNBLOCK=0 STUB_TICKET_NEXT_EXIT=0 STUB_TICKET_NEXT_PATH="$P/.scratch/demo/issues/02-b.md"
OUT="$(run_once)"
expect_no_out 'DONE-UNBLOCK' 'TICKET_WATCH_DONE_UNBLOCK=0 关闭候选扫描'
if [ ! -s "$STUB_TICKET_NEXT_CALLS" ]; then ok '关闭时不调 ticket.sh next'; else bad '关闭时不调 ticket.sh next' "$(ticket_next_calls)"; fi
expect_no_calls '关闭时不触发 dev'
expect_pmf "notify --trigger watch --project $P --ticket 01" '关闭不影响回流兜底'
expect_pmf "retry-pending --project $P" '关闭不影响 retry-pending'

new_case 'done-unblock-none'
ticket 01-a ready-to-merge
ticket 02-b ready-for-agent
run_once >/dev/null
ticket 01-a done
export STUB_TICKET_NEXT_EXIT=3
OUT="$(run_once)"
expect_no_out 'DONE-UNBLOCK' '无候选静默'
expect_no_out 'gate-skip' '无候选不刷 gate-skip'
if [ ! -s "$S"/*/pending-gate.tsv ]; then ok '无候选不写 pending-gate'; else bad '无候选不写 pending-gate' "$(cat "$S"/*/pending-gate.tsv 2>/dev/null)"; fi
if [ ! -s "$STUB_GATE_CALLS" ]; then ok '无候选不调 precheck'; else bad '无候选不调 precheck' "$(cat "$STUB_GATE_CALLS")"; fi
expect_no_calls '无候选不触发 dev'

new_case 'done-unblock-gate'
ticket 01-a ready-to-merge
ticket 02-b ready-for-agent
run_once >/dev/null
ticket 01-a done
export STUB_TICKET_NEXT_EXIT=0 STUB_TICKET_NEXT_PATH="$P/.scratch/demo/issues/02-b.md"
export DEV_PRECHECK_BIN="$STUB_BIN/dev-precheck-blocked.sh"
OUT="$(run_once)"
expect_out 'DONE-UNBLOCK ' '候选被闸门拦截也记录 DONE-UNBLOCK'
expect_out 'gate-skip dev for demo/issues/02-b\.md' '候选闸门拦截记 gate-skip'
expect_no_calls '闸门拦截不触发 dev'
if awk -F'\t' '$1==".scratch/demo/issues/02-b.md" && $2=="ready-for-agent"{f=1} END{exit !f}' "$S"/*/pending-gate.tsv 2>/dev/null; then ok 'pending-gate key 为候选票路径 + ready-for-agent'; else bad 'pending-gate key 为候选票路径 + ready-for-agent' "$(cat "$S"/*/pending-gate.tsv 2>/dev/null)"; fi
export TICKET_WATCH_GATE_RETRY_SECONDS=0 DEV_PRECHECK_BIN="$STUB_BIN/dev-precheck-ok.sh"
: > "$C"
OUT="$(run_once)"
expect_out 'gate 恢复：补触发 demo/issues/02-b\.md' '条件恢复后补触发候选'
expect_calls 'run dev-auto ' '恢复后触发 dev'
if [ ! -s "$S"/*/pending-gate.tsv ]; then ok '恢复后 pending-gate 清空'; else bad '恢复后 pending-gate 清空' "$(cat "$S"/*/pending-gate.tsv 2>/dev/null)"; fi
unset TICKET_WATCH_GATE_RETRY_SECONDS DEV_PRECHECK_BIN

new_case 'done-unblock-lock-retry'
ticket 01-a ready-to-merge
ticket 02-b ready-for-agent
run_once >/dev/null
ticket 01-a done
export STUB_TICKET_NEXT_EXIT=0 STUB_TICKET_NEXT_PATH="$P/.scratch/demo/issues/02-b.md"
export DEV_PRECHECK_BIN="$STUB_BIN/dev-precheck-lock-busy.sh"
OUT="$(run_once)"
expect_out 'DONE-UNBLOCK ' 'done 轮候选扫描遇到 dev 锁忙仍记录 DONE-UNBLOCK'
expect_out 'gate-skip dev for demo/issues/02-b\.md：跳过：锁在别人手里' '锁忙走既有闸门拦截路径'
expect_no_calls '锁忙当轮不触发 dev'
if awk -F'\t' '$1==".scratch/demo/issues/02-b.md" && $2=="ready-for-agent"{f=1} END{exit !f}' "$S"/*/pending-gate.tsv 2>/dev/null; then ok '锁忙记录可重试的 pending-gate 条目'; else bad '锁忙记录可重试的 pending-gate 条目' "$(cat "$S"/*/pending-gate.tsv 2>/dev/null)"; fi
if [ ! -s "$S"/*/pending.tsv ]; then ok '锁忙不再写无重试消费者的 pending.tsv'; else bad '锁忙不再写无重试消费者的 pending.tsv' "$(cat "$S"/*/pending.tsv 2>/dev/null)"; fi
# 下一轮锁释放：由既有 retry_gated 补触发一次
export TICKET_WATCH_GATE_RETRY_SECONDS=0 DEV_PRECHECK_BIN="$STUB_BIN/dev-precheck-ok.sh"
: > "$C"
OUT="$(run_once)"
expect_out 'gate 恢复：补触发 demo/issues/02-b\.md' '锁释放后由既有重试路径补触发候选'
expect_calls 'run dev-auto ' '补触发 dev automation 一次'
if [ ! -s "$S"/*/pending-gate.tsv ]; then ok '补触发后 pending-gate 清空'; else bad '补触发后 pending-gate 清空' "$(cat "$S"/*/pending-gate.tsv 2>/dev/null)"; fi
# 再下一轮不重复
: > "$C"
OUT="$(run_once)"
expect_no_calls '补触发之后不重复触发'
expect_no_out 'DONE-UNBLOCK' '补触发之后不重复候选扫描'
if [ ! -s "$S"/*/pending-gate.tsv ] && [ ! -s "$S"/*/pending.tsv ]; then ok '补触发之后无残留 pending/pending-gate'; else bad '补触发之后无残留 pending/pending-gate' "$(cat "$S"/*/pending*.tsv 2>/dev/null)"; fi
unset TICKET_WATCH_GATE_RETRY_SECONDS DEV_PRECHECK_BIN
# 结构断言：done_unblock_scan 的 rc=2 也复用 gate_note，不再 defer_note
UNBLOCK_BODY="$(sed -n '/^done_unblock_scan()/,/^}/p' "$WATCH")"
if printf '%s\n' "$UNBLOCK_BODY" | grep -q 'defer_note'; then bad 'done_unblock_scan 不再写 pending.tsv defer' '仍调用 defer_note'; else ok 'done_unblock_scan 不再写 pending.tsv defer'; fi
if printf '%s\n' "$UNBLOCK_BODY" | awk '/^[[:space:]]*2\)/{in2=1; next} in2 && /gate_note "\$rel" "ready-for-agent"/{ok=1} in2 && /^[[:space:]]*;;/{in2=0} END{exit !ok}'; then ok 'done_unblock_scan rc=2 复用 gate_note ready-for-agent'; else bad 'done_unblock_scan rc=2 复用 gate_note ready-for-agent' "$UNBLOCK_BODY"; fi

new_case 'done-unblock-same-round-dev'
ticket 01-a ready-to-merge
ticket 02-b in-review
ticket 03-c ready-for-agent
run_once >/dev/null
ticket 01-a done
ticket 02-b ready-for-agent
export STUB_TICKET_NEXT_EXIT=0 STUB_TICKET_NEXT_PATH="$P/.scratch/demo/issues/03-c.md"
OUT="$(run_once)"
expect_out 'triggered dev' '同轮 dev 路由照常触发'
if [ ! -s "$STUB_TICKET_NEXT_CALLS" ]; then ok '同轮已有 dev 路由触发时不调 ticket.sh next'; else bad '同轮已有 dev 路由触发时不调 ticket.sh next' "$(ticket_next_calls)"; fi
expect_calls 'run dev-auto ' '同轮只触发一次 dev'

new_case 'done-unblock-real-ticket'
init_git_main
printf '# 01: fix\n\n**Status:** ready-to-merge\n\n## 验收\n\n- [x] done\n' > "$P/.scratch/demo/issues/01-a.md"
printf '# 02: blocked\n\n**Status:** ready-for-agent\n\n**Blocked by:** 01\n\n## 验收\n\n- [ ] todo\n' > "$P/.scratch/demo/issues/02-b.md"
commit_all 'ready'
run_once >/dev/null
printf '# 01: fix\n\n**Status:** done\n\n## 验收\n\n- [x] done\n' > "$P/.scratch/demo/issues/01-a.md"
commit_all 'done'
export TICKET_SH_BIN="$ROOT/scripts/ticket.sh"
OUT="$(run_once)"
expect_out 'DONE-UNBLOCK ' '真实 ticket.sh：done 后找到被解除阻塞的候选'
expect_out 'triggered dev' '真实 ticket.sh：候选触发 dev'
expect_calls 'run dev-auto ' '真实 ticket.sh 候选触发 dev automation'

# ---------------------------------------------------------------------------
section '18. 结构断言：handoff 发送与去重只在 post-merge-followup.sh'
STRUCT_HINT='handoff 发送与去重只在 post-merge-followup.sh'
if grep -qE 'orca[[:space:]]+orchestration[[:space:]]+send' "$WATCH"; then bluff=1; else bluff=0; fi
if [ "$bluff" -eq 0 ]; then ok "ticket-watch 不直发 handoff（${STRUCT_HINT}）"; else bad "ticket-watch 不直发 handoff（${STRUCT_HINT}）" '发现 orca orchestration send'; fi
if grep -q 'post-merge-followup\.tsv' "$WATCH"; then bad "ticket-watch 不写去重账本（${STRUCT_HINT}）" '发现 post-merge-followup.tsv'; else ok "ticket-watch 不写去重账本（${STRUCT_HINT}）"; fi
if grep -q 'post-merge-followup\.sh' "$WATCH"; then ok 'ticket-watch 只调用 post-merge-followup.sh'; else bad 'ticket-watch 只调用 post-merge-followup.sh' "${STRUCT_HINT}"; fi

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
