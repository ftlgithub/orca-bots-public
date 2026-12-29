#!/usr/bin/env bash
# dev-precheck.sh 的自检：DAG 门禁 + 项目桶并发闸门 + claim-stale 兜底。
#
# 用临时 repo + 临时 SCAN_CLAIM_DIR + 桩 orca / scan-claim.sh，不碰真实
# ~/.orca/scan-locks，也不碰真实 ~/.orca/bin。ticket.sh 用仓内真脚本（外面套一层
# 记录调用的 wrapper），夹具票放进临时 repo 的 .scratch/<slug>/issues/。
#
# 覆盖：
#   - 有 ready-for-agent 可派票 → 调 claim，exit 0
#   - 只有 blocked 票 → 不调 claim、不建锁、exit 1（门禁跳过）
#   - blocked 票 + changes-requested 返工票 → 仍调 claim（返工不被吞）
#   - 本项目桶满员（默认 / plan / override 上限）→ 不解析票、不 claim、exit 1
#   - A 项目满员不拦 B 项目；全局上限只在 override 写了 global_dev_wip 时生效
#   - override dev_wip 0 硬暂停 / plan dev_wip 0 软满员不自锁
#   - plan 缺失 / 过期 / 未排到 / 项目未登记 → 默认 2、全局不封顶、不参与 rank
#   - unknown>0 或 worker-list 坏 JSON → 本项目桶按 in-progress 近似（degraded）
#   - 无可派票 + in-progress 超时票 → 只调 claim-stale，exit 跟随其返回
#   - 多个 .scratch/<slug>/issues 目录：任一有票即认
#   - ticket.sh next 异常退出码 → fail-closed，不调 claim、exit 1
#   - ticket.sh 缺失 → 退回旧行为（直接 claim）
#   - 没有 .scratch/*/issues 目录 → 只走 claim-stale
#   - 超时 in-progress 票 + 对应活 worker → 不调 claim-stale、不建锁、exit 1
#   - 超时票的 worker 已 exited / 没有活 worker / worktree 命名不符 / worker-list
#     失败或输出不合法 / workspace 为空 → 照旧 claim-stale（收口兜底不被误杀）
#   - frontier>0 时活 worker 不影响派工
#
# 用法：
#   ./scripts/tests/test-dev-precheck.sh
#
# 退出码：0 全过；1 有失败。
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
PRECHECK="$ROOT/scripts/dev-precheck.sh"
TICKET="$ROOT/scripts/ticket.sh"
[ -f "$PRECHECK" ] || { echo "找不到 $PRECHECK" >&2; exit 2; }
[ -f "$TICKET" ] || { echo "找不到 $TICKET" >&2; exit 2; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/dev-precheck-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0
FAILED_NAMES=""
CASE=""
D=""
P=""
BIN=""
LOCKS=""
STUB_LOG=""
OUT=""
ERR=""
RC=0

ok() { PASS=$((PASS + 1)); printf '  \033[32m✓\033[0m %s\n' "$1"; }
bad() {
  FAIL=$((FAIL + 1))
  FAILED_NAMES="$FAILED_NAMES
  - $CASE: $1${2:+（$2）}"
  printf '  \033[31m✗\033[0m %s\n' "$1"
  [ -n "${2:-}" ] && printf '      %s\n' "$2"
}
section() { printf '\n\033[1m%s\033[0m\n' "$1"; }

# 桩：orca（worker 计数）、scan-claim.sh（记录调用 + 模拟成功 claim 建锁）、
# ticket.sh（记录调用后转给仓内真脚本）。
write_stubs() {
  cat > "$BIN/orca" <<'STUB'
#!/usr/bin/env bash
printf 'orca %s\n' "$*" >> "$STUB_LOG"
if [ "${1:-}" = orchestration ] && [ "${2:-}" = worker-list ]; then
  if [ -n "${STUB_WORKER_JSON:-}" ]; then
    printf '%s\n' "$STUB_WORKER_JSON"
    exit 0
  fi
  if [ "${STUB_WORKERS_FAIL:-0}" = 1 ]; then
    echo "worker-list 失败" >&2
    exit 1
  fi
  n="${STUB_WORKERS:-0}"
  bucket="${STUB_WORKER_BUCKET:-demo}"
  printf '{"result":{"workers":['
  i=1
  while [ "$i" -le "$n" ]; do
    [ "$i" -gt 1 ] && printf ','
    printf '{"id":"w%s","liveness":"%s","workspace":"u::/tmp/ws/%s/0%s-x"}' "$i" "${STUB_LIVENESS:-running}" "$bucket" "$i"
    i=$((i + 1))
  done
  printf ']}}\n'
  exit 0
fi
exit 0
STUB
  chmod +x "$BIN/orca"

  # 真 scan-claim 只在真抢到锁时建目录；桩照这个口径：claim 一律建锁，
  # claim-stale 默认不建（blocked-only 用例要断言锁目录没被创建）。
  cat > "$BIN/scan-claim.sh" <<'STUB'
#!/usr/bin/env bash
printf 'scan-claim %s\n' "$*" >> "$STUB_LOG"
case "${1:-}" in
  claim) mkdir -p "$SCAN_CLAIM_DIR/stub-lock" 2>/dev/null || true ;;
  claim-stale)
    [ "${STUB_STALE_LOCKS:-0}" = 1 ] && mkdir -p "$SCAN_CLAIM_DIR/stub-lock" 2>/dev/null
    ;;
esac
exit "${STUB_CLAIM_RC:-0}"
STUB
  chmod +x "$BIN/scan-claim.sh"

  cat > "$BIN/ticket.sh" <<STUB
#!/usr/bin/env bash
printf 'ticket %s\n' "\$*" >> "\$STUB_LOG"
exec bash "$TICKET" "\$@"
STUB
  chmod +x "$BIN/ticket.sh"
}

new_case() {
  CASE="$1"
  D="$WORK/$CASE"
  P="$D/repo"
  BIN="$D/bin"
  LOCKS="$D/locks"
  STUB_LOG="$D/calls.log"
  mkdir -p "$P/.scratch" "$BIN"
  : > "$STUB_LOG"
  export SCAN_CLAIM_BIN="$BIN/scan-claim.sh"
  export TICKET_SH_BIN="$BIN/ticket.sh"
  export ORCA_CLI="$BIN/orca"
  export SCAN_CLAIM_DIR="$LOCKS"
  export STUB_LOG
  export STUB_WORKERS=0 STUB_LIVENESS=running STUB_CLAIM_RC=0 STUB_STALE_LOCKS=0
  export STUB_WORKER_BUCKET=demo
  export STUB_WORKER_JSON="" STUB_WORKERS_FAIL=0
  export DEV_MAX_WORKERS=2 DEV_STALE_SECONDS=60
  unset DEV_PROJECT DEV_RECONCILE_SECONDS 2>/dev/null || true
  # 多项目计划：每个用例一份独立 portfolio，默认没有 plan / override。
  export PORTFOLIO_DIR="$D/portfolio"
  export ORCA_BOT_PROJECTS="$D/bot-projects.md"
  mkdir -p "$PORTFOLIO_DIR"
  rm -f "$PORTFOLIO_DIR/plan.md" "$PORTFOLIO_DIR/override.md"
  printf '| slug | path | remote | default_branch |\n|---|---|---|---|\n| demo | %s | x | main |\n' "$P" > "$ORCA_BOT_PROJECTS"
  export PLAN_GLOBAL=3
  write_stubs
  printf '\n--- %s ---\n' "$CASE"
}

# 夹具票：$1 目录、$2 编号、$3 状态、$4 Blocked by（默认 None）
ticket() {
  local dir="$1" number="$2" status="$3" blocked="${4:-None}"
  mkdir -p "$dir"
  {
    printf '# %s: fixture %s\n\n' "$number" "$number"
    printf '**What to build:** fixture only.\n\n'
    printf '**Blocked by:** %s\n\n' "$blocked"
    printf '**Status:** %s\n\n' "$status"
    printf '**Assignee:**\n'
  } > "$dir/$number-fixture.md"
}

issues() { printf '%s/.scratch/%s/issues' "$P" "$1"; }
default_issues() { issues demo; }

write_plan() { # <expires_epoch> <表格行...>
  local exp="$1"
  shift
  {
    printf '# chief plan v1\n# expires_epoch: %s\n# global_dev_wip: %s\n\n' "$exp" "$PLAN_GLOBAL"
    printf '| rank | slug | dev_wip | note |\n|---|---|---|---|\n'
    printf '%s\n' "$@"
  } > "$PORTFOLIO_DIR/plan.md"
}

fresh_epoch() { echo $(( $(date +%s) + 3600 )); }

# 单个活 worker 的 worker-list 输出：workspace 形如 <uuid>::<path>，path 的
# basename 决定它对应哪张票。$1 = worktree basename，$2 = dispatchId。
worker_json() {
  printf '{"result":{"workers":[{"dispatchId":"%s","liveness":"live","workspace":"u::/tmp/w/%s"}]}}\n' "$2" "$1"
}

# 多桶 worker-list：<bucket>=<n> ...（bucket 为 "-" 表示 workspace 为空 → unknown）。
worker_json_buckets() {
  python3 - "$@" <<'PY'
import json, sys
workers = []
i = 0
for spec in sys.argv[1:]:
    bucket, _, count = spec.rpartition("=")
    for _ in range(int(count)):
        i += 1
        ws = "" if bucket == "-" else "u::/tmp/ws/%s/%02d-x" % (bucket, i)
        workers.append({"dispatchId": "ctx_%d" % i, "liveness": "live", "workspace": ws})
print(json.dumps({"result": {"workers": workers}}))
PY
}

stale_ticket() { # <编号>：建 in-progress 票并把 mtime 拨到 2020 年（超过 MIN_AGE）
  ticket "$(default_issues)" "$1" in-progress
  touch -t 202001010000 "$(default_issues)/$1-fixture.md"
}

touch_age_seconds() { # <file> <seconds>：把 mtime 拨到 N 秒前
  python3 - "$1" "$2" <<'PY'
import os, sys, time
path, age = sys.argv[1], float(sys.argv[2])
ts = time.time() - age
os.utime(path, (ts, ts))
PY
}

run_precheck() { # [repo_path]，默认本次用例的项目
  local repo="${1:-$P}"
  RC=0
  OUT="$("$PRECHECK" "$repo" 2>"$D/stderr")" || RC=$?
  ERR="$(cat "$D/stderr" 2>/dev/null || true)"
}

log_has() { grep -qE "$1" "$STUB_LOG" 2>/dev/null; }
log_has_fixed() { grep -qF "$1" "$STUB_LOG" 2>/dev/null; }
err_has() { printf '%s' "$ERR" | grep -qE "$1"; }
out_has() { printf '%s' "$OUT" | grep -qE "$1"; }

expect_rc() {
  if [ "$RC" = "$1" ]; then ok "$2（rc=${RC}）"; else bad "$2" "期望 rc=$1 实际 rc=${RC}；stderr：$(printf '%s' "$ERR" | tr '\n' '|')"; fi
}
expect_log() {
  if log_has "$1"; then ok "$2"; else bad "$2" "日志里没有 /$1/：$(tr '\n' '|' <"$STUB_LOG")"; fi
}
expect_no_log() {
  if log_has "$1"; then bad "$2" "日志里不该出现 /$1/：$(tr '\n' '|' <"$STUB_LOG")"; else ok "$2"; fi
}
expect_log_fixed() {
  if log_has_fixed "$1"; then ok "$2"; else bad "$2" "日志里没有「$1」：$(tr '\n' '|' <"$STUB_LOG")"; fi
}
expect_err() {
  if err_has "$1"; then ok "$2"; else bad "$2" "stderr 里没有 /$1/：$(printf '%s' "$ERR" | tr '\n' '|')"; fi
}
expect_no_err() {
  if err_has "$1"; then bad "$2" "stderr 里不该出现 /$1/：$(printf '%s' "$ERR" | tr '\n' '|')"; else ok "$2"; fi
}
expect_out() {
  if out_has "$1"; then ok "$2"; else bad "$2" "stdout 里没有 /$1/：$(printf '%s' "$OUT" | tr '\n' '|')"; fi
}
expect_no_out() {
  if out_has "$1"; then bad "$2" "stdout 里不该出现 /$1/：$(printf '%s' "$OUT" | tr '\n' '|')"; else ok "$2"; fi
}
expect_lock() {
  if [ -d "$LOCKS/stub-lock" ]; then ok "$1"; else bad "$1" '锁目录没建'; fi
}
expect_no_lock_dir() {
  if [ ! -e "$LOCKS" ]; then ok "$1"; else bad "$1" "锁目录被创建了：$LOCKS"; fi
}

printf 'dev-precheck.sh 自检（夹具 + 桩）\n'

# ---------------------------------------------------------------------------
section '1. DAG 门禁：有可派票才 claim'

new_case 'startable'
ticket "$(default_issues)" 01 ready-for-agent
run_precheck
expect_rc 0 '有 ready-for-agent 票：exit 0'
expect_log '^scan-claim claim dev ' '调了 claim 且状态口径不变'
expect_log_fixed 'claim dev ready-for-agent|changes-requested' 'claim 的状态参数没变'
expect_no_log '^scan-claim claim-stale' '没有多调 claim-stale'
expect_lock 'claim 成功后锁目录已建'

new_case 'blocked-only'
ticket "$(default_issues)" 05 in-progress
ticket "$(default_issues)" 09 ready-for-agent 05
export STUB_CLAIM_RC=1
run_precheck
expect_rc 1 '只有 blocked 票：claim-stale 返回 1，exit 跟随'
expect_no_log '^scan-claim claim ' '不调 claim'
expect_no_lock_dir '锁目录没被创建'
expect_err 'frontier 0' 'stderr 说明 frontier 0'
expect_err 'blocked by 05' 'stderr 保留了 ticket.sh 的 blocker 诊断'

new_case 'blocked-plus-rework'
ticket "$(default_issues)" 05 in-review
ticket "$(default_issues)" 09 ready-for-agent 05
ticket "$(default_issues)" 10 changes-requested
run_precheck
expect_rc 0 '返工票仍被放行：exit 0'
expect_log '^scan-claim claim dev ' '调了 claim'
expect_err 'changes-requested' 'stderr 说明放行原因是返工票'

# ---------------------------------------------------------------------------
section '2. 项目桶满员优先于解析票'

new_case 'workers-full'
ticket "$(default_issues)" 01 ready-for-agent
export STUB_WORKERS=2
run_precheck
expect_rc 1 '本项目桶满员：exit 1'
expect_no_log '^scan-claim' '不调 scan-claim'
expect_no_log '^ticket ' '不解析票'
expect_out 'dev_wip=2' 'stdout 说明有效上限'
expect_out 'src=default' 'stdout 说明上限来源'
expect_out 'workers=2' 'stdout 说明本项目活跃 worker 数'

# ---------------------------------------------------------------------------
section '3. 无 frontier 时 claim-stale 兜底'

new_case 'stale-only'
ticket "$(default_issues)" 02 in-progress
touch -t 202001010000 "$(default_issues)/02-fixture.md"
export STUB_CLAIM_RC=1
run_precheck
expect_rc 1 'claim-stale 返回 1：exit 跟随'
expect_log '^scan-claim claim-stale dev ' '调了 claim-stale'
expect_no_log '^scan-claim claim ' '没有调 claim'

new_case 'no-issues-dir'
mkdir -p "$P/.scratch/demo"
export STUB_CLAIM_RC=0
run_precheck
expect_rc 0 '没有票目录：exit 跟随 claim-stale'
expect_log '^scan-claim claim-stale dev ' '没有票目录时只走 claim-stale'
expect_no_log '^scan-claim claim ' '没有调 claim'
expect_err '没有 \.scratch/\*/issues 目录' 'stderr 说明没有票目录'

# ---------------------------------------------------------------------------
section '4. 多目录与判定失败'

new_case 'multi-dir'
ticket "$(issues one)" 05 in-progress
ticket "$(issues one)" 06 ready-for-agent 05
ticket "$(issues two)" 07 ready-for-agent
run_precheck
expect_rc 0 '第二个目录有票即认：exit 0'
expect_log '^scan-claim claim dev ' '调了 claim'

new_case 'next-fails'
ticket "$(default_issues)" 01 ready-for-agent
cat > "$BIN/ticket.sh" <<'STUB'
#!/usr/bin/env bash
printf 'ticket %s\n' "$*" >> "$STUB_LOG"
exit 2
STUB
chmod +x "$BIN/ticket.sh"
export STUB_CLAIM_RC=1
run_precheck
expect_rc 1 'next 异常：claim-stale 返回 1，exit 1'
expect_no_log '^scan-claim claim ' 'fail-closed：不调 claim'
expect_err '判定失败' 'stderr 说明 ticket.sh 判定失败'
expect_log '^scan-claim claim-stale dev ' '仍走 claim-stale 兜底'

new_case 'no-ticket-sh'
ticket "$(default_issues)" 01 ready-for-agent
export TICKET_SH_BIN="$BIN/missing-ticket.sh"
run_precheck
expect_rc 0 'ticket.sh 缺失：退回旧行为，claim 成功 exit 0'
expect_log '^scan-claim claim dev ' '没有门禁也照旧 claim'
expect_err '跳过 DAG 门禁' 'stderr 说明退回了旧行为'

# ---------------------------------------------------------------------------
section '5. 多项目计划：plan 有效时接管闸门'

new_case 'plan-hold'
ticket "$(default_issues)" 01 ready-for-agent
printf 'hold demo\n' > "$PORTFOLIO_DIR/override.md"
write_plan "$(fresh_epoch)" '| 1 | demo | 2 | test |'
run_precheck
expect_rc 1 'override hold：exit 1'
expect_no_log '^scan-claim' '不调 scan-claim'
expect_out 'hold' 'stdout 说明被 hold'

new_case 'plan-wip-full'
ticket "$(default_issues)" 01 ready-for-agent
export STUB_WORKERS=2
write_plan "$(fresh_epoch)" '| 1 | demo | 2 | test |'
run_precheck
expect_rc 1 '本项目活跃 worker 达到 plan 上限：exit 1'
expect_no_log '^scan-claim' '不调 scan-claim'
expect_out 'dev_wip=2' 'stdout 说明 dev_wip 满员'
expect_out 'src=plan' 'stdout 说明上限来自 plan'

new_case 'plan-global-header-ignored'
ticket "$(default_issues)" 01 ready-for-agent
export STUB_WORKERS=3
write_plan "$(fresh_epoch)" '| 1 | demo | 5 | test |'
run_precheck
expect_rc 0 'plan 头部 global_dev_wip 不再封全局：exit 0'
expect_log '^scan-claim claim dev ' '放行并 claim'
expect_out 'global=unlimited' 'stdout 说明全局不封顶'

new_case 'frontier-skips-non-candidate-dirs'
ticket "$(default_issues)" 01 done
mkdir -p "$(issues other)"
ticket "$(issues other)" 01 ready-for-agent
run_precheck
expect_rc 0 '候选目录有票：派工'
NEXT_DIRS="$(grep '^ticket next' "$STUB_LOG" | sed 's/.*--local //' | tr '\n' ' ')"
case "$NEXT_DIRS" in
  *"other/issues"*)
    case "$NEXT_DIRS" in
      *"demo/issues"*) bad '全 done 目录不跑 ticket next' "next 调用了：$NEXT_DIRS" ;;
      *) ok '全 done 目录不跑 ticket next（只扫候选目录）' ;;
    esac
    ;;
  *) bad '候选目录被扫描' "next 调用了：$NEXT_DIRS" ;;
esac

new_case 'frontier-budget-falls-to-stale'
ticket "$(default_issues)" 01 ready-for-agent
ticket "$(default_issues)" 02 in-progress
export DEV_FRONTIER_BUDGET_SECONDS=0
run_precheck
unset DEV_FRONTIER_BUDGET_SECONDS
expect_rc 0 '预算耗尽：走 claim-stale 兜底'
expect_err '预算' 'stderr 说明预算耗尽'
expect_log '^scan-claim claim-stale' '确实调 claim-stale'
expect_no_log '^scan-claim claim dev' '没有调普通 claim'

new_case 'plan-not-listed-utf8'
ticket "$(default_issues)" 01 ready-for-agent
# 本项目不在 plan 里。bash 3.2 在 UTF-8 locale 下会把「$slug，」的全角逗号吞进变量名
# （C locale 反而安全），set -u 直接 unbound variable。
write_plan "$(fresh_epoch)" '| 1 | other | 2 | 更高优先 |'
LC_ALL=en_US.UTF-8 run_precheck
expect_rc 0 'UTF-8 locale：未排到项目不报 unbound，按默认上限派工'
expect_err '没排到' 'stderr 说明未排到'
expect_no_err 'unbound variable' '不出现 unbound variable'
expect_log '^scan-claim claim dev' '未排到项目仍 claim'
expect_out 'src=default' 'stdout 说明落回默认上限'

new_case 'plan-wip-zero-unsticks'
ticket "$(default_issues)" 01 ready-for-agent
write_plan "$(fresh_epoch)" '| 1 | demo | 0 | 满员写 0 |'
run_precheck
expect_rc 0 'dev_wip=0 且活跃 worker=0：按默认容量放行（不自锁）'
expect_log '^scan-claim claim dev' '放行后正常 claim'
expect_out 'soft-full' 'stdout 说明软满员按默认容量'

new_case 'plan-wip-zero-busy'
ticket "$(default_issues)" 01 ready-for-agent
export STUB_WORKERS=1
write_plan "$(fresh_epoch)" '| 1 | demo | 0 | 满员写 0 |'
run_precheck
expect_rc 1 'dev_wip=0 且已有活跃 worker：仍拦'
expect_no_log '^scan-claim claim dev' '不调 claim'
expect_out 'dev_wip=0' 'stdout 显示有效上限 0'

new_case 'plan-higher-first'
ticket "$(default_issues)" 01 ready-for-agent
OTHER="$D/other"
mkdir -p "$OTHER/.scratch/x"
ticket "$OTHER/.scratch/x/issues" 01 ready-for-agent
printf '| slug | path | remote | default_branch |\n|---|---|---|---|\n| demo | %s | x | main |\n| other | %s | x | main |\n' "$P" "$OTHER" > "$ORCA_BOT_PROJECTS"
write_plan "$(fresh_epoch)" '| 1 | other | 2 | 更高优先 |' '| 2 | demo | 2 | 后面 |'
run_precheck
expect_rc 1 '更高 rank 有可派票：本项目让路'
expect_no_log '^scan-claim' '不调 scan-claim'
expect_out '轮流到|轮到' 'stdout 说明轮到 other'

new_case 'plan-higher-idle'
ticket "$(default_issues)" 01 ready-for-agent
OTHER="$D/other"
mkdir -p "$OTHER/.scratch/x"
printf '| slug | path | remote | default_branch |\n|---|---|---|---|\n| demo | %s | x | main |\n| other | %s | x | main |\n' "$P" "$OTHER" > "$ORCA_BOT_PROJECTS"
write_plan "$(fresh_epoch)" '| 1 | other | 2 | 没票 |' '| 2 | demo | 2 | 正常 |'
run_precheck
expect_rc 0 '更高 rank 没有可派票：本项目继续'
expect_log '^scan-claim claim dev ' '调了 claim'

new_case 'plan-higher-blocked-only'
ticket "$(default_issues)" 01 ready-for-agent
OTHER="$D/other"
mkdir -p "$OTHER/.scratch/x"
ticket "$OTHER/.scratch/x/issues" 07 in-review
ticket "$OTHER/.scratch/x/issues" 08 ready-for-agent 07
printf '| slug | path | remote | default_branch |\n|---|---|---|---|\n| demo | %s | x | main |\n| other | %s | x | main |\n' "$P" "$OTHER" > "$ORCA_BOT_PROJECTS"
write_plan "$(fresh_epoch)" '| 1 | other | 2 | 只有被 blocker 挡住的 ready 票 |' '| 2 | demo | 2 | 后面 |'
run_precheck
expect_rc 0 '更高 rank 只有 blocked 的 ready 票（无真正可派）：本项目继续'
expect_log '^scan-claim claim dev ' '放行后正常 claim'

new_case 'plan-higher-rework'
ticket "$(default_issues)" 01 ready-for-agent
OTHER="$D/other"
mkdir -p "$OTHER/.scratch/x"
ticket "$OTHER/.scratch/x/issues" 07 in-review
ticket "$OTHER/.scratch/x/issues" 08 changes-requested 07
printf '| slug | path | remote | default_branch |\n|---|---|---|---|\n| demo | %s | x | main |\n| other | %s | x | main |\n' "$P" "$OTHER" > "$ORCA_BOT_PROJECTS"
write_plan "$(fresh_epoch)" '| 1 | other | 2 | 有返工票 |' '| 2 | demo | 2 | 后面 |'
run_precheck
expect_rc 1 '更高 rank 有 changes-requested 返工票：本项目让路'
expect_no_log '^scan-claim' '不调 scan-claim'
expect_out '轮流到|轮到' 'stdout 说明轮到 other'

new_case 'plan-expired'
ticket "$(default_issues)" 01 ready-for-agent
export STUB_WORKERS=2
write_plan 1 '| 1 | demo | 2 | 过期 |'
run_precheck
expect_rc 1 'plan 过期：按本项目默认上限拦'
expect_out 'src=default' 'stdout 说明上限来源是默认'
expect_out 'dev_wip=2' 'stdout 说明默认上限 2'
expect_no_log '^scan-claim' '不调 scan-claim'

# ---------------------------------------------------------------------------
section '6. claim-stale 前查活 worker：长任务不再空唤醒'

new_case 'stale-live-worker'
stale_ticket 02
export STUB_WORKER_JSON="$(worker_json 02-fixture ctx_live_02)"
run_precheck
expect_rc 1 '超时票 + 对应活 worker：exit 1'
expect_no_log '^scan-claim' '不调 claim、也不调 claim-stale'
expect_no_lock_dir '没有抢锁'
expect_err '02 → ctx_live_02' 'stderr 写明票号与匹配到的 dispatch'

new_case 'stale-live-worker-fresh-ticket'
ticket "$(default_issues)" 02 in-progress
export STUB_WORKER_JSON="$(worker_json 02-fixture ctx_live_02)"
run_precheck
expect_rc 0 '未超时的 in-progress 票：不拦，exit 跟随 claim-stale'
expect_log '^scan-claim claim-stale dev ' '照旧调 claim-stale'

new_case 'stale-worker-exited'
stale_ticket 02
export STUB_WORKER_JSON='{"result":{"workers":[{"dispatchId":"ctx_gone","liveness":"exited","workspace":"u::/tmp/w/02-fixture"}]}}'
run_precheck
expect_rc 0 'worker 已 exited：照旧 claim-stale，收口不被误杀'
expect_log '^scan-claim claim-stale dev ' '调了 claim-stale'
expect_no_log '^scan-claim claim ' '没有调 claim'

new_case 'stale-mixed'
stale_ticket 02
stale_ticket 03
export STUB_WORKER_JSON="$(worker_json 02-fixture ctx_live_02)"
run_precheck
expect_rc 0 '一张有活 worker、另一张没有：仍 claim-stale（收口优先）'
expect_log '^scan-claim claim-stale dev ' '调了 claim-stale'

new_case 'stale-name-mismatch'
stale_ticket 02
export STUB_WORKER_JSON="$(worker_json spike-02 ctx_live_02)"
run_precheck
expect_rc 0 'worktree 名不以票号开头：保守 claim-stale'
expect_log '^scan-claim claim-stale dev ' '调了 claim-stale'
expect_no_log '^scan-claim claim ' '没有调 claim'

new_case 'stale-worker-list-fail'
stale_ticket 02
export STUB_WORKERS_FAIL=1
run_precheck
expect_rc 0 'worker-list 失败：照旧 claim-stale'
expect_log '^scan-claim claim-stale dev ' '调了 claim-stale'
expect_err '照旧 claim-stale' 'stderr 有降级说明'

new_case 'stale-worker-list-invalid'
stale_ticket 02
export STUB_WORKER_JSON='{"result":{"workers":"nope"}}'
run_precheck
expect_rc 0 '输出不合法：照旧 claim-stale'
expect_log '^scan-claim claim-stale dev ' '调了 claim-stale'
expect_err '不是合法 JSON' 'stderr 有降级说明'

new_case 'stale-worker-empty-workspace'
stale_ticket 02
export STUB_WORKER_JSON='{"result":{"workers":[{"dispatchId":"ctx_x","liveness":"live","workspace":""}]}}'
run_precheck
expect_rc 0 'workspace 为空：照旧 claim-stale'
expect_log '^scan-claim claim-stale dev ' '调了 claim-stale'
expect_err '对不上票号' 'stderr 有降级说明'

new_case 'stale-worker-empty-workspace-fresh'
ticket "$(default_issues)" 02 in-progress
export STUB_WORKER_JSON='{"result":{"workers":[{"dispatchId":"ctx_x","liveness":"live","workspace":""}]}}'
run_precheck
expect_rc 0 '没有超时票：照旧 claim-stale'
expect_log '^scan-claim claim-stale dev ' '调了 claim-stale'
expect_no_err '对不上票号' '没有超时票时不打降级噪音'

new_case 'frontier-with-live-worker'
ticket "$(default_issues)" 09 ready-for-agent
export STUB_WORKER_JSON="$(worker_json 09-full-acceptance ctx_live_09)"
run_precheck
expect_rc 0 'frontier>0 不受影响：仍派工'
expect_log '^scan-claim claim dev ' '仍调 claim'
expect_no_log '^scan-claim claim-stale' '没有调 claim-stale'

# ---------------------------------------------------------------------------
section '7. in-progress + worker exited 提前对账加速（item 103）'

new_case 'reconcile-exited-fresh'
ticket "$(default_issues)" 02 in-progress
touch_age_seconds "$(default_issues)/02-fixture.md" 10
export STUB_WORKER_JSON='{"result":{"workers":[{"dispatchId":"ctx_gone_02","liveness":"exited","workspace":"u::/tmp/w/02-fixture"}]}}'
run_precheck
expect_rc 0 'worker exited + mtime 10s：提前放行对账'
expect_log '^scan-claim claim-stale dev ' '调 claim-stale'
expect_log '^scan-claim claim-stale dev .* 0$' '对账阈值 0（不等 600s）'
expect_no_log '^scan-claim claim dev' '不调普通 claim'
expect_err '对账加速' 'stderr 说明对账加速'

new_case 'reconcile-exited-live-same-ticket'
ticket "$(default_issues)" 02 in-progress
touch_age_seconds "$(default_issues)/02-fixture.md" 10
export STUB_WORKER_JSON='{"result":{"workers":[{"dispatchId":"ctx_old","liveness":"exited","workspace":"u::/tmp/w/02-fixture"},{"dispatchId":"ctx_live","liveness":"live","workspace":"u::/tmp/w/02-fixture"}]}}'
export STUB_CLAIM_RC=1
run_precheck
expect_rc 1 '同票另有活 worker：跳过，不提前对账'
expect_log '^scan-claim claim-stale dev .* 60$' '仍按原阈值 60（测试 MIN_AGE）'
expect_no_log '^scan-claim claim-stale dev .* 0$' '不用对账阈值 0'
expect_no_log '^scan-claim claim dev' '不调普通 claim'
expect_no_err '对账加速' '没有提前放行'

new_case 'reconcile-live-worker-fresh'
ticket "$(default_issues)" 02 in-progress
touch_age_seconds "$(default_issues)/02-fixture.md" 10
export STUB_WORKER_JSON="$(worker_json 02-fixture ctx_live_02)"
export STUB_CLAIM_RC=1
run_precheck
expect_rc 1 '活 worker + 未超时：跳过，不提前对账'
expect_log '^scan-claim claim-stale dev .* 60$' '按原阈值 60'
expect_no_log '^scan-claim claim-stale dev .* 0$' '不用对账阈值 0'
expect_no_log '^scan-claim claim dev' '不调普通 claim'

new_case 'reconcile-no-worker-info'
ticket "$(default_issues)" 02 in-progress
touch_age_seconds "$(default_issues)/02-fixture.md" 10
export STUB_WORKER_JSON='{"result":{"workers":[]}}'
export STUB_CLAIM_RC=1
run_precheck
expect_rc 1 '无 worker 信息：按原阈值规则（未超时不放行）'
expect_log '^scan-claim claim-stale dev .* 60$' '按原阈值 60'
expect_no_log '^scan-claim claim-stale dev .* 0$' '不用对账阈值 0'
expect_no_err '对账加速' '不产生加速说明'

new_case 'reconcile-worker-list-fail-fresh'
ticket "$(default_issues)" 02 in-progress
touch_age_seconds "$(default_issues)/02-fixture.md" 10
export STUB_WORKERS_FAIL=1 STUB_CLAIM_RC=1
run_precheck
expect_rc 1 'worker-list 失败 + 未超时：退回原规则'
expect_log '^scan-claim claim-stale dev .* 60$' '按原阈值 60'
expect_no_log '^scan-claim claim-stale dev .* 0$' '不用对账阈值 0'

new_case 'reconcile-exited-no-workspace'
ticket "$(default_issues)" 02 in-progress
touch_age_seconds "$(default_issues)/02-fixture.md" 10
export STUB_WORKER_JSON='{"result":{"workers":[{"dispatchId":"ctx_x","liveness":"exited","workspace":""}]}}'
export STUB_CLAIM_RC=1
run_precheck
expect_rc 1 'exited worker workspace 对不上：退回原规则'
expect_log '^scan-claim claim-stale dev .* 60$' '按原阈值 60'
expect_no_log '^scan-claim claim-stale dev .* 0$' '不用对账阈值 0'

new_case 'reconcile-threshold-env'
ticket "$(default_issues)" 02 in-progress
touch_age_seconds "$(default_issues)/02-fixture.md" 70
export STUB_WORKER_JSON='{"result":{"workers":[{"dispatchId":"ctx_gone_02","liveness":"exited","workspace":"u::/tmp/w/02-fixture"}]}}'
export DEV_STALE_SECONDS=600 DEV_RECONCILE_SECONDS=60
run_precheck
expect_rc 0 'DEV_RECONCILE_SECONDS=60：mtime 70s 的 exited 票提前对账'
expect_log '^scan-claim claim-stale dev .* 60$' '用配置的对账阈值 60（而非 600）'

# ---------------------------------------------------------------------------
section '8. 项目桶计数 + override 上限'

new_case 'bucket-override-full'
ticket "$(default_issues)" 01 ready-for-agent
printf 'dev_wip demo 2\n' > "$PORTFOLIO_DIR/override.md"
export STUB_WORKERS=2
run_precheck
expect_rc 1 '本项目 2 个活跃 worker、override 上限 2：拦'
expect_no_log '^scan-claim' '不调 scan-claim'
expect_out 'dev_wip=2.*src=override.*workers=2' '诊断含 dev_wip= / src=override / workers='
expect_out 'global=unlimited' '未写 global_dev_wip：全局不封顶'

new_case 'bucket-isolation'
ticket "$(default_issues)" 01 ready-for-agent
OTHER="$D/other"
mkdir -p "$OTHER/.scratch/x"
ticket "$OTHER/.scratch/x/issues" 01 ready-for-agent
printf '| slug | path | remote | default_branch |\n|---|---|---|---|\n| demo | %s | x | main |\n| other | %s | x | main |\n' "$P" "$OTHER" > "$ORCA_BOT_PROJECTS"
printf 'dev_wip demo 3\n' > "$PORTFOLIO_DIR/override.md"
export STUB_WORKER_JSON="$(worker_json_buckets demo=3 other=1)"
run_precheck
expect_rc 1 'demo 3 个 worker 达到 override 上限 3：拦'
expect_out 'workers=3' 'demo 诊断按自己的桶计数'
expect_no_log '^scan-claim' 'demo 不调 scan-claim'
: > "$STUB_LOG"
run_precheck "$OTHER"
expect_rc 0 'other 只有 1 个 worker：放行（A 满不拦 B）'
expect_log '^scan-claim claim dev ' 'other 正常 claim'
expect_out 'workers=1' 'other 诊断按自己的桶计数'

new_case 'override-beats-plan'
ticket "$(default_issues)" 01 ready-for-agent
export STUB_WORKERS=2
printf 'dev_wip demo 3\n' > "$PORTFOLIO_DIR/override.md"
write_plan "$(fresh_epoch)" '| 1 | demo | 1 | plan 写 1 |'
run_precheck
expect_rc 0 'override 3 覆盖 plan 1：2 个 worker 仍放行'
expect_log '^scan-claim claim dev ' '放行并 claim'
expect_out 'dev_wip=3.*src=override' '诊断用 override 的 3'

new_case 'override-above-64'
ticket "$(default_issues)" 01 ready-for-agent
export STUB_WORKERS=3
printf 'dev_wip demo 100\n' > "$PORTFOLIO_DIR/override.md"
run_precheck
expect_rc 0 'override 100（>64）按契约域生效，不当非法值忽略'
expect_out 'dev_wip=100.*src=override' '诊断用 100'
expect_log '^scan-claim claim dev ' '放行并 claim'

new_case 'pause-override-zero'
ticket "$(default_issues)" 01 ready-for-agent
printf 'dev_wip demo 0\n' > "$PORTFOLIO_DIR/override.md"
run_precheck
expect_rc 1 'override dev_wip 0 且无活跃 worker：仍拦（暂停）'
expect_out 'dev_wip=0.*src=override' '诊断说明 override 上限 0'
expect_out '暂停' '诊断写明是暂停'
expect_no_log '^scan-claim' '不调 scan-claim'

new_case 'fallback-no-plan'
ticket "$(default_issues)" 01 ready-for-agent
export STUB_WORKERS=2
run_precheck
expect_rc 1 'plan 缺失：每项目默认 2 拦'
expect_out 'src=default' '来源是默认'
expect_out 'dev_wip=2' '上限 2'
expect_out 'global=unlimited' '全局不封顶'
expect_no_log '^scan-claim' '不调 scan-claim'

new_case 'fallback-plan-no-row'
ticket "$(default_issues)" 01 ready-for-agent
OTHER="$D/other"
mkdir -p "$OTHER/.scratch/x"
ticket "$OTHER/.scratch/x/issues" 01 ready-for-agent
printf '| slug | path | remote | default_branch |\n|---|---|---|---|\n| demo | %s | x | main |\n| other | %s | x | main |\n' "$P" "$OTHER" > "$ORCA_BOT_PROJECTS"
export STUB_WORKERS=2
write_plan "$(fresh_epoch)" '| 1 | other | 2 | 更高优先 |'
run_precheck
expect_rc 1 '项目未排到 plan：默认 2 拦'
expect_out 'src=default' '来源是默认'
expect_no_out '先轮到' '不参与 rank（不是被更高 rank 让路）'

new_case 'fallback-unregistered'
ticket "$(default_issues)" 01 ready-for-agent
export ORCA_BOT_PROJECTS="$D/no-registry.md"
export STUB_WORKER_BUCKET="$(basename "$P")" STUB_WORKERS=2
run_precheck
expect_rc 1 '项目未登记：按目录名分桶 + 默认 2 拦'
expect_out 'src=default.*workers=2' '默认上限与桶计数'
expect_out 'global=unlimited' '全局不封顶'

new_case 'fallback-hold-still-applies'
ticket "$(default_issues)" 01 ready-for-agent
printf 'hold demo\n' > "$PORTFOLIO_DIR/override.md"
run_precheck
expect_rc 1 'plan 缺失但 override hold：仍拦'
expect_out 'hold' '诊断说明被 hold'
expect_no_log '^scan-claim' '不调 scan-claim'

new_case 'global-unset-unlimited'
ticket "$(default_issues)" 01 ready-for-agent
export STUB_WORKERS=6
write_plan "$(fresh_epoch)" '| 1 | demo | 100 | 大容量 |'
run_precheck
expect_rc 0 '6 个全局 worker 不因全局数被拦'
expect_out 'global=unlimited' '诊断 global=unlimited'
expect_log '^scan-claim claim dev ' '放行并 claim'

new_case 'no-global-busy-gate'
ticket "$(default_issues)" 01 ready-for-agent
export STUB_WORKER_JSON="$(worker_json_buckets demo=1 other=5)"
write_plan 1 '| 1 | demo | 2 | 过期 |'
run_precheck
expect_rc 0 'plan 过期且全局 6 个 worker：按本项目 1/2 放行（旧全局闸门已删）'
expect_out 'src=default.*workers=1' '按本项目桶计数'
expect_out 'global=unlimited' '不封全局'
expect_log '^scan-claim claim dev ' '放行并 claim'

new_case 'global-override-blocks'
ticket "$(default_issues)" 01 ready-for-agent
printf 'global_dev_wip 1\ndev_wip demo 100\n' > "$PORTFOLIO_DIR/override.md"
export STUB_WORKERS=1
run_precheck
expect_rc 1 '写了 global_dev_wip 1 且全局已有 1 个：拦'
expect_out 'global=1' '诊断 global=1'
expect_no_log '^scan-claim' '不调 scan-claim'

new_case 'global-override-zero'
ticket "$(default_issues)" 01 ready-for-agent
printf 'global_dev_wip 0\n' > "$PORTFOLIO_DIR/override.md"
run_precheck
expect_rc 1 'global_dev_wip 0：全局暂停派新工'
expect_out 'global=0' '诊断 global=0'
expect_no_log '^scan-claim' '不调 scan-claim'

# ---------------------------------------------------------------------------
section '9. 降级：unknown>0 / worker-list 坏 JSON 用 in-progress 近似'

new_case 'unknown-degrades-project-bucket'
ticket "$(default_issues)" 01 in-progress
ticket "$(default_issues)" 02 in-progress
printf 'global_dev_wip 5\n' > "$PORTFOLIO_DIR/override.md"
export STUB_WORKER_JSON="$(worker_json_buckets demo=1 -=1)"
run_precheck
expect_rc 1 'unknown>0：本项目桶按 in-progress（2）近似，达到默认 2 拦'
expect_out 'degraded' '诊断带 degraded'
expect_out 'workers=2' '本项目桶用 in-progress 近似'
expect_out 'global=2' '全局活跃 worker 数仍精确'
expect_no_log '^scan-claim' '不调 scan-claim'

new_case 'unknown-free-bucket-dispatches'
ticket "$(default_issues)" 01 ready-for-agent
export STUB_WORKER_JSON="$(worker_json_buckets -=1)"
run_precheck
expect_rc 0 'unknown>0 但本项目 in-progress=0：放行（不被降级卡死）'
expect_out 'degraded' '诊断带 degraded'
expect_log '^scan-claim claim dev ' '放行并 claim'

new_case 'bad-json-degrades'
ticket "$(default_issues)" 01 in-progress
ticket "$(default_issues)" 02 in-progress
printf 'global_dev_wip 5\n' > "$PORTFOLIO_DIR/override.md"
export STUB_WORKER_JSON='not json'
run_precheck
expect_rc 1 'worker-list 坏 JSON：本项目按 in-progress 近似拦'
expect_out 'degraded' '诊断带 degraded'
expect_out 'workers=2' '本项目桶用 in-progress 近似'
expect_out 'global=unknown' '全局数拿不到时标注 unknown'
expect_no_log '^scan-claim' '不调 scan-claim'

new_case 'bad-json-free-bucket'
ticket "$(default_issues)" 01 ready-for-agent
export STUB_WORKER_JSON='not json'
run_precheck
expect_rc 0 '坏 JSON 且本项目无 in-progress：放行，不永久停摆'
expect_out 'degraded' '诊断带 degraded'
expect_log '^scan-claim claim dev ' '放行并 claim'

# ---------------------------------------------------------------------------
# 静态：claim-stale 兜底阈值默认收紧到 600s（10 分钟，2026-12-18）
if grep -q 'DEV_STALE_SECONDS:-600' "$ROOT/scripts/dev-precheck.sh"; then
  ok 'claim-stale 默认阈值 600s'
else
  bad 'claim-stale 默认阈值 600s'
fi
if grep -q 'DEV_RECONCILE_SECONDS:-0' "$ROOT/scripts/dev-precheck.sh"; then
  ok 'worker exited 对账加速默认阈值 0（立即对账）'
else
  bad 'worker exited 对账加速默认阈值 0（立即对账）'
fi

printf '\n\033[1m结果：%d 通过，%d 失败\033[0m\n' "$PASS" "$FAIL"
if [ "$FAIL" -gt 0 ]; then
  printf '%s\n' "$FAILED_NAMES"
  exit 1
fi
