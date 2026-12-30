#!/usr/bin/env bash
# qa-tier.sh 的自检（item 93）：分档边界 / 测试文件排除 / 敏感面 / 票面与 iid /
# 视觉与 CI / full 触发 / 三种输入格式 / budget 计时与超时 / 日志。
#
# 用法：./scripts/tests/test-qa-tier.sh
# 退出码：0 全过；1 有失败。
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
QT="$ROOT/scripts/qa-tier.sh"
[ -x "$QT" ] || { echo "找不到可执行的 $QT" >&2; exit 2; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/qa-tier-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0
FAILED_NAMES=""
CASE=""
D=""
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

new_case() {
  CASE="$1"
  D="$WORK/$CASE"
  mkdir -p "$D"
  OUT=""
  ERR=""
  RC=0
  printf '\n--- %s ---\n' "$CASE"
}

run() {
  OUT="$("$QT" "$@" 2>"$D/.stderr")"
  RC=$?
  ERR="$(cat "$D/.stderr")"
}

expect_rc() { if [ "$RC" = "$1" ]; then ok "$2（rc=${RC}）"; else bad "$2" "期望 rc=$1 实际 rc=${RC}；out=$(printf '%s' "$OUT" | tr '\n' '|') err=$(printf '%s' "$ERR" | tr '\n' '|')"; fi; }
expect_out() {
  # herestring 而不是管道喂 grep -q：grep -q 命中即退出会让写端拿到 EPIPE，
  # pipefail 把整条管道判成 141，文本明明匹配也会走失败分支（并发负载下必现）。
  if grep -qE -- "$1" <<<"$OUT"; then ok "$2"; else bad "$2" "输出里没有 /$1/：$(printf '%s' "$OUT" | tr '\n' '|')"; fi
}
expect_no_out() {
  if grep -qE -- "$1" <<<"$OUT"; then bad "$2" "输出里不该有 /$1/：$(printf '%s' "$OUT" | tr '\n' '|')"; else ok "$2"; fi
}
expect_file() { # <file> <grep pattern> <desc>
  if grep -qE -- "$2" "$1" 2>/dev/null; then ok "$3"; else bad "$3" "文件 $1 没有 /$2/"; fi
}
write_ns() { # <file> <add> <del> <path> ...
  local f="$1"; shift
  : > "$f"
  while [ $# -ge 3 ]; do
    printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$f"
    shift 3
  done
}
write_ticket() { # <file> <surface> <mr-url> <qa-line>
  cat > "$1" <<T
# 01: demo

**Surface:** $2
**MR:** $3
**Status:** review-approved

## 交接
- 阶段：dev → qa
- QA: $4
T
}
json_assert() { # <python expr with d>
  if printf '%s' "$OUT" | python3 -c '
import json, sys
d = json.load(sys.stdin)
assert eval(sys.argv[1], {"d": d})
' "$1" 2>"$D/.jsonerr"; then ok "JSON 契约：$1"; else bad "JSON 契约：$1" "$(cat "$D/.jsonerr" 2>/dev/null) out=$(printf '%s' "$OUT" | tr '\n' '|')"; fi
}

printf 'qa-tier.sh 自检\n'

section '1. T0 边界：非测试文件 ≤30 行且 ≤2 文件'
new_case 't0-boundary-30-2'
write_ns "$D/ns" 20 10 src/a.ts 0 0 src/b.ts
run suggest --numstat "$D/ns" --review-suggest smoke --ci green --iid 11
expect_rc 0 '合法输入退出 0'
expect_out '^tier=T0$' '30 行 2 文件 → T0'
expect_out '^tier_label=smoke$' 'T0 label=smoke'
expect_out '^budget_seconds=300$' 'T0 预算 300s'
expect_out '^budget_tool_calls=15$' 'T0 工具调用预算 15'
expect_out '^non_test_lines=30$' '非测试行数 30'
expect_out '^non_test_files=2$' '非测试文件 2'
expect_out '^reason=ok$' 'T0 reason=ok'
expect_out '^reasons=$' 'T0 reasons 空'

new_case 't0-boundary-2files-only'
write_ns "$D/ns" 1 0 src/a.ts 1 0 src/b.ts
run suggest --numstat "$D/ns" --review-suggest smoke --ci green --iid 11 --json
expect_rc 0 'json 退出 0'
json_assert 'd["tier"] == "T0" and d["tier_label"] == "smoke" and d["budget_seconds"] == 300 and d["budget_tool_calls"] == 15'
json_assert 'd["non_test_lines"] == 2 and d["non_test_files"] == 2 and d["smoke_eligible"] is True and d["reasons"] == []'
json_assert 'd["thresholds"] == {"max_lines": 30, "max_files": 2, "budget_seconds": 300}'

new_case 't1-lines-over-31'
write_ns "$D/ns" 16 15 src/a.ts 0 0 src/b.ts
run suggest --numstat "$D/ns" --review-suggest smoke --ci green --iid 11
expect_rc 0 '超行数仍正常输出建议'
expect_out '^tier=T1$' '31 行 → T1'
expect_out 'non_test_lines_over\(max=30,actual=31\)' '理由写明行数超限'
expect_out '^smoke_eligible=false$' 'smoke_eligible=false'

new_case 't1-files-over-3'
write_ns "$D/ns" 1 0 src/a.ts 1 0 src/b.ts 1 0 src/c.ts
run suggest --numstat "$D/ns" --review-suggest smoke --ci green --iid 11
expect_out '^tier=T1$' '3 文件 → T1'
expect_out 'non_test_files_over\(max=2,actual=3\)' '理由写明文件数超限'
expect_out '^non_test_files=3$' '非测试文件 3'

new_case 'custom-thresholds'
write_ns "$D/ns" 5 0 src/a.ts
run suggest --numstat "$D/ns" --review-suggest smoke --ci green --iid 2 --max-lines 4 --max-files 1
expect_out '^tier=T1$' '--max-lines 覆盖阈值'
expect_out 'non_test_lines_over\(max=4,actual=5\)' '自定义行数阈值生效'
run suggest --numstat "$D/ns" --review-suggest smoke --ci green --iid 2 --max-lines 5 --max-files 0
expect_out '^tier=T1$' '--max-files 0 覆盖阈值'
expect_out 'non_test_files_over\(max=0,actual=1\)' '自定义文件阈值生效'

section '2. 测试文件不计入行数/文件数'
new_case 'test-files-excluded'
write_ns "$D/ns" \
  100 0 test/a.test.ts \
  80 0 tests/b.ts \
  70 0 src/__tests__/c.ts \
  60 0 spec/d_spec.rb \
  50 0 src/e.test.js \
  40 0 src/f.spec.ts \
  30 0 test_g.py \
  20 0 h_test.go \
  10 5 src/real.ts
run suggest --numstat "$D/ns" --review-suggest smoke --ci green --iid 12
expect_out '^tier=T0$' '测试文件全部排除 → T0'
expect_out '^non_test_lines=15$' '只累计非测试 10+5 行'
expect_out '^non_test_files=1$' '只计 1 个非测试文件'
expect_out '^test_files=8$' '统计测试文件 8 个'

new_case 'test-like-but-nontest'
write_ns "$D/ns" 16 15 src/contest.ts
run suggest --numstat "$D/ns" --review-suggest smoke --ci green --iid 12
expect_out '^non_test_files=1$' 'contest.ts 不是测试文件'
expect_out '^tier=T1$' '非测试 31 行 → T1'

section '3. 敏感面 / 依赖 / 显式标记'
new_case 'sensitive-auth'
write_ns "$D/ns" 2 0 src/auth/login.ts
run suggest --numstat "$D/ns" --review-suggest smoke --ci green --iid 1
expect_out '^tier=T1$' 'auth 路径 → T1'
expect_out 'sensitive_path\(auth/permission\)' '理由写明 auth/permission'

new_case 'sensitive-manifest'
write_ns "$D/ns" 1 0 package.json
run suggest --numstat "$D/ns" --review-suggest smoke --ci green --iid 1
expect_out '^tier=T1$' 'package.json → T1'
expect_out 'dependency_manifest' '理由写明 dependency_manifest'

new_case 'sensitive-ci-migration'
write_ns "$D/ns" 1 0 .github/workflows/ci.yml 1 0 db/migrations/001.sql
run suggest --numstat "$D/ns" --review-suggest smoke --ci green --iid 1
expect_out '^tier=T1$' 'CI/迁移路径 → T1'
expect_out 'sensitive_path\(infra/ci\)' '理由 infra/ci'
expect_out 'sensitive_path\(migration/schema\)' '理由 migration/schema'

new_case 'explicit-flags'
write_ns "$D/ns" 1 0 src/a.ts
run suggest --numstat "$D/ns" --review-suggest smoke --ci green --iid 1 --new-deps
expect_out '^tier=T1$' '--new-deps → T1'
expect_out 'new_deps' '理由 new_deps'
run suggest --numstat "$D/ns" --review-suggest smoke --ci green --iid 1 --sensitive
expect_out '^tier=T1$' '--sensitive → T1'
expect_out 'sensitive_flagged' '理由 sensitive_flagged'
write_ns "$D/ns-secret" 1 0 secretdir/x.ts
run suggest --numstat "$D/ns-secret" --review-suggest smoke --ci green --iid 1 --sensitive-path secretdir
expect_out '^tier=T1$' '额外 --sensitive-path 命中 → T1'
expect_out 'sensitive_path\(sensitive_path:secretdir\)' '理由带额外敏感路径'

section '4. 票面与 review 定档 / iid 抽样'
new_case 'ticket-smoke'
write_ns "$D/ns" 3 0 src/a.ts
write_ticket "$D/ticket.md" backend 'https://github.com/org/repo/pull/12' smoke
run suggest --numstat "$D/ns" --ticket "$D/ticket.md" --ci green
expect_out '^tier=T0$' '票面 - QA: smoke → T0'
expect_out '^review_suggest=smoke$' '解析票面 QA 建议'
expect_out '^iid=12$' '从票面 MR 解析 iid=12'

new_case 'ticket-full'
write_ns "$D/ns" 3 0 src/a.ts
write_ticket "$D/ticket.md" backend 'https://github.com/org/repo/pull/13' full
run suggest --numstat "$D/ns" --ticket "$D/ticket.md" --ci green
expect_out '^tier=T1$' '票面 - QA: full → T1'
expect_out 'review_suggest_not_smoke\(full\)' '理由写明 review full'

new_case 'no-review-suggest'
write_ns "$D/ns" 1 0 src/a.ts
run suggest --numstat "$D/ns" --ci green --iid 1
expect_out '^tier=T1$' '没有 smoke 建议 → T1（只升不降）'
expect_out 'review_suggest_not_smoke\(unknown\)' '理由 unknown'

new_case 'iid-sampling'
write_ns "$D/ns" 1 0 src/a.ts
run suggest --numstat "$D/ns" --review-suggest smoke --ci green --iid 10
expect_out '^tier=T1$' 'iid %10==0 → T1'
expect_out 'iid_sampling\(iid=10\)' '理由 iid_sampling'
run suggest --numstat "$D/ns" --review-suggest smoke --ci green --iid 11
expect_out '^tier=T0$' 'iid 11 → T0'

new_case 'ticket-iid-sampling'
write_ns "$D/ns" 1 0 src/a.ts
write_ticket "$D/ticket.md" backend 'https://github.com/org/repo/pull/20' smoke
run suggest --numstat "$D/ns" --ticket "$D/ticket.md" --ci green
expect_out '^tier=T1$' '票面 MR iid 20 → T1'
expect_out 'iid_sampling\(iid=20\)' '票面 iid 抽样理由'

section '5. 视觉与 CI'
new_case 'ui-surface'
write_ns "$D/ns" 1 0 src/button.ts
write_ticket "$D/ticket.md" ui 'https://github.com/org/repo/pull/14' smoke
run suggest --numstat "$D/ns" --ticket "$D/ticket.md" --ci green
expect_out '^tier=T1$' 'UI 面未声明纯文案 → T1'
expect_out 'ui_visual_unknown' '理由 ui_visual_unknown'
run suggest --numstat "$D/ns" --ticket "$D/ticket.md" --ci green --ui-copy-only
expect_out '^tier=T0$' '--ui-copy-only → 允许 T0'
run suggest --numstat "$D/ns" --ticket "$D/ticket.md" --ci green --visual-change
expect_out '^tier=T1$' '--visual-change → T1'
expect_out 'visual_change' '理由 visual_change'

new_case 'ci-gates'
write_ns "$D/ns" 1 0 src/a.ts
run suggest --numstat "$D/ns" --review-suggest smoke --ci red --iid 1
expect_out '^tier=T1$' 'CI red → T1'
expect_out 'ci_red' '理由 ci_red'
run suggest --numstat "$D/ns" --review-suggest smoke --iid 1
expect_out '^tier=T1$' 'CI 未知 → T1'
expect_out 'ci_unknown' '理由 ci_unknown'
run suggest --numstat "$D/ns" --review-suggest smoke --ci green --iid 1
expect_out '^tier=T0$' 'CI green → T0'

section '6. full 档触发'
new_case 'full-flags'
write_ns "$D/ns" 1 0 src/a.ts
for flag in --release --high-risk --exploratory --cross-browser; do
  run suggest --numstat "$D/ns" --review-suggest smoke --ci green --iid 1 "$flag"
  expect_out '^tier=full$' "$flag → full"
  expect_out '^tier_label=full$' "$flag label=full"
  expect_out '^budget_seconds=3600$' "$flag full 预算 3600s"
done
run suggest --numstat "$D/ns" --review-suggest smoke --ci green --iid 1 --release --json
json_assert 'd["tier"] == "full" and d["tier_label"] == "full" and "release_requested" in d["reasons"]'

section '7. 输入格式：diff --stat / stdin / git diff'
new_case 'diff-stat-input'
cat > "$D/stat" <<'STAT'
 src/a.ts | 20 ++++++++++----------
 test/a.test.ts | 100 ++++++++++++++++++++++
 2 files changed, 110 insertions(+), 10 deletions(-)
STAT
run suggest --diff-stat "$D/stat" --review-suggest smoke --ci green --iid 1
expect_out '^tier=T0$' 'diff --stat 解析 → T0'
expect_out '^non_test_lines=20$' 'diff --stat 非测试行数 20'
expect_out '^non_test_files=1$' 'diff --stat 非测试文件 1'
expect_out '^test_files=1$' 'diff --stat 排除测试文件'

new_case 'numstat-stdin'
write_ns "$D/ns" 2 1 src/a.ts
OUT="$( "$QT" suggest --numstat - --review-suggest smoke --ci green --iid 1 <"$D/ns" 2>"$D/.stderr" )"; RC=$?
expect_rc 0 'stdin 输入退出 0'
expect_out '^tier=T0$' 'stdin numstat → T0'
expect_out '^non_test_lines=3$' 'stdin 行数 3'

new_case 'git-diff-input'
R="$D/repo"
git init -q "$R"
git -C "$R" config user.email test@example.com
git -C "$R" config user.name test
git -C "$R" config commit.gpgsign false
printf 'base\n' > "$R/README.md"
git -C "$R" add README.md
git -C "$R" commit -qm base
BASE_SHA="$(git -C "$R" rev-parse HEAD)"
mkdir -p "$R/src" "$R/test"
printf 'one\ntwo\nthree\n' > "$R/src/a.ts"
printf 'x\n' > "$R/test/a.test.ts"
git -C "$R" add -A
git -C "$R" commit -qm head
HEAD_SHA="$(git -C "$R" rev-parse HEAD)"
run suggest --repo "$R" --base "$BASE_SHA" --head "$HEAD_SHA" --review-suggest smoke --ci green --iid 1
expect_rc 0 'git 模式退出 0'
expect_out '^tier=T0$' 'git diff --numstat → T0'
expect_out '^non_test_lines=3$' 'git 模式非测试行数 3'
expect_out '^non_test_files=1$' 'git 模式非测试文件 1'
expect_out '^test_files=1$' 'git 模式测试文件 1'

section '8. budget 计时器：未超时/超时/升档/JSON/日志'
new_case 'budget-t0'
run budget --started-at 1000 --tier T0 --now 1299
expect_rc 0 'T0 299s 未超时 exit 0'
expect_out '^tier=T0$' 'timer tier=T0'
expect_out '^elapsed_seconds=299$' 'elapsed_seconds=299'
expect_out '^budget_seconds=300$' 'budget_seconds=300'
expect_out '^remaining_seconds=1$' 'remaining_seconds=1'
expect_out '^exceeded=false$' 'exceeded=false'
expect_out '^action=continue$' 'action=continue'
expect_out '^upgrade_to=$' '未超时不升档'

run budget --started-at 1000 --tier T0 --now 1300
expect_rc 1 'T0 300s 超时 exit 1'
expect_out '^elapsed_seconds=300$' 'elapsed_seconds=300'
expect_out '^remaining_seconds=0$' 'remaining_seconds=0'
expect_out '^exceeded=true$' 'exceeded=true'
expect_out '^action=upgrade$' 'action=upgrade'
expect_out '^upgrade_to=T1$' 'T0 超时升 T1'

new_case 'budget-t1-full'
run budget --started-at 1000 --tier T1 --now 2799
expect_rc 0 'T1 1799s 未超时'
expect_out '^remaining_seconds=1$' 'T1 剩余 1'
run budget --started-at 1000 --tier T1 --now 2800
expect_rc 1 'T1 1800s 超时'
expect_out '^action=upgrade$' 'T1 action=upgrade'
expect_out '^upgrade_to=full$' 'T1 超时升 full'
run budget --started-at 1000 --tier full --now 4600
expect_rc 1 'full 3600s 超时'
expect_out '^action=finish$' 'full 超时 action=finish'
expect_out '^upgrade_to=full$' 'full 已是最高档'

new_case 'budget-signal-json-log'
run budget --started-at 1000 --tier T0 --now 1300 --json
expect_rc 1 'json 超时 exit 1'
json_assert 'd["tier"] == "T0" and d["elapsed_seconds"] == 300 and d["budget_seconds"] == 300 and d["remaining_seconds"] == 0 and d["exceeded"] is True and d["action"] == "upgrade" and d["upgrade_to"] == "T1"'
run budget --started-at 1000 --tier T0 --now 1300 --log "$D/timer.log" --label 'ticket 01'
expect_rc 1 '带日志超时 exit 1'
expect_file "$D/timer.log" 'label=ticket 01 tier=T0 started_at=1000 now=1300 elapsed_seconds=300 budget_seconds=300 remaining_seconds=0 exceeded=true action=upgrade upgrade_to=T1' '日志写入计时记录（不写 Status）'
run budget --started-at 1000 --tier T0 --now 1400 --log "$D/timer.log"
expect_rc 1 '第二次超时仍退出 1'
if [ "$(wc -l < "$D/timer.log" | tr -d ' ')" = 2 ]; then ok '日志追加第二行'; else bad '日志追加第二行' "$(cat "$D/timer.log")"; fi

new_case 'budget-overrides'
run budget --started-at 100 --tier T0 --now 159 --budget-seconds 60
expect_rc 0 '--budget-seconds 60：59s 未超'
expect_out '^budget_seconds=60$' '自定义预算 60 生效'
run budget --started-at 100 --tier T0 --now 160 --budget-seconds 60
expect_rc 1 '--budget-seconds 60：60s 超时'
QA_TIER_T0_BUDGET_SECONDS=120 run budget --started-at 100 --tier T0 --now 220
expect_rc 1 'QA_TIER_T0_BUDGET_SECONDS=120 生效'
expect_out '^budget_seconds=120$' 'env 预算覆盖默认 300'

section '9. 用法/输入错误 exit 2'
new_case 'usage-errors'
run suggest
expect_rc 2 'suggest 缺输入 exit 2'
write_ns "$D/ns" 1 0 src/a.ts
run suggest --numstat "$D/ns" --diff-stat "$D/ns"
expect_rc 2 '同时给 numstat 与 diff-stat exit 2'
run suggest --numstat "$D/no-such" --review-suggest smoke
expect_rc 2 'numstat 文件不存在 exit 2'
printf 'bad line\n' > "$D/bad"
run suggest --numstat "$D/bad" --review-suggest smoke
expect_rc 2 'numstat 格式非法 exit 2'
run suggest --numstat "$D/ns" --ci maybe
expect_rc 2 '非法 --ci 值 exit 2'
run suggest --numstat "$D/ns" --ticket "$D/no-ticket.md"
expect_rc 2 '票文件不存在 exit 2'
run budget --tier T0 --now 1
expect_rc 2 'budget 缺 --started-at exit 2'
run budget --started-at abc --tier T0
expect_rc 2 'budget 非数字 started-at exit 2'
run budget --started-at 1 --tier T9
expect_rc 2 'budget 非法 tier exit 2'
run budget --started-at 1 --tier T0 --now x
expect_rc 2 'budget 非数字 now exit 2'

printf '\n\033[1m结果：%d 通过，%d 失败\033[0m\n' "$PASS" "$FAIL"
if [ "$FAIL" -gt 0 ]; then
  printf '%s\n' "$FAILED_NAMES"
  exit 1
fi
