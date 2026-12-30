#!/usr/bin/env bash
# gate-a-shadow.sh 的自检：用临时 git 仓库 + 临时 bare remote 验证 ref 基线、漂移识别、switch-log。
#
# 不碰真实 acme-plugin / orca-bots 工作树：项目是临时仓库，HOME 指向临时目录，
# `orca` 只输出夹具 automation；不读生产 ~/.orca/bot-projects.md（item 92）。只有 pipeline CLI
# 需要真实检出，缺省按顺序取：PIPELINE_REPO → --pipeline-repo <dir> → PIPELINE_PLUGIN_DIR → 仓 sibling。
# 没有该检出时依赖 CLI 的用例明确 SKIP 并计数，不假绿。
#
# 用法：
#   ./scripts/tests/test-gate-a.sh                 # 跑全部用例
#   ./scripts/tests/test-gate-a.sh -v              # 额外打印每个用例的输出
#   ./scripts/tests/test-gate-a.sh --pipeline-repo /path/to/acme-plugin
#
# 退出码：0 全过（含 SKIP）；1 有失败。
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck disable=SC1091
. "$ROOT/scripts/tests/test_isolation_lib.sh"
PROD_HOME="$HOME"
GATE="$ROOT/scripts/gate-a-shadow.sh"
VERBOSE=0
PIPELINE_REPO="${PIPELINE_REPO:-}"
while [ $# -gt 0 ]; do
  case "$1" in
    --pipeline-repo) PIPELINE_REPO="${2:-}"; shift ;;
    -v) VERBOSE=1 ;;
    -h | --help)
      sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *) echo "未知参数：$1" >&2; exit 2 ;;
  esac
  shift
done

[ -f "$GATE" ] || { echo "找不到 $GATE" >&2; exit 2; }

# item 92：不读生产 ~/.orca/bot-projects.md；按 PIPELINE_REPO/PIPELINE_PLUGIN_DIR → 仓 sibling 找检出
if [ -z "$PIPELINE_REPO" ]; then
  for _cand in "${PIPELINE_PLUGIN_DIR:-}" "$ROOT/../acme-plugin" "$ROOT/../../acme-plugin"; do
    if [ -n "$_cand" ] && [ -f "$_cand/cli/pipeline.ts" ]; then
      PIPELINE_REPO="$(cd "$_cand" && pwd -P)"
      break
    fi
  done
  unset _cand
fi
HAVE_PIPELINE=0
[ -n "$PIPELINE_REPO" ] && [ -f "$PIPELINE_REPO/cli/pipeline.ts" ] && HAVE_PIPELINE=1

WORK="$(mktemp -d "${TMPDIR:-/tmp}/gate-a-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
export HOME="$WORK/home"
mkdir -p "$HOME"
case "$HOME" in "$WORK"/*) ;; *) echo "测试隔离失败：HOME 不在临时目录：$HOME" >&2; exit 2 ;; esac
PROD_BEFORE="$(prod_state_snapshot "$PROD_HOME")"

STUB_BIN="$WORK/bin"; mkdir -p "$STUB_BIN"
cat > "$STUB_BIN/orca" <<'STUB'
#!/usr/bin/env bash
if [ "${1:-}" != "automations" ] || [ "${2:-}" != "list" ] || [ "${3:-}" != "--json" ]; then
  echo "stub orca: unexpected args: $*" >&2
  exit 9
fi
cat "$STUB_AUTOMATIONS"
STUB
chmod +x "$STUB_BIN/orca"

# 夹具图：与 acme-plugin 当前 main 的 pipeline.yaml 一致（20 项检查的依据）。
FIXTURE="$WORK/pipeline.yaml"
cat > "$FIXTURE" <<'YAML'
version: 2
project: acme-plugin
off_graph: [hold, needs-decision]
shared: [ready-for-agent, changes-requested, needs-spec-rework]

nodes:
  - { id: spec, bot: spec-butler, trigger: human }
  - { id: dev, bot: dev-butler, working: in-progress }
  - { id: review, bot: review-butler }
  - { id: qa, bot: qa-butler }
  - { id: merge, bot: merge-butler }

edges:
  - { from: spec.pass, status: ready-for-agent, to: [dev] }
  - { from: dev.pass, status: in-review, to: [review] }
  - { from: dev.fail, status: ready-for-agent, to: [dev] }
  - { from: dev.spec, status: needs-spec-rework, to: [spec] }
  - { from: review.pass, status: review-approved, to: [qa] }
  - { from: review.fail, status: changes-requested, to: [dev] }
  - { from: review.spec, status: needs-spec-rework, to: [spec] }
  - { from: qa.pass, status: ready-to-merge, to: [merge] }
  - { from: qa.fail, status: changes-requested, to: [dev] }
  - { from: qa.spec, status: needs-spec-rework, to: [spec] }
  - { from: merge.pass, status: done, to: ["@done"] }
  - { from: merge.fail, status: changes-requested, to: [dev] }
YAML

PASS=0
FAIL=0
SKIP=0
FAILED_NAMES=""
CASE=""
OUT=""
ERRM=""
RC=0

ok() { PASS=$((PASS + 1)); printf '  \033[32m✓\033[0m %s\n' "$1"; }
bad() {
  FAIL=$((FAIL + 1))
  FAILED_NAMES="$FAILED_NAMES
  - $CASE: $1${2:+（$2）}"
  printf '  \033[31m✗\033[0m %s\n' "$1"
  [ -n "${2:-}" ] && printf '      %s\n' "$2"
}
skip() { SKIP=$((SKIP + 1)); printf '  \033[33m-\033[0m SKIP %s\n' "$1"; }
note() { printf '  \033[36m·\033[0m %s\n' "$1"; }
section() { printf '\n\033[1m%s\033[0m\n' "$1"; }

# 建一个临时项目：bare remote + 本地检出 + 假 HOME（注册表 / dev-precheck）+ 夹具 automation。
# 第二个参数是默认分支名（默认 main），给「origin/HEAD 缺失、按注册表 default_branch 兜底」用。
setup_repo() {
  CASE="$1"
  BRANCH="${2:-main}"
  BASE="$WORK/$CASE"
  rm -rf "$BASE"
  mkdir -p "$BASE"
  REMOTE="$BASE/remote.git"
  REPO="$BASE/repo"
  HOME_DIR="$BASE/home"
  case "$HOME_DIR" in "$WORK"/*) ;; *) echo "测试隔离失败：HOME_DIR 不在临时目录：$HOME_DIR" >&2; exit 2 ;; esac
  mkdir -p "$HOME_DIR/.orca/bin"

  git init -q --bare "$REMOTE"
  git clone -q "$REMOTE" "$REPO" 2>/dev/null || { printf 'git clone 失败\n' >&2; exit 9; }
  git -C "$REPO" config user.email test@example.com
  git -C "$REPO" config user.name "gate-a test"
  git -C "$REPO" checkout -q -b "$BRANCH"
  cp "$FIXTURE" "$REPO/pipeline.yaml"
  printf '# gate-a test\n' > "$REPO/README.md"
  git -C "$REPO" add -A
  git -C "$REPO" commit -q -m "init pipeline graph"
  printf 'second\n' >> "$REPO/README.md"
  git -C "$REPO" add -A
  git -C "$REPO" commit -q -m "second"
  git -C "$REPO" push -q -u origin "$BRANCH"
  git -C "$REPO" remote set-head origin "$BRANCH"

  cat > "$HOME_DIR/.orca/bot-projects.md" <<EOF
# gate-a 测试注册表

| slug | path | remote | default_branch |
|---|---|---|---|
| gate-test | $REPO | $REMOTE | $BRANCH |
EOF

  cat > "$HOME_DIR/.orca/bin/dev-precheck.sh" <<'EOF'
#!/usr/bin/env bash
"$SC" claim dev 'ready-for-agent|changes-requested' "$REPO"
EOF
  chmod +x "$HOME_DIR/.orca/bin/dev-precheck.sh"

  cat > "$BASE/automations.json" <<EOF
{"result":{"automations":[
  {"name": "Frontier 扫描 · gate-test", "precheck": {"command": "dev-precheck.sh \\"$REPO\\""}},
  {"name": "退回票分诊 · gate-test", "precheck": {"command": "scan-claim.sh claim spec needs-spec-rework \\"$REPO\\""}},
  {"name": "待评审扫描 · gate-test", "precheck": {"command": "scan-claim.sh claim review in-review \\"$REPO\\""}},
  {"name": "待验收扫描 · gate-test", "precheck": {"command": "scan-claim.sh claim qa review-approved \\"$REPO\\""}},
  {"name": "待合并扫描 · gate-test", "precheck": {"command": "scan-claim.sh claim merge ready-to-merge \\"$REPO\\""}}
]}}
EOF

  LOG="$REPO/.scratch/runtime-effective/switch-log.md"
  [ "$VERBOSE" = 1 ] && printf '\n--- %s（%s）---\n' "$CASE" "$REPO"
}

run_gate() {
  OUT="$(HOME="$HOME_DIR" PATH="$STUB_BIN:$PATH" STUB_AUTOMATIONS="$BASE/automations.json" \
    bash "$GATE" --slug gate-test "$@" 2>"$BASE/.stderr")"
  RC=$?
  ERRM="$(cat "$BASE/.stderr")"
  if [ "$VERBOSE" = 1 ]; then
    printf 'rc=%s\nSTDOUT:\n%s\nSTDERR:\n%s\n' "$RC" "$OUT" "$ERRM"
  fi
}

expect_rc() { if [ "$RC" = "$1" ]; then ok "$2（rc=${RC}）"; else bad "$2" "期望 rc=${1}，实际 rc=${RC}"; fi; }
expect_out() {
  if printf '%s' "$OUT" | grep -qE "$1"; then ok "$2"; else bad "$2" "stdout 没有 /$1/：$(printf '%s' "$OUT" | tr '\n' '|')"; fi
}
expect_err() {
  if printf '%s' "$ERRM" | grep -qE -- "$1"; then ok "$2"; else bad "$2" "stderr 没有 /$1/：$(printf '%s' "$ERRM" | tr '\n' '|')"; fi
}
switch_rows() {
  if [ -f "$LOG" ]; then grep -cE '\| gate-a \|' "$LOG" 2>/dev/null || true; else printf '0\n'; fi
}
expect_rows() {
  local got; got="$(switch_rows)"
  if [ "${got:-0}" = "$1" ]; then ok "$2（${1} 条）"; else bad "$2" "期望 $1 条，实际 ${got:-0} 条"; fi
}

printf 'gate-a-shadow 自检（临时仓库 + 桩）\n'
if [ "$HAVE_PIPELINE" = 1 ]; then
  printf 'pipeline CLI：%s\n' "$PIPELINE_REPO"
else
  printf 'pipeline CLI：缺失（依赖它的用例将 SKIP）\n'
fi

# ---------------------------------------------------------------------------
section '1. 正常路径：干净且等于 ref → 20/20，switch-log 记录 ref'
setup_repo normal
if [ "$HAVE_PIPELINE" = 1 ]; then
  run_gate --pipeline-repo "$PIPELINE_REPO"
  expect_rc 0 '正常路径退出 0'
  expect_out '全部 20 项一致' '检查条数与结果保持 20/20'
  if [ -f "$LOG" ]; then ok 'switch-log 已创建'; else bad 'switch-log 已创建' "$LOG 不存在"; fi
  HEAD_SHA="$(git -C "$REPO" rev-parse HEAD)"
  if grep -qF "$HEAD_SHA" "$LOG" 2>/dev/null; then ok 'switch-log 记录 ref commit'; else bad 'switch-log 记录 ref commit' "找不到 $HEAD_SHA"; fi
  if grep -qE '\| sha256:[0-9a-f]{64} \|' "$LOG" 2>/dev/null; then ok 'switch-log 记录 source_hash'; else bad 'switch-log 记录 source_hash' "$(cat "$LOG" 2>/dev/null)"; fi
  if grep -q '^# runtime-effective switch-log' "$LOG" 2>/dev/null; then ok 'switch-log 带表头'; else bad 'switch-log 带表头' '首行不是表头'; fi
  expect_rows 1 'switch-log 一条 gate-a 记录'
else
  skip '正常路径与 switch-log（缺少 pipeline CLI）'
fi

# ---------------------------------------------------------------------------
section '2. --json 结构不变'
setup_repo json
if [ "$HAVE_PIPELINE" = 1 ]; then
  run_gate --pipeline-repo "$PIPELINE_REPO" --json
  expect_rc 0 '--json 退出 0'
  printf '%s' "$OUT" > "$BASE/out.json"
  if python3 - "$(git -C "$REPO" rev-parse HEAD)" "$BASE/out.json" <<'PY'
import json, sys
doc = json.load(open(sys.argv[2], encoding='utf-8'))
sha = sys.argv[1]
assert {'slug', 'checks', 'ok'} <= set(doc), sorted(doc)
assert doc['slug'] == 'gate-test', doc['slug']
assert doc['ok'] is True, doc['ok']
assert isinstance(doc['checks'], list) and len(doc['checks']) == 20, len(doc.get('checks', []))
assert all({'kind', 'ok', 'title', 'detail'} <= set(c) and c['ok'] for c in doc['checks'])
assert doc.get('ref', {}).get('commit') == sha, doc.get('ref')
PY
  then ok 'slug / checks(20) / ok 契约保持，ref.commit 正确'; else bad '--json 契约' '字段或条数不符'; fi
  expect_rows 1 '--json 也写 switch-log'
else
  skip '--json 结构（缺少 pipeline CLI）'
fi

# ---------------------------------------------------------------------------
section '3. switch-log 被跟踪后再次运行不被当成脏工作树'
setup_repo log-tracked
if [ "$HAVE_PIPELINE" = 1 ]; then
  run_gate --pipeline-repo "$PIPELINE_REPO"
  expect_rc 0 '首次运行成功'
  git -C "$REPO" add .scratch/runtime-effective/switch-log.md
  git -C "$REPO" commit -q -m "commit switch-log"
  git -C "$REPO" push -q origin main
  expect_rows 1 '提交后仍是一条'
  run_gate --pipeline-repo "$PIPELINE_REPO"
  expect_rc 0 'switch-log 有改动不算脏'
  expect_out '全部 20 项一致' '第二次仍 20/20'
  expect_rows 2 'switch-log 追加第二条'
  # 真实小时场景：上一轮追加还没提交，下一轮的脏检查必须排除 switch-log。
  # 第二次之后不提交，第三次才会把 grep 排除逻辑压到承重位置。
  run_gate --pipeline-repo "$PIPELINE_REPO"
  expect_rc 0 '上一轮未提交的 switch-log 不算脏'
  expect_out '全部 20 项一致' '第三次仍 20/20'
  expect_rows 3 'switch-log 追加第三条'
else
  skip 'switch-log 跟踪后重跑（缺少 pipeline CLI）'
fi

# ---------------------------------------------------------------------------
section '4. 本地有未推 commit 被识别'
setup_repo unpushed
printf 'local only\n' >> "$REPO/README.md"
git -C "$REPO" add -A
git -C "$REPO" commit -q -m "local only"
run_gate
expect_rc 2 '未推 commit 退出 2'
expect_err '未推 commit' 'stderr 写明本地有未推 commit'
expect_rows 0 '失败不写 switch-log'
run_gate --json
expect_rc 2 '未推 commit + --json 退出 2'
if printf '%s' "$OUT" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["ok"] is False and "未推" in d["error"]' 2>/dev/null; then
  ok '--json 报告 ok=false 且给出原因'
else
  bad '--json 报告 ok=false 且给出原因' "$(printf '%s' "$OUT" | tr '\n' '|')"
fi

# ---------------------------------------------------------------------------
section '5. 脏工作树（tracked 改动）被识别'
setup_repo dirty
printf 'dirty\n' >> "$REPO/README.md"
run_gate
expect_rc 2 '脏工作树退出 2'
expect_err '脏工作树' 'stderr 写明脏工作树'
expect_rows 0 '失败不写 switch-log'

# ---------------------------------------------------------------------------
section '6. 工作树检出与 ref 不一致被识别'
setup_repo diverged
git -C "$REPO" checkout -q -B other HEAD~1
printf '\n# diverged graph\n' >> "$REPO/pipeline.yaml"
git -C "$REPO" add -A
git -C "$REPO" commit -q -m "other graph"
run_gate
expect_rc 2 '检出别的分支退出 2'
expect_err '不一致' 'stderr 写明检出与 ref 不一致'
expect_rows 0 '失败不写 switch-log'

# ---------------------------------------------------------------------------
section '7. 未跟踪文件不算脏（锁定口径）'
setup_repo untracked
printf 'scratch\n' > "$REPO/untracked.txt"
if [ "$HAVE_PIPELINE" = 1 ]; then
  run_gate --pipeline-repo "$PIPELINE_REPO"
  expect_rc 0 '未跟踪文件不影响结果'
  expect_out '全部 20 项一致' '仍 20/20'
else
  skip '未跟踪文件不算脏（缺少 pipeline CLI）'
fi

# ---------------------------------------------------------------------------
section '8. --ref 指向不存在的 ref 被拒绝'
setup_repo bad-ref
run_gate --ref no-such-ref
expect_rc 2 '坏 ref 退出 2'
expect_err 'ref 不存在' 'stderr 写明 ref 不存在'

# ---------------------------------------------------------------------------
section '9. 选项缺值或空值按用法错误拒绝，不回退默认 ref'
setup_repo missing-value
run_gate --ref
expect_rc 2 '--ref 缺值退出 2'
expect_err '--ref 需要一个非空值' 'stderr 写明 --ref 缺值'
run_gate --ref ""
expect_rc 2 '--ref 空值退出 2'
run_gate --slug
expect_rc 2 '--slug 缺值退出 2'
run_gate --pipeline-repo
expect_rc 2 '--pipeline-repo 缺值退出 2'

# ---------------------------------------------------------------------------
section '10. origin/HEAD 缺失时按注册表 default_branch 兜底'
setup_repo registry-default trunk
git -C "$REPO" remote set-head origin -d >/dev/null 2>&1
if git -C "$REPO" symbolic-ref --quiet refs/remotes/origin/HEAD >/dev/null 2>&1; then
  bad 'origin/HEAD 已移除' '仍能解析 origin/HEAD，兜底路径没被激活'
else
  ok 'origin/HEAD 已移除'
fi
if [ "$HAVE_PIPELINE" = 1 ]; then
  run_gate --pipeline-repo "$PIPELINE_REPO"
  expect_rc 0 '用注册表 default_branch 解析 ref'
  expect_out '全部 20 项一致' '仍 20/20'
  TRUNK_SHA="$(git -C "$REPO" rev-parse HEAD)"
  if grep -qF "$TRUNK_SHA" "$LOG" 2>/dev/null; then ok 'switch-log 记录 trunk 的 ref commit'; else bad 'switch-log 记录 trunk 的 ref commit' "找不到 $TRUNK_SHA"; fi
else
  skip '注册表 default_branch 兜底（缺少 pipeline CLI）'
fi

# ---------------------------------------------------------------------------
section '11. switch-log 写入失败时 --json 报 logged=false 并退出 2'
setup_repo log-fail
if [ "$HAVE_PIPELINE" = 1 ]; then
  mkdir -p "$REPO/.scratch"
  : > "$REPO/.scratch/runtime-effective"
  run_gate --pipeline-repo "$PIPELINE_REPO" --json
  expect_rc 2 '写 switch-log 失败退出 2'
  printf '%s' "$OUT" > "$BASE/out.json"
  if python3 - "$BASE/out.json" <<'PY'
import json, sys
doc = json.load(open(sys.argv[1], encoding='utf-8'))
assert doc.get('ok') is True, doc.get('ok')
assert doc.get('logged') is False, doc.get('logged')
PY
  then ok '--json 在写入之后打印且 logged=false'; else bad '--json 在写入之后打印且 logged=false' "$(printf '%s' "$OUT" | tr '\n' '|')"; fi
else
  skip 'switch-log 写入失败语义（缺少 pipeline CLI）'
fi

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

printf '\n\033[1m结果：%d 通过，%d 失败，%d 跳过\033[0m\n' "$PASS" "$FAIL" "$SKIP"
if [ "$FAIL" -gt 0 ]; then
  printf '%s\n' "$FAILED_NAMES"
  exit 1
fi
