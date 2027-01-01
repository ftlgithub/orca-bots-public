#!/usr/bin/env bash
# review-tier.sh 的自检（review-risk-tiering/01）：R0/R1/R2 定级顺序、敏感面、
# 返工与 risks、强制 R2、坏输入 fail-safe、测试文件排除、三种输入格式与 JSON 契约。
#
# 用法：./scripts/tests/test-review-tier.sh
# 退出码：0 全过；1 有失败。
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
RT="$ROOT/scripts/review-tier.sh"
[ -x "$RT" ] || { echo "找不到可执行的 $RT" >&2; exit 2; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/review-tier-test.XXXXXX")"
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
  OUT="$("$RT" "$@" 2>"$D/.stderr")"
  RC=$?
  ERR="$(cat "$D/.stderr")"
}

expect_rc() { if [ "$RC" = "$1" ]; then ok "$2（rc=${RC}）"; else bad "$2" "期望 rc=$1 实际 rc=${RC}；out=$(printf '%s' "$OUT" | tr '\n' '|') err=$(printf '%s' "$ERR" | tr '\n' '|')"; fi; }
expect_out() {
  if printf '%s' "$OUT" | grep -qE -- "$1"; then ok "$2"; else bad "$2" "输出里没有 /$1/：$(printf '%s' "$OUT" | tr '\n' '|')"; fi
}
json_assert() { # <python expr with d>
  if printf '%s' "$OUT" | python3 -c '
import json, sys
d = json.load(sys.stdin)
assert eval(sys.argv[1], {"d": d})
' "$1" 2>"$D/.jsonerr"; then ok "JSON 契约：$1"; else bad "JSON 契约：$1" "$(cat "$D/.jsonerr" 2>/dev/null) out=$(printf '%s' "$OUT" | tr '\n' '|')"; fi
}
write_ns() { # <file> <add> <del> <path> ...
  local f="$1"; shift
  : > "$f"
  while [ $# -ge 3 ]; do
    printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$f"
    shift 3
  done
}
write_ticket() { # <file> <status> <from> <to> [risks]
  cat > "$1" <<T
# 01: demo

**Status:** $2

## 交接

- 阶段：$3 → $4
- QA: smoke

## Worker Report

tests: test-review-tier.sh 全绿
tdd: 红→绿
design-delta: n/a
risks: ${5:-}
T
}

GOOD_TICKET="$WORK/good-ticket.md"
write_ticket "$GOOD_TICKET" in-review dev qa
GOOD_NS="$WORK/good.ns"
write_ns "$GOOD_NS" 1 0 src/a.ts

printf 'review-tier.sh 自检\n'

section '1. 用法与参数校验'
new_case 'usage'
run
expect_rc 2 '无参数 exit 2'
run --help
expect_rc 0 '--help exit 0'
expect_out 'review-tier.sh' '--help 打印用法（头注释）'
expect_out '默认 30 / 3' '--help 说明默认阈值 30 / 3'
run nope --numstat -
expect_rc 2 '未知子命令 exit 2'
write_ns "$D/ns" 1 0 src/a.ts
run classify --numstat "$D/ns" --bogus
expect_rc 2 '未知参数 exit 2'
run classify --numstat "$D/ns" --force R1
expect_rc 2 '--force 只接受 R2'
run classify --numstat "$D/ns" --force
expect_rc 2 '--force 缺值 exit 2'
run classify --numstat "$D/ns" --max-lines x
expect_rc 2 '坏 --max-lines exit 2'
run classify --numstat "$D/ns" --max-files -1
expect_rc 2 '坏 --max-files exit 2'
run classify --repo "$D" --base main
expect_rc 2 'git 模式缺 --head exit 2'
run classify --numstat "$D/ns" --diff-stat "$D/ns"
expect_rc 2 '--numstat 与 --diff-stat 同时给 exit 2'

section '2. R0：只有文档 / 测试 / fixture'
new_case 'r0-docs'
write_ns "$D/ns" 120 40 README.md 30 0 docs/design.md
run classify --ticket "$GOOD_TICKET" --numstat "$D/ns"
expect_rc 0 '仅文档正常定级 exit 0'
expect_out '^tier=R0$' '仅 *.md → R0'
expect_out '^exec_lines=0$' '可执行改动 0 行'
expect_out '^exec_files=0$' '可执行文件 0'
expect_out '^doc_files=2$' '文档文件 2'
expect_out '^non_test_files=0$' '文档不计入文件数上限'
expect_out '^non_test_lines=190$' '文档仍计入 non_test 行数'
expect_out '^reasons=$' 'R0 无命中理由'

new_case 'r0-tests-only'
write_ns "$D/ns" 100 0 test/a.test.ts 50 0 tests/b.ts 20 0 src/cross_spec.rb
run classify --ticket "$GOOD_TICKET" --numstat "$D/ns"
expect_out '^tier=R0$' '仅测试文件 → R0'
expect_out '^test_files=3$' '测试文件 3'
expect_out '^exec_lines=0$' '测试行数不计入可执行'
expect_out '^reasons=$' 'R0 无命中理由'

new_case 'r0-fixture'
write_ns "$D/ns" 10 5 fixtures/data.json
run classify --ticket "$GOOD_TICKET" --numstat "$D/ns"
expect_out '^tier=R0$' '仅 fixture → R0'
expect_out '^exec_lines=0$' 'fixture 不计可执行'
expect_out '^non_test_files=0$' 'fixture 不计入文件数上限'
expect_out '^non_test_lines=15$' 'fixture 计入 non_test 行数'

new_case 'r0-ticket-only'
write_ns "$D/ns" 30 20 .scratch/demo/issues/01.md 5 0 .scratch/demo/spec.md
run classify --ticket "$GOOD_TICKET" --numstat "$D/ns"
expect_out '^tier=R0$' '仅票面 → R0'
expect_out '^changed_files=2$' '票面计入 changed_files'
expect_out '^doc_files=0$' '票面不计 doc_files'
expect_out '^exec_files=0$' '票面不计 exec_files'
expect_out '^non_test_files=0$' '票面不计 non_test_files'
expect_out '^non_test_lines=0$' '票面不计 non_test_lines'
expect_out '^reasons=$' 'R0 无命中理由'

new_case 'r0-binary'
printf -- '-\t-\tassets/logo.png\n' > "$D/ns"
run classify --ticket "$GOOD_TICKET" --numstat "$D/ns"
expect_rc 0 '二进制行正常解析'
expect_out '^tier=R0$' '二进制 - - 按 0 行计 → R0'
expect_out '^exec_lines=0$' '二进制 0 行'
expect_out '^changed_files=1$' '仍统计 1 个改动文件'

section '3. R1 边界与阈值'
new_case 'r1-boundary'
write_ns "$D/ns" 20 10 src/a.ts 0 0 src/b.ts
run classify --ticket "$GOOD_TICKET" --numstat "$D/ns"
expect_rc 0 '边界内正常定级'
expect_out '^tier=R1$' '30 行 2 文件 → R1'
expect_out '^exec_lines=30$' '可执行 30 行'
expect_out '^non_test_lines=30$' '非测试 30 行'
expect_out '^non_test_files=2$' '非测试 2 文件'
expect_out '^reasons=$' 'R1 无命中理由'
expect_out '^rework=false$' '非返工'
expect_out '^risks=none$' 'risks 空视为无风险'

new_case 'r1-31-lines'
write_ns "$D/ns" 16 15 src/a.ts
run classify --ticket "$GOOD_TICKET" --numstat "$D/ns"
expect_out '^tier=R2$' '31 行 → R2'
expect_out 'non_test_lines_over\(max=30,actual=31\)' '理由写明行数超限'

new_case 'r1-3-files'
write_ns "$D/ns" 1 0 src/a.ts 1 0 src/b.ts 1 0 src/c.ts
run classify --ticket "$GOOD_TICKET" --numstat "$D/ns"
expect_out '^tier=R1$' '3 个代码文件 → R1（默认 MAX_FILES=3）'
expect_out '^non_test_files=3$' '代码文件 3'
expect_out '^reasons=$' 'R1 无命中理由'

new_case 'r2-4-files'
write_ns "$D/ns" 1 0 src/a.ts 1 0 src/b.ts 1 0 src/c.ts 1 0 src/d.ts
run classify --ticket "$GOOD_TICKET" --numstat "$D/ns"
expect_out '^tier=R2$' '4 个代码文件 → R2'
expect_out 'non_test_files_over\(max=3,actual=4\)' '理由写明文件数超限（默认 max=3）'
expect_out '^non_test_files=4$' '代码文件数 4'

new_case 'r1-30-lines-3-files'
write_ns "$D/ns" 10 0 src/a.ts 10 0 src/b.ts 10 0 src/c.ts
run classify --ticket "$GOOD_TICKET" --numstat "$D/ns"
expect_out '^tier=R1$' '30 行 3 代码文件 → R1'
expect_out '^reasons=$' 'R1 无命中理由'

new_case 'threshold-overrides'
write_ns "$D/ns" 5 0 src/a.ts
run classify --ticket "$GOOD_TICKET" --numstat "$D/ns" --max-lines 4
expect_out '^tier=R2$' '--max-lines 4 覆盖默认'
expect_out 'non_test_lines_over\(max=4,actual=5\)' '自定义行数阈值生效'
run classify --ticket "$GOOD_TICKET" --numstat "$D/ns" --max-lines 5
expect_out '^tier=R1$' '--max-lines 5 放行'
REVIEW_TIER_MAX_LINES=4 run classify --ticket "$GOOD_TICKET" --numstat "$D/ns"
expect_out '^tier=R2$' 'REVIEW_TIER_MAX_LINES=4 生效'
run classify --ticket "$GOOD_TICKET" --numstat "$D/ns" --max-files 0
expect_out '^tier=R2$' '--max-files 0 覆盖默认'
expect_out 'non_test_files_over\(max=0,actual=1\)' '自定义文件阈值生效'
REVIEW_TIER_MAX_FILES=0 run classify --ticket "$GOOD_TICKET" --numstat "$D/ns"
expect_out '^tier=R2$' 'REVIEW_TIER_MAX_FILES=0 生效'
write_ns "$D/ns" 1 0 src/a.ts 1 0 src/b.ts 1 0 src/c.ts
run classify --ticket "$GOOD_TICKET" --numstat "$D/ns" --max-files 2
expect_out '^tier=R2$' '--max-files 2 时 3 个代码文件 → R2'
expect_out 'non_test_files_over\(max=2,actual=3\)' '自定义文件阈值 2 生效'
REVIEW_TIER_MAX_FILES=2 run classify --ticket "$GOOD_TICKET" --numstat "$D/ns"
expect_out '^tier=R2$' 'REVIEW_TIER_MAX_FILES=2 时 3 个代码文件 → R2'

new_case 'docs-plus-code-r1'
write_ns "$D/ns" 2 0 docs/a.md 2 0 docs/b.md 2 0 docs/c.md 8 0 scripts/helper.sh
run classify --ticket "$GOOD_TICKET" --numstat "$D/ns"
expect_out '^tier=R1$' '3 文档 + 1 代码 14 行 → R1'
expect_out '^doc_files=3$' '文档文件 3'
expect_out '^exec_files=1$' '代码文件 1'
expect_out '^non_test_files=1$' 'non_test_files 只数代码文件'
expect_out '^non_test_lines=14$' '文档行数计入 non_test_lines'
expect_out '^reasons=$' 'R1 无命中理由'

new_case 'docs-plus-4-code-r2'
write_ns "$D/ns" 1 0 docs/a.md 1 0 docs/b.md 1 0 docs/c.md \
  1 0 src/a.ts 1 0 src/b.ts 1 0 src/c.ts 1 0 src/d.ts
run classify --ticket "$GOOD_TICKET" --numstat "$D/ns"
expect_out '^tier=R2$' '3 文档 + 4 代码 → R2'
expect_out 'non_test_files_over\(max=3,actual=4\)' '理由按代码文件数'
expect_out '^non_test_files=4$' 'non_test_files=4（不含文档）'

new_case 'doc-lines-count'
write_ns "$D/ns" 20 11 docs/big.md 1 0 src/a.ts
run classify --ticket "$GOOD_TICKET" --numstat "$D/ns"
expect_out '^tier=R2$' '1 文档 31 行 + 1 代码 1 行 → R2'
expect_out 'non_test_lines_over\(max=30,actual=32\)' '文档行数仍计入 non_test_lines'
expect_out '^non_test_files=1$' '文件数只数 1 个代码文件'

new_case 'ticket-lines-excluded'
write_ns "$D/ns" 50 0 .scratch/demo/issues/01.md 2 3 src/a.ts
run classify --ticket "$GOOD_TICKET" --numstat "$D/ns"
expect_out '^tier=R1$' '票面 50 行 + 1 代码 5 行 → R1'
expect_out '^non_test_lines=5$' '票面行数不计入 non_test_lines'
expect_out '^non_test_files=1$' '文件数只数代码文件'
expect_out '^changed_files=2$' '票面仅计入 changed_files'

new_case 'scratch-non-ticket-normal'
write_ns "$D/ns" 5 5 .scratch/demo/fixtures/data.json \
  3 0 .scratch/demo/proto/page.ts 4 0 .scratch/demo/design-notes.md
run classify --ticket "$GOOD_TICKET" --numstat "$D/ns"
expect_out '^tier=R1$' '.scratch 非票面路径正常评 → R1'
expect_out '^doc_files=1$' '.scratch 下普通文档计 doc_files'
expect_out '^exec_files=1$' '.scratch 下代码计 exec_files'
expect_out '^non_test_files=1$' 'fixture 与文档不计文件数'
expect_out '^non_test_lines=17$' 'fixture/文档/代码行数计入 non_test_lines'

new_case 'test-files-excluded'
write_ns "$D/ns" \
  100 0 test/x.ts \
  80 0 src/y.test.ts \
  40 0 src/z.spec.ts \
  30 0 test_a.py \
  20 0 b_test.go \
  10 0 c_spec.rb \
  3 2 src/real.ts
run classify --ticket "$GOOD_TICKET" --numstat "$D/ns"
expect_out '^tier=R1$' '测试文件不参与计数 → R1'
expect_out '^exec_lines=5$' '只累计非测试 3+2 行'
expect_out '^non_test_files=1$' '只计 1 个非测试文件'
expect_out '^test_files=6$' '统计 6 个测试文件'

section '4. 敏感面（任一命中即 R2）'
new_case 'sensitive-pipeline-scripts'
for p in scripts/ticket.sh scripts/predicates.sh scripts/plan-gate.sh scripts/dev-precheck.sh \
  scripts/dispatch-once.sh scripts/scan-claim.sh scripts/stall-watch.sh scripts/stall-notify.sh; do
  write_ns "$D/ns" 1 0 "$p"
  run classify --ticket "$GOOD_TICKET" --numstat "$D/ns"
  expect_out '^tier=R2$' "敏感脚本 ${p} → R2"
  expect_out "sensitive_path\\([^:]*:${p}\\)" "理由点名 ${p}"
done

new_case 'sensitive-public-bootstrap-scripts'
for p in scripts/bootstrap.sh scripts/init-global.sh scripts/init-project.sh scripts/preflight.sh \
  scripts/install-skills.sh scripts/sync-runtime.sh scripts/create-demo-project.sh; do
  write_ns "$D/ns" 1 0 "$p"
  run classify --ticket "$GOOD_TICKET" --numstat "$D/ns"
  expect_out '^tier=R2$' "公开部署/引导脚本 ${p} → R2"
  expect_out "sensitive_path\\(runtime-bootstrap:${p}\\)" "理由点名 runtime-bootstrap（${p}）"
done

new_case 'sensitive-runtime-bin'
write_ns "$D/ns" 1 0 '~/.orca/bin/custom-tool.sh'
run classify --ticket "$GOOD_TICKET" --numstat "$D/ns"
expect_out '^tier=R2$' '~/.orca/bin/ 下的路径 → R2'
expect_out 'sensitive_path\(runtime-bin:' '理由 runtime-bin'

new_case 'sensitive-watch-configs'
write_ns "$D/ns" 1 0 config/ticket-watch.conf
run classify --ticket "$GOOD_TICKET" --numstat "$D/ns"
expect_out '^tier=R2$' 'ticket-watch 配置 → R2'
expect_out 'ticket-watch-config' '理由点名 ticket-watch-config'
write_ns "$D/ns" 1 0 config/stall.conf
run classify --ticket "$GOOD_TICKET" --numstat "$D/ns"
expect_out '^tier=R2$' 'stall 配置 → R2'
expect_out 'stall-config' '理由点名 stall-config'

new_case 'sensitive-keywords'
for spec in \
  'db/migrations/001.sql:data-delete-migration' \
  'src/auth/login.ts:auth-secrets' \
  '.github/workflows/ci.yml:deps-build-ci' \
  'src/lock-manager.ts:lock-concurrency' \
  'package.json:deps-build-ci' \
  'src/http-client.ts:network' \
  'scripts/sha256-manifest.sh:cross-repo-sha' \
  'src/permissions.ts:auth-secrets' \
  'infra/Dockerfile:deps-build-ci'; do
  p="${spec%:*}"
  label="${spec##*:}"
  write_ns "$D/ns" 1 0 "$p"
  run classify --ticket "$GOOD_TICKET" --numstat "$D/ns"
  expect_out '^tier=R2$' "关键词面 ${p} → R2"
  expect_out "sensitive_path\\(${label}:" "理由标签 ${label}"
done

new_case 'sensitive-beats-r0'
write_ns "$D/ns" 5 0 docs/auth.md
run classify --ticket "$GOOD_TICKET" --numstat "$D/ns"
expect_out '^tier=R2$' '文档命中敏感面也升 R2（敏感面先于 R0）'

new_case 'explicit-sensitive-flags'
write_ns "$D/ns" 1 0 src/a.ts
run classify --ticket "$GOOD_TICKET" --numstat "$D/ns" --sensitive
expect_out '^tier=R2$' '--sensitive 显式升 R2'
expect_out 'sensitive_flagged\(--sensitive\)' '理由 sensitive_flagged'
write_ns "$D/ns" 1 0 secretdir/x.ts
run classify --ticket "$GOOD_TICKET" --numstat "$D/ns" --sensitive-path secretdir --sensitive-path other
expect_out '^tier=R2$' '--sensitive-path 命中 → R2'
expect_out 'sensitive_path\(extra:secretdir\)' '理由点名额外敏感路径'
write_ns "$D/ns" 1 0 src/a.ts
run classify --ticket "$GOOD_TICKET" --numstat "$D/ns" --sensitive-path secretdir
expect_out '^tier=R1$' '额外敏感路径未命中不升档'

section '5. 票面解析：Status / 交接方向 / risks'
new_case 'ticket-missing'
run classify --ticket "$D/no-such.md" --numstat "$GOOD_NS"
expect_rc 0 '票不存在不 exit 2（fail-safe）'
expect_out '^tier=R2$' '票不存在 → R2'
expect_out 'undecidable\(ticket_not_found' '理由写明票不存在'
expect_out '^status=$' 'status 为空'
expect_out '^risks=unknown$' 'risks 未知'

new_case 'ticket-no-status'
cat > "$D/t.md" <<'T'
# 01: demo

## 交接

- 阶段：dev → qa
T
run classify --ticket "$D/t.md" --numstat "$GOOD_NS"
expect_rc 0 '缺 Status 不 exit 2'
expect_out '^tier=R2$' '缺 **Status:** → R2（不可判定）'
expect_out 'undecidable\(ticket_status_missing\)' '理由写明缺 Status'

new_case 'ticket-rework'
write_ticket "$D/t.md" in-review qa dev
run classify --ticket "$D/t.md" --numstat "$GOOD_NS"
expect_out '^tier=R2$' '交接 qa → dev → R2'
expect_out '^rework=true$' 'rework=true'
expect_out 'rework\(handoff:qa->dev\)' '理由写明返工方向'

new_case 'ticket-rework-multi-arrow'
cat > "$D/t.md" <<'T'
# 03: demo

**Status:** in-review

## 交接

- 阶段：dev → review → qa → dev（qa 返工）
T
run classify --ticket "$D/t.md" --numstat "$GOOD_NS"
expect_out '^tier=R2$' '多箭头行里的 qa → dev → R2'
expect_out '^rework=true$' '多箭头 rework=true'
expect_out 'rework\(handoff:qa->dev\)' '理由写明返工方向'
if [ "$(printf '%s' "$OUT" | grep '^reasons=' | grep -o 'rework(handoff:qa->dev)' | wc -l | tr -d ' ')" = "1" ]; then
  ok '返工理由只记一次'
else
  bad '返工理由只记一次' "$(printf '%s' "$OUT" | tr '\n' '|')"
fi

new_case 'ticket-rework-multi-arrow-json'
cat > "$D/t.md" <<'T'
# 03: demo

**Status:** in-review

## 交接

- 阶段：dev → review → qa → dev（qa 返工）
T
run classify --ticket "$D/t.md" --numstat "$GOOD_NS" --json
expect_rc 0 '多箭头 --json 退出 0'
json_assert 'd["tier"] == "R2" and d["rework"] is True and "rework(handoff:qa->dev)" in d["reasons"]'

new_case 'ticket-rework-chain'
cat > "$D/t.md" <<'T'
# 03: demo

**Status:** in-review

## 交接

- 阶段：dev → qa → dev
T
run classify --ticket "$D/t.md" --numstat "$GOOD_NS"
expect_out '^tier=R2$' '链式 dev → qa → dev 的第二对相邻节点也算返工'
expect_out '^rework=true$' '链式 rework=true'

new_case 'ticket-handoff-no-false-positive'
cat > "$D/t.md" <<'T'
# 03: demo

**Status:** in-review

## 交接

- 阶段：dev → review → qa
- 说明：上一轮由 qa 提出、dev 已修
T
run classify --ticket "$D/t.md" --numstat "$GOOD_NS"
expect_out '^tier=R1$' '多箭头但无 qa → dev 不误判'
expect_out '^rework=false$' '不误判时 rework=false'

new_case 'ticket-status-changes-requested'
write_ticket "$D/t.md" changes-requested dev qa
run classify --ticket "$D/t.md" --numstat "$GOOD_NS"
expect_out '^tier=R2$' 'Status changes-requested → R2'
expect_out 'rework\(status:changes-requested\)' '理由写明 changes-requested 回流'

new_case 'risks-reported'
write_ticket "$D/t.md" in-review dev qa '需要手工核数据迁移'
run classify --ticket "$D/t.md" --numstat "$GOOD_NS"
expect_out '^tier=R2$' 'risks 非空 → R2'
expect_out '^risks=reported$' 'risks=reported'
expect_out 'worker_report_risks_reported' '理由写明自报风险'

new_case 'risks-forms'
for v in '' '无' 'none' 'N/A'; do
  write_ticket "$D/t.md" in-review dev qa "$v"
  run classify --ticket "$D/t.md" --numstat "$GOOD_NS"
  expect_out '^tier=R1$' "risks='${v}' 视为无风险"
  expect_out '^risks=none$' "risks='${v}' → none"
done

new_case 'no-worker-report'
cat > "$D/t.md" <<'T'
# 01: demo

**Status:** in-review

## 交接

- 阶段：dev → qa
T
run classify --ticket "$D/t.md" --numstat "$GOOD_NS"
expect_out '^tier=R1$' '无 Worker Report 视为未自报风险 → R1'
expect_out '^risks=none$' 'risks=none'

new_case 'ticket-readonly'
write_ticket "$D/t.md" in-review dev qa
BEFORE="$(shasum -a 256 "$D/t.md" | awk '{print $1}')"
run classify --ticket "$D/t.md" --numstat "$GOOD_NS"
AFTER="$(shasum -a 256 "$D/t.md" | awk '{print $1}')"
if [ "$BEFORE" = "$AFTER" ]; then ok '定级不改票面（sha256 一致）'; else bad '定级不改票面' "before=$BEFORE after=$AFTER"; fi

section '6. 强制 R2（逃生口）'
new_case 'force-flag'
write_ns "$D/ns" 1 0 src/a.ts
run classify --ticket "$GOOD_TICKET" --numstat "$D/ns" --force R2
expect_rc 0 '--force R2 正常退出 0'
expect_out '^tier=R2$' '--force R2 → R2'
expect_out '^forced=true$' 'forced=true'
expect_out 'force_R2\(--force\)' '理由 force_R2(--force)'

new_case 'force-env'
write_ns "$D/ns" 1 0 src/a.ts
REVIEW_TIER_FORCE=R2 run classify --ticket "$GOOD_TICKET" --numstat "$D/ns"
expect_out '^tier=R2$' 'REVIEW_TIER_FORCE=R2 → R2'
expect_out 'force_R2\(REVIEW_TIER_FORCE\)' '理由写明 env 强制'

new_case 'force-env-other-ignored'
write_ns "$D/ns" 1 0 src/a.ts
REVIEW_TIER_FORCE=R1 run classify --ticket "$GOOD_TICKET" --numstat "$D/ns"
expect_out '^tier=R1$' 'REVIEW_TIER_FORCE 只认 R2，其它值不生效'

new_case 'force-beats-r0'
write_ns "$D/ns" 50 0 README.md
run classify --ticket "$GOOD_TICKET" --numstat "$D/ns" --force R2
expect_out '^tier=R2$' '强制 R2 先于 R0'

section '7. 坏输入 fail-safe（一律 R2，不 exit 2）'
new_case 'bad-numstat'
printf 'oops\n' > "$D/bad"
run classify --ticket "$GOOD_TICKET" --numstat "$D/bad"
expect_rc 0 '坏 numstat 不 exit 2'
expect_out '^tier=R2$' '坏 numstat → R2'
expect_out 'undecidable\(numstat_parse_error' '理由写明 numstat 解析失败'

new_case 'bad-numstat-numbers'
printf '1\tx\tsrc/a.ts\n' > "$D/bad"
run classify --ticket "$GOOD_TICKET" --numstat "$D/bad"
expect_out '^tier=R2$' '坏数字 → R2'
expect_out 'undecidable\(numstat_parse_error' '理由写明解析失败'

new_case 'missing-numstat-file'
run classify --ticket "$GOOD_TICKET" --numstat "$D/nope.numstat"
expect_rc 0 'numstat 文件不存在不 exit 2'
expect_out '^tier=R2$' 'numstat 文件不存在 → R2'
expect_out 'undecidable\(numstat_not_found' '理由写明文件不存在'

new_case 'no-diff-input'
run classify --ticket "$GOOD_TICKET"
expect_rc 0 '缺 diff 输入不 exit 2'
expect_out '^tier=R2$' '缺 diff 输入 → R2'
expect_out 'undecidable\(no_diff_input\)' '理由写明没有 diff 输入'

new_case 'no-ticket'
write_ns "$D/ns" 1 0 src/a.ts
run classify --numstat "$D/ns"
expect_rc 0 '缺票面不 exit 2'
expect_out '^tier=R2$' '没有 --ticket → R2'
expect_out 'undecidable\(ticket_required\)' '理由写明缺票面'

new_case 'git-bad-rev'
run classify --ticket "$GOOD_TICKET" --repo "$D" --base main --head nope
expect_rc 0 'git diff 失败不 exit 2'
expect_out '^tier=R2$' 'git diff 失败 → R2'
expect_out 'undecidable\(git_diff_failed' '理由写明 git diff 失败'

section '8. 输入格式与 JSON 契约'
new_case 'diffstat'
cat > "$D/stat" <<'STAT'
 src/a.ts | 5 +++--
 test/a.test.ts | 100 ++++++++++++++++++++++
 2 files changed, 105 insertions(+), 0 deletions(-)
STAT
run classify --ticket "$GOOD_TICKET" --diff-stat "$D/stat"
expect_rc 0 'diff --stat 输入 exit 0'
expect_out '^tier=R1$' 'diff --stat → R1'
expect_out '^exec_lines=5$' 'diff --stat 非测试行数 5'
expect_out '^test_files=1$' 'diff --stat 排除测试文件'

new_case 'diffstat-truncated'
cat > "$D/stat" <<'STAT'
 .../scripts/ticket.sh | 3 +--
 src/a.ts             | 2 +-
 2 files changed, 3 insertions(+), 2 deletions(-)
STAT
run classify --ticket "$GOOD_TICKET" --diff-stat "$D/stat"
expect_rc 0 '截断 diff-stat 不 exit 2'
expect_out '^tier=R2$' '截断路径 → R2'
expect_out 'undecidable\(diffstat_truncated_path:\.\.\./scripts/ticket\.sh\)' '理由写明截断路径'
expect_out '^changed_files=1$' '截断行不进入文件统计'

new_case 'diffstat-truncated-mid'
cat > "$D/stat" <<'STAT'
 src/.../deep/file.ts | 4 ++--
 1 file changed, 2 insertions(+), 2 deletions(-)
STAT
run classify --ticket "$GOOD_TICKET" --diff-stat "$D/stat"
expect_out '^tier=R2$' '中段 .../ 截断 → R2'
expect_out 'undecidable\(diffstat_truncated_path:src/\.\.\./deep/file\.ts\)' '理由保留原始路径'
expect_out '^changed_files=0$' '截断行不进入文件统计'

new_case 'diffstat-rename'
cat > "$D/stat" <<'STAT'
 src/{old.ts => new.ts} | 4 ++--
 1 file changed, 2 insertions(+), 2 deletions(-)
STAT
run classify --ticket "$GOOD_TICKET" --diff-stat "$D/stat"
expect_rc 0 '重命名 diff-stat 不 exit 2'
expect_out '^tier=R2$' '无法还原全路径的重命名 → R2'
expect_out 'undecidable\(diffstat_rename_path:src/\{old\.ts => new\.ts\}\)' '理由写明重命名路径'
expect_out '^changed_files=0$' '重命名行不进入文件统计'

new_case 'stdin-numstat'
write_ns "$D/ns" 2 1 src/a.ts
OUT="$( "$RT" classify --ticket "$GOOD_TICKET" --numstat - <"$D/ns" 2>"$D/.stderr" )"; RC=$?
expect_rc 0 'stdin 输入 exit 0'
expect_out '^tier=R1$' 'stdin numstat → R1'
expect_out '^exec_lines=3$' 'stdin 行数 3'

new_case 'git-mode'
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
run classify --ticket "$GOOD_TICKET" --repo "$R" --base "$BASE_SHA" --head "$HEAD_SHA"
expect_rc 0 'git 模式 exit 0'
expect_out '^tier=R1$' 'git diff --numstat → R1'
expect_out '^source=git$' 'source=git'
expect_out '^exec_lines=3$' 'git 模式可执行行数 3'

new_case 'json-r1'
write_ns "$D/ns" 2 1 src/a.ts
run classify --ticket "$GOOD_TICKET" --numstat "$D/ns" --json
expect_rc 0 '--json 退出 0'
json_assert 'd["tier"] == "R1" and d["reasons"] == [] and d["reason"] == "ok"'
json_assert 'd["exec_lines"] == 3 and d["exec_files"] == 1 and d["non_test_lines"] == 3 and d["non_test_files"] == 1'
json_assert 'd["thresholds"] == {"max_lines": 30, "max_files": 3} and d["max_files"] == 3'
json_assert 'd["status"] == "in-review" and d["rework"] is False and d["risks"] == "none" and d["forced"] is False'

new_case 'json-r2'
write_ns "$D/ns" 16 15 src/a.ts
run classify --ticket "$GOOD_TICKET" --numstat "$D/ns" --json
expect_rc 0 'R2 也是成功退出 0'
json_assert 'd["tier"] == "R2" and any("non_test_lines_over" in r for r in d["reasons"])'
json_assert 'd["exec_lines"] == 31 and d["source"] == "numstat" and bool(d["ticket"])'

new_case 'json-sensitive'
write_ns "$D/ns" 1 0 scripts/ticket.sh
run classify --ticket "$GOOD_TICKET" --numstat "$D/ns" --json
json_assert 'd["tier"] == "R2" and any("pipeline-script" in r for r in d["reasons"]) and "pipeline-script" in d["sensitive"]'

section '9. 异常兜底（Python try/except + bash 兜底）'
new_case 'bash-fallback-python-fails'
mkdir -p "$D/bin"
cat > "$D/bin/python3" <<'S'
#!/usr/bin/env bash
exit 1
S
chmod +x "$D/bin/python3"
write_ns "$D/ns" 1 0 src/a.ts
OUT="$(PATH="$D/bin:$PATH" "$RT" classify --ticket "$GOOD_TICKET" --numstat "$D/ns" 2>"$D/.stderr")"; RC=$?
expect_rc 0 'python3 失败仍 exit 0'
expect_out '^tier=R2$' 'python3 失败 → R2'
expect_out '^reason=error\(python_failed\)$' '理由 error(python_failed)'
expect_out '^reasons=error\(python_failed\)$' 'reasons 同步'

new_case 'bash-fallback-python-garbage'
write_ns "$D/ns" 1 0 src/a.ts
mkdir -p "$D/bin"
cat > "$D/bin/python3" <<'S'
#!/usr/bin/env bash
printf 'oops, not a classification\n'
exit 0
S
chmod +x "$D/bin/python3"
OUT="$(PATH="$D/bin:$PATH" "$RT" classify --ticket "$GOOD_TICKET" --numstat "$D/ns" 2>"$D/.stderr")"; RC=$?
expect_rc 0 '无 tier= 输出仍 exit 0'
expect_out '^tier=R2$' '无 tier= 输出 → R2'
expect_out '^reason=error\(python_failed\)$' '理由 error(python_failed)'

new_case 'bash-fallback-python-garbage-json'
write_ns "$D/ns" 1 0 src/a.ts
mkdir -p "$D/bin"
cat > "$D/bin/python3" <<'S'
#!/usr/bin/env bash
printf '{"tier": "R2", "reason": "ok", "reasons": []\n'
exit 0
S
chmod +x "$D/bin/python3"
OUT="$(PATH="$D/bin:$PATH" "$RT" classify --ticket "$GOOD_TICKET" --numstat "$D/ns" --json 2>"$D/.stderr")"; RC=$?
expect_rc 0 '坏 JSON 输出仍 exit 0'
json_assert 'd["tier"] == "R2" and d["reason"] == "error(python_failed)" and d["reasons"] == ["error(python_failed)"]'

new_case 'embedded-python-exception'
write_ns "$D/ns" 1 0 src/a.ts
awk '/<<.PY./{f=1;next} f&&/^PY$/{exit} f' "$RT" > "$D/embed.py"
OUT="$(python3 "$D/embed.py" numstat "$D/ns" 0 "$GOOD_TICKET" '' '' 0 '' abc 2 '' numstat 2>"$D/.stderr")"; RC=$?
expect_rc 0 '内嵌 Python 未预期异常仍 exit 0'
expect_out '^tier=R2$' '异常 → R2'
expect_out '^reason=error\(ValueError:' '理由含异常类型'
if printf '%s' "$OUT" | grep -q 'Traceback'; then bad 'stdout 没有裸 traceback'; else ok 'stdout 没有裸 traceback'; fi

new_case 'embedded-python-exception-json'
write_ns "$D/ns" 1 0 src/a.ts
awk '/<<.PY./{f=1;next} f&&/^PY$/{exit} f' "$RT" > "$D/embed.py"
OUT="$(python3 "$D/embed.py" numstat "$D/ns" 1 "$GOOD_TICKET" '' '' 0 '' abc 2 '' numstat 2>"$D/.stderr")"; RC=$?
expect_rc 0 '内嵌 Python 异常 --json 仍 exit 0'
json_assert 'd["tier"] == "R2" and d["reason"].startswith("error(ValueError") and any(r.startswith("error(ValueError") for r in d["reasons"])'

printf '\n\033[1m结果：%d 通过，%d 失败\033[0m\n' "$PASS" "$FAIL"
if [ "$FAIL" -gt 0 ]; then
  printf '%s\n' "$FAILED_NAMES"
  exit 1
fi
