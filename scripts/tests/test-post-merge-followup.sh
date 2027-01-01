#!/usr/bin/env bash
# post-merge-followup.sh 的自检：判据 A/B/C、RUNTIME_TOOLS 单一来源、去重账本与
# pending 状态机、并发单飞、retry-pending 与 handoff 发送契约。
#
# 全部在临时目录里跑：临时 HOME / 临时项目 / 临时票文件 / 临时 POST_MERGE_STATE_DIR /
# 桩 orca / 桩 sync-runtime；不写生产 ~/.orca。
#
# 用法：./scripts/tests/test-post-merge-followup.sh
# 退出码：0 全过；1 有失败。
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck disable=SC1091
. "$ROOT/scripts/tests/test_isolation_lib.sh"
PMF="$ROOT/scripts/post-merge-followup.sh"
[ -x "$PMF" ] || { echo "找不到可执行的 $PMF" >&2; exit 2; }

PROD_HOME="$HOME"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/post-merge-followup-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
export HOME="$WORK/home"
mkdir -p "$HOME"
case "$HOME" in "$WORK"/*) ;; *) echo "测试隔离失败：HOME 不在临时目录：$HOME" >&2; exit 2 ;; esac
PROD_BEFORE="$(prod_state_snapshot "$PROD_HOME")"

PASS=0
FAIL=0
FAILED_NAMES=""
CASE=""
D=""
P=""
OUT=""
ERR=""
ALL=""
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

# ---------------------------------------------------------------------------
# 夹具
setup_case() {
  CASE="$1"
  D="$WORK/$CASE"
  P="$D/demo-project"
  mkdir -p "$P/.scratch/post-merge-followup/issues" "$P/scripts" "$D/state" "$D/bin" "$D/home"
  export HOME="$D/home"
  export POST_MERGE_STATE_DIR="$D/state"
  export POST_MERGE_ORCA_BIN="$D/bin/orca"
  export POST_MERGE_NOW=1000000
  export ORCA_BOT_PROJECTS="$D/registry.md"
  export STUB_ORCA_LOG="$D/orca.log"
  export STUB_BODY_LOG="$D/body.log"
  unset STUB_ITEMS_JSON STUB_ITEM_LIST_FAIL STUB_SEND_FAIL STUB_SEND_SLEEP STUB_MSG_ID
  unset STUB_CHECK_DRIFT STUB_CHECK_FAIL STUB_CHECK_HANG POST_MERGE_CHECK_TIMEOUT
  unset POST_MERGE_SYNC_RUNTIME POST_MERGE_REPO_ROOT ORCA_BOTS_DIR ORCA_BIN_DIR
  : > "$STUB_ORCA_LOG"
  : > "$STUB_BODY_LOG"
  git init -q "$P" 2>/dev/null || true
  git -C "$P" remote add origin https://github.com/example/demo.git 2>/dev/null || true
  write_sync_stub "$P" 'scan-claim.sh predicates.sh model-config.env stall-watch.sh post-merge-followup.sh'
  write_orca_stub
  OUT=""
  ERR=""
  ALL=""
  RC=0
  printf '\n--- %s ---\n' "$CASE"
}

write_sync_stub() { # <project> <tools-string>
  local pp="$1" tools="$2"
  cat > "$pp/scripts/sync-runtime.sh" <<STUB
#!/usr/bin/env bash
RUNTIME_TOOLS="$tools"
if [ "\${1:-}" = "--check" ]; then
  if [ "\${STUB_CHECK_HANG:-0}" = 1 ]; then sleep 5; fi
  if [ "\${STUB_CHECK_FAIL:-0}" = 1 ]; then echo "boom" >&2; exit 2; fi
  if [ "\${STUB_CHECK_DRIFT:-0}" = 1 ]; then
    echo "≠ ticket-watch.sh: 运行版缺失或与草稿不一致"
    echo "≠ stall-watch.sh: 运行版缺失或与草稿不一致"
    echo "汇总：更新 0，一致 3，缺失 1，不一致 2"
    echo "  - ticket-watch.sh 有更新/不一致"
    echo "  - stall-watch.sh 有更新/不一致"
    exit 1
  fi
  echo "汇总：更新 0，一致 5，缺失 0，不一致 0"
  exit 0
fi
STUB
  chmod +x "$pp/scripts/sync-runtime.sh"
}

write_orca_stub() {
  cat > "$D/bin/orca" <<'STUB'
#!/usr/bin/env bash
if [ "${1:-}" = "bot" ] && [ "${2:-}" = "item" ] && [ "${3:-}" = "list" ]; then
  if [ "${STUB_ITEM_LIST_FAIL:-0}" = 1 ]; then echo "items unavailable" >&2; exit 1; fi
  if [ -n "${STUB_ITEMS_FILE:-}" ]; then cat "$STUB_ITEMS_FILE"; exit 0; fi
  if [ -n "${STUB_ITEMS_JSON:-}" ]; then printf '%s\n' "$STUB_ITEMS_JSON"; exit 0; fi
  printf '%s\n' '{"ok":true,"result":{"items":[]}}'
  exit 0
fi
if [ "${1:-}" = "orchestration" ] && [ "${2:-}" = "send" ]; then
  printf '%s\n' "$*" >> "$STUB_ORCA_LOG"
  body=""
  prev=""
  for a in "$@"; do
    if [ "$prev" = "--body-file" ]; then body="$a"; fi
    prev="$a"
  done
  if [ -n "$body" ] && [ -f "$body" ]; then
    { printf '===CALL===\n'; cat "$body"; } >> "$STUB_BODY_LOG"
  fi
  if [ "${STUB_SEND_SLEEP:-0}" != 0 ]; then sleep "$STUB_SEND_SLEEP"; fi
  if [ "${STUB_SEND_FAIL:-0}" = 1 ]; then echo "send refused" >&2; exit 1; fi
  if [ "${STUB_SEND_BADFROM:-0}" = 1 ]; then echo "bad sender" >&2; exit 1; fi
  printf '{"ok":true,"result":{"messageId":"%s"}}\n' "${STUB_MSG_ID:-msg_test_1}"
  exit 0
fi
exit 9
STUB
  chmod +x "$D/bin/orca"
}

write_ticket() { # <ticket-file> ; content from stdin
  mkdir -p "$(dirname "$1")"
  cat > "$1"
}

TICKET_REL=".scratch/post-merge-followup/issues/01-followup-evaluator.md"
write_default_ticket() { # <mr-url-or-empty> [extra-body]
  local mr="$1"
  local f="$P/$TICKET_REL"
  mkdir -p "$(dirname "$f")"
  {
    printf '# 01: 回流评估器\n\n**Status:** done\n\n'
    if [ -n "$mr" ]; then printf '**MR:** %s\n\n' "$mr"; fi
    printf '## 验收\n\n- [ ] 普通验收无关键词\n'
    if [ -n "${2:-}" ]; then printf '%s\n' "$2"; fi
  } > "$f"
}

run_pmf() {
  OUT="$(bash "$PMF" "$@" 2>"$D/err")"
  RC=$?
  ERR="$(cat "$D/err" 2>/dev/null || true)"
  ALL="$OUT
$ERR"
}

expect_rc() { if [ "$RC" = "$1" ]; then ok "$2（rc=${RC}）"; else bad "$2" "期望 rc=$1 实际 rc=${RC}；out=$(printf '%s' "$ALL" | tr '\n' '|')"; fi; }
expect_all() { if printf '%s' "$ALL" | grep -qF -- "$1"; then ok "$2"; else bad "$2" "输出没有：$1；实际=$(printf '%s' "$ALL" | tr '\n' '|')"; fi; }
expect_out() { if printf '%s' "$OUT" | grep -qE -- "$1"; then ok "$2"; else bad "$2" "stdout 没有 /$1/：$(printf '%s' "$OUT" | tr '\n' '|')"; fi; }
expect_no_all() { if printf '%s' "$ALL" | grep -qF -- "$1"; then bad "$2" "输出不应出现：$1"; else ok "$2"; fi; }
expect_no_out() { if printf '%s' "$OUT" | grep -qE -- "$1"; then bad "$2" "stdout 不应出现 /$1/：$(printf '%s' "$OUT" | tr '\n' '|')"; else ok "$2"; fi; }
expect_body() { # <literal> <name>
  if [ -f "$STUB_BODY_LOG" ] && grep -qF -- "$1" "$STUB_BODY_LOG"; then ok "$2"; else bad "$2" "handoff 正文没有：$1；body=$(tr '\n' '|' < "$STUB_BODY_LOG" 2>/dev/null | head -c 500)"; fi
}
expect_last_body() { # <literal> <name> ; 只看最后一次 handoff 正文
  local body=""
  if [ -f "$STUB_BODY_LOG" ]; then
    body="$(awk '/^===CALL===$/{buf=""} {buf=buf $0 "\n"} END{printf "%s", buf}' "$STUB_BODY_LOG")"
  fi
  if printf '%s' "$body" | grep -qF -- "$1"; then ok "$2"; else bad "$2" "最后一次 handoff 正文没有：$1；body=$(printf '%s' "$body" | tr '\n' '|' | head -c 500)"; fi
}
send_calls() { if [ -f "$STUB_ORCA_LOG" ]; then grep -c '^orchestration send ' "$STUB_ORCA_LOG" 2>/dev/null || true; else echo 0; fi; }
body_calls() { if [ -f "$STUB_BODY_LOG" ]; then grep -c '^===CALL===' "$STUB_BODY_LOG" 2>/dev/null || true; else echo 0; fi; }
ledger_file() { printf '%s/post-merge-followup.tsv' "$POST_MERGE_STATE_DIR"; }
ledger_row() { [ -f "$(ledger_file)" ] && grep -F -- "$1" "$(ledger_file)" | head -1 || true; }
ledger_field() { # <key> <1-based field>
  local row
  row="$(ledger_row "$1")"
  [ -n "$row" ] || return 0
  printf '%s' "$row" | awk -F'\t' -v n="$2" '{print $n}'
}
ledger_lines() { if [ -f "$(ledger_file)" ]; then wc -l < "$(ledger_file)" | tr -d ' '; else echo 0; fi; }
key_of() { printf 'demo-project|%s|example/demo#%s' "$1" "$2"; }

# ===========================================================================
printf 'post-merge-followup.sh 自检\n'

section '1. CLI / --help / 错误码 / evaluate 只读'

setup_case cli
write_default_ticket ''
run_pmf
expect_rc 2 '无参数 exit 2'
run_pmf --help
expect_rc 0 '--help exit 0'
expect_all 'post-merge-followup.sh' '--help 打印头注释'
expect_all 'retry-pending' '--help 列出子命令'
expect_all 'POST_MERGE_REPO_ROOT' '--help 列出 POST_MERGE_REPO_ROOT'
expect_all 'POST_MERGE_SYNC_RUNTIME' '--help 列出 POST_MERGE_SYNC_RUNTIME'
expect_all 'ORCA_BOTS_DIR' '--help 列出 ORCA_BOTS_DIR'
run_pmf nope --project "$P"
expect_rc 2 '未知子命令 exit 2'
run_pmf evaluate --project "$P"
expect_rc 2 '缺 --ticket/--ticket-file exit 2'
run_pmf evaluate --project "$P" --ticket 01 --bogus x
expect_rc 2 '未知参数 exit 2'
run_pmf notify --project "$P" --ticket 01 --trigger bad
expect_rc 2 '坏 --trigger exit 2'
run_pmf evaluate --project "$D/no-such-project" --ticket 01
expect_rc 2 '不存在的项目 exit 2'
run_pmf evaluate --project "$P" --ticket abc
expect_rc 2 '坏票号 exit 2'
run_pmf evaluate --project "$P" --ticket 01 --files "$D/no-files.txt"
expect_rc 2 '--files 不存在 exit 2'
POST_MERGE_NOW=bad run_pmf evaluate --project "$P" --ticket 01
expect_rc 2 '坏 POST_MERGE_NOW exit 2'

# evaluate 只读：不创建 state 目录、不改票
write_default_ticket 'https://github.com/example/demo/pull/41'
TICKET_SHA_BEFORE="$(shasum -a 256 "$P/$TICKET_REL" | awk '{print $1}')"
printf 'scripts/stall-watch.sh\n' > "$D/files.txt"
run_pmf evaluate --project "$P" --ticket 01 --mr 41 --files "$D/files.txt"
expect_rc 0 'evaluate 退出 0'
expect_out '^followup=hit$' 'evaluate 命中输出 followup=hit'
expect_out '^hit_a=true$' 'evaluate hit_a=true'
expect_out '^hit_b=false$' 'evaluate hit_b=false'
expect_out '^hit_c=false$' 'evaluate hit_c=false'
if printf '%s' "$OUT" | grep -q 'reason_a=scripts/stall-watch.sh'; then ok 'reason_a 列出命中文件'; else bad 'reason_a 列出命中文件' "$OUT"; fi
if [ ! -e "$POST_MERGE_STATE_DIR/post-merge-followup.tsv" ] && [ ! -e "$POST_MERGE_STATE_DIR/.post-merge-followup.lock" ]; then ok 'evaluate 不写账本/锁'; else bad 'evaluate 不写账本/锁' "$(ls -la "$POST_MERGE_STATE_DIR")"; fi
if [ "$(shasum -a 256 "$P/$TICKET_REL" | awk '{print $1}')" = "$TICKET_SHA_BEFORE" ]; then ok 'evaluate 不改票文件'; else bad 'evaluate 不改票文件' '票面 sha 变化'; fi
# JSON 输出
run_pmf evaluate --project "$P" --ticket 01 --mr 41 --files "$D/files.txt" --json
expect_rc 0 'evaluate --json exit 0'
if printf '%s' "$OUT" | python3 -c '
import json,sys
d=json.load(sys.stdin)
assert d["followup"]=="hit"
assert d["hit_a"] is True and d["hit_b"] is False and d["hit_c"] is False
assert d["a_hits"][0]["file"]=="scripts/stall-watch.sh"
assert d["key"]=="demo-project|01|example/demo#41"
assert d["actions"]
' 2>"$D/jsonerr"; then ok 'evaluate --json 结构完整'; else bad 'evaluate --json 结构完整' "$(cat "$D/jsonerr") $(printf '%s' "$OUT" | tr '\n' '|' | head -c 300)"; fi

# --files - 从 stdin 读取
OUT="$(printf 'scripts/stall-watch.sh\n' | POST_MERGE_STATE_DIR="$D/state" POST_MERGE_ORCA_BIN="$D/bin/orca" POST_MERGE_NOW=1000000 ORCA_BOT_PROJECTS="$D/registry.md" bash "$PMF" evaluate --project "$P" --ticket 01 --mr 41 --files - 2>"$D/err")"
RC=$?; ERR="$(cat "$D/err")"; ALL="$OUT
$ERR"
expect_rc 0 '--files - 读 stdin exit 0'
expect_out '^hit_a=true$' '--files - 生效'

# ===========================================================================
section '2. 判据 A：部署面清单与单一来源 / 改动文件来源'

setup_case a-nohit
write_default_ticket 'https://github.com/example/demo/pull/41'
FAILED_LOG_FAIL=0
: > "$D/files.txt"
for f in docs/guide.md src/app.ts scripts/README.md scripts/tests/foo.sh .scratch/post-merge-followup/spec.md scripts/register-project.sh scripts/check-bot-icons.sh; do
  printf '%s\n' "$f" >> "$D/files.txt"
done
run_pmf evaluate --project "$P" --ticket 01 --mr 41 --files "$D/files.txt"
expect_rc 0 '非部署面 evaluate exit 0'
expect_out '^hit_a=false$' 'docs/业务代码/README/tests/.scratch/register/check-icons 不判 A 命中'
expect_out '^followup=noop$' '无命中 followup=noop'
run_pmf notify --project "$P" --ticket 01 --mr 41 --files "$D/files.txt" --trigger merge
expect_rc 0 '非部署面 notify exit 0'
expect_out '^followup=noop$' 'notify 无命中 followup=noop'
expect_out '^reason=no-hit$' 'notify 无命中 reason=no-hit'
if [ "$(send_calls)" = 0 ] && [ "$(ledger_lines)" = 0 ]; then ok '未命中：桩 orca 0 次调用、账本不新增行'; else bad '未命中：桩 orca 0 次调用、账本不新增行' "calls=$(send_calls) lines=$(ledger_lines)"; fi

setup_case a-hits
write_default_ticket 'https://github.com/example/demo/pull/42'
printf 'scripts/stall-watch.sh\n' > "$D/files.txt"
run_pmf evaluate --project "$P" --ticket 01 --mr 42 --files "$D/files.txt"
expect_out '^hit_a=true$' 'RUNTIME_TOOLS 工具 scripts/stall-watch.sh 判 A 命中'
expect_out '^reason_a=.*scripts/stall-watch.sh' 'A 理由列出文件'
expect_out '^a_categories=.*sync-runtime' 'A 类别 sync-runtime'
expect_out '^action=.*sync-runtime\.sh' 'A 动作含 sync-runtime.sh'
expect_out '^action=.*重启' 'A 动作含重启 watcher'
expect_out '^action=.*隔离验证' 'A 动作含隔离验证'
expect_out '^action=.*--check' 'A 动作含回读 --check'

for f in merge-butler/phases/close.md shared/refs/execution.md dev-butler/SOUL.md review-butler/scripts/foo.sh; do
  printf '%s\n' "$f" > "$D/files.txt"
  run_pmf evaluate --project "$P" --ticket 01 --mr 42 --files "$D/files.txt"
  expect_out '^hit_a=true$' "sync-runtime 范围（${f}）判 A 命中"
done

for f in scripts/model-config.env scripts/init-project.sh scripts/sync-project.sh scripts/ticket.sh handoff.md; do
  printf '%s\n' "$f" > "$D/files.txt"
  run_pmf evaluate --project "$P" --ticket 01 --mr 42 --files "$D/files.txt"
  expect_out '^hit_a=true$' "sync-project 源（${f}）判 A 命中"
  expect_out '^a_categories=.*sync-project' "sync-project 源（${f}）归类 sync-project"
  expect_out '^action=.*sync-project\.sh <slug>' "sync-project 源（${f}）动作含 sync-project.sh <slug>"
done

# 单一来源：RUNTIME_TOOLS 新增工具自动判 A 命中；清单外脚本不命中
setup_case a-parity
write_default_ticket ''
printf 'scripts/new-butler-tool.sh\n' > "$D/files.txt"
write_sync_stub "$P" 'new-butler-tool.sh'
run_pmf evaluate --project "$P" --ticket 01 --mr 43 --files "$D/files.txt"
expect_out '^hit_a=true$' '夹具 RUNTIME_TOOLS 新增工具自动判 A 命中'
printf 'scripts/old-tool.sh\n' > "$D/files.txt"
run_pmf evaluate --project "$P" --ticket 01 --mr 43 --files "$D/files.txt"
expect_out '^hit_a=false$' '不在 RUNTIME_TOOLS 的 scripts/old-tool.sh 不命中'
REAL_TOOLS_LINE="$(grep -m1 '^RUNTIME_TOOLS=' "$ROOT/scripts/sync-runtime.sh" | sed -E 's/^RUNTIME_TOOLS="([^"]*)".*/\1/')"
write_sync_stub "$P" "$REAL_TOOLS_LINE"
PARITY_FAIL=0
for tool in $REAL_TOOLS_LINE; do
  printf 'scripts/%s\n' "$tool" > "$D/files.txt"
  run_pmf evaluate --project "$P" --ticket 01 --mr 43 --files "$D/files.txt"
  if ! printf '%s' "$OUT" | grep -q '^hit_a=true$'; then
    PARITY_FAIL=$((PARITY_FAIL + 1))
    bad "RUNTIME_TOOLS 工具判 A 命中：scripts/$tool" "更新 RUNTIME_TOOLS 解析或评估器清单来源（out=$(printf '%s' "$OUT" | tr '\n' '|')）"
  fi
done
if [ "$PARITY_FAIL" = 0 ]; then ok "RUNTIME_TOOLS 每个工具名判 A 命中（$(printf '%s' "$REAL_TOOLS_LINE" | wc -w | tr -d ' ') 项）"; fi
printf 'scripts/README.md\nscripts/tests/x.sh\n' > "$D/files.txt"
run_pmf evaluate --project "$P" --ticket 01 --mr 43 --files "$D/files.txt"
expect_out '^hit_a=false$' '清单外 scripts/README.md / scripts/tests/x.sh 不命中'

# 无 --files 且无 --commit：A 不命中并 WARN
setup_case a-nofiles
write_default_ticket ''
run_pmf evaluate --project "$P" --ticket 01 --mr 44
expect_rc 0 '无 --files/--commit evaluate exit 0'
expect_out '^hit_a=false$' '无改动文件来源 A 不命中'
expect_all 'WARN' '无改动文件来源记 WARN'

# --commit 第一父 diff：二父 merge commit 与单父 squash commit
setup_case a-commit
git -C "$P" config user.email test@example.com
git -C "$P" config user.name test
write_default_ticket ''
mkdir -p "$P/docs"
printf 'base\n' > "$P/docs/base.md"
printf '#!/usr/bin/env bash\nRUNTIME_TOOLS="stall-watch.sh qa-tier.sh"\nif [ "${1:-}" = --check ]; then echo "汇总：更新 0，一致 1，缺失 0，不一致 0"; exit 0; fi\n' > "$P/scripts/sync-runtime.sh"
chmod +x "$P/scripts/sync-runtime.sh"
git -C "$P" add -A && git -C "$P" commit -qm 'init'
BASE_SHA="$(git -C "$P" rev-parse HEAD)"
git -C "$P" checkout -q -b feat/a
mkdir -p "$P/scripts"
printf 'tool v2\n' > "$P/scripts/stall-watch.sh"
git -C "$P" add -A && git -C "$P" commit -qm 'feat deploy tool'
git -C "$P" checkout -q main 2>/dev/null || git -C "$P" checkout -q master
printf 'other\n' > "$P/docs/other.md"
git -C "$P" add -A && git -C "$P" commit -qm 'main advance'
git -C "$P" merge -q --no-ff feat/a -m 'merge feat/a' 2>/dev/null
MERGE_SHA="$(git -C "$P" rev-parse HEAD)"
if [ "$(git -C "$P" rev-list --parents -n1 "$MERGE_SHA" | wc -w | tr -d ' ')" = 3 ]; then ok '夹具 merge commit 有两个父'; else bad '夹具 merge commit 有两个父' "sha=$MERGE_SHA"; fi
run_pmf evaluate --project "$P" --ticket 01 --mr 45 --commit "$MERGE_SHA"
expect_rc 0 '只给 --commit（merge commit）exit 0'
expect_out '^hit_a=true$' '第一父 diff 推导命中 A'
expect_out '^reason_a=.*scripts/stall-watch.sh' 'merge commit 第一父 diff 含部署面文件'
# squash commit（单父）
printf 'tool v3\n' > "$P/scripts/qa-tier.sh"
git -C "$P" add -A && git -C "$P" commit -qm 'squash-like single parent change'
SQUASH_SHA="$(git -C "$P" rev-parse HEAD)"
run_pmf evaluate --project "$P" --ticket 01 --mr 46 --commit "$SQUASH_SHA"
expect_out '^hit_a=true$' '只给 --commit（单父 squash commit）推导命中 A'
expect_out '^reason_a=.*scripts/qa-tier.sh' 'squash commit diff 含部署面文件'

# sync-runtime --check 存量漂移不作独立触发；B 命中时写入证据
setup_case drift
write_default_ticket ''
printf 'docs/a.md\n' > "$D/files.txt"
run_pmf evaluate --project "$P" --ticket 01 --mr 47 --files "$D/files.txt"
expect_out '^hit_a=false$' '存量漂移不单独触发 A'
expect_out '^followup=noop$' '存量漂移且无命中 → noop'
printf '# 01: x\n\n**Post-merge:** 跑 sync-runtime 并重启 ticket-watch\n' > "$P/$TICKET_REL"
OUT="$(STUB_CHECK_DRIFT=1 bash "$PMF" notify --project "$P" --ticket 01 --mr 47 --files "$D/files.txt" --trigger merge 2>"$D/err")"
RC=$?; ERR="$(cat "$D/err")"; ALL="$OUT
$ERR"
expect_rc 0 'B 命中 + 漂移 notify exit 0'
expect_out '^followup=sent$' 'B 命中通知发送成功'
expect_body '不一致 2，缺失 1' 'handoff 正文含 --check 漂移计数'
expect_body 'ticket-watch.sh' 'handoff 正文含待重启 watcher'
expect_out '^check_status=drift$' '输出 check_status=drift'
# --check 失败不阻止通知
setup_case drift-fail
printf '# 01: x\n\n**Post-merge:** 跑 sync-runtime\n' > "$P/$TICKET_REL"
OUT="$(STUB_CHECK_FAIL=1 bash "$PMF" notify --project "$P" --ticket 01 --mr 48 --trigger merge 2>"$D/err")"
RC=$?; ERR="$(cat "$D/err")"; ALL="$OUT
$ERR"
expect_rc 0 '--check 失败 notify 仍 exit 0'
expect_out '^followup=sent$' '--check 失败不阻止通知'
expect_body '漂移检查失败' '--check 失败在正文注明'
# --check 超时（有界）不阻止通知
setup_case drift-timeout
printf '# 01: x\n\n**Post-merge:** 跑 sync-runtime\n' > "$P/$TICKET_REL"
OUT="$(STUB_CHECK_HANG=1 POST_MERGE_CHECK_TIMEOUT=1 bash "$PMF" notify --project "$P" --ticket 01 --mr 49 --trigger merge 2>"$D/err")"
RC=$?; ERR="$(cat "$D/err")"; ALL="$OUT
$ERR"
expect_rc 0 '--check 超时通知仍 exit 0'
expect_out '^followup=sent$' '--check 超时仍发送'
expect_body '漂移检查失败/超时' '--check 超时在正文注明'

# 环境变量：POST_MERGE_SYNC_RUNTIME / POST_MERGE_REPO_ROOT / ORCA_BOTS_DIR
setup_case env-sync-runtime-override
write_default_ticket ''
rm -f "$P/scripts/sync-runtime.sh"
cat > "$D/override-sync-runtime.sh" <<'STUB'
#!/usr/bin/env bash
RUNTIME_TOOLS="stall-watch.sh"
if [ "${1:-}" = "--check" ]; then echo "汇总：更新 0，一致 1，缺失 0，不一致 0"; exit 0; fi
STUB
chmod +x "$D/override-sync-runtime.sh"
printf 'scripts/stall-watch.sh\n' > "$D/files.txt"
export POST_MERGE_SYNC_RUNTIME="$D/override-sync-runtime.sh"
run_pmf evaluate --project "$P" --ticket 01 --mr 44 --files "$D/files.txt"
expect_out '^hit_a=true$' 'POST_MERGE_SYNC_RUNTIME 覆盖 sync-runtime 路径并生效'
expect_out '^reason_a=.*scripts/stall-watch.sh' 'override 的 RUNTIME_TOOLS 用于判 A'
expect_out '^check_status=ok$' 'override 脚本用于 --check 快照'
unset POST_MERGE_SYNC_RUNTIME

setup_case env-repo-root
write_default_ticket ''
rm -f "$P/scripts/sync-runtime.sh"
mkdir -p "$D/repo/scripts" "$D/repo/custom-butler"
cat > "$D/repo/scripts/sync-runtime.sh" <<'STUB'
#!/usr/bin/env bash
RUNTIME_TOOLS="stall-watch.sh"
if [ "${1:-}" = "--check" ]; then echo "汇总：更新 0，一致 1，缺失 0，不一致 0"; exit 0; fi
STUB
chmod +x "$D/repo/scripts/sync-runtime.sh"
printf '# custom butler\n' > "$D/repo/custom-butler/SOUL.md"
export POST_MERGE_REPO_ROOT="$D/repo"
printf 'scripts/stall-watch.sh\n' > "$D/files.txt"
run_pmf evaluate --project "$P" --ticket 01 --mr 44 --files "$D/files.txt"
expect_out '^hit_a=true$' 'POST_MERGE_REPO_ROOT 回落 sync-runtime 并判 A'
printf 'custom-butler/SOUL.md\n' > "$D/files.txt"
run_pmf evaluate --project "$P" --ticket 01 --mr 44 --files "$D/files.txt"
expect_out '^hit_a=true$' 'POST_MERGE_REPO_ROOT 发现 Bot 目录判 A'
unset POST_MERGE_REPO_ROOT

setup_case env-bots-dir
printf '# 01: x\n\n**Post-merge:** 跑 sync-runtime\n' > "$P/$TICKET_REL"
mkdir -p "$D/bots"
export STUB_BOTS_DIR="$D/bots"
cat > "$P/scripts/sync-runtime.sh" <<'STUB'
#!/usr/bin/env bash
RUNTIME_TOOLS="stall-watch.sh"
if [ "${1:-}" = "--check" ]; then
  if [ "${ORCA_BOTS_DIR:-}" = "${STUB_BOTS_DIR:-__none__}" ]; then
    echo "汇总：更新 0，一致 1，缺失 0，不一致 0"
    exit 0
  fi
  echo "ORCA_BOTS_DIR mismatch: ${ORCA_BOTS_DIR:-}" >&2
  exit 2
fi
STUB
chmod +x "$P/scripts/sync-runtime.sh"
export ORCA_BOTS_DIR="$D/bots"
run_pmf notify --project "$P" --ticket 01 --mr 44 --trigger merge
expect_out '^followup=sent$' 'ORCA_BOTS_DIR 透传下 notify 成功'
expect_out '^check_status=ok$' 'ORCA_BOTS_DIR 透传给 sync-runtime --check'
unset ORCA_BOTS_DIR
run_pmf notify --project "$P" --ticket 01 --mr 45 --trigger merge
expect_out '^followup=sent$' '缺 ORCA_BOTS_DIR 仍发送不阻断'
expect_out '^check_status=failed$' '--check 能看到 ORCA_BOTS_DIR 缺失（证明确实透传）'

# ===========================================================================
section '3. 判据 B：显式标记 / 验收兜底 / 否定语境 / 不扫事后段'

setup_case b-explicit
write_ticket "$P/$TICKET_REL" <<'EOF'
# 01: x

**Status:** done

**Post-merge:** 跑 sync-runtime 并重启 ticket-watch

## 验收

- [ ] 没关键词
EOF
run_pmf evaluate --project "$P" --ticket 01 --mr 50
expect_out '^hit_b=true$' '显式 **Post-merge:** 命中 B'
expect_out '^reason_b=.*\*\*Post-merge:\*\* 跑 sync-runtime 并重启 ticket-watch' 'B 理由/动作引原文'
expect_out '^action=.*跑 sync-runtime 并重启 ticket-watch' 'B 动作引用显式行'

setup_case b-acceptance
write_ticket "$P/$TICKET_REL" <<'EOF'
# 01: x

**Status:** done

## 验收

- [ ] 合并后跑 sync-runtime.sh 并回读 --check 一致
- [ ] 普通项

## Outcome

- [x] 合并后须跑 sync-runtime
EOF
run_pmf evaluate --project "$P" --ticket 01 --mr 50
expect_out '^hit_b=true$' '## 验收 关键词命中 B'
expect_out '^reason_b=.*合并后跑 sync-runtime\.sh' 'B 理由包含验收原文'
expect_out '^action=.*合并后跑 sync-runtime\.sh' 'B 动作含验收原文'

setup_case b-head
write_ticket "$P/$TICKET_REL" <<'EOF'
# 01: x

**Status:** done

**MR:** https://github.com/example/demo/pull/51

- [ ] 重启 stall-watch
- [x] 普通项
EOF
run_pmf evaluate --project "$P" --ticket 01 --mr 51
expect_out '^hit_b=true$' '头部验收清单命中 B'
expect_out '^reason_b=.*重启 stall-watch' '头部清单原文保留'

setup_case b-ignore
write_ticket "$P/$TICKET_REL" <<'EOF'
# 01: x

**Status:** done

## 验收

- [ ] 纯功能验收

## Outcome

- 合并后须跑 sync-runtime

## QA Evidence

- 真机验证通过，观察窗口 24h

## Worker Report

tests: 全绿
risks: 需要重启 stall-watch

## 交接

- 阶段：dev → review
- 合并后部署

## Review Digest

- 建议部署
EOF
run_pmf evaluate --project "$P" --ticket 01 --mr 52
expect_out '^hit_b=false$' '事后段（Outcome/QA/Worker/交接/Review Digest）不扫'

setup_case b-negation
write_ticket "$P/$TICKET_REL" <<'EOF'
# 01: x

**Status:** done

## 验收

- [ ] 不需要先 `sync-runtime.sh`
- [ ] 无需部署
- [ ] 不用重启
- [ ] 不必真机
- [ ] 无须观察窗口
- [ ] 不需要上线观察
- [ ] 普通验收功能
EOF
run_pmf evaluate --project "$P" --ticket 01 --mr 53
expect_out '^hit_b=false$' '同一分句否定语境不算命中'

setup_case b-placeholder
write_ticket "$P/$TICKET_REL" <<'EOF'
# 01: x

**Status:** done

**Post-merge:** n/a

## 验收

- [ ] 普通验收
EOF
run_pmf evaluate --project "$P" --ticket 01 --mr 54
expect_out '^hit_b=false$' 'Post-merge 占位 n/a 不命中且继续兜底'
# 占位 + 验收关键词 → 继续兜底命中
write_ticket "$P/$TICKET_REL" <<'EOF'
# 01: x

**Status:** done

**Post-merge:** 无

## 验收

- [ ] 合并后部署到运行版
EOF
run_pmf evaluate --project "$P" --ticket 01 --mr 54
expect_out '^hit_b=true$' '占位标记继续兜底扫描并命中'
expect_out '^reason_b=.*部署到运行版' '兜底命中行是验收原文'
# 未填写的模板占位符不命中（普通票不误触发）
write_ticket "$P/$TICKET_REL" <<'EOF'
# 01: x

**Status:** done

**Post-merge:** <合入后要做的动作，没有写 n/a>

## 验收

- [ ] 普通验收
EOF
run_pmf evaluate --project "$P" --ticket 01 --mr 58
expect_out '^hit_b=false$' '未填写的 <...> 模板占位不命中 B'
run_pmf notify --project "$P" --ticket 01 --mr 58 --trigger merge
expect_out '^followup=noop$' '模板占位 notify 不误触发'
if [ "$(send_calls)" = 0 ]; then ok '模板占位不发送 handoff'; else bad '模板占位不发送 handoff' "calls=$(send_calls)"; fi
# 无尖括号的模板原句同样排除
write_ticket "$P/$TICKET_REL" <<'EOF'
# 01: x

**Status:** done

**Post-merge:** 合入后要做的动作，没有写 n/a

## 验收

- [ ] 普通验收
EOF
run_pmf evaluate --project "$P" --ticket 01 --mr 59
expect_out '^hit_b=false$' '模板原句占位不命中 B'

setup_case b-donemeans
write_ticket "$P/$TICKET_REL" <<'EOF'
# 01: x

**Status:** done

**Done means:** 上线观察 24 小时后确认无异常
EOF
run_pmf evaluate --project "$P" --ticket 01 --mr 55
expect_out '^hit_b=true$' 'Done means 行关键词命中 B'
expect_out '^reason_b=.*上线观察' 'Done means 原文保留'

setup_case b-case
write_ticket "$P/$TICKET_REL" <<'EOF'
# 01: x

**Status:** done

## 验收

- [ ] 跑 SYNC-PROJECT.sh 刷新各项目
EOF
run_pmf evaluate --project "$P" --ticket 01 --mr 56
expect_out '^hit_b=true$' '关键词大小写不敏感（SYNC-PROJECT）'

setup_case b-narrative
write_ticket "$P/$TICKET_REL" <<'EOF'
# 01: x

**Status:** done

本票合并后可能涉及部署，但这里只是叙述段，不是验收清单。

## 交接

- 阶段：dev → review
EOF
run_pmf evaluate --project "$P" --ticket 01 --mr 57
expect_out '^hit_b=false$' '正文叙述段不扫'

# ===========================================================================
section '4. 判据 C：dev Waiting item 启发式匹配'

setup_case c-link
write_default_ticket 'https://github.com/example/demo/pull/33'
export STUB_ITEMS_JSON='{"ok":true,"result":{"items":[{"number":301,"title":"demo-project #33 收口","status":"waiting","links":[{"kind":"url","ref":"https://github.com/example/demo/pull/33"}],"wait":null}]}}'
run_pmf evaluate --project "$P" --ticket 01 --mr 33
expect_out '^hit_c=true$' 'MR URL link 命中 C'
expect_out '^c_items=301$' 'C 命中的 item 号'
expect_out '^item=301$' '--item 取第一个'
run_pmf notify --project "$P" --ticket 01 --mr 33 --trigger merge
expect_out '^followup=sent$' 'C 命中 notify 发送'
if grep -Fq -- '--item 301' "$STUB_ORCA_LOG"; then ok 'C 命中带 --item 301'; else bad 'C 命中带 --item 301' "$(cat "$STUB_ORCA_LOG")"; fi
expect_body 'item #301' 'handoff 正文列命中 item'
expect_body '收口' 'handoff 正文含收口要求'

setup_case c-prlink
write_default_ticket ''
export STUB_ITEMS_JSON='{"ok":true,"result":{"items":[{"number":302,"title":"等 demo-project PR #34","status":"waiting","links":[{"kind":"pr","ref":"example/demo#34"}],"wait":null}]}}'
run_pmf evaluate --project "$P" --ticket 01 --mr 34
expect_out '^hit_c=true$' 'pr link repo#iid 命中 C'

setup_case c-waitnote
write_default_ticket ''
export STUB_ITEMS_JSON='{"ok":true,"result":{"items":[{"number":303,"title":"收口等待","status":"waiting","wait":{"text":"等 demo-project 的 MR !41 合入"},"links":[]}]}}'
run_pmf evaluate --project "$P" --ticket 01 --mr 41
expect_out '^hit_c=true$' 'wait note 的 MR !iid + 项目标识命中 C'
expect_out '^c_items=303$' 'wait note 命中 item 303'

setup_case c-ticketid
write_default_ticket ''
export STUB_ITEMS_JSON='{"ok":true,"result":{"items":[{"number":304,"title":"等 post-merge-followup/01 派工","status":"waiting","wait":null,"links":[]}]}}'
run_pmf evaluate --project "$P" --ticket 01
expect_out '^hit_c=true$' 'wait note/标题的 <feature>/<NN> 命中 C'

setup_case c-ticketfilelink
write_default_ticket ''
export STUB_ITEMS_JSON='{"ok":true,"result":{"items":[{"number":305,"title":"票文件 link","status":"waiting","wait":null,"links":[{"kind":"file","ref":".scratch/post-merge-followup/issues/01-followup-evaluator.md"}]}]}}'
run_pmf evaluate --project "$P" --ticket 01
expect_out '^hit_c=true$' '票文件路径 link 命中 C'

setup_case c-negative
write_default_ticket ''
export STUB_ITEMS_JSON='{"ok":true,"result":{"items":[{"number":306,"title":"裸票号 05","status":"waiting","wait":{"text":"等 05 派工"},"links":[]},{"number":307,"title":"别的项目 PR #33","status":"waiting","wait":{"text":"等 other-proj PR !33"},"links":[{"kind":"pr","ref":"someone/other-proj#33"}]}]}}'
run_pmf evaluate --project "$P" --ticket 01 --mr 33
expect_out '^hit_c=false$' '裸票号 / 别的项目同号 MR 不算命中'

setup_case c-multi
write_default_ticket 'https://github.com/example/demo/pull/35'
export STUB_ITEMS_JSON='{"ok":true,"result":{"items":[{"number":308,"title":"后一条","status":"waiting","links":[{"kind":"url","ref":"https://github.com/example/demo/pull/35"}],"wait":null},{"number":301,"title":"前一条","status":"waiting","links":[{"kind":"url","ref":"https://github.com/example/demo/pull/35"}],"wait":null}]}}'
run_pmf notify --project "$P" --ticket 01 --mr 35 --trigger merge
expect_out '^followup=sent$' '多 item 命中 notify 发送'
if grep -Fq -- '--item 301' "$STUB_ORCA_LOG"; then ok '--item 取升序第一个（301）'; else bad '--item 取升序第一个（301）' "$(cat "$STUB_ORCA_LOG")"; fi
expect_body 'item #301' '正文列第一个 item'
expect_body 'item #308' '正文列全部命中 item'

setup_case c-error-ab
printf '# 01: x\n\n**Post-merge:** 跑 sync-runtime 重启\n' > "$P/$TICKET_REL"
export STUB_ITEM_LIST_FAIL=1
run_pmf notify --project "$P" --ticket 01 --mr 36 --trigger merge
expect_out '^followup=sent$' 'C 读取失败但 B 命中仍发送'
expect_body 'C 未评估（item 列表读取失败）' 'handoff 正文注明 C 未评估'
if grep -Fq -- '--item' "$STUB_ORCA_LOG"; then bad 'C 未评估不带 --item' "$(cat "$STUB_ORCA_LOG")"; else ok 'C 未评估不带 --item'; fi

setup_case c-error-noab
write_default_ticket ''
export STUB_ITEM_LIST_FAIL=1
run_pmf notify --project "$P" --ticket 01 --mr 37 --trigger merge
expect_out '^followup=pending$' 'C 读取失败且 A/B 未命中 → pending'
expect_out '^reason=eval-error:item-list$' 'pending reason=eval-error:item-list'
if [ "$(ledger_field "$(key_of 01 37)" 2)" = "pending" ]; then ok '账本记 pending'; else bad '账本记 pending' "$(cat "$(ledger_file)" 2>/dev/null)"; fi
# 修好 item list 后 retry-pending 重评命中 C 并补发
unset STUB_ITEM_LIST_FAIL
export STUB_ITEMS_JSON='{"ok":true,"result":{"items":[{"number":309,"title":"等 demo-project PR #37","status":"waiting","links":[{"kind":"pr","ref":"example/demo#37"}],"wait":null}]}}'
POST_MERGE_NOW=1000060 run_pmf retry-pending --project "$P"
expect_out '^followup=sent$' 'retry-pending 重评命中 C 后补发'
if grep -Fq -- '--item 309' "$STUB_ORCA_LOG"; then ok 'retry 补发带 --item 309'; else bad 'retry 补发带 --item 309' "$(cat "$STUB_ORCA_LOG")"; fi

# ===========================================================================
section '5. 去重账本 / pending 状态机 / ALERT / resolved-on-retry / stale sending'

setup_case dedup
printf '# 01: x\n\n**Post-merge:** 跑 sync-runtime\n' > "$P/$TICKET_REL"
run_pmf notify --project "$P" --ticket 01 --mr 60 --trigger merge
expect_out '^followup=sent$' '首次 notify 发送成功'
KEY="$(key_of 01 60)"
if [ "$(ledger_field "$KEY" 2)" = "sent" ] && [ "$(ledger_field "$KEY" 5)" = "1" ]; then ok '账本 sent、attempts=1'; else bad '账本 sent、attempts=1' "$(cat "$(ledger_file)")"; fi
if [ "$(ledger_field "$KEY" 7)" = "msg_test_1" ]; then ok '账本记 msg_id'; else bad '账本记 msg_id' "$(cat "$(ledger_file)")"; fi
if [ "$(awk -F'\t' 'NR==1{print NF}' "$(ledger_file)")" = 8 ]; then ok '账本行 8 列 tab 分隔'; else bad '账本行 8 列 tab 分隔' "$(cat "$(ledger_file)")"; fi
run_pmf notify --project "$P" --ticket 01 --mr 60 --trigger watch
expect_out '^followup=duplicate$' '同键第二触发 duplicate'
if [ "$(send_calls)" = 1 ] && [ "$(ledger_lines)" = 1 ]; then ok '重复跳过：桩 orca 总发送 1 次、账本 1 行'; else bad '重复跳过：桩 orca 总发送 1 次、账本 1 行' "calls=$(send_calls) lines=$(ledger_lines)"; fi
# 同票第二张 MR → 新键再发
run_pmf notify --project "$P" --ticket 01 --mr 61 --trigger watch
expect_out '^followup=sent$' '同票第二张 MR 新键再发'
if [ "$(send_calls)" = 2 ] && [ "$(ledger_lines)" = 2 ]; then ok '新键独立成行'; else bad '新键独立成行' "calls=$(send_calls) lines=$(ledger_lines)"; fi

setup_case dedup-mr-token
write_default_ticket 'https://github.com/example/demo/pull/62'
printf '\n**Post-merge:** 跑 sync-runtime\n' >> "$P/$TICKET_REL"
run_pmf notify --project "$P" --ticket 01 --trigger merge
expect_out '^followup=sent$' '票面 **MR:** 链接归一 mr-token 发送'
if [ -n "$(ledger_row "$(key_of 01 62)")" ]; then ok 'mr-token 从票面 MR 链接归一为 repo#iid'; else bad 'mr-token 从票面 MR 链接归一为 repo#iid' "$(cat "$(ledger_file)")"; fi
run_pmf notify --project "$P" --ticket 01 --mr 62 --trigger watch
expect_out '^followup=duplicate$' 'watch 主触发与票面 MR 归一后同键 duplicate'

setup_case pending
printf '# 01: x\n\n**Post-merge:** 跑 sync-runtime\n' > "$P/$TICKET_REL"
OUT="$(STUB_SEND_FAIL=1 bash "$PMF" notify --project "$P" --ticket 01 --mr 63 --trigger merge 2>"$D/err")"
RC=$?; ERR="$(cat "$D/err")"; ALL="$OUT
$ERR"
expect_out '^followup=pending$' '首次发送失败 → followup=pending'
expect_out '^reason=send-failed:rc=1$' '失败 reason 记录'
expect_all 'WARN' '发送失败记 WARN'
KEY="$(key_of 01 63)"
if [ "$(ledger_field "$KEY" 2)" = "pending" ] && [ "$(ledger_field "$KEY" 5)" = "1" ]; then ok '账本 pending、attempts=1'; else bad '账本 pending、attempts=1' "$(cat "$(ledger_file)")"; fi
# 60s 内 retry-pending 不发
POST_MERGE_NOW=1000030 run_pmf retry-pending --project "$P"
expect_out '^followup=noop$' '退避 60s 内 retry-pending 不发'
if [ "$(send_calls)" = 1 ]; then ok '退避内无新发送尝试'; else bad '退避内无新发送尝试' "calls=$(send_calls)"; fi
# +60 后重试成功
POST_MERGE_NOW=1000060 run_pmf retry-pending --project "$P"
expect_out '^followup=sent$' '+60s retry-pending 重试成功'
if [ "$(ledger_field "$KEY" 2)" = "sent" ] && [ "$(ledger_field "$KEY" 7)" = "msg_test_1" ]; then ok '重试成功置 sent 记 msg_id'; else bad '重试成功置 sent 记 msg_id' "$(cat "$(ledger_file)")"; fi
if [ "$(send_calls)" = 2 ]; then ok '重试总调用 2（1 失败 + 1 成功，成功发送 1 次）'; else bad '重试总调用 2（1 失败 + 1 成功，成功发送 1 次）' "calls=$(send_calls)"; fi
expect_last_body '触发：merge' 'retry-pending 沿用原始 merge trigger'
POST_MERGE_NOW=1000200 run_pmf retry-pending --project "$P"
expect_out '^followup=noop$' 'sent 后不再重试'

setup_case pending-watch-trigger
printf '# 01: x\n\n**Post-merge:** 跑 sync-runtime\n' > "$P/$TICKET_REL"
OUT="$(STUB_SEND_FAIL=1 bash "$PMF" notify --project "$P" --ticket 01 --mr 69 --trigger watch 2>"$D/err")"
RC=$?; ERR="$(cat "$D/err")"; ALL="$OUT
$ERR"
expect_out '^followup=pending$' 'watch trigger 首次失败 pending'
POST_MERGE_NOW=1000060 run_pmf retry-pending --project "$P"
expect_out '^followup=sent$' 'watch trigger pending 重试成功'
expect_last_body '触发：watch' 'retry-pending 还原 watch trigger（不写成 merge）'

setup_case retry-ticket-file
mkdir -p "$P/.scratch/feature-a/issues" "$P/.scratch/feature-b/issues"
write_ticket "$P/.scratch/feature-a/issues/01-real.md" <<'EOF'
# 01: real

**Status:** done

**Post-merge:** 跑 sync-runtime 并重启 ticket-watch
EOF
write_ticket "$P/.scratch/feature-b/issues/01-other.md" <<'EOF'
# 01: other

**Status:** done

## 验收

- [ ] 普通验收无关键词
EOF
touch -t 203001010000 "$P/.scratch/feature-b/issues/01-other.md"
KEY="$(key_of 01 69)"
OUT="$(STUB_SEND_FAIL=1 bash "$PMF" notify --project "$P" --ticket-file "$P/.scratch/feature-a/issues/01-real.md" --mr 69 --trigger merge 2>"$D/err")"
RC=$?; ERR="$(cat "$D/err")"; ALL="$OUT
$ERR"
expect_out '^followup=pending$' '同票号跨目录 --ticket-file 发送失败 pending'
if [ "$(ledger_field "$KEY" 2)" = "pending" ]; then ok '跨目录用例账本 pending'; else bad '跨目录用例账本 pending' "$(cat "$(ledger_file)" 2>/dev/null)"; fi
if [ -f "$POST_MERGE_STATE_DIR/post-merge-followup.context.json" ] && grep -Fq 'feature-a/issues/01-real.md' "$POST_MERGE_STATE_DIR/post-merge-followup.context.json"; then ok 'context.json 持久化 ticket_file'; else bad 'context.json 持久化 ticket_file' "$(cat "$POST_MERGE_STATE_DIR/post-merge-followup.context.json" 2>/dev/null)"; fi
POST_MERGE_NOW=1000060 run_pmf retry-pending --project "$P"
expect_out '^followup=sent$' '跨目录 pending 重试发送成功'
expect_out '^hit_b=true$' '重评还原原票文件并命中 B'
expect_out '^ticket_file=.*feature-a/issues/01-real\.md$' '重评使用持久化的原票文件'
expect_no_out '01-other' '重评未退回按 mtime 选票'
expect_last_body '跑 sync-runtime 并重启 ticket-watch' '重发正文保留原票 B 动作'

setup_case alert
printf '# 01: x\n\n**Post-merge:** 跑 sync-runtime\n' > "$P/$TICKET_REL"
KEY="$(key_of 01 64)"
OUT="$(STUB_SEND_FAIL=1 bash "$PMF" notify --project "$P" --ticket 01 --mr 64 --trigger merge 2>"$D/err")"
RC=$?; ERR="$(cat "$D/err")"; ALL="$OUT
$ERR"
expect_out '^followup=pending$' 'ALERT 用例首次失败 pending'
# 持续失败：+60 / +120 不 ALERT
OUT="$(STUB_SEND_FAIL=1 POST_MERGE_NOW=1000060 bash "$PMF" retry-pending --project "$P" 2>"$D/err")"
RC=$?; ERR="$(cat "$D/err")"; ALL="$OUT
$ERR"
expect_no_all 'ALERT' '+60s 无 ALERT'
OUT="$(STUB_SEND_FAIL=1 POST_MERGE_NOW=1000120 bash "$PMF" retry-pending --project "$P" 2>"$D/err")"
RC=$?; ERR="$(cat "$D/err")"; ALL="$OUT
$ERR"
expect_no_all 'ALERT' '+120s 无 ALERT'
# +901s：首次 ALERT
OUT="$(STUB_SEND_FAIL=1 POST_MERGE_NOW=1000901 bash "$PMF" retry-pending --project "$P" 2>"$D/err")"
RC=$?; ERR="$(cat "$D/err")"; ALL="$OUT
$ERR"
expect_out '^followup=pending$' '+901s 仍失败保持 pending'
if printf '%s' "$ALL" | grep -c '^ALERT ' | grep -qx 1; then ok '超 900s 首次记一条 ALERT'; else bad '超 900s 首次记一条 ALERT' "$(printf '%s' "$ALL" | tr '\n' '|')"; fi
if [ "$(ledger_field "$KEY" 6)" = "1" ]; then ok '账本 alerted=1'; else bad '账本 alerted=1' "$(cat "$(ledger_file)")"; fi
# 再失败不重复 ALERT
OUT="$(STUB_SEND_FAIL=1 POST_MERGE_NOW=1000961 bash "$PMF" retry-pending --project "$P" 2>"$D/err")"
RC=$?; ERR="$(cat "$D/err")"; ALL="$OUT
$ERR"
expect_out '^followup=pending$' '+961s 仍按 60s 重试'
expect_no_all 'ALERT' 'ALERT 只记一次不再重复'

setup_case resolved
write_default_ticket ''
export STUB_ITEMS_JSON='{"ok":true,"result":{"items":[{"number":301,"title":"等 demo-project PR #65","status":"waiting","links":[{"kind":"pr","ref":"example/demo#65"}],"wait":null}]}}'
KEY="$(key_of 01 65)"
OUT="$(STUB_SEND_FAIL=1 bash "$PMF" notify --project "$P" --ticket 01 --mr 65 --trigger merge 2>"$D/err")"
RC=$?; ERR="$(cat "$D/err")"; ALL="$OUT
$ERR"
expect_out '^followup=pending$' 'resolved 用例首次失败 pending'
# Waiting item 已收口
export STUB_ITEMS_JSON='{"ok":true,"result":{"items":[]}}'
CALLS_BEFORE="$(send_calls)"
POST_MERGE_NOW=1000060 run_pmf retry-pending --project "$P"
expect_out '^followup=resolved$' 'pending 重评不再命中 → resolved'
expect_all 'resolved-on-retry' '输出含 resolved-on-retry'
if [ "$(ledger_field "$KEY" 2)" = "sent" ] && [ "$(ledger_field "$KEY" 8)" = "resolved-on-retry" ]; then ok '账本置 sent reason=resolved-on-retry'; else bad '账本置 sent reason=resolved-on-retry' "$(cat "$(ledger_file)")"; fi
if [ "$(send_calls)" = "$CALLS_BEFORE" ]; then ok 'resolved-on-retry 不发消息'; else bad 'resolved-on-retry 不发消息' "calls=$(send_calls) before=$CALLS_BEFORE"; fi

setup_case stale-sending
printf '# 01: x\n\n**Post-merge:** 跑 sync-runtime\n' > "$P/$TICKET_REL"
KEY="$(key_of 01 66)"
mkdir -p "$POST_MERGE_STATE_DIR"
printf '%s\tsending\t1000000\t1000000\t1\t0\t-\t-\n' "$KEY" > "$(ledger_file)"
# 未超 600s：跳过
POST_MERGE_NOW=1000500 run_pmf retry-pending --project "$P"
expect_out '^followup=noop$' 'sending 未超 600s 跳过'
if [ "$(send_calls)" = 0 ]; then ok '未超 600s 不发送'; else bad '未超 600s 不发送' "calls=$(send_calls)"; fi
# 超 600s：接管重试
POST_MERGE_NOW=1000600 run_pmf retry-pending --project "$P"
expect_out '^followup=sent$' 'sending 超 600s 被当作 pending 接管重试'
if [ "$(ledger_field "$KEY" 2)" = "sent" ]; then ok '接管后 sent'; else bad '接管后 sent' "$(cat "$(ledger_file)")"; fi

setup_case retry-a-files
printf '# 01: x\n\n# 普通票\n' > "$P/$TICKET_REL"
printf 'scripts/stall-watch.sh\n' > "$D/files.txt"
OUT="$(STUB_SEND_FAIL=1 bash "$PMF" notify --project "$P" --ticket 01 --mr 67 --files "$D/files.txt" --trigger merge 2>"$D/err")"
RC=$?; ERR="$(cat "$D/err")"; ALL="$OUT
$ERR"
expect_out '^followup=pending$' 'A 命中发送失败 pending'
POST_MERGE_NOW=1000060 run_pmf retry-pending --project "$P"
expect_out '^followup=sent$' 'pending 重评仍判 A 命中（--files 上下文保留）并发送'
expect_out '^hit_a=true$' '重评 hit_a=true'
expect_body 'scripts/stall-watch.sh' '重试 handoff 仍列出 A 命中文件'

setup_case ledger-invalid
printf '# 01: x\n\n**Post-merge:** 跑 sync-runtime\n' > "$P/$TICKET_REL"
mkdir -p "$POST_MERGE_STATE_DIR"
printf 'garbage line\n%s\tsent\t1000000\t1000000\t1\t0\tmsg_x\t-\n' "$(key_of 01 68)" > "$(ledger_file)"
run_pmf notify --project "$P" --ticket 01 --mr 68 --trigger merge
expect_rc 0 '账本含非法行仍 exit 0'
expect_all 'WARN' '非法行跳过并记 WARN'
expect_out '^followup=duplicate$' '非法行不影响合法 sent 行判 duplicate'

setup_case ticket-error
# --ticket-file 缺失且可派生 key（--commit）→ pending eval-error:ticket
run_pmf notify --project "$P" --ticket 01 --ticket-file "$D/no-such-ticket.md" --commit abcdef1234567890 --trigger merge
expect_out '^followup=pending$' '票文件读不到 → pending'
expect_out '^reason=eval-error:ticket$' '票文件读不到 reason=eval-error:ticket'
KEY="demo-project|01|commit:abcdef1234567890"
if [ "$(ledger_field "$KEY" 2)" = "pending" ]; then ok '票文件失败写 pending'; else bad '票文件失败写 pending' "$(cat "$(ledger_file)" 2>/dev/null)"; fi

# ===========================================================================
section '6. 并发单飞与锁 TTL'

setup_case concurrency
printf '# 01: x\n\n**Post-merge:** 跑 sync-runtime\n' > "$P/$TICKET_REL"
export STUB_SEND_SLEEP=0.6
POST_MERGE_NOW=1000000 bash "$PMF" notify --project "$P" --ticket 01 --mr 70 --trigger merge >"$D/o1" 2>"$D/e1" &
PID1=$!
sleep 0.1
POST_MERGE_NOW=1000000 bash "$PMF" notify --project "$P" --ticket 01 --mr 70 --trigger watch >"$D/o2" 2>"$D/e2" &
PID2=$!
wait "$PID1"; wait "$PID2"
OUT="$(cat "$D/o1" "$D/o2")"
ALL="$OUT
$(cat "$D/e1" "$D/e2")"
RC=0
if [ "$(send_calls)" = 1 ] && [ "$(body_calls)" = 1 ]; then ok '两个 notify 并行同键：桩 orca 只发送 1 次'; else bad '两个 notify 并行同键：桩 orca 只发送 1 次' "calls=$(send_calls) body=$(body_calls)"; fi
if printf '%s' "$OUT" | grep -q '^followup=sent$' && [ "$(printf '%s' "$OUT" | grep -c '^followup=duplicate$')" -ge 1 ]; then ok '一方 sent、另一方 duplicate'; else bad '一方 sent、另一方 duplicate' "$(printf '%s' "$OUT" | tr '\n' '|')"; fi
if [ "$(ledger_lines)" = 1 ] && [ "$(ledger_field "$(key_of 01 70)" 2)" = "sent" ]; then ok '并发后账本 sent 1 行'; else bad '并发后账本 sent 1 行' "$(cat "$(ledger_file)")"; fi
if [ ! -e "$POST_MERGE_STATE_DIR/.post-merge-followup.lock" ]; then ok '锁已释放'; else bad '锁已释放' "$(ls -la "$POST_MERGE_STATE_DIR")"; fi

setup_case stale-lock
printf '# 01: x\n\n**Post-merge:** 跑 sync-runtime\n' > "$P/$TICKET_REL"
mkdir -p "$POST_MERGE_STATE_DIR/.post-merge-followup.lock"
printf '0\n' > "$POST_MERGE_STATE_DIR/.post-merge-followup.lock/started"
POST_MERGE_NOW=1000000 run_pmf notify --project "$P" --ticket 01 --mr 71 --trigger merge
expect_rc 0 'stale 锁 TTL 回收后 exit 0'
expect_out '^followup=sent$' 'stale 锁回收后正常发送'
if [ ! -e "$POST_MERGE_STATE_DIR/.post-merge-followup.lock" ]; then ok '回收后的锁已清理'; else bad '回收后的锁已清理' "$(ls -la "$POST_MERGE_STATE_DIR")"; fi

# ===========================================================================
section '7. 发送契约（参数/主题/正文）与 --from'

setup_case send-contract
write_default_ticket 'https://github.com/example/demo/pull/80'
printf 'scripts/stall-watch.sh\n' > "$D/files.txt"
printf '\n- [ ] 合并后跑 sync-runtime.sh 并回读 --check\n' >> "$P/$TICKET_REL"
# 避免 B 与 A 同时命中太乱：重写票面只保留 A
printf '# 01: x\n\n**Status:** done\n**MR:** https://github.com/example/demo/pull/80\n' > "$P/$TICKET_REL"
run_pmf notify --project "$P" --ticket 01 --mr 80 --commit 0123456789abcdef0123456789abcdef01234567 --files "$D/files.txt" --trigger merge --from bot:merge-butler
expect_out '^followup=sent$' '发送契约用例发送成功'
CALL_LINE="$(tail -1 "$STUB_ORCA_LOG")"
case "$CALL_LINE" in
  *"--to bot:dev-butler"*) ok '调用 --to bot:dev-butler' ;;
  *) bad '调用 --to bot:dev-butler' "$CALL_LINE" ;;
esac
case "$CALL_LINE" in
  *"--type handoff"*) ok '调用 --type handoff' ;;
  *) bad '调用 --type handoff' "$CALL_LINE" ;;
esac
case "$CALL_LINE" in
  *"--chat"*) bad '不传 --chat new（默认 Home）' "$CALL_LINE" ;;
  *) ok '不传 --chat new（默认 Home）' ;;
esac
case "$CALL_LINE" in
  *"--from bot:merge-butler"*) ok '显式 --from 透传' ;;
  *) bad '显式 --from 透传' "$CALL_LINE" ;;
esac
if printf '%s' "$CALL_LINE" | grep -qE -- '--subject 合入后回流 · demo-project 01 example/demo#80 · A'; then ok '主题格式：合入后回流 · project NN MR · 命中组合'; else bad '主题格式：合入后回流 · project NN MR · 命中组合' "$CALL_LINE"; fi
expect_body '## 判据与证据' '正文含判据与证据'
expect_body 'scripts/stall-watch.sh' '正文含 A 命中文件'
expect_body '## 合并信息' '正文含合并信息'
expect_body 'demo-project' '正文含项目'
expect_body '01' '正文含票号'
expect_body 'example/demo#80' '正文含 MR 标识'
expect_body '0123456789abcdef0123456789abcdef01234567' '正文含 merge commit'
expect_body '## 需执行项' '正文含需执行项 checklist'
expect_body '- [ ] ' '正文 checklist 使用 - [ ]'
expect_body '## 回读与证据要求' '正文含回读与证据要求'
expect_body '## 当前 sync-runtime.sh --check 漂移快照' '正文含漂移快照'
expect_body '## 去重声明' '正文含去重声明'
expect_body '只通知一次' '正文含只通知一次声明'
# 发送身份被拒 → pending
setup_case bad-from
printf '# 01: x\n\n**Post-merge:** 跑 sync-runtime\n' > "$P/$TICKET_REL"
OUT="$(STUB_SEND_BADFROM=1 bash "$PMF" notify --project "$P" --ticket 01 --mr 81 --trigger merge --from bad:handle 2>"$D/err")"
RC=$?; ERR="$(cat "$D/err")"; ALL="$OUT
$ERR"
expect_out '^followup=pending$' 'CLI 拒绝身份走 pending'
if [ "$(ledger_field "$(key_of 01 81)" 2)" = "pending" ]; then ok '身份被拒账本 pending'; else bad '身份被拒账本 pending' "$(cat "$(ledger_file)")"; fi

setup_case default-from
printf '# 01: x\n\n**Post-merge:** 跑 sync-runtime\n' > "$P/$TICKET_REL"
OUT="$(env -u ORCA_AGENT_SESSION_ID -u ORCA_TERMINAL_HANDLE -u ORCA_AGENT_SESSION_SPAWN_TOKEN -u ORCA_STRUCTURED_SESSION \
  POST_MERGE_NOW=1000000 POST_MERGE_STATE_DIR="$D/state" POST_MERGE_ORCA_BIN="$D/bin/orca" ORCA_BOT_PROJECTS="$D/registry.md" \
  STUB_ORCA_LOG="$STUB_ORCA_LOG" STUB_BODY_LOG="$STUB_BODY_LOG" \
  bash "$PMF" notify --project "$P" --ticket 01 --mr 82 --trigger watch 2>"$D/err")"
RC=$?
ERR="$(cat "$D/err")"; ALL="$OUT
$ERR"
expect_out '^followup=sent$' '无 ORCA 会话环境（watcher）notify 成功'
if grep -Fq -- '--from bot:ticket-watch' "$STUB_ORCA_LOG"; then ok 'watcher 无会话环境自动带 --from bot:ticket-watch'; else bad 'watcher 无会话环境自动带 --from bot:ticket-watch' "$(cat "$STUB_ORCA_LOG")"; fi

# ===========================================================================
section '8. retry-pending / 项目 slug / 无到期立即返回'

setup_case retry-empty
run_pmf retry-pending --project "$P"
expect_rc 0 '无账本 retry-pending exit 0'
expect_out '^followup=noop$' '无到期行立即返回 noop'
if [ "$(send_calls)" = 0 ]; then ok '无到期行不调发送'; else bad '无到期行不调发送' "calls=$(send_calls)"; fi
if [ ! -e "$(ledger_file)" ]; then ok '无账本时不创建账本'; else bad '无账本时不创建账本' "$(ls -la "$POST_MERGE_STATE_DIR")"; fi

setup_case project-slug
printf '# 01: x\n\n**Post-merge:** 跑 sync-runtime\n' > "$P/$TICKET_REL"
mkdir -p "$D"
printf '# registry\n\n## 项目\n\n| slug | path | remote | default_branch |\n|---|---|---|---|\n| demo-slug | %s | https://github.com/example/demo.git | main |\n' "$P" > "$D/registry.md"
run_pmf notify --project demo-slug --ticket 01 --mr 90 --trigger merge
expect_out '^followup=sent$' '--project <slug> 从注册表解析并发送'
if [ -n "$(ledger_row 'demo-slug|01|example/demo#90')" ]; then ok 'slug 进入去重键与账本'; else bad 'slug 进入去重键与账本' "$(cat "$(ledger_file)" 2>/dev/null)"; fi

setup_case retry-notdue
printf '# 01: x\n\n**Post-merge:** 跑 sync-runtime\n' > "$P/$TICKET_REL"
run_pmf notify --project "$P" --ticket 01 --mr 91 --trigger merge
POST_MERGE_NOW=1000030 run_pmf retry-pending --project "$P"
expect_out '^followup=noop$' 'retry-pending 无到期行返回 noop（sent 行不处理）'

# ---------------------------------------------------------------------------
section '9. 生产 ~/.orca 隔离与结构断言'
PROD_VERDICT="$(prod_state_verdict "$PROD_HOME" "$PROD_BEFORE" "$WORK")"
PROD_RC=$?
if [ "$PROD_RC" = 0 ] || [ "$PROD_RC" = 3 ]; then ok "生产 ~/.orca 状态未泄漏（${PROD_VERDICT}）"; else bad '生产 ~/.orca 状态未泄漏' "$PROD_VERDICT"; fi
# 结构断言：发送与去重只在 eval 脚本一侧可继续扩展（调用方测试补齐）；至少校验不变量：
if grep -Fq -- "orca orchestration send" "$PMF"; then ok '发送调用在 post-merge-followup.sh'; else bad '发送调用在 post-merge-followup.sh' '脚本没有 orchestration send'; fi
if grep -Fq 'post-merge-followup.tsv' "$PMF"; then ok '账本文件路径在 post-merge-followup.sh'; else bad '账本文件路径在 post-merge-followup.sh' '脚本没有 ledger path'; fi
# var-braces lint 覆盖新脚本
if bash "$ROOT/scripts/tests/test-var-braces.sh" >/dev/null 2>&1; then ok '$var 后紧贴非 ASCII lint 通过'; else bad '$var 后紧贴非 ASCII lint 通过' "$(bash "$ROOT/scripts/tests/test-var-braces.sh" 2>&1 | tail -5)"; fi

printf '\n'
if [ "$FAIL" -eq 0 ]; then
  printf '\033[32m结果：%d 通过，%d 失败\033[0m\n' "$PASS" "$FAIL"
  exit 0
fi
printf '\033[31m结果：%d 通过，%d 失败\033[0m%s\n' "$PASS" "$FAIL" "$FAILED_NAMES"
exit 1
