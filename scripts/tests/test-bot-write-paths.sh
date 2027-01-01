#!/usr/bin/env bash
# 四个 Bot 写路径（端口形式）的冒烟：每个 Bot 的 pass 端口从假 round.json 快照解析到目标状态。
#
# 用临时 git 仓（带 bare origin）+ 夹具票面 + 桩 effective.sh，不碰真实 Orca，
# 也不碰真实 ~/.orca/scan-locks（SCAN_CLAIM_DIR 指向临时目录）。
#
# 覆盖：
#   - dev pass：review-off 快照 → review-approved；review-on 快照 → in-review
#   - review pass → review-approved；qa pass → ready-to-merge；spec pass → ready-for-agent
#   - monitor 自 claim → 端口写 → release；claim 失败 fail-closed 不写票
#   - 对账补写「in-progress + MR 已填」的死票（claim-stale 持锁 + 端口写）
#   - 旧裸状态形式仍可用（S5 / 人工）；merge pass 仍拒绝 done（done 只由 close 写）
#   - 阶段文件静态断言：写入口用 --node/--port/--round，dev 交接块带 Review: skipped
#
# 用法：
#   ./scripts/tests/test-bot-write-paths.sh
#
# 退出码：0 全过；1 有失败。
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TICKET="$ROOT/scripts/ticket.sh"
[ -f "$TICKET" ] || { echo "找不到 $TICKET" >&2; exit 2; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/bot-write-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0
FAILED_NAMES=""
CASE=""
P=""
REMOTE=""
LOCKS=""
BIN=""
PP=""
OUT=""
RC=0
BEFORE_HEAD=""
BEFORE_FILE=""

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
  REMOTE="$d/remote.git"
  LOCKS="$d/locks"
  BIN="$d/bin"
  mkdir -p "$P/.scratch/demo/issues" "$LOCKS" "$BIN"
  git init -q --bare "$REMOTE"
  git -C "$P" init -q -b main
  git -C "$P" config user.email test@example.com
  git -C "$P" config user.name "bot write test"
  git -C "$P" config commit.gpgsign false
  printf 'demo\n' > "$P/README.md"
  git -C "$P" add README.md
  git -C "$P" commit -q -m init
  git -C "$P" remote add origin "$REMOTE"
  git -C "$P" push -q -u origin main
  cp "$TICKET" "$BIN/ticket.sh"
  chmod +x "$BIN/ticket.sh"
  cp "$ROOT/scripts/scan-claim.sh" "$BIN/scan-claim.sh"
  chmod +x "$BIN/scan-claim.sh"
  cp "$ROOT/scripts/scan-claim-lock.sh" "$BIN/scan-claim-lock.sh"
  cp "$ROOT/scripts/scan-claim-effective.sh" "$BIN/scan-claim-effective.sh"
  cp "$ROOT/scripts/scan-claim-claim.sh" "$BIN/scan-claim-claim.sh"
  cp "$ROOT/scripts/scan-claim-json.py" "$BIN/scan-claim-json.py"
  chmod +x "$BIN/scan-claim-json.py"
  cp "$ROOT/scripts/predicates.sh" "$BIN/predicates.sh"
  cat > "$BIN/review-gate.sh" <<'SH'
#!/usr/bin/env bash
echo "review-gate $*" >> "$STUB_REVIEW_CALLS"
exit "${STUB_REVIEW_RC:-0}"
SH
  chmod +x "$BIN/review-gate.sh"
  reader
  PP="$(cd "$P" && pwd -P)"
  export TICKET_DEFAULT_BRANCH=main SCAN_CLAIM_DIR="$LOCKS"
  export STUB_REVIEW_CALLS="$d/review-calls.log"
  : > "$STUB_REVIEW_CALLS"
  unset STUB_REVIEW_RC
  printf '\n--- %s ---\n' "$CASE"
}

reader() { # on | off | hardcoded
  local mode="${1:-on}" doc
  case "$mode" in
    hardcoded) doc='{"source":"hardcoded"}' ;;
    off) doc='{"source":"effective","source_hash":"sha256:test","ref":"deadbeef","read_at":"2026-12-13T00:00:00Z","node":{"enabled":true,"scan":["ready-for-agent","changes-requested"],"write":{"pass":"review-approved","fail":"ready-for-agent","spec":"needs-spec-rework"}},"nodes":{"dev":{"scan":["ready-for-agent","changes-requested"],"write":{"pass":"review-approved","fail":"ready-for-agent","spec":"needs-spec-rework"},"working":"in-progress"}}}' ;;
    *) doc='{"source":"effective","source_hash":"sha256:test","ref":"deadbeef","read_at":"2026-12-13T00:00:00Z","node":{"enabled":true,"scan":["ready-for-agent","changes-requested"],"write":{"pass":"in-review","fail":"ready-for-agent","spec":"needs-spec-rework"}},"nodes":{"dev":{"scan":["ready-for-agent","changes-requested"],"write":{"pass":"in-review","fail":"ready-for-agent","spec":"needs-spec-rework"},"working":"in-progress"}}}' ;;
  esac
  cat > "$BIN/effective.sh" <<STUB
effective_has_config() { return 0; }
if [ "\${1:-}" = "resolve" ]; then
  printf '%s\n' '$doc'
  exit 0
fi
STUB
}

ticket() { # id status
  printf '# %s\n\n**Status:** %s\n\n- [ ] box\n' "$1" "$2" > "$P/.scratch/demo/issues/$1.md"
  git -C "$P" add -A
  git -C "$P" commit -q -m "fixture $1"
}

ticket_mr() { # id status mr
  printf '# %s\n\n**Status:** %s\n\n**MR:** %s\n\n- [ ] box\n' "$1" "$2" "$3" > "$P/.scratch/demo/issues/$1.md"
  git -C "$P" add -A
  git -C "$P" commit -q -m "fixture $1"
}

lockkey() {
  printf '%s-%s' "$(basename "$PP")" "$(printf '%s' "$PP" | cksum | awk '{print $1}')"
}

snapshot() { # node claimed heartbeat scan_json write_json [working]
  local node="$1" claimed="$2" hb="$3" scan="$4" write="$5" working="${6:-}"
  mkdir -p "$LOCKS/$(lockkey)/$node.lock"
  printf '{"source":"effective","source_hash":"sha256:test","ref":"deadbeef","read_at":%s,"claimed_at":"%s","heartbeat":%s,"node":"%s","scan":%s,"write":%s,"working":"%s"}\n' \
    "$(date +%s)" "$claimed" "$hb" "$node" "$scan" "$write" "$working" \
    > "$LOCKS/$(lockkey)/$node.lock/round.json"
}

run() { ( cd "$P" && "$BIN/ticket.sh" "$@" --local "$P/.scratch/demo/issues" ) 2>&1; }
run_all() { OUT="$(run "$@")"; RC=$?; }
sc_out() { ( cd "$P" && SCAN_CLAIM_DIR="$LOCKS" "$BIN/scan-claim.sh" "$@" ) 2>&1; }
sc_all() { OUT="$(sc_out "$@")"; RC=$?; }
lock_path() { printf '%s/%s/dev.lock' "$LOCKS" "$(lockkey)"; }

status_of() { sed -n 's/^\*\*Status:\*\*[[:space:]]*//p' "$P/.scratch/demo/issues/$1.md" | head -1; }
freeze() {
  BEFORE_HEAD="$(git -C "$P" rev-parse HEAD)"
  BEFORE_FILE="$(cat "$P/.scratch/demo/issues/$1.md")"
}

expect_rc() {
  if [ "$RC" = "$1" ]; then ok "$2（rc=${RC}）"; else bad "$2" "期望 rc=$1 实际 rc=${RC}，输出：$(printf '%s' "$OUT" | tr '\n' '|')"; fi
}
expect_out() {
  if printf '%s' "$OUT" | grep -qE "$1"; then ok "$2"; else bad "$2" "输出里没有 /$1/：$(printf '%s' "$OUT" | tr '\n' '|')"; fi
}
expect_status() {
  local got
  got="$(status_of "$1")"
  if [ "$got" = "$2" ]; then ok "$3"; else bad "$3" "期望 $2 实际 ${got:-（空）}"; fi
}
expect_no_write() {
  if [ "$(git -C "$P" rev-parse HEAD)" = "$BEFORE_HEAD" ] && [ "$(cat "$P/.scratch/demo/issues/$1.md")" = "$BEFORE_FILE" ]; then
    ok "$2"
  else
    bad "$2" "票面或提交被改动了"
  fi
}

has() { grep -qF -- "$2" "$1"; }
file_has() {
  if has "$1" "$2"; then ok "$3"; else bad "$3" "找不到固定串：$2"; fi
}
file_lacks() {
  if has "$1" "$2"; then bad "$3" "仍存在旧串：$2"; else ok "$3"; fi
}

printf 'Bot 写路径冒烟（端口形式 + 假 round.json）\n'

# ---------------------------------------------------------------------------
section '1. 每个 Bot 的 pass 端口解析到验收目标'
new_case 'dev-review-off'
ticket 01-a in-progress
C="$(date +%s)"
snapshot dev "$C" "$C" '["ready-for-agent","changes-requested"]' \
  '{"pass":"review-approved","fail":"ready-for-agent","spec":"needs-spec-rework"}' in-progress
run_all status 01-a --node dev --port pass --round "$C"
expect_rc 0 'dev pass 写入成功'
expect_status 01-a review-approved 'dev pass（review-off）→ review-approved'

new_case 'dev-review-on'
ticket 01-a in-progress
C="$(date +%s)"
snapshot dev "$C" "$C" '["ready-for-agent","changes-requested"]' \
  '{"pass":"in-review","fail":"ready-for-agent","spec":"needs-spec-rework"}' in-progress
run_all status 01-a --node dev --port pass --round "$C"
expect_rc 0 'dev pass 写入成功'
expect_status 01-a in-review 'dev pass（review-on）→ in-review'

new_case 'review-pass'
ticket 01-a in-review
C="$(date +%s)"
snapshot review "$C" "$C" '["in-review"]' \
  '{"pass":"review-approved","fail":"changes-requested","spec":"needs-spec-rework"}'
run_all status 01-a --node review --port pass --round "$C"
expect_rc 0 'review pass 写入成功（review-gate 放行）'
expect_status 01-a review-approved 'review pass → review-approved'
if grep -q '^review-gate --ticket ' "$STUB_REVIEW_CALLS"; then ok 'review pass 写票前调用 review-gate.sh'; else bad 'review pass 写票前调用 review-gate.sh' "$(cat "$STUB_REVIEW_CALLS")"; fi

new_case 'review-pass-blocked'
ticket 01-a in-review
C="$(date +%s)"
snapshot review "$C" "$C" '["in-review"]' \
  '{"pass":"review-approved","fail":"changes-requested","spec":"needs-spec-rework"}'
export STUB_REVIEW_RC=1
freeze 01-a
run_all status 01-a --node review --port pass --round "$C"
unset STUB_REVIEW_RC
expect_rc 1 'review-gate 拦截时拒绝置 review-approved'
expect_out 'review-gate 拦截' '输出 review-gate 拦截原因'
expect_status 01-a in-review '被拦后票面仍 in-review'
expect_no_write 01-a '被拦后票面/commit 不变'

new_case 'qa-pass'
ticket 01-a review-approved
C="$(date +%s)"
snapshot qa "$C" "$C" '["review-approved"]' \
  '{"pass":"ready-to-merge","fail":"changes-requested","spec":"needs-spec-rework"}'
run_all status 01-a --node qa --port pass --round "$C"
expect_rc 0 'qa pass 写入成功（review-gate 放行）'
expect_status 01-a ready-to-merge 'qa pass → ready-to-merge'
if grep -q '^review-gate --ticket ' "$STUB_REVIEW_CALLS"; then ok 'qa pass 写票前调用 review-gate.sh（未 resolve 说明帖前置拦截）'; else bad 'qa pass 写票前调用 review-gate.sh' "$(cat "$STUB_REVIEW_CALLS")"; fi

new_case 'qa-pass-blocked'
ticket 01-a review-approved
C="$(date +%s)"
snapshot qa "$C" "$C" '["review-approved"]' \
  '{"pass":"ready-to-merge","fail":"changes-requested","spec":"needs-spec-rework"}'
export STUB_REVIEW_RC=1
freeze 01-a
run_all status 01-a --node qa --port pass --round "$C"
unset STUB_REVIEW_RC
expect_rc 1 'qa-gate 拦截时拒绝置 ready-to-merge'
expect_out 'review-gate 拦截' '输出 review-gate 拦截原因'
expect_status 01-a review-approved '被拦后票面仍 review-approved'
expect_no_write 01-a '被拦后票面/commit 不变'

new_case 'spec-pass'
ticket 01-a needs-spec-rework
C="$(date +%s)"
snapshot spec "$C" "$C" '["needs-spec-rework"]' \
  '{"pass":"ready-for-agent","fail":"changes-requested","spec":"needs-spec-rework"}'
run_all status 01-a --node spec --port pass --round "$C"
expect_rc 0 'spec pass 写入成功'
expect_status 01-a ready-for-agent 'spec pass → ready-for-agent'

# ---------------------------------------------------------------------------
section '2. 旧裸状态形式与 merge 的 done 边界'
new_case 'legacy-human'
ticket 01-a in-progress
run_all status 01-a needs-decision
expect_rc 0 '旧裸状态形式仍可用（S5 / 人工）'
expect_status 01-a needs-decision '旧形式写 needs-decision 成功'

new_case 'merge-done'
ticket 01-a ready-to-merge
C="$(date +%s)"
snapshot merge "$C" "$C" '["ready-to-merge"]' '{"pass":"done","fail":"changes-requested"}'
freeze 01-a
run_all status 01-a --node merge --port pass --round "$C"
expect_rc 1 'merge pass 端口仍拒绝 done'
expect_out '不接受 done' '错误写明 done 只由 close 写'
expect_no_write 01-a 'done 拒绝不写票'

# ---------------------------------------------------------------------------
section '3. monitor 自 claim → 端口写 → release'
new_case 'monitor-selfclaim-on'
reader on
ticket_mr 01-a in-progress 'https://example.test/mr/7'
sc_all claim dev 'in-progress' "$PP"
expect_rc 0 'monitor 自 claim 成功'
ROUND="$(sc_out round dev "$PP")"
case "$ROUND" in
  '' | *[!0-9]*) bad '拿到 claimed_at' "round 输出：${ROUND:-（空）}" ;;
  *) ok '拿到 claimed_at' ;;
esac
run_all status 01-a --node dev --port pass --round "$ROUND" --note 'MR !7'
expect_rc 0 '端口写状态成功'
expect_status 01-a in-review 'monitor 端口写（review-on）→ in-review'
sc_all release dev "$PP" --round "$ROUND"
expect_rc 0 '收口后释放本轮锁'
if [ ! -d "$(lock_path)" ]; then ok '锁已释放'; else bad '锁已释放' 'dev.lock 仍在'; fi

new_case 'monitor-selfclaim-off'
reader off
ticket_mr 01-a in-progress 'https://example.test/mr/7'
sc_all claim dev 'in-progress' "$PP"
expect_rc 0 'monitor 自 claim 成功（review-off）'
ROUND="$(sc_out round dev "$PP")"
run_all status 01-a --node dev --port pass --round "$ROUND"
expect_rc 0 '端口写状态成功（review-off）'
expect_status 01-a review-approved 'monitor 端口写（review-off）→ review-approved'
sc_all release dev "$PP" --round "$ROUND"
expect_rc 0 '收口后释放本轮锁（review-off）'

new_case 'monitor-claim-fail-closed'
reader on
ticket_mr 01-a in-progress 'https://example.test/mr/7'
C="$(date +%s)"
snapshot dev "$C" "$C" '["ready-for-agent","changes-requested"]' \
  '{"pass":"in-review","fail":"ready-for-agent","spec":"needs-spec-rework"}' in-progress
sc_all claim dev 'in-progress' "$PP"
expect_rc 1 '扫描持锁时 monitor 自 claim 失败'
expect_out '上一轮仍在处理' 'claim 失败原因可见'
freeze 01-a
run_all status 01-a --node dev --port pass --round 1
expect_rc 1 '没有自己的 round 时端口写被拒'
expect_no_write 01-a 'fail-closed 不写票'
expect_status 01-a in-progress '票保持 in-progress'
if [ -f "$(lock_path)/round.json" ]; then ok '不误放别人的锁'; else bad '不误放别人的锁' '锁被删掉了'; fi

# ---------------------------------------------------------------------------
section '4. 对账补写 in-progress + MR 已填的死票'
new_case 'reconcile-mr-filled'
reader on
ticket_mr 01-a in-progress 'https://example.test/mr/7'
sc_all claim-stale dev "$PP" 0
expect_rc 0 'claim-stale 为对账唤醒并持锁'
ROUND="$(sc_out round dev "$PP")"
run_all status 01-a --node dev --port pass --round "$ROUND" --note 'MR !7'
expect_rc 0 '死票端口写成功'
expect_status 01-a in-review 'in-progress + MR 已填 + worker 已结束 → in-review'
sc_all release dev "$PP" --round "$ROUND"
expect_rc 0 '对账后释放本轮锁'

# ---------------------------------------------------------------------------
section '5. 阶段文件没有回退到裸状态'
CASE='static'
DEV="$ROOT/dev-butler/phases/scan.md"
MON="$ROOT/dev-butler/phases/monitor.md"
REVIEW="$ROOT/review-butler/phases/done.md"
QA="$ROOT/qa-butler/phases/done.md"
SPEC="$ROOT/spec-butler/phases/scan.md"
file_has "$DEV" '--node dev --port pass --round "$ROUND"' 'dev 写入口用 --node dev --port pass --round'
file_has "$DEV" '--note "PR #<n> head <sha>"' 'dev 端口写 note 用 GitHub 记法'
file_has "$DEV" 'round dev "' 'dev 从 scan-claim round 取轮次 id'
file_has "$DEV" '`MR:` 已填' 'dev 对账覆盖 MR 已填的 in-progress'
file_has "$DEV" 'worker 已结束是硬判据' 'dev 对账以 worker 已结束为硬判据'
file_has "$DEV" 'liveness != "exited"' 'dev 用 worker-list liveness 判活跃'
file_has "$DEV" '待收口' 'dev 锁拿不到记待收口'
file_has "$DEV" 'Review: skipped (review disabled)' 'dev 交接块带 review-off 标记'
file_lacks "$DEV" 'status <id> in-review' 'dev 不再写裸 in-review'
file_has "$MON" "claim dev 'in-progress'" 'monitor 进入自 claim in-progress 轮次'
file_has "$MON" '--wait 120' 'monitor 收口自 claim 带 --wait 120 短退避重试'
file_has "$MON" '--node dev --port pass --round "$ROUND"' 'monitor 收口用端口形式'
file_has "$MON" '--note "PR #<n> head <sha>"' 'monitor 端口写 note 用 GitHub 记法'
file_has "$MON" 'release dev "$PROJECT" --round "$ROUND"' 'monitor 收口后带 round 释放'
file_has "$MON" 'Review: skipped (review disabled)' 'monitor review-off 交接标记'
file_has "$MON" '不写裸状态' 'monitor fail-closed 明确不写裸状态'
file_has "$MON" '待收口' 'monitor claim 失败记待收口'
file_lacks "$MON" 'status <id> in-review' 'monitor 不再写裸 in-review'
file_has "$MON" 'tdd: 未回报' 'monitor 补报固定记 tdd: 未回报'
file_has "$MON" 'tdd: skipped' 'monitor 异常收口写 tdd: skipped'
file_has "$MON" '核心字段' 'monitor：Worker Report 只写核心字段（可选 tests + tdd + design-delta）'
file_has "$MON" '不落票' 'monitor：其余字段不原样落票'
HANDOFF="$ROOT/handoff.md"
HANDOFF_DOC="$ROOT/docs/agents/handoff.md"
BLOCKED_TMPL='**Blocked by:** <依赖的票号>（只写票号，多个用半角逗号：01, 02），或 None (can start immediately)；标题 / 原因 / 括注写正文'
file_has "$HANDOFF" '不落票' 'handoff：Worker Report 只留核心字段'
file_has "$HANDOFF_DOC" '不落票' 'docs/agents/handoff：Worker Report 只留核心字段'
file_has "$HANDOFF" "$BLOCKED_TMPL" 'handoff：Blocked by 模板只写票号'
file_has "$HANDOFF_DOC" "$BLOCKED_TMPL" 'docs/agents/handoff：Blocked by 模板只写票号'
file_lacks "$HANDOFF" '票号/标题' 'handoff：去掉 Blocked by「票号/标题」旧文案'
file_lacks "$HANDOFF_DOC" '票号/标题' 'docs/agents/handoff：去掉 Blocked by「票号/标题」旧文案'
file_lacks "$HANDOFF" '用文本引用票号' 'handoff：去掉 Blocked by「用文本引用票号」旧文案'
file_lacks "$HANDOFF_DOC" '用文本引用票号' 'docs/agents/handoff：去掉 Blocked by「用文本引用票号」旧文案'
POST_MERGE_TMPL='**Post-merge:** <合入后要做的动作，没有写 n/a>'
file_has "$HANDOFF" "$POST_MERGE_TMPL" 'handoff：Post-merge 模板字段'
file_has "$HANDOFF_DOC" "$POST_MERGE_TMPL" 'docs/agents/handoff：Post-merge 模板字段'
file_has "$HANDOFF" '不阻塞 Dev 接收检查' 'handoff：Post-merge 不阻塞 Dev 接收检查'
file_has "$HANDOFF_DOC" '不阻塞 Dev 接收检查' 'docs/agents/handoff：Post-merge 不阻塞 Dev 接收检查'
file_has "$HANDOFF" '| 版本 | 2.8 |' 'handoff：版本 2.8'
file_has "$HANDOFF_DOC" '| 版本 | 2.8 |' 'docs/agents/handoff：版本 2.8'
file_has "$HANDOFF" '| 生效日期 | 2027-01-01 |' 'handoff：生效日期 2027-01-01'
file_has "$HANDOFF_DOC" '| 生效日期 | 2027-01-01 |' 'docs/agents/handoff：生效日期 2027-01-01'
DISPATCH="$ROOT/dev-butler/phases/dispatch.md"
WCONTRACT="$ROOT/dev-butler/refs/worker-contract.md"
file_has "$DISPATCH" '测试 seam' 'dispatch：worker prompt 必含测试 seam'
file_has "$DISPATCH" '实现纪律' 'dispatch：worker prompt 必含实现纪律 6 条'
file_lacks "$DISPATCH" 'poteto-mode' 'dispatch：不再要求 poteto-mode'
file_has "$WCONTRACT" 'tdd:' 'worker-contract：九行第 8 行为 tdd'
file_has "$WCONTRACT" '不原样落九行' 'worker-contract：收口不原样落九行（item 128）'
file_has "$WCONTRACT" '只保留核心字段' 'worker-contract：Worker Report 只保留核心字段'
file_has "$WCONTRACT" '落票格式' 'worker-contract：给出收窄后的落票格式'
file_has "$WCONTRACT" '实现纪律' 'worker-contract：含实现纪律 6 条'
file_lacks "$WCONTRACT" 'poteto:' 'worker-contract：不再有 poteto 回报字段'
file_has "$REVIEW" '--node review --port pass --round "$ROUND"' 'review 写入口用 --node review --port pass'
file_has "$REVIEW" 'round review "' 'review 从 scan-claim round 取轮次 id'
file_lacks "$REVIEW" 'status <id> review-approved' 'review 不再写裸 review-approved'
file_has "$QA" '--node qa --port pass --round "$ROUND"' 'qa 写入口用 --node qa --port pass'
MON="$ROOT/dev-butler/phases/monitor.md"
SCAN="$ROOT/dev-butler/phases/scan.md"
file_has "$MON" '不论信封是' 'monitor：done 以 body status 为准、question 信封也收口'
file_has "$MON" '禁止 reply' 'monitor：禁止回信 done 回报'
file_has "$MON" '必须收口' 'monitor：票仍 in-progress 且 done 必须收口'
file_has "$SCAN" '兜底加强' 'scan：对账兜底加强（MR 已填/question 信封/连续两轮升级）'
for f in "$REVIEW" "$QA" "$ROOT/merge-butler/phases/close.md" "$ROOT/dev-butler/phases/monitor.md"; do
  file_has "$f" 'Worker Report' "阶段文件不得删 Worker Report：$(basename "$(dirname "$f")")/$(basename "$f")"
  file_has "$f" '核心字段' "阶段文件对齐收窄后的核心字段：$(basename "$(dirname "$f")")/$(basename "$f")"
done
file_has "$QA" 'round qa "' 'qa 从 scan-claim round 取轮次 id'
file_lacks "$QA" 'status <id> ready-to-merge' 'qa 不再写裸 ready-to-merge'
QA_EXEC="$ROOT/qa-butler/phases/execute.md"
QA_INTAKE="$ROOT/qa-butler/phases/intake.md"
file_has "$QA_EXEC" 'qa-tier.sh budget' 'qa execute 接入 qa-tier.sh budget 计时器'
file_has "$QA_EXEC" 'upgrade_to' 'qa execute 写明超预算升档规则'
file_has "$QA_INTAKE" 'qa-tier.sh suggest' 'qa intake 用 qa-tier.sh suggest 定档'
file_has "$ROOT/scripts/init-project.sh" 'qa-tier.sh suggest' 'init-project QA prompt 接入 qa-tier suggest'
file_has "$ROOT/scripts/init-project.sh" 'qa-tier.sh budget' 'init-project QA prompt 接入 qa-tier budget'
file_has "$SPEC" '--node spec --port pass --round "$ROUND"' 'spec 写入口用 --node spec --port pass'
file_has "$SPEC" 'round spec "' 'spec 从 scan-claim round 取轮次 id'
file_lacks "$SPEC" 'status <id> ready-for-agent' 'spec 不再写裸 ready-for-agent'
REVIEW_DONE="$ROOT/review-butler/phases/done.md"
file_has "$REVIEW_DONE" 'review-gate.sh' 'review：approve 前先跑 review-gate 预闸'
file_has "$REVIEW_DONE" '未 resolve review thread' 'review：未 resolve thread 须先处理或改 changes-requested'
MERGE_SCAN="$ROOT/merge-butler/phases/scan.md"
MERGE_MERGE="$ROOT/merge-butler/phases/merge.md"
file_has "$MERGE_SCAN" 'MR:' 'merge scan：读票面 MR 行'
file_has "$MERGE_SCAN" 'n/a' 'merge scan：本地 demo MR 标记含 n/a'
file_has "$MERGE_SCAN" 'local' 'merge scan：本地 demo MR 标记含 local'
file_has "$MERGE_SCAN" '本机路径' 'merge scan：origin 本机路径判定'
file_has "$MERGE_SCAN" '跳过 GATE/TEST/MERGE' 'merge scan：本地 demo 跳过 GATE/TEST/MERGE'
file_has "$MERGE_SCAN" '默认分支' 'merge scan：本地闭环在默认分支 checkout 复核'
file_has "$MERGE_SCAN" '验收框' 'merge scan：本地闭环复核验收框'
file_has "$MERGE_SCAN" 'ticket.sh close <id> --local .scratch/<slug>/issues --body' 'merge scan：本地闭环用 ticket.sh close --local'
file_has "$MERGE_MERGE" '本地闭环不 push MR' 'merge merge：本地闭环不 push MR'
QA_EVIDENCE="$ROOT/qa-butler/phases/evidence.md"
QA_REPORT="$ROOT/qa-butler/phases/report.md"
file_has "$QA_EVIDENCE" '~/.orca/qa-evidence/<slug>/<ticket-id>/run-<n>/' 'qa evidence：固定本地证据目录'
file_has "$QA_EVIDENCE" '不入库' 'qa evidence：证据目录不入库'
file_has "$QA_EVIDENCE" '绝对路径' 'qa evidence：票面写绝对路径'
file_has "$QA_EVIDENCE" '/tmp' 'qa evidence：禁止 /tmp'
file_has "$QA_EVIDENCE" '/private/var/folders' 'qa evidence：禁止 /private/var/folders'
file_has "$QA_REPORT" '~/.orca/qa-evidence/' 'qa report：证据链接使用固定目录'
file_has "$QA_REPORT" '/private/var/folders' 'qa report：禁止临时目录'
file_has "$QA" '~/.orca/qa-evidence/' 'qa done：证据绝对路径使用固定目录'
file_has "$QA" '/tmp' 'qa done：禁止 /tmp'
file_has "$QA" '/private/var/folders' 'qa done：禁止 /private/var/folders'
file_has "$ROOT/agent-runbook.md" 'autostart=0' 'runbook：说明 autostart=0'
file_has "$ROOT/agent-runbook.md" 'orca repo add --path' 'runbook §4：说明 Orca repo 登记'
file_has "$ROOT/agent-runbook.md" 'local-no-mr' 'runbook：说明本地 demo review-gate 放行'
file_has "$ROOT/README.md" 'local-no-mr' 'README：说明本地 demo review-gate 放行'
file_has "$ROOT/README.md" 'autostart=0' 'README：说明 autostart=0'
file_has "$ROOT/README.md" '~/.orca/qa-evidence/' 'README：记录 QA 证据目录'
file_has "$ROOT/multi-project-setup.md" 'orca repo add --path' 'multi-project-setup：说明 Orca repo 登记'
file_has "$ROOT/multi-project-setup.md" 'autostart=0' 'multi-project-setup：说明 autostart=0'
ARCH="$ROOT/architect-butler/SOUL.md"
file_has "$ARCH" '流水线故障归因（按需）' 'architect：按需流水线故障归因触发行'
file_has "$ARCH" '不做定时扫描、不做值班轮询、不因票状态变化自动醒来' 'architect：故障归因不值班/不自动醒来'
file_has "$ARCH" '不改票 `Status:`、不改 `scripts/`、不抢锁、不 merge' 'architect：故障归因只读边界'
file_has "$ARCH" '先定性后佐证' 'architect：故障归因先定性即收口'
file_has "$ARCH" '未证实就标未证实' 'architect：未证实标可疑'
file_has "$ARCH" '超过约 15 分钟仍未收口' 'architect：15 分钟 / ≤1 页时限'
file_has "$ARCH" '产出结构' 'architect：固定产出结构'
file_has "$ROOT/architect-butler/refs/triage.md" '先定位注入点 / 关键两处代码即收口' 'architect triage ref：收口口径'
file_has "$ROOT/architect-butler/refs/triage.md" 'refs/design-principles.md' 'architect triage：产出覆盖脚本优先'
file_has "$ROOT/architect-butler/refs/ownership.md" '流水线故障归因（按需' 'architect ownership：故障归因边界'
file_has "$ARCH" '能脚本规范化的尽量脚本' 'architect：脚本优先设计原则'
file_has "$ARCH" '可下沉为脚本的 LLM 步骤' 'architect：评审需列可下沉清单'
file_has "$ROOT/architect-butler/refs/design-principles.md" '能用脚本确定性规范化处理的尽量用脚本' 'architect design-principles ref：脚本优先'

# ---------------------------------------------------------------------------
printf '\n\033[1m结果：%d 通过，%d 失败\033[0m\n' "$PASS" "$FAIL"
if [ "$FAIL" -gt 0 ]; then
  printf '%s\n' "$FAILED_NAMES"
  exit 1
fi
