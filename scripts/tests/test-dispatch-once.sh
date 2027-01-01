#!/usr/bin/env bash
# dispatch-once.sh 自检：夹具项目 + 桩 orca / ticket.sh / scan-claim。
#
# 覆盖：
#   - --dry-run 只打印计划与 prompt，不建 run/task/worktree/worker，不 claim
#   - 正常路径的调用顺序与参数（worktree 分支/base、worker-start 的 task/worktree/model）
#   - Worktree 字段写进票面、claim 被调用、dev 锁被释放、映射落盘
#   - 幂等：已有 MR / 已有同名 worker → 跳过且零副作用
#   - plan 闸门：共享解析的结论行（dev_wip/src/hold/workers/global）与是否真的派工
#   - 闸门 fail-open 只剩脚本缺失 / 用法错误
#
# 用法：./scripts/tests/test-dispatch-once.sh
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SCRIPT="$ROOT/dev-butler/scripts/dispatch-once.sh"
[ -f "$SCRIPT" ] || { echo "找不到 $SCRIPT" >&2; exit 2; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/dispatch-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
PASS=0
FAIL=0
FAILED=""
CASE=""
OUT=""
RC=0

ok() { PASS=$((PASS + 1)); printf '  \033[32m✓\033[0m %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); FAILED="$FAILED
  - $CASE: $1"; printf '  \033[31m✗\033[0m %s\n' "$1"; }
section() { printf '\n\033[1m%s\033[0m\n' "$1"; }

new_case() {
  CASE="$1"
  local d="$WORK/$CASE"
  P="$d/proj"; REMOTE="$d/remote.git"; BIN="$d/bin"; STATE="$d/state"
  mkdir -p "$P/.scratch/demo/issues" "$BIN" "$STATE" "$d/home"
  git init -q --bare "$REMOTE"
  git -C "$P" init -q -b main
  git -C "$P" config user.email t@e; git -C "$P" config user.name t; git -C "$P" config commit.gpgsign false
  printf 'x\n' >"$P/README.md"; git -C "$P" add README.md; git -C "$P" commit -qm init
  git -C "$P" remote add origin "$REMOTE"; git -C "$P" push -qu origin main
  git -C "$P" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
  mkdir -p "$P/scripts"
  cat >"$P/scripts/ticket.sh" <<'SH'
#!/usr/bin/env bash
echo "ticket $*" >>"$STUB_LOG"
if [ "${1:-}" = claim ]; then
  f=$(ls "$4"/"$2"*.md 2>/dev/null | head -1)
  [ -n "$f" ] && sed -i '' 's/^\*\*Status:\*\*.*/**Status:** in-progress/' "$f"
fi
exit 0
SH
  chmod +x "$P/scripts/ticket.sh"
  cat >"$BIN/scan-claim.sh" <<'SH'
#!/usr/bin/env bash
echo "scan-claim $*" >>"$STUB_LOG"
case "${1:-}" in
  round) printf '%s\n' "${STUB_ROUND:-1797000000}"; exit 0 ;;
  release)
    if [ "${STUB_RELEASE_FAIL:-0}" = 1 ]; then
      echo "拒绝：无主锁不能用裸 release 释放（stub）" >&2
      exit 1
    fi
    ;;
esac
exit 0
SH
  cat >"$BIN/orca" <<'SH'
#!/usr/bin/env bash
echo "orca $*" >>"$STUB_LOG"
case "$*" in
  *worker-list*)
    if [ -n "${STUB_WORKERS_RAW:-}" ]; then
      printf '%s\n' "$STUB_WORKERS_RAW"
    else
      printf '{"result":{"workers":%s}}\n' "${STUB_WORKERS:-[]}"
    fi
    ;;
  *"run-create"*) printf '{"ok":true,"result":{"run":{"id":"run_test"}}}\n' ;;
  *"task-create"*) printf '{"ok":true,"result":{"task":{"id":"task_test"}}}\n' ;;
  *"worktree create"*) printf '{"ok":true,"result":{"worktree":{"path":"%s"}}}\n' "$STUB_WT" ;;
  *"worker-start"*) printf '{"ok":true,"result":{"dispatchId":"ctx_test"}}\n' ;;
  *) printf '{"ok":true,"result":{}}\n' ;;
esac
SH
  chmod +x "$BIN/scan-claim.sh" "$BIN/orca"
  STUB_LOG="$STATE/calls.log"
  : >"$STUB_LOG"
  STUB_WT="$d/wt/01-demo"
  printf '| slug | path | remote | default_branch | test_cmd |\n|---|---|---|---|---|\n| proj | %s | - | main | npm test |\n' "$P" >"$d/registry.md"
  cat >"$P/.scratch/demo/issues/01-demo.md" <<'T'
# 01: 演示票

**What to build:** 做一个可观测的小改动。

**Blocked by:** None (can start immediately)

**Surface:** backend

**Design:** n/a

**模块:** `lib/demo.js`

**测试 seam:** `lib/demo.test.js`（公共 CLI 输出/退出码）

**Status:** ready-for-agent

**MR:**

**Part of:** `.scratch/demo/spec.md`

- [ ] 验收一
T
  git -C "$P" add -A; git -C "$P" commit -qm fixture
  export STUB_LOG STUB_WT STUB_WORKERS='[]' ORCA_CLI="$BIN/orca" SCAN_CLAIM="$BIN/scan-claim.sh" \
    BOT_PROJECTS="$d/registry.md" HOME="$d/home" DEV_MAX_WORKERS=2
  # 默认不读本机真实 profile-state.db：每个用例显式指向不存在的临时路径，并按需覆盖。
  export ORCA_BOT_DB="$d/no-such-bot-db.sqlite"
  unset PORTFOLIO_PLAN PORTFOLIO_OVERRIDE PORTFOLIO_DIR PLAN_GATE_NOW MODEL_CONFIG
  unset STUB_RELEASE_FAIL STUB_ROUND STUB_WORKERS_RAW PLAN_GATE_BIN NOTIFY_BIN
  unset ORCA_DATA_DIR ORCA_PROFILE XDG_CONFIG_HOME APPDATA
  OUT=""
  printf '\n--- %s ---\n' "$CASE"
}

run_all() { OUT="$("$SCRIPT" "$@" 2>&1)"; RC=$?; }
has() { case "$OUT" in *"$1"*) ok "$2" ;; *) bad "$2（输出没有：$1）" ;; esac; }
hasnt() { case "$OUT" in *"$1"*) bad "$2（不该出现：$1）" ;; *) ok "$2" ;; esac; }
logged() { grep -qF -- "$1" "$STUB_LOG" && ok "$2" || bad "$2（日志没有：$1）"; }
not_logged() { grep -qF -- "$1" "$STUB_LOG" && bad "$2（不该调用：$1）" || ok "$2"; }
expect_rc() { [ "$RC" = "$1" ] && ok "$2（rc=${RC}）" || bad "$2（期望 $1，实际 ${RC}）"; }

# 临时 sqlite 夹具：建 profile_state_documents(domain, payload) 并写入一条 domain 记录。
make_bot_db() { # <db-path> <payload> [domain]
  local db="$1" payload="$2" domain="${3:-botsNewerAgents}"
  mkdir -p "$(dirname "$db")"
  python3 - "$db" "$payload" "$domain" <<'PY'
import sqlite3, sys
db, payload, domain = sys.argv[1], sys.argv[2], sys.argv[3]
con = sqlite3.connect(db)
con.execute("CREATE TABLE profile_state_documents (domain TEXT NOT NULL, payload TEXT, PRIMARY KEY (domain))")
con.execute("INSERT INTO profile_state_documents (domain, payload) VALUES (?, ?)", (domain, payload))
con.commit()
con.close()
PY
}
sha256_of() { shasum -a 256 "$1" 2>/dev/null | awk '{print $1}'; }
assert_fallback() { # <label>：无 bot 设置时静默回退默认 model-config
  expect_rc 0 "$1：退出 0"
  has "worker: agent=opencode2 (source=model-config) model=$MODEL_FROM_SOURCE (source=model-config)" "$1：静默回退 model-config"
  hasnt 'Traceback' "$1：不打印 Python 错误"
  hasnt 'error:' "$1：不打印错误"
}

printf 'dispatch-once.sh 自检\n'

section '1. --dry-run：只打印，不执行'
new_case 'dry-run'
run_all demo/01 --repo "$P" --dry-run
expect_rc 0 'dry-run 退出 0'
has 'branch=feat/01-demo base=main' '显示分支与 base'
has '## 模块落点' 'prompt 含模块段'
has 'lib/demo.js' 'prompt 含模块路径'
has 'npm test' 'prompt 含 test_cmd'
has 'worker-report.txt' 'prompt 含回报命令'
has '## 测试 seam' 'prompt 含测试 seam 段'
has 'lib/demo.test.js' 'prompt 含票面测试 seam 解析结果'
has '## 实现纪律（照做）' 'prompt 含实现纪律段'
has '只实现票面既定内容' 'prompt 含实现纪律 1'
has '测试只打公共 seam' 'prompt 含实现纪律 2'
has '先红后绿' 'prompt 含实现纪律 3'
has '自查不等于评审' 'prompt 含实现纪律 6'
has 'tdd: <按票面' 'prompt 含 tdd 回报字段'
has 'questions / tdd / design-delta' 'prompt 声明九行含 tdd'
has 'design-delta: <逐项' 'prompt 含 design-delta 回报字段'
has '缺失/为空将退回补报' 'prompt 显式警告缺字段会退回'
hasnt 'poteto-mode' 'prompt 不再出现 poteto-mode'
hasnt 'poteto:' 'prompt 不再出现 poteto 回报字段'
not_logged 'run-create' '不建 run'
not_logged 'task-create' '不建 task'
not_logged 'worktree create' '不建 worktree'
not_logged 'worker-start' '不起 worker'
not_logged 'ticket claim' '不 claim 票'

section '1.1 --dry-run：缺测试 seam 的存量票走 fallback'
new_case 'dry-run-no-seam'
python3 - "$P/.scratch/demo/issues/01-demo.md" <<'PY'
import sys
p = sys.argv[1]
lines = [line for line in open(p, encoding="utf-8") if not line.startswith("**测试 seam:**")]
open(p, "w", encoding="utf-8").writelines(lines)
PY
run_all demo/01 --repo "$P" --dry-run
expect_rc 0 '缺 seam dry-run 退出 0'
has '票面未声明 seam' 'prompt 给出缺 seam fallback'
has '按 **模块:**' 'fallback 指引按模块预置'
has 'tdd: 列出' 'fallback 要求回报 tdd 列出'
has 'lib/demo.js' 'fallback 仍带模块路径'
has '只实现票面既定内容' 'fallback prompt 仍含实现纪律'
hasnt 'poteto-mode' 'fallback prompt 不含 poteto-mode'
hasnt 'poteto:' 'fallback prompt 不含 poteto 字段'
not_logged 'worker-start' 'fallback dry-run 不起 worker'

section '2. 正常路径：调用顺序与参数'
new_case 'real'
run_all demo/01 --repo "$P"
expect_rc 0 '派工成功'
logged 'orca orchestration run-create' '建 run'
logged 'orca orchestration task-create --spec-file' 'task 从 prompt 文件建'
logged 'orca worktree create --name 01-demo' '建 worktree（名字=票名）'
logged '--branch feat/01-demo' '分支正确'
logged '--base-branch main' 'base 正确'
logged 'orca orchestration worker-start --task task_test' 'worker 挂到 task'
logged "path:$STUB_WT" 'worker worktree 指向新建目录'
logged '--agent opencode2' 'agent 正确'
MODEL_FROM_SOURCE="$(. "$ROOT/scripts/model-config.env"; printf '%s' "$WORKER_MODEL")"
logged "--model $MODEL_FROM_SOURCE" '默认模型来自单一源 model-config.env（WORKER_MODEL）'
logged 'ticket claim 01' 'claim 票'
logged 'scan-claim release dev' '释放 dev 锁'
grep -q '^\*\*Worktree:\*\* '"$STUB_WT" "$P/.scratch/demo/issues/01-demo.md" && ok '票面写了 Worktree' || bad '票面写了 Worktree'
grep -q '^\*\*Status:\*\* in-progress' "$P/.scratch/demo/issues/01-demo.md" && ok '票已 in-progress' || bad '票已 in-progress'
# item 132：claim --local 只改工作树，dispatch-once 要自己提交推送票面。
case "$(git -C "$P" log -1 --format=%s)" in *'ticket(01): claim'*) ok '票面改动已提交（本地）' ;; *) bad '票面改动已提交（本地）' ;; esac
git -C "$P" status --porcelain -- .scratch/demo/issues/01-demo.md | grep -q . && bad '票面改动仍留在工作树（未提交）' || ok '票面改动不在工作树'
case "$(git -C "$REMOTE" log -1 --format=%s main)" in *'ticket(01): claim'*) ok '票面改动已推远端' ;; *) bad '票面改动已推远端' ;; esac
# item 132：预抢锁无 session，释放必须带本轮 round，否则会被安全护栏拒绝。
logged 'scan-claim round dev' '先取本轮 round'
logged 'scan-claim release dev' '释放 dev 锁'
logged "--round ${STUB_ROUND:-1797000000}" 'release 带 --round'
MAP="$HOME/.orca/runtime/$(basename "$P")/dispatch.tsv"
[ -f "$MAP" ] && grep -q 'ctx_test' "$MAP" && ok '映射落盘（含 dispatch id）' || bad '映射落盘（含 dispatch id）'

section '2.2 dev 锁释放失败：不再吞掉（输出报错 + 退出 1，映射仍落盘）'
new_case 'release-fails'
export STUB_RELEASE_FAIL=1
run_all demo/01 --repo "$P"
expect_rc 1 '锁没释放出来就退出 1（不再打印成功）'
has 'dev 锁释放失败' '报出释放失败'
has '拒绝：无主锁不能用裸 release 释放' '带出 scan-claim 的拒绝原因'
has 'release dev' '给出手工收尾命令'
has '--round' '手工命令带 --round'
logged 'worker-start' 'worker 已起（派工不因锁失败回滚）'
MAP="$HOME/.orca/runtime/$(basename "$P")/dispatch.tsv"
[ -f "$MAP" ] && grep -q 'ctx_test' "$MAP" && ok '锁失败也落映射（可对账）' || bad '锁失败也落映射（可对账）'
unset STUB_RELEASE_FAIL

section '2.1 模型单一源：改 model-config.env 即生效（默认 worker 模型）'
new_case 'model-from-source'
cp "$ROOT/scripts/model-config.env" "$WORK/$CASE/model-config.env"
python3 - "$WORK/$CASE/model-config.env" <<'PY'
import sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read()
s = s.replace('WORKER_MODEL="${MODEL_DEEPSEEK_FLASH}"', 'WORKER_MODEL=opencode-go/custom-worker-source')
open(p, "w", encoding="utf-8").write(s)
PY
export MODEL_CONFIG="$WORK/$CASE/model-config.env"
run_all demo/01 --repo "$P" --dry-run
expect_rc 0 '自定义单一源 dry-run 退出 0'
has '--agent opencode2 --model opencode-go/custom-worker-source' '改单一源 WORKER_MODEL 后 dispatch-once 默认模型随之变化'
unset MODEL_CONFIG

section '3. 幂等：有 MR 就跳过'
new_case 'has-mr'
sed -i '' 's#^\*\*MR:\*\*.*#**MR:** https://example/pr/1#' "$P/.scratch/demo/issues/01-demo.md"
git -C "$P" commit -qam mr
run_all demo/01 --repo "$P"
expect_rc 0 '跳过时退出 0'
has '已有 MR' '说明跳过原因'
not_logged 'worktree create' '不建 worktree'

section '4. 项目桶满员：plan-gate 拦截，不建 worktree'
new_case 'workers-full'
STUB_WORKERS='[{"liveness":"live","workspace":"u::/w/workspaces/proj/01-x"},{"liveness":"live","workspace":"u::/w/workspaces/proj/02-y"}]'
run_all demo/01 --repo "$P"
expect_rc 0 '满员跳过退出 0'
has 'plan-gate 拦截' '说明被 plan 闸门拦住'
has 'plan-gate: proj dev_wip=2 src=default (hold=no, workers=2, global=unlimited) → block' '闸门行：默认 2 / workers=2 / unlimited'
not_logged 'worktree create' '不建 worktree'
not_logged 'worker-start' '不起 worker'
not_logged 'ticket claim' '不 claim 票'

section '5. 找不到票 / 非 ready 票'
new_case 'guards'
run_all demo/99 --repo "$P"
expect_rc 1 '缺票退出 1'
sed -i '' 's/^\*\*Status:\*\*.*/**Status:** done/' "$P/.scratch/demo/issues/01-demo.md"
run_all demo/01 --repo "$P"
expect_rc 0 '非 ready 票跳过'
has '只派 ready-for-agent' '说明原因'

section '6. Plan 闸门（只读）：共享解析的结论行 + 是否真的派工'
new_case 'plan-wip-zero-proceed'
NOWT="$(date +%s)"
printf '# expires_epoch: %s\n\n| rank | slug | dev_wip |\n|---|---|---|\n| 1 | proj | 0 |\n' "$((NOWT + 3600))" > "$WORK/$CASE/plan.md"
export PORTFOLIO_PLAN="$WORK/$CASE/plan.md" PLAN_GATE_NOW="$NOWT"
run_all demo/01 --repo "$P"
expect_rc 0 'plan dev_wip=0 且无活跃 worker：按默认容量放行（不自锁）'
has 'plan-gate: proj dev_wip=0 src=plan (hold=no, workers=0, global=unlimited) → proceed' 'proceed 行含 src/workers/global'
has '软满员' '诊断说明软满员'
logged 'worktree create' '放行后正常建 worktree'
logged 'worker-start' '放行后正常起 worker'

new_case 'plan-wip-zero-busy'
NOWT="$(date +%s)"
printf '# expires_epoch: %s\n\n| rank | slug | dev_wip |\n|---|---|---|\n| 1 | proj | 0 |\n' "$((NOWT + 3600))" > "$WORK/$CASE/plan.md"
export PORTFOLIO_PLAN="$WORK/$CASE/plan.md" PLAN_GATE_NOW="$NOWT"
STUB_WORKERS='[{"liveness":"live","workspace":"u::/w/workspaces/proj/02-busy"}]'
run_all demo/01 --repo "$P"
expect_rc 0 'plan dev_wip=0 且已有活跃 worker：拦截时跳过退出 0'
has 'plan-gate: proj dev_wip=0 src=plan (hold=no, workers=1, global=unlimited) → block' 'block 行含 workers=1'
not_logged 'worktree create' '不建 worktree'
not_logged 'worker-start' '不起 worker'
not_logged 'ticket claim' '不 claim 票'
not_logged 'run-create' '不建 run'

new_case 'plan-expired'
NOWT="$(date +%s)"
printf '# expires_epoch: %s\n\n| rank | slug | dev_wip |\n|---|---|---|\n| 1 | proj | 0 |\n' "$((NOWT - 60))" > "$WORK/$CASE/plan.md"
export PORTFOLIO_PLAN="$WORK/$CASE/plan.md" PLAN_GATE_NOW="$NOWT"
STUB_WORKERS='[{"liveness":"live","workspace":"u::/w/workspaces/proj/01-a"},{"liveness":"live","workspace":"u::/w/workspaces/proj/02-b"}]'
run_all demo/01 --repo "$P"
expect_rc 0 '过期 plan 不再 fail-open：按默认 2 拦住时跳过退出 0'
has 'plan-gate: proj dev_wip=2 src=default (hold=no, workers=2, global=unlimited) → block' '过期 plan 行：默认 2 / src=default'
hasnt 'fail-open' '不再输出 fail-open'
not_logged 'worktree create' '不建 worktree'

new_case 'plan-missing'
STUB_WORKERS='[{"liveness":"live","workspace":"u::/w/workspaces/proj/01-a"},{"liveness":"live","workspace":"u::/w/workspaces/proj/02-b"}]'
run_all demo/01 --repo "$P"
expect_rc 0 'plan 缺失：按默认 2 拦住时跳过退出 0（不因缺失 exit 0）'
has 'plan-gate: proj dev_wip=2 src=default (hold=no, workers=2, global=unlimited) → block' 'plan 缺失行：src=default / global=unlimited'
hasnt 'fail-open' 'plan 缺失不 fail-open'
not_logged 'worktree create' '不建 worktree'

new_case 'plan-missing-idle'
run_all demo/01 --repo "$P"
expect_rc 0 'plan 缺失且无活跃 worker：按默认容量正常派工'
has 'plan-gate: proj dev_wip=2 src=default (hold=no, workers=0, global=unlimited) → proceed' 'proceed 行 src=default'
logged 'worktree create' '默认容量下正常建 worktree'

new_case 'plan-no-row'
NOWT="$(date +%s)"
printf '# expires_epoch: %s\n\n| rank | slug | dev_wip |\n|---|---|---|\n| 1 | other | 3 |\n' "$((NOWT + 3600))" > "$WORK/$CASE/plan.md"
export PORTFOLIO_PLAN="$WORK/$CASE/plan.md" PLAN_GATE_NOW="$NOWT"
STUB_WORKERS='[{"liveness":"live","workspace":"u::/w/workspaces/proj/01-a"},{"liveness":"live","workspace":"u::/w/workspaces/proj/02-b"}]'
run_all demo/01 --repo "$P"
expect_rc 0 'plan 没排到本项目：按默认 2 拦住时跳过退出 0'
has 'plan-gate: proj dev_wip=2 src=default (hold=no, workers=2, global=unlimited) → block' '无本项目行也走默认 2'
not_logged 'worktree create' '不建 worktree'

new_case 'plan-hold'
NOWT="$(date +%s)"
printf '# expires_epoch: %s\n\n| rank | slug | dev_wip |\n|---|---|---|\n| 1 | proj | 2 |\n' "$((NOWT + 3600))" > "$WORK/$CASE/plan.md"
printf 'hold proj\n' > "$WORK/$CASE/override.md"
export PORTFOLIO_PLAN="$WORK/$CASE/plan.md" PLAN_GATE_NOW="$NOWT"
run_all demo/01 --repo "$P"
expect_rc 0 'override hold 拦截时跳过退出 0'
has 'plan-gate: proj dev_wip=2 src=plan (hold=yes, workers=0, global=unlimited) → block' 'hold=yes 写进输出'
not_logged 'worktree create' 'hold 时不建 worktree'

new_case 'override-wip-block'
NOWT="$(date +%s)"
printf '# expires_epoch: %s\n\n| rank | slug | dev_wip |\n|---|---|---|\n| 1 | proj | 5 |\n' "$((NOWT + 3600))" > "$WORK/$CASE/plan.md"
printf 'dev_wip proj 2\n' > "$WORK/$CASE/override.md"
export PORTFOLIO_PLAN="$WORK/$CASE/plan.md" PLAN_GATE_NOW="$NOWT"
STUB_WORKERS='[{"liveness":"live","workspace":"u::/w/workspaces/proj/01-a"},{"liveness":"live","workspace":"u::/w/workspaces/proj/02-b"}]'
run_all demo/01 --repo "$P"
expect_rc 0 'override dev_wip=2 且已有 2 个活跃 worker：block'
has 'plan-gate: proj dev_wip=2 src=override (hold=no, workers=2, global=unlimited) → block' 'override 覆盖 plan 5，src=override'
not_logged 'worktree create' '不建 worktree'
not_logged 'worker-start' '不起 worker'

new_case 'override-wip-pause'
NOWT="$(date +%s)"
printf '# expires_epoch: %s\n\n| rank | slug | dev_wip |\n|---|---|---|\n| 1 | proj | 2 |\n' "$((NOWT + 3600))" > "$WORK/$CASE/plan.md"
printf 'dev_wip proj 0\n' > "$WORK/$CASE/override.md"
export PORTFOLIO_PLAN="$WORK/$CASE/plan.md" PLAN_GATE_NOW="$NOWT"
run_all demo/01 --repo "$P"
expect_rc 0 'override dev_wip=0 且无活跃 worker：仍 block'
has 'plan-gate: proj dev_wip=0 src=override (hold=no, workers=0, global=unlimited) → block' '硬暂停写进结论行'
has '暂停' '诊断写明暂停'
not_logged 'worktree create' '暂停时不建 worktree'

new_case 'override-wip-last-line-100'
NOWT="$(date +%s)"
printf '# expires_epoch: %s\n\n| rank | slug | dev_wip |\n|---|---|---|\n| 1 | proj | 1 |\n' "$((NOWT + 3600))" > "$WORK/$CASE/plan.md"
printf 'dev_wip proj 2\ndev_wip proj 100\n' > "$WORK/$CASE/override.md"
export PORTFOLIO_PLAN="$WORK/$CASE/plan.md" PLAN_GATE_NOW="$NOWT"
STUB_WORKERS='[{"liveness":"live","workspace":"u::/w/workspaces/proj/01-a"},{"liveness":"live","workspace":"u::/w/workspaces/proj/02-b"}]'
run_all demo/01 --repo "$P"
expect_rc 0 'override 多行取最后一行（100）：2 个 worker 下放行'
has 'plan-gate: proj dev_wip=100 src=override (hold=no, workers=2, global=unlimited) → proceed' '值域 0–999：100 按 100'
logged 'worktree create' '放行后正常建 worktree'

new_case 'global-unlimited'
NOWT="$(date +%s)"
printf '# expires_epoch: %s\n\n| rank | slug | dev_wip |\n|---|---|---|\n| 1 | proj | 2 |\n' "$((NOWT + 3600))" > "$WORK/$CASE/plan.md"
export PORTFOLIO_PLAN="$WORK/$CASE/plan.md" PLAN_GATE_NOW="$NOWT"
STUB_WORKERS='[{"liveness":"live","workspace":"u::/w/workspaces/other/01-a"},{"liveness":"live","workspace":"u::/w/workspaces/other/02-b"},{"liveness":"live","workspace":"u::/w/workspaces/other/03-c"},{"liveness":"live","workspace":"u::/w/workspaces/other/04-d"},{"liveness":"live","workspace":"u::/w/workspaces/other/05-e"},{"liveness":"live","workspace":"u::/w/workspaces/other/06-f"}]'
run_all demo/01 --repo "$P"
expect_rc 0 '没写 global_dev_wip：全局 6 个 worker 也不拦本项目'
has 'plan-gate: proj dev_wip=2 src=plan (hold=no, workers=0, global=unlimited) → proceed' 'global=unlimited'
logged 'worktree create' '放行后正常建 worktree'

new_case 'global-cap'
NOWT="$(date +%s)"
printf '# expires_epoch: %s\n\n| rank | slug | dev_wip |\n|---|---|---|\n| 1 | proj | 2 |\n' "$((NOWT + 3600))" > "$WORK/$CASE/plan.md"
printf 'global_dev_wip 9\nglobal_dev_wip 1\n' > "$WORK/$CASE/override.md"
export PORTFOLIO_PLAN="$WORK/$CASE/plan.md" PLAN_GATE_NOW="$NOWT"
STUB_WORKERS='[{"liveness":"live","workspace":"u::/w/workspaces/other/01-a"}]'
run_all demo/01 --repo "$P"
expect_rc 0 'global_dev_wip 取最后一行=1 且全局已满：block'
has 'plan-gate: proj dev_wip=2 src=plan (hold=no, workers=0, global=1) → block' '全局满时 block，global=1'
has '全局已满' '诊断写明全局已满'
not_logged 'worktree create' '不建 worktree'

new_case 'degraded'
NOWT="$(date +%s)"
printf '# 02: 在跑\n\n**Status:** in-progress\n' > "$P/.scratch/demo/issues/02-busy.md"
git -C "$P" add -A; git -C "$P" commit -qm fixture-busy
printf '# expires_epoch: %s\n\n| rank | slug | dev_wip |\n|---|---|---|\n| 1 | proj | 2 |\n' "$((NOWT + 3600))" > "$WORK/$CASE/plan.md"
export PORTFOLIO_PLAN="$WORK/$CASE/plan.md" PLAN_GATE_NOW="$NOWT"
export STUB_WORKERS_RAW='not json at all'
run_all demo/01 --repo "$P"
expect_rc 0 'worker-list 坏 JSON：按 in-progress 近似后放行'
has 'degraded' '诊断带 degraded'
has 'plan-gate: proj dev_wip=2 src=plan (hold=no, workers=1, global=unlimited) → proceed' 'workers 用 in-progress=1 近似'
logged 'worktree create' '放行后正常建 worktree'

section '7. 闸门自身：fail-open 只剩用法错误 / 脚本缺失'
new_case 'gate-usage'
OUT="$("$ROOT/dev-butler/scripts/plan-gate.sh" 2>&1)"; RC=$?
expect_rc 2 '缺参数：用法错误 rc=2'
has '用法' '带用法提示'
OUT="$("$ROOT/dev-butler/scripts/plan-gate.sh" "$WORK/no-such-dir" 2>&1)"; RC=$?
expect_rc 2 '目录不存在：rc=2'
has '不存在' '说明目录不存在'

new_case 'gate-missing'
export PLAN_GATE_BIN="$WORK/$CASE/no-plan-gate.sh"
run_all demo/01 --repo "$P"
expect_rc 0 '闸门脚本缺失时 fail-open 继续派工'
has '找不到 plan-gate.sh' '提示脚本缺失'
has 'fail-open' '标注 fail-open'
logged 'worktree create' '脚本缺失仍建 worktree'
unset PLAN_GATE_BIN

section '8. worker agent/model 优先级与 Bot 设置只读读取'

new_case 'default-source'
run_all demo/01 --repo "$P" --dry-run
expect_rc 0 '无 DB dry-run 退出 0'
MODEL_FROM_SOURCE="$(. "$ROOT/scripts/model-config.env"; printf '%s' "$WORKER_MODEL")"
has "worker: agent=opencode2 (source=model-config) model=$MODEL_FROM_SOURCE (source=model-config)" '无 DB 时打印 model-config 来源'
has "--agent opencode2 --model $MODEL_FROM_SOURCE" 'dry-run worker-start 使用解析后的 agent/model'
OUT="$(bash "$SCRIPT" --help 2>&1)"; RC=$?
has '[--agent <id>] [--model <id>]' '--help 用法含 --agent/--model'

new_case 'bot-settings-dry-run'
make_bot_db "$WORK/$CASE/db/profile-state.db" '[{"name":"dev-butler","agent":"pi","launch":{"model":"open-design/x"}}]'
export ORCA_BOT_DB="$WORK/$CASE/db/profile-state.db"
run_all demo/01 --repo "$P" --dry-run
expect_rc 0 'DB bot 设置 dry-run 退出 0'
has 'worker: agent=pi (source=bot) model=open-design/x (source=bot)' 'dry-run 打印 bot 来源'
has '--agent pi --model open-design/x' 'dry-run worker-start 用 bot agent/model'

new_case 'bot-settings-real'
make_bot_db "$WORK/$CASE/db/profile-state.db" '[{"name":"dev-butler","agent":"pi","launch":{"model":"open-design/x"}}]'
export ORCA_BOT_DB="$WORK/$CASE/db/profile-state.db"
run_all demo/01 --repo "$P"
expect_rc 0 'DB bot 设置真实派工退出 0'
has 'worker: agent=pi (source=bot) model=open-design/x (source=bot)' '真实派工打印 bot 来源'
logged '--agent pi --model open-design/x' '真实 worker-start 用 bot agent/model'
has '✓ dispatched' '真实路径 ✓ dispatched 不变'
MAP="$HOME/.orca/runtime/$(basename "$P")/dispatch.tsv"
[ -f "$MAP" ] && grep -q 'ctx_test' "$MAP" && ok '映射仍落盘' || bad '映射仍落盘'

new_case 'cli-override'
cp "$ROOT/scripts/model-config.env" "$WORK/$CASE/model-config.env"
python3 - "$WORK/$CASE/model-config.env" <<'PY'
import sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read()
s = s.replace('WORKER_AGENT=opencode2', 'WORKER_AGENT=env-agent')
s = s.replace('WORKER_MODEL="${MODEL_DEEPSEEK_FLASH}"', 'WORKER_MODEL=env/model')
open(p, "w", encoding="utf-8").write(s)
PY
export MODEL_CONFIG="$WORK/$CASE/model-config.env"
make_bot_db "$WORK/$CASE/db/profile-state.db" '[{"name":"dev-butler","agent":"bot-agent","launch":{"model":"bot/model"}}]'
export ORCA_BOT_DB="$WORK/$CASE/db/profile-state.db"
DB_BEFORE="$(sha256_of "$ORCA_BOT_DB")"; CFG_BEFORE="$(sha256_of "$MODEL_CONFIG")"
run_all demo/01 --repo "$P" --dry-run --agent cli-agent --model cli/model
expect_rc 0 'CLI 覆盖 dry-run 退出 0'
has 'worker: agent=cli-agent (source=cli) model=cli/model (source=cli)' 'CLI 覆盖两者且来源 cli'
has '--agent cli-agent --model cli/model' 'CLI 覆盖进入 dry-run worker-start'
run_all demo/01 --repo "$P" --dry-run
expect_rc 0 '第二次无覆盖 dry-run 退出 0'
has 'worker: agent=bot-agent (source=bot) model=bot/model (source=bot)' 'CLI 覆盖仅影响当次，下一次回到 bot'
unset ORCA_BOT_DB
run_all demo/01 --repo "$P" --dry-run
expect_rc 0 '无 DB 回退 env dry-run 退出 0'
has 'worker: agent=env-agent (source=model-config) model=env/model (source=model-config)' '无 DB 时回退 model-config 自定义值'
[ "$(sha256_of "$WORK/$CASE/db/profile-state.db")" = "$DB_BEFORE" ] && ok 'CLI 覆盖与派工不改 DB' || bad 'CLI 覆盖与派工不改 DB'
[ "$(sha256_of "$MODEL_CONFIG")" = "$CFG_BEFORE" ] && ok 'CLI 覆盖不写回 model-config.env' || bad 'CLI 覆盖不写回 model-config.env'

new_case 'cli-agent-missing'
run_all demo/01 --repo "$P" --dry-run --agent
expect_rc 2 '--agent 缺值 exit 2'
new_case 'cli-agent-empty'
run_all demo/01 --repo "$P" --dry-run --agent ""
expect_rc 2 '--agent 空值 exit 2'
new_case 'cli-model-missing'
run_all demo/01 --repo "$P" --dry-run --model
expect_rc 2 '--model 缺值 exit 2'
new_case 'cli-model-empty'
run_all demo/01 --repo "$P" --dry-run --model ""
expect_rc 2 '--model 空值 exit 2'

new_case 'cli-override-real'
make_bot_db "$WORK/$CASE/db/profile-state.db" '[{"name":"dev-butler","agent":"bot-agent","launch":{"model":"bot/model"}}]'
export ORCA_BOT_DB="$WORK/$CASE/db/profile-state.db"
run_all demo/01 --repo "$P" --agent cli-agent --model cli/model
expect_rc 0 '真实派工 CLI 覆盖退出 0'
has 'worker: agent=cli-agent (source=cli) model=cli/model (source=cli)' '真实派工打印 cli 来源'
logged '--agent cli-agent --model cli/model' '真实 worker-start 用 CLI 覆盖'
sed -e 's/01: 演示票/02: 演示票/' -e 's/^\*\*Status:\*\*.*/**Status:** ready-for-agent/' \
  -e '/^\*\*Worktree:\*\*/d' "$P/.scratch/demo/issues/01-demo.md" >"$P/.scratch/demo/issues/02-demo.md"
git -C "$P" add -A; git -C "$P" commit -qm fixture-02
run_all demo/02 --repo "$P" --dry-run
expect_rc 0 '下一次无覆盖 dry-run 退出 0'
has 'worker: agent=bot-agent (source=bot) model=bot/model (source=bot)' '真实 CLI 覆盖仅影响当次，下一次回到 bot'

new_case 'model-config-custom'
cp "$ROOT/scripts/model-config.env" "$WORK/$CASE/model-config.env"
python3 - "$WORK/$CASE/model-config.env" <<'PY'
import sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read()
s = s.replace('WORKER_AGENT=opencode2', 'WORKER_AGENT=pi')
s = s.replace('WORKER_MODEL="${MODEL_DEEPSEEK_FLASH}"', 'WORKER_MODEL=custom/model')
open(p, "w", encoding="utf-8").write(s)
PY
export MODEL_CONFIG="$WORK/$CASE/model-config.env"
run_all demo/01 --repo "$P" --dry-run
expect_rc 0 '自定义 model-config 无 DB dry-run 退出 0'
has 'worker: agent=pi (source=model-config) model=custom/model (source=model-config)' '自定义 WORKER_AGENT/WORKER_MODEL 回退'
unset MODEL_CONFIG

new_case 'worker-agent-missing-default'
cp "$ROOT/scripts/model-config.env" "$WORK/$CASE/model-config.env"
python3 - "$WORK/$CASE/model-config.env" <<'PY'
import sys
p = sys.argv[1]
lines = [l for l in open(p, encoding="utf-8") if not l.startswith("WORKER_AGENT=")]
open(p, "w", encoding="utf-8").writelines(lines)
PY
export MODEL_CONFIG="$WORK/$CASE/model-config.env"
run_all demo/01 --repo "$P" --dry-run
expect_rc 0 'WORKER_AGENT 缺省 dry-run 退出 0'
has "worker: agent=opencode2 (source=model-config) model=$MODEL_FROM_SOURCE (source=model-config)" 'WORKER_AGENT 缺省回退 opencode2'
unset MODEL_CONFIG

new_case 'worker-agent-empty-default'
cp "$ROOT/scripts/model-config.env" "$WORK/$CASE/model-config.env"
python3 - "$WORK/$CASE/model-config.env" <<'PY'
import sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read().replace('WORKER_AGENT=opencode2', 'WORKER_AGENT=')
open(p, "w", encoding="utf-8").write(s)
PY
export MODEL_CONFIG="$WORK/$CASE/model-config.env"
run_all demo/01 --repo "$P" --dry-run
expect_rc 0 'WORKER_AGENT 为空 dry-run 退出 0'
has "worker: agent=opencode2 (source=model-config) model=$MODEL_FROM_SOURCE (source=model-config)" 'WORKER_AGENT 为空回退 opencode2'
unset MODEL_CONFIG

new_case 'bot-agent-only-empty-model'
make_bot_db "$WORK/$CASE/db/profile-state.db" '[{"name":"dev-butler","agent":"pi","launch":{"model":""}}]'
export ORCA_BOT_DB="$WORK/$CASE/db/profile-state.db"
run_all demo/01 --repo "$P" --dry-run
expect_rc 0 'DB 只有 agent dry-run 退出 0'
has "worker: agent=pi (source=bot) model=$MODEL_FROM_SOURCE (source=model-config)" 'DB 只有 agent：agent 用 bot，model 独立回退'

new_case 'bot-agent-only-missing-model'
make_bot_db "$WORK/$CASE/db/profile-state.db" '[{"name":"dev-butler","agent":"pi"}]'
export ORCA_BOT_DB="$WORK/$CASE/db/profile-state.db"
run_all demo/01 --repo "$P" --dry-run
expect_rc 0 'DB 缺 launch.model dry-run 退出 0'
has "worker: agent=pi (source=bot) model=$MODEL_FROM_SOURCE (source=model-config)" 'DB 缺 launch.model：model 独立回退'

new_case 'bot-model-only-missing-agent'
make_bot_db "$WORK/$CASE/db/profile-state.db" '[{"name":"dev-butler","launch":{"model":"open-design/x"}}]'
export ORCA_BOT_DB="$WORK/$CASE/db/profile-state.db"
run_all demo/01 --repo "$P" --dry-run
expect_rc 0 'DB 只有 launch.model dry-run 退出 0'
has "worker: agent=opencode2 (source=model-config) model=open-design/x (source=bot)" 'DB 只有 launch.model：agent 独立回退，model 用 bot'

new_case 'bot-model-only-empty-agent'
make_bot_db "$WORK/$CASE/db/profile-state.db" '[{"name":"dev-butler","agent":"  ","launch":{"model":"open-design/x"}}]'
export ORCA_BOT_DB="$WORK/$CASE/db/profile-state.db"
run_all demo/01 --repo "$P" --dry-run
expect_rc 0 'DB agent 空白 dry-run 退出 0'
has "worker: agent=opencode2 (source=model-config) model=open-design/x (source=bot)" 'DB agent 空白：agent 回退，model 用 bot'

new_case 'bot-empty-fields'
make_bot_db "$WORK/$CASE/db/profile-state.db" '[{"name":"dev-butler","agent":"  ","launch":{"model":"   "}}]'
export ORCA_BOT_DB="$WORK/$CASE/db/profile-state.db"
run_all demo/01 --repo "$P" --dry-run
assert_fallback 'DB 空字段'

new_case 'bot-wrong-types'
make_bot_db "$WORK/$CASE/db/profile-state.db" '[{"name":"dev-butler","agent":123,"launch":{"model":["x"]}}]'
export ORCA_BOT_DB="$WORK/$CASE/db/profile-state.db"
run_all demo/01 --repo "$P" --dry-run
assert_fallback 'DB 字段类型不对'

new_case 'bot-no-dev-butler'
make_bot_db "$WORK/$CASE/db/profile-state.db" '[{"name":"other","agent":"pi","launch":{"model":"open-design/x"}}]'
export ORCA_BOT_DB="$WORK/$CASE/db/profile-state.db"
run_all demo/01 --repo "$P" --dry-run
assert_fallback 'DB 无 dev-butler'

new_case 'bot-old-domain-ignored'
make_bot_db "$WORK/$CASE/db/profile-state.db" '[{"name":"dev-butler","agent":"old-agent","launch":{"model":"old/model"}}]' bots
export ORCA_BOT_DB="$WORK/$CASE/db/profile-state.db"
run_all demo/01 --repo "$P" --dry-run
assert_fallback '不读旧 bots domain'

new_case 'db-empty-file'
mkdir -p "$WORK/$CASE/db"; : >"$WORK/$CASE/db/profile-state.db"
export ORCA_BOT_DB="$WORK/$CASE/db/profile-state.db"
run_all demo/01 --repo "$P" --dry-run
assert_fallback '空文件 DB'

new_case 'db-non-sqlite'
mkdir -p "$WORK/$CASE/db"; printf 'not a sqlite database\n' >"$WORK/$CASE/db/profile-state.db"
export ORCA_BOT_DB="$WORK/$CASE/db/profile-state.db"
run_all demo/01 --repo "$P" --dry-run
assert_fallback '非 sqlite DB'

new_case 'db-missing-table'
mkdir -p "$WORK/$CASE/db"
python3 - "$WORK/$CASE/db/profile-state.db" <<'PY'
import sqlite3, sys
con = sqlite3.connect(sys.argv[1])
con.execute("CREATE TABLE unrelated (x TEXT)")
con.commit(); con.close()
PY
export ORCA_BOT_DB="$WORK/$CASE/db/profile-state.db"
run_all demo/01 --repo "$P" --dry-run
assert_fallback '缺表 DB'

new_case 'db-missing-domain'
make_bot_db "$WORK/$CASE/db/profile-state.db" '[{"name":"dev-butler","agent":"pi","launch":{"model":"open-design/x"}}]' otherDomain
export ORCA_BOT_DB="$WORK/$CASE/db/profile-state.db"
run_all demo/01 --repo "$P" --dry-run
assert_fallback '缺 domain DB'

new_case 'db-bad-json'
make_bot_db "$WORK/$CASE/db/profile-state.db" '{not json'
export ORCA_BOT_DB="$WORK/$CASE/db/profile-state.db"
run_all demo/01 --repo "$P" --dry-run
assert_fallback '坏 JSON payload'

new_case 'db-unreadable'
make_bot_db "$WORK/$CASE/db/profile-state.db" '[{"name":"dev-butler","agent":"pi","launch":{"model":"open-design/x"}}]'
chmod 000 "$WORK/$CASE/db/profile-state.db"
export ORCA_BOT_DB="$WORK/$CASE/db/profile-state.db"
run_all demo/01 --repo "$P" --dry-run
assert_fallback 'DB 不可读'

new_case 'python3-fails'
make_bot_db "$WORK/$CASE/db/profile-state.db" '[{"name":"dev-butler","agent":"pi","launch":{"model":"open-design/x"}}]'
export ORCA_BOT_DB="$WORK/$CASE/db/profile-state.db"
export NOTIFY_BIN="$WORK/$CASE/no-such-notify.sh"
mkdir -p "$WORK/$CASE/fakebin"
export FAKE_PY_REAL="$(command -v python3)"
export FAKE_PY_TARGET="$WORK/$CASE/db/profile-state.db"
cat >"$WORK/$CASE/fakebin/python3" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = "-" ] && [ "${2:-}" = "${FAKE_PY_TARGET:-}" ]; then
  echo "FAKE_PYTHON_BOOM" >&2
  exit 1
fi
exec "$FAKE_PY_REAL" "$@"
SH
chmod +x "$WORK/$CASE/fakebin/python3"
OLD_PATH="$PATH"; export PATH="$WORK/$CASE/fakebin:$PATH"
run_all demo/01 --repo "$P" --dry-run
PATH="$OLD_PATH"; export PATH
unset FAKE_PY_REAL FAKE_PY_TARGET
assert_fallback 'python3 失败'
hasnt 'FAKE_PYTHON_BOOM' 'python3 失败不打印 stderr'

new_case 'readonly-db'
DB="$WORK/$CASE/dbdir/profile-state.db"
make_bot_db "$DB" '[{"name":"dev-butler","agent":"pi","launch":{"model":"open-design/x"}}]'
export ORCA_BOT_DB="$DB"
DB_BEFORE="$(sha256_of "$DB")"
run_all demo/01 --repo "$P" --dry-run
expect_rc 0 '只读 dry-run 退出 0'
has 'worker: agent=pi (source=bot) model=open-design/x (source=bot)' '只读 dry-run 读到 bot 设置'
run_all demo/01 --repo "$P"
expect_rc 0 '只读真实派工退出 0'
has 'worker: agent=pi (source=bot) model=open-design/x (source=bot)' '只读真实派工读到 bot 设置'
[ "$(sha256_of "$DB")" = "$DB_BEFORE" ] && ok 'DB sha256 不变' || bad 'DB sha256 不变'
EXTRA="$(ls -A "$(dirname "$DB")" | grep -v '^profile-state\.db$' || true)"
[ -z "$EXTRA" ] && ok 'DB 目录无新增 -wal/-shm/-journal 等文件' || bad "DB 目录有新增文件：$EXTRA"

new_case 'auto-home-macos'
make_bot_db "$HOME/Library/Application Support/orca/profiles/local-default/profile-state.db" \
  '[{"name":"dev-butler","agent":"home-agent","launch":{"model":"home/model"}}]'
unset ORCA_BOT_DB
run_all demo/01 --repo "$P" --dry-run
expect_rc 0 '临时 HOME macOS 自动路径 dry-run 退出 0'
has 'worker: agent=home-agent (source=bot) model=home/model (source=bot)' '自动定位 HOME macOS profile-state.db'

new_case 'auto-profile'
BASE="$HOME/Library/Application Support/orca/profiles"
make_bot_db "$BASE/local-default/profile-state.db" '[{"name":"dev-butler","agent":"default-agent","launch":{"model":"default/model"}}]'
make_bot_db "$BASE/work/profile-state.db" '[{"name":"dev-butler","agent":"work-agent","launch":{"model":"work/model"}}]'
unset ORCA_BOT_DB
export ORCA_PROFILE=work
run_all demo/01 --repo "$P" --dry-run
expect_rc 0 'ORCA_PROFILE 自动路径 dry-run 退出 0'
has 'worker: agent=work-agent (source=bot) model=work/model (source=bot)' 'ORCA_PROFILE 读对应 profile DB'

new_case 'auto-data-dir'
make_bot_db "$HOME/Library/Application Support/orca/profiles/local-default/profile-state.db" \
  '[{"name":"dev-butler","agent":"home-agent","launch":{"model":"home/model"}}]'
make_bot_db "$WORK/$CASE/data/profiles/local-default/profile-state.db" \
  '[{"name":"dev-butler","agent":"data-agent","launch":{"model":"data/model"}}]'
unset ORCA_BOT_DB
export ORCA_DATA_DIR="$WORK/$CASE/data"
run_all demo/01 --repo "$P" --dry-run
expect_rc 0 'ORCA_DATA_DIR 自动路径 dry-run 退出 0'
has 'worker: agent=data-agent (source=bot) model=data/model (source=bot)' 'ORCA_DATA_DIR 覆盖数据根'

new_case 'bot-db-overrides-auto'
make_bot_db "$HOME/Library/Application Support/orca/profiles/local-default/profile-state.db" \
  '[{"name":"dev-butler","agent":"home-agent","launch":{"model":"home/model"}}]'
make_bot_db "$WORK/$CASE/data/profiles/local-default/profile-state.db" \
  '[{"name":"dev-butler","agent":"data-agent","launch":{"model":"data/model"}}]'
make_bot_db "$WORK/$CASE/explicit.db" '[{"name":"dev-butler","agent":"explicit-agent","launch":{"model":"explicit/model"}}]'
export ORCA_BOT_DB="$WORK/$CASE/explicit.db"
export ORCA_DATA_DIR="$WORK/$CASE/data"
run_all demo/01 --repo "$P" --dry-run
expect_rc 0 'ORCA_BOT_DB 优先 dry-run 退出 0'
has 'worker: agent=explicit-agent (source=bot) model=explicit/model (source=bot)' 'ORCA_BOT_DB 设置后只读它'

new_case 'db-path-special'
DB="$WORK/$CASE/db dir/profile#state.db"
make_bot_db "$DB" '[{"name":"dev-butler","agent":"space-agent","launch":{"model":"space/model"}}]'
export ORCA_BOT_DB="$DB"
run_all demo/01 --repo "$P" --dry-run
expect_rc 0 '含空格/# 的 DB 路径 dry-run 退出 0'
has 'worker: agent=space-agent (source=bot) model=space/model (source=bot)' '含空格/# 的 DB 路径正确转义'

printf '\n\033[1m结果：%d 通过，%d 失败\033[0m\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ] || { printf '%s\n' "$FAILED"; exit 1; }
