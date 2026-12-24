#!/usr/bin/env bash
# notify.sh 的自检：标记写入、去重节奏、failure 优先、双 Bot 同 tick、原子写、清/删。
#
# 用临时目录 + RUNTIME_NOW 注入时间，不碰真实 ~/.orca/runtime，也不碰任何项目。
#
# 用法：./scripts/tests/test-notify.sh
# 退出码：0 全过；1 有失败。
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
NOTIFY="$ROOT/scripts/notify.sh"
[ -f "$NOTIFY" ] || { echo "找不到 $NOTIFY" >&2; exit 2; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/notify-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0
FAILED_NAMES=""
CASE=""
P=""
STATE=""
OUT=""
RC=0
T0=1700000000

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
  local d="$WORK/$CASE"
  P="$d/proj"
  STATE="$d/state"
  mkdir -p "$P/.scratch/demo/issues"
  export NOTIFY_STATE_DIR="$STATE" RUNTIME_NOW="$T0"
  unset EFFECTIVE_STATE_DIR
  printf '\n--- %s ---\n' "$CASE"
}

run() { OUT="$(bash "$NOTIFY" "$@" 2>&1)"; RC=$?; }

marker() { printf '%s/pending/%s.%s.json' "$STATE" "$1" "$2"; }

expect_rc() {
  if [ "$RC" = "$1" ]; then ok "$2（rc=${RC}）"; else bad "$2" "期望 rc=$1 实际 rc=${RC}，输出：$(printf '%s' "$OUT" | tr '\n' '|')"; fi
}

expect_out() {
  if printf '%s' "$OUT" | grep -qE "$1"; then ok "$2"; else bad "$2" "输出里没有 /$1/：$(printf '%s' "$OUT" | tr '\n' '|')"; fi
}

expect_marker() { # node kind desc
  if [ -f "$(marker "$1" "$2")" ]; then ok "$3"; else bad "$3" "标记不存在：$(marker "$1" "$2")"; fi
}

expect_no_marker() {
  if [ ! -f "$(marker "$1" "$2")" ]; then ok "$3"; else bad "$3" "标记仍在：$(marker "$1" "$2")"; fi
}

expect_field() { # node kind field expected desc
  local got
  got="$(python3 - "$(marker "$1" "$2")" "$3" <<'PY'
import json
import sys
try:
    with open(sys.argv[1], encoding="utf-8") as handle:
        data = json.load(handle)
except Exception:
    print("<missing>")
    raise SystemExit(0)
value = data.get(sys.argv[2], "<missing>") if isinstance(data, dict) else "<missing>"
print(json.dumps(value, ensure_ascii=False) if isinstance(value, (dict, list)) else value)
PY
)"
  if [ "$got" = "$4" ]; then ok "$5"; else bad "$5" "期望 $3=$4 实际 $got"; fi
}

expect_state() { # expr desc  （rows = notify.json entries 的值列表）
  if python3 - "$STATE/notify.json" "$1" <<'PY'
import json
import sys
try:
    with open(sys.argv[1], encoding="utf-8") as handle:
        doc = json.load(handle)
except Exception:
    raise SystemExit(1)
entries = doc.get("entries") if isinstance(doc, dict) else None
if not isinstance(entries, dict):
    raise SystemExit(1)
rows = list(entries.values())
try:
    good = bool(eval(sys.argv[2], {"rows": rows, "entries": entries}))
except Exception:
    good = False
raise SystemExit(0 if good else 1)
PY
  then ok "$2"; else bad "$2" "notify.json 断言失败：$1"; fi
}

pending() { run pending --project "$P" "$@"; }

printf 'notify.sh 自检（临时状态目录 + 注入时间）\n'

# ---------------------------------------------------------------------------
section '1. 首次立即写标记，标记按 project+node+kind 分文件'

new_case 'first-immediate'
pending --node merge --kind manual --ticket 06-x --status ready-to-merge --mr "https://example/mr/1"
expect_rc 0 '首次到期：写标记'
expect_out '^PENDING kind=manual node=merge' '打印 PENDING 行'
expect_marker merge manual '标记落在 merge.manual.json'
expect_field merge manual kind manual 'kind 记对了'
expect_field merge manual node merge 'node 记对了'
expect_field merge manual ticket 06-x 'ticket 记对了'
expect_field merge manual status ready-to-merge 'status 记对了'
expect_field merge manual mr "https://example/mr/1" 'mr 记对了'
expect_field merge manual project_slug proj '记了项目 slug'
if ls "$STATE"/pending/.*.tmp.* >/dev/null 2>&1; then
  bad '原子写不留 tmp 文件' "残留：$(ls "$STATE"/pending/.*.tmp.* 2>/dev/null | tr '\n' ' ')"
else
  ok '原子写不留 tmp 文件'
fi

new_case 'payload-text-and-json'
pending --node qa --kind manual --ticket 01-a --status review-approved --payload '就是一段文本'
expect_field qa manual payload '就是一段文本' '文本 payload 原样存'
rm -f "$(marker qa manual)"
pending --node qa --kind manual --ticket 01-a --status review-approved --payload '{"mr":3,"why":"等待验收"}'
expect_field qa manual payload '{"mr": 3, "why": "等待验收"}' 'JSON payload 解析后存'

# ---------------------------------------------------------------------------
section '2. manual：首次立即 → 24 小时 → 之后每天最多一次'

new_case 'manual-cadence'
pending --node merge --kind manual --ticket 06-x --status ready-to-merge
expect_rc 0 'T0 首次提醒'
run clear --project "$P" --node merge
expect_rc 0 'run 清掉标记'
expect_out 'CLEARED 1' '清掉一条'
expect_no_marker merge manual '标记被删'
RUNTIME_NOW=$((T0 + 86399))
pending --node merge --kind manual --ticket 06-x --status ready-to-merge
expect_rc 1 '距上次 23:59:59 不提醒'
expect_out 'NOT-DUE' '打印 NOT-DUE'
RUNTIME_NOW=$((T0 + 86400))
pending --node merge --kind manual --ticket 06-x --status ready-to-merge
expect_rc 0 '满 24 小时再提醒'
run clear --project "$P" --node merge
expect_state 'len(rows) == 1 and rows[0]["count"] == 2 and rows[0]["first"] == 1700000000 and rows[0]["last"] == 1700086400' '记了 first / last / count'
RUNTIME_NOW=$((T0 + 86400 + 3600))
pending --node merge --kind manual --ticket 06-x --status ready-to-merge
expect_rc 1 '第二次提醒后 1 小时不重复'
RUNTIME_NOW=$((T0 + 86400 + 86400))
pending --node merge --kind manual --ticket 06-x --status ready-to-merge
expect_rc 0 '之后每天最多一次'

new_case 'manual-per-ticket'
pending --node merge --kind manual --ticket 06-x --status ready-to-merge
run clear --project "$P" --node merge
pending --node merge --kind manual --ticket 05-y --status ready-to-merge
expect_rc 0 '另一张票有自己的提醒节奏'

# ---------------------------------------------------------------------------
section '3. failure：按 project+node 去重，1 小时内最多一条'

new_case 'failure-hourly'
RUNTIME_NOW=$T0
pending --node dev --kind failure --reason '读取生效图失败'
expect_rc 0 '首次读失败：写标记'
expect_field dev failure kind failure 'kind=failure'
expect_field dev failure reason '读取生效图失败' 'reason 记下了'
expect_field dev failure ticket '' 'failure 不按票去重'
run clear --project "$P" --node dev
expect_rc 0 'run 清掉 failure 标记'
RUNTIME_NOW=$((T0 + 3599))
pending --node dev --kind failure --reason '又失败'
expect_rc 1 '59:59 内不重复告警'
RUNTIME_NOW=$((T0 + 3600))
pending --node dev --kind failure --reason '又失败' --ticket 07-z --status in-review
expect_rc 0 '满 1 小时再告警'
expect_field dev failure ticket '' '换票也仍按 project+node 去重'
run clear --project "$P" --node dev
expect_state 'len(rows) == 1 and rows[0]["count"] == 2' '两次告警记在同一条 entry'

# ---------------------------------------------------------------------------
section '4. failure 优先于 manual；两个 Bot 同 tick 各自 pending 不丢'

new_case 'failure-first'
pending --node merge --kind manual --ticket 06-x --status ready-to-merge
pending --node merge --kind failure --reason '读取生效图失败'
run list --project "$P" --node merge
expect_rc 0 'list 有输出'
KINDS="$(printf '%s\n' "$OUT" | python3 -c 'import json,sys; print(",".join(json.loads(l)["kind"] for l in sys.stdin if l.strip()))')"
if [ "$KINDS" = "failure,manual" ]; then ok 'failure 排在 manual 前'; else bad 'failure 排在 manual 前' "实际顺序：$KINDS"; fi
run list --project "$P" --node qa
expect_rc 1 '别的节点没有标记：list 退出 1'

new_case 'two-bots-same-tick'
RUNTIME_NOW=$T0
bash "$NOTIFY" pending --project "$P" --node merge --kind manual --ticket 06-x --status ready-to-merge >"$WORK/m1.out" 2>&1 &
ONE=$!
bash "$NOTIFY" pending --project "$P" --node qa --kind manual --ticket 05-y --status review-approved >"$WORK/m2.out" 2>&1 &
TWO=$!
wait "$ONE" || true
wait "$TWO" || true
if grep -q '^PENDING' "$WORK/m1.out"; then ok 'merge 在自己的 tick 写了标记'; else bad 'merge 在自己的 tick 写了标记' "$(cat "$WORK/m1.out")"; fi
if grep -q '^PENDING' "$WORK/m2.out"; then ok 'qa 在自己的 tick 写了标记'; else bad 'qa 在自己的 tick 写了标记' "$(cat "$WORK/m2.out")"; fi
expect_marker merge manual 'merge 标记在'
expect_marker qa manual 'qa 标记在（没被覆盖）'
bash "$NOTIFY" clear --project "$P" --node merge >/dev/null 2>&1 &
THREE=$!
bash "$NOTIFY" clear --project "$P" --node qa >/dev/null 2>&1 &
FOUR=$!
wait "$THREE" || true
wait "$FOUR" || true
expect_state 'len(rows) == 2' '并发 clear 两条都记进了 notify.json'

# ---------------------------------------------------------------------------
section '5. clear / drop / list 的边界'

new_case 'clear-idempotent'
pending --node merge --kind manual --ticket 06-x --status ready-to-merge
run clear --project "$P" --node merge
expect_rc 0 '清标记成功'
run clear --project "$P" --node merge
expect_rc 0 '再清一次不报错'
expect_out 'CLEARED 0' '第二次清 0 条'

new_case 'drop-does-not-record'
pending --node merge --kind manual --ticket 06-x --status ready-to-merge
run drop --project "$P" --node merge --kind manual
expect_rc 0 'drop 成功'
expect_out 'CLEARED 1' 'drop 删掉了标记'
expect_no_marker merge manual '标记没了'
if [ -f "$STATE/notify.json" ]; then bad 'drop 不写已通知时间' 'notify.json 不该存在'; else ok 'drop 不写已通知时间'; fi
pending --node merge --kind manual --ticket 06-x --status ready-to-merge
expect_rc 0 'drop 之后仍是首次提醒'

new_case 'clear-kind-scope'
pending --node merge --kind manual --ticket 06-x --status ready-to-merge
pending --node merge --kind failure --reason '读失败'
run clear --project "$P" --node merge --kind manual
expect_no_marker merge manual '只清 manual'
expect_marker merge failure 'failure 标记保留'
run list --project "$P"
expect_rc 0 'list 仍能看到 failure'
expect_out '"kind": "failure"' 'list 输出 JSON'

new_case 'no-state'
run list --project "$P"
expect_rc 1 '没有状态目录：list 退出 1'
if [ -z "$OUT" ]; then ok '没有状态目录：list 不输出'; else bad '没有状态目录：list 不输出' "$OUT"; fi
run clear --project "$P" --node merge
expect_rc 0 '没有状态目录：clear 也不报错'
expect_out 'CLEARED 0' 'clear 打印 0'

new_case 'usage-errors'
run pending --project "$P" --node merge
expect_rc 2 '缺 --kind：用法错误'
run pending --project "$P" --node merge --kind sometimes
expect_rc 2 '非法 --kind：用法错误'
run pending --project "$P" --node ../etc --kind manual
expect_rc 2 '节点名带路径：拒绝'
run pending --project "$WORK/nope" --node merge --kind manual
expect_rc 2 '项目不存在：用法错误'
RUNTIME_NOW=abc
run pending --project "$P" --node merge --kind manual
expect_rc 2 'RUNTIME_NOW 非整数：拒绝'
export RUNTIME_NOW="$T0"

# ---------------------------------------------------------------------------
section '6. 通知闸门 gate：只读、不误清标记；notify 放行 / scan 挡'

new_case 'gate-readonly'
pending --node merge --kind manual --ticket 06-x --status ready-to-merge
BEFORE_SHA="$(shasum -a 256 "$(marker merge manual)" | awk '{print $1}')"
run gate --project "$P" --node merge --mode notify
expect_rc 0 '有 pending：notify 模式放行通知 run'
expect_out '^GATE-PENDING node=merge pending=1' '输出 GATE-PENDING'
expect_out '^PENDING kind=manual node=merge ticket=06-x' '列出 marker 摘要'
run gate --project "$P" --node merge --mode scan
expect_rc 1 '有 pending：scan 模式挡住 SCAN'
expect_out '^GATE-BLOCK node=merge pending=1' '输出 GATE-BLOCK'
expect_marker merge manual '两次 gate 后标记仍在（不误清）'
AFTER_SHA="$(shasum -a 256 "$(marker merge manual)" | awk '{print $1}')"
[ "$BEFORE_SHA" = "$AFTER_SHA" ] && ok 'gate 不改写标记内容' || bad 'gate 不改写标记内容'
[ ! -f "$STATE/notify.json" ] && ok 'gate 不写 notify.json（只读）' || bad 'gate 不写 notify.json（只读）'
run gate --project "$P" --node qa --mode scan
expect_rc 0 '无 pending：scan 正常放行'
expect_out '^GATE-PASS node=qa' '输出 GATE-PASS'
run gate --project "$P" --node qa --mode notify
expect_rc 1 '无 pending：notify 不放行通知 run'
expect_out '^GATE-NONE node=qa' '输出 GATE-NONE'
run clear --project "$P" --node merge
run gate --project "$P" --node merge --mode scan
expect_rc 0 'clear 后 SCAN 放行'
run gate --project "$P" --node merge --mode notify
expect_rc 1 'clear 后通知 run 不再放行'

new_case 'gate-failure-manual-order'
pending --node merge --kind manual --ticket 06-x --status ready-to-merge
pending --node merge --kind failure --reason '读取生效图失败'
run gate --project "$P" --node merge --mode notify
expect_rc 0 '两种标记：放行通知 run'
expect_out 'GATE-PENDING node=merge pending=2' 'pending=2'
FIRST_KIND="$(printf '%s\n' "$OUT" | sed -n 's/^PENDING kind=\([^ ]*\).*/\1/p' | head -n1)"
[ "$FIRST_KIND" = 'failure' ] && ok 'gate 输出 failure 优先' || bad 'gate 输出 failure 优先' "实际：${FIRST_KIND}"
expect_marker merge failure 'failure 标记仍在'
expect_marker merge manual 'manual 标记仍在'

new_case 'gate-usage'
run gate --project "$P" --node merge --mode sometimes
expect_rc 2 '非法 --mode：用法错误'
run gate --project "$P"
expect_rc 2 '缺 --node：用法错误'
run list --project "$P" --node merge --mode scan
expect_rc 2 '--mode 只用于 gate'

# ---------------------------------------------------------------------------
printf '\n\033[1m结果：%d 通过，%d 失败\033[0m\n' "$PASS" "$FAIL"
if [ "$FAIL" -gt 0 ]; then
  printf '%s\n' "$FAILED_NAMES"
  exit 1
fi
