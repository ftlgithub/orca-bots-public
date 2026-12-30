#!/usr/bin/env bash
# scan-claim.sh 的自检：读取器接线、禁用节点、round 快照、轮次身份、续期、释放守卫、快照失败回滚。
#
# 用临时 git 仓 + 桩 effective.sh，SCAN_CLAIM_DIR 指向临时目录，
# 不碰真实 ~/.orca/scan-locks，也不碰真实项目与真实读取器。
#
# 用法：./scripts/tests/test-scan-claim.sh
# 退出码：0 全过；1 有失败。
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck disable=SC1091
. "$ROOT/scripts/tests/test_isolation_lib.sh"
PROD_HOME="$HOME"
SCAN_CLAIM="$ROOT/scripts/scan-claim.sh"
[ -f "$SCAN_CLAIM" ] || { echo "找不到 $SCAN_CLAIM" >&2; exit 2; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/scan-claim-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
export HOME="$WORK/home"
mkdir -p "$HOME"
case "$HOME" in "$WORK"/*) ;; *) echo "测试隔离失败：HOME 不在临时目录：$HOME" >&2; exit 2 ;; esac
PROD_BEFORE="$(prod_state_snapshot "$PROD_HOME")"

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

ok() { PASS=$((PASS + 1)); printf '  \033[32m✓\033[0m %s\n' "$1"; }
bad() {
  FAIL=$((FAIL + 1))
  FAILED_NAMES="$FAILED_NAMES
  - $CASE: $1${2:+（$2）}"
  printf '  \033[31m✗\033[0m %s\n' "$1"
  [ -n "${2:-}" ] && printf '      %s\n' "$2"
}
note() { printf '  \033[36m·\033[0m %s\n' "$1"; }
section() { printf '\n\033[1m%s\033[0m\n' "$1"; }

# 桩读取器：yes=有配置 no=未配置 fail=探测/读取失败 disabled=节点禁用 badscan=字段非法。
# 每次调用都往 STUB_COUNT_FILE 记一行，用来断言「一次 claim 只读一次图」。
write_reader() {
  cat > "$BIN/effective.sh" <<'STUB'
#!/usr/bin/env bash
case "${1:-}" in
  resolve) ;;
  *) echo "stub: 只支持 resolve" >&2; exit 2 ;;
esac
shift
[ -n "${STUB_RESOLVE_SLEEP:-}" ] && sleep "$STUB_RESOLVE_SLEEP"
project=""
node=""
while [ $# -gt 0 ]; do
  case "$1" in
    --project) project="${2:-}"; shift 2 ;;
    --node) node="${2:-}"; shift 2 ;;
    *) shift ;;
  esac
done
if [ -n "${STUB_COUNT_FILE:-}" ]; then
  printf 'resolve\n' >> "$STUB_COUNT_FILE"
fi
case "${STUB_EFFECTIVE:-yes}" in
  fail)
    echo "stub: 探测失败" >&2
    echo "error=probe-failed" >&2
    exit 1
    ;;
  no)
    printf '{"source":"hardcoded","source_hash":null,"default_branch":"main","ref":"origin/main","ref_commit":"%s","read_at":"2026-12-13T00:00:00Z","node":null,"nodes":null}\n' \
      "${STUB_REF_COMMIT:-deadbeef}"
    ;;
  yes | disabled | badscan | manual)
    enabled=true
    mode=auto
    [ "${STUB_EFFECTIVE}" = disabled ] && enabled=false
    [ "${STUB_EFFECTIVE}" = manual ] && mode=manual
    case "$node" in
      dev) scan='["ready-for-agent","changes-requested"]'; write='{"pass":"review-approved","fail":"ready-for-agent","spec":"needs-spec-rework"}'; working='in-progress' ;;
      review) scan='["in-review"]'; write='{"pass":"review-approved","fail":"changes-requested","spec":"needs-spec-rework"}'; working='' ;;
      qa) scan='["review-approved"]'; write='{"pass":"ready-to-merge","fail":"changes-requested","spec":"needs-spec-rework"}'; working='' ;;
      merge) scan='["ready-to-merge"]'; write='{"pass":"done","fail":"changes-requested","spec":"needs-spec-rework"}'; working='' ;;
      spec) scan='["needs-spec-rework"]'; write='{"pass":"ready-for-agent"}'; working='' ;;
      *) echo "stub: 未知节点 $node" >&2; exit 1 ;;
    esac
    [ "${STUB_EFFECTIVE}" = badscan ] && scan='"not-an-array"'
    extra=""
    [ -n "$working" ] && extra=",\"working\":\"$working\""
    printf '{"source":"effective","source_hash":"%s","default_branch":"main","ref":"origin/main","ref_commit":"%s","read_at":"2026-12-13T00:00:00Z","node":{"id":"%s","enabled":%s,"mode":"%s","scan":%s,"write":%s},"nodes":{"%s":{"id":"%s","enabled":%s,"scan":%s,"write":%s%s}}}\n' \
      "${STUB_HASH:-sha256:stub}" "${STUB_REF_COMMIT:-deadbeef}" "$node" "$enabled" "$mode" "$scan" "$write" "$node" "$node" "$enabled" "$scan" "$write" "$extra"
    ;;
  *)
    echo "stub: 未知 STUB_EFFECTIVE" >&2
    exit 1
    ;;
esac
STUB
  chmod +x "$BIN/effective.sh"
}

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
  git -C "$P" config user.name "scan-claim test"
  git -C "$P" config commit.gpgsign false
  printf 'demo\n' > "$P/README.md"
  git -C "$P" add README.md
  git -C "$P" commit -q -m init
  git -C "$P" remote add origin "$REMOTE"
  git -C "$P" push -q -u origin main
  PP="$(cd "$P" && pwd -P)"
  cp "$SCAN_CLAIM" "$BIN/scan-claim.sh"
  chmod +x "$BIN/scan-claim.sh"
  cp "$ROOT/scripts/scan-claim-lock.sh" "$BIN/scan-claim-lock.sh"
  cp "$ROOT/scripts/scan-claim-effective.sh" "$BIN/scan-claim-effective.sh"
  cp "$ROOT/scripts/scan-claim-claim.sh" "$BIN/scan-claim-claim.sh"
  cp "$ROOT/scripts/scan-claim-json.py" "$BIN/scan-claim-json.py"
  chmod +x "$BIN/scan-claim-json.py"
  cp "$ROOT/scripts/predicates.sh" "$BIN/predicates.sh"
  cp "$ROOT/scripts/notify.sh" "$BIN/notify.sh"
  chmod +x "$BIN/notify.sh"
  cp "$ROOT/scripts/ticket-brief.sh" "$BIN/ticket-brief.sh"
  chmod +x "$BIN/ticket-brief.sh"
  write_reader
  # 桩 orca：agent show <sid> 只对 STUB_ALIVE_FILE 里列出的 session 报存在。
  cat > "$BIN/orca" <<'STUB'
#!/usr/bin/env bash
if [ "${1:-}" = agent ] && [ "${2:-}" = show ]; then
  [ -n "${STUB_ORCA_CALLS:-}" ] && printf 'call\n' >> "$STUB_ORCA_CALLS"
  sid="${3:-}"
  state=""
  if [ -n "$sid" ] && [ -f "${STUB_ALIVE_FILE:-}" ]; then
    state="$(awk -v id="$sid" '$1 == id { print $2; exit }' "$STUB_ALIVE_FILE")"
  fi
  case "$state" in
    working | idle | waiting) echo "stub-bot · opencode2 chat · ${state}" ;;
    done) echo "stub-bot · opencode2 chat · done" ;;
    closed) echo "Agent orca_session_id:${sid} (chat) isn't open in any workspace right now." ;;
    weird) echo "something the CLI never prints" ;;
    *) echo "No agent ${sid} on this Orca." ;;
  esac
  exit 0
fi
echo "stub orca: unexpected args: $*" >&2
exit 9
STUB
  chmod +x "$BIN/orca"
  export ORCA_CLI="$BIN/orca" STUB_ALIVE_FILE="$d/alive-sessions" STUB_ORCA_CALLS="$d/orca-calls"
  : > "$STUB_ALIVE_FILE" "$STUB_ORCA_CALLS"
  unset ORCA_AGENT_SESSION_ID
  export SCAN_CLAIM_DIR="$LOCKS" SCAN_CLAIM_TTL_SECONDS=720 STUB_EFFECTIVE=yes STUB_REF_COMMIT=deadbeef
  export ORCA_BIN_DIR="$BIN" EFFECTIVE_STATE_DIR="$d/runtime" STUB_COUNT_FILE="$d/resolve.count"
  unset STUB_HASH RUNTIME_NOW NOTIFY_STATE_DIR STUB_RESOLVE_SLEEP
  : > "$STUB_COUNT_FILE"
  printf '\n--- %s ---\n' "$CASE"
}

ticket() { printf '# %s\n\n**Status:** %s\n\n- [ ] box\n' "$1" "$2" > "$P/.scratch/demo/issues/$1.md"; }

lockkey() { printf '%s-%s' "$(basename "$PP")" "$(printf '%s' "$PP" | cksum | awk '{print $1}')"; }
lock_of() { printf '%s/%s/%s.lock' "$LOCKS" "$(lockkey)" "$1"; }

run() { OUT="$( ( cd "$PP" && "$BIN/scan-claim.sh" "$@" ) 2>&1 )"; RC=$?; }

reader_calls() { wc -l < "$STUB_COUNT_FILE" 2>/dev/null | tr -d ' '; }

expect_eq() {
  if [ "$1" = "$2" ]; then ok "$3"; else bad "$3" "期望 $2 实际 $1"; fi
}

expect_log() { # path expr desc
  if python3 - "$1" "$2" <<'PY'
import json
import sys
try:
    with open(sys.argv[1], encoding="utf-8") as handle:
        rows = [json.loads(line) for line in handle if line.strip()]
except Exception:
    raise SystemExit(1)
try:
    good = bool(eval(sys.argv[2], {"rows": rows}))
except Exception:
    good = False
raise SystemExit(0 if good else 1)
PY
  then ok "$3"; else bad "$3" "日志断言失败：$2"; fi
}

setup_dev_precheck() { # worker_count
  DEV_HOME="$WORK/$CASE/home"
  mkdir -p "$DEV_HOME/.orca/bin"
  cp "$SCAN_CLAIM" "$DEV_HOME/.orca/bin/scan-claim.sh"
  chmod +x "$DEV_HOME/.orca/bin/scan-claim.sh"
  cp "$ROOT/scripts/scan-claim-lock.sh" "$DEV_HOME/.orca/bin/scan-claim-lock.sh"
  cp "$ROOT/scripts/scan-claim-effective.sh" "$DEV_HOME/.orca/bin/scan-claim-effective.sh"
  cp "$ROOT/scripts/scan-claim-claim.sh" "$DEV_HOME/.orca/bin/scan-claim-claim.sh"
  cp "$ROOT/scripts/scan-claim-json.py" "$DEV_HOME/.orca/bin/scan-claim-json.py"
  chmod +x "$DEV_HOME/.orca/bin/scan-claim-json.py"
  cp "$ROOT/scripts/predicates.sh" "$DEV_HOME/.orca/bin/predicates.sh"
  cp "$BIN/effective.sh" "$DEV_HOME/.orca/bin/effective.sh"
  chmod +x "$DEV_HOME/.orca/bin/effective.sh"
  DEV_ORCA="$BIN/orca"
  cat > "$DEV_ORCA" <<EOF
#!/usr/bin/env bash
if [ "\${1:-}" != "orchestration" ]; then exit 2; fi
python3 - <<'PY'
import json
print(json.dumps({"result": {"workers": [{"liveness": "running", "workspace": "u::${PP}/0%d-x" % i} for i in range($1)]}}))
PY
EOF
  chmod +x "$DEV_ORCA"
}

run_dev_precheck() {
  OUT="$( cd "$PP" && HOME="$DEV_HOME" ORCA_CLI="$DEV_ORCA" "$ROOT/scripts/dev-precheck.sh" "$PP" 2>&1 )"
  RC=$?
}

expect_rc() {
  if [ "$RC" = "$1" ]; then ok "$2（rc=${RC}）"; else bad "$2" "期望 rc=$1 实际 rc=${RC}，输出：$(printf '%s' "$OUT" | tr '\n' '|')"; fi
}
expect_out() {
  if printf '%s' "$OUT" | grep -qE "$1"; then ok "$2"; else bad "$2" "输出里没有 /$1/：$(printf '%s' "$OUT" | tr '\n' '|')"; fi
}
expect_no_out() {
  if printf '%s' "$OUT" | grep -qE "$1"; then bad "$2" "输出里不该有 /$1/：$(printf '%s' "$OUT" | tr '\n' '|')"; else ok "$2"; fi
}
expect_lock_present() {
  if [ -d "$(lock_of "$1")" ]; then ok "$2"; else bad "$2" "锁不存在：$(lock_of "$1")"; fi
}
expect_lock_absent() {
  if [ ! -d "$(lock_of "$1")" ]; then ok "$2"; else bad "$2" "锁仍在：$(lock_of "$1")"; fi
}

# 快照断言：expr 里用 d 表示 round.json 解析结果。
expect_snapshot() {
  local node="$1" expr="$2" desc="$3"
  if python3 - "$(lock_of "$node")/round.json" "$expr" <<'PY'
import json
import sys
try:
    with open(sys.argv[1], encoding="utf-8") as handle:
        data = json.load(handle)
except Exception:
    raise SystemExit(1)
try:
    good = bool(eval(sys.argv[2], {"d": data}))
except Exception:
    good = False
raise SystemExit(0 if good else 1)
PY
  then ok "$desc"; else bad "$desc" "快照断言失败：$expr"; fi
}

json_get() {
  python3 - "$(lock_of "$1")/round.json" "$2" <<'PY'
import json
import sys
try:
    with open(sys.argv[1], encoding="utf-8") as handle:
        data = json.load(handle)
except Exception:
    print("<missing>")
    raise SystemExit(0)
value = data.get(sys.argv[2], "<missing>") if isinstance(data, dict) else "<missing>"
if value is None:
    print("<null>")
elif isinstance(value, bool):
    print(str(value).lower())
elif isinstance(value, (int, str)):
    print(value)
else:
    print(json.dumps(value, ensure_ascii=False))
PY
}

marker_of() { printf '%s/pending/%s.%s.json' "$EFFECTIVE_STATE_DIR" "$1" "$2"; }

expect_marker() { # node kind desc
  if [ -f "$(marker_of "$1" "$2")" ]; then ok "$3"; else bad "$3" "标记不存在：$(marker_of "$1" "$2")"; fi
}

expect_no_marker() { # node kind desc
  if [ ! -f "$(marker_of "$1" "$2")" ]; then ok "$3"; else bad "$3" "标记仍在：$(marker_of "$1" "$2")"; fi
}

expect_marker_field() { # node kind field value desc
  local got
  got="$(python3 - "$(marker_of "$1" "$2")" "$3" <<'PY_M'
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
PY_M
)"
  if [ "$got" = "$4" ]; then ok "$5"; else bad "$5" "期望 $3=$4 实际 $got"; fi
}

expect_ticket_status() { # name status desc
  local got
  got="$(sed -n 's/^\*\*Status:\*\*[[:space:]]*//p' "$P/.scratch/demo/issues/$1.md" | head -1 | tr -d '\r')"
  if [ "$got" = "$2" ]; then ok "$3"; else bad "$3" "期望 $2 实际 $got"; fi
}

set_round_time() { # node claimed heartbeat
  python3 - "$(lock_of "$1")/round.json" "$2" "$3" <<'PY'
import json
import sys
path, claimed, beat = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
with open(path, encoding="utf-8") as handle:
    data = json.load(handle)
data["claimed_at"] = claimed
data["heartbeat"] = beat
with open(path, "w", encoding="utf-8") as handle:
    json.dump(data, handle, ensure_ascii=False)
    handle.write("\n")
PY
}

printf 'scan-claim.sh 自检（夹具 + 桩）\n'

# ---------------------------------------------------------------------------
section '1. claim 写 round 快照（configured / hardcoded）'

new_case 'claim-configured-dev'
ticket 01-a ready-for-agent
run claim dev 'ready-for-agent|changes-requested' "$PP"
expect_rc 0 'claim 成功'
expect_out '^claimed dev ' '成功后才打印 claimed'
expect_snapshot dev 'set(d) >= {"source","source_hash","ref","ref_commit","read_at","claimed_at","heartbeat","scan","write","working"}' '快照字段齐全'
expect_snapshot dev 'd["source"] == "effective"' 'source=effective'
expect_snapshot dev 'd["source_hash"] == "sha256:stub"' 'source_hash 来自读取器'
expect_snapshot dev 'd["ref"] == "origin/main" and d["ref_commit"] == "deadbeef"' 'ref / ref_commit 落盘'
expect_snapshot dev 'isinstance(d["read_at"], str) and d["read_at"]' 'read_at 是 ISO 字符串'
expect_snapshot dev 'isinstance(d["claimed_at"], int) and d["heartbeat"] == d["claimed_at"]' 'claim 时 heartbeat == claimed_at'
STARTED="$(cat "$(lock_of dev)/started" 2>/dev/null || true)"
CLAIMED="$(json_get dev claimed_at)"
# claimed_at 与 started 各取一次 `date +%s`，中间还隔着一次 resolve 子进程，
# 跨秒边界时会差 1 秒。契约只要求 claimed_at 在 claim 时刻写一次并充当轮次 id，
# 不要求与 started 严格相等；因此用容差断言，同时要求两者都是整数，才能证明
# claimed_at 确实取自 claim 时刻，而不是某个任意常量。
case "$STARTED:$CLAIMED" in
  :* | *: | *[!0-9:]*)
    bad 'claimed_at 与 started 同为整数且相差 ≤1' "started=$STARTED claimed=$CLAIMED"
    ;;
  *)
    DT=$((CLAIMED - STARTED))
    [ "$DT" -lt 0 ] && DT=$((-DT))
    if [ "$DT" -le 1 ]; then
      ok 'claimed_at 与 started 同为整数且相差 ≤1'
    else
      bad 'claimed_at 与 started 同为整数且相差 ≤1' "started=$STARTED claimed=$CLAIMED diff=$DT"
    fi
    ;;
esac
expect_snapshot dev 'd["scan"] == ["ready-for-agent","changes-requested"]' 'scan 与节点一致'
expect_snapshot dev 'd["write"] == {"pass":"review-approved","fail":"ready-for-agent","spec":"needs-spec-rework"}' 'write 取节点端口映射（不是硬编码 in-review）'
expect_snapshot dev 'd["working"] == "in-progress"' 'working 取节点进行中状态'
expect_eq "$(reader_calls)" 1 '一次 claim 只读一次图'
expect_log "$EFFECTIVE_STATE_DIR/effective.jsonl" "len(rows) == 1 and rows[0]['action'] == 'claim' and rows[0]['result'] == 'ok' and rows[0]['source_hash'] == 'sha256:stub' and rows[0]['node'] == 'dev' and rows[0]['detail'] == '$CLAIMED'" 'claim 记一行 effective.jsonl（含版本与轮次 id）'

new_case 'claim-unconfigured-dev'
ticket 01-a ready-for-agent
STUB_EFFECTIVE=no
run claim dev 'ready-for-agent|changes-requested' "$PP"
expect_rc 0 '未配置 claim 成功'
expect_snapshot dev 'd["source"] == "hardcoded" and d["source_hash"] is None' 'source=hardcoded，source_hash=null'
expect_snapshot dev 'd["scan"] == ["ready-for-agent","changes-requested"]' '硬编码 dev scan'
expect_snapshot dev 'd["write"] == {"pass":"in-review","fail":"ready-for-agent","spec":"needs-spec-rework"}' '硬编码 dev write 与 ticket.sh 同口径'
expect_snapshot dev 'd["working"] == "in-progress"' '硬编码 dev working'
expect_eq "$(reader_calls)" 1 '未配置也经同一读取器（不各自解析）'
expect_log "$EFFECTIVE_STATE_DIR/effective.jsonl" "len(rows) == 1 and rows[0]['action'] == 'claim' and rows[0]['source'] == 'hardcoded' and rows[0]['source_hash'] is None" '未配置也记 claim（source=hardcoded）'

new_case 'claim-unconfigured-review'
ticket 02-b in-review
STUB_EFFECTIVE=no
run claim review 'in-review' "$PP"
expect_rc 0 '未配置 review claim 成功'
expect_snapshot review 'd["scan"] == ["in-review"] and d["write"]["pass"] == "review-approved"' '硬编码 review scan / write'
expect_snapshot review '"working" not in d' '非 dev 节点不写 working'

new_case 'claim-stale-snapshot'
ticket 01-a in-progress
run claim-stale dev "$PP" 0
expect_rc 0 'claim-stale 成功'
expect_snapshot dev 'd["source"] == "effective" and isinstance(d["claimed_at"], int)' 'claim-stale 也写快照'

# ---------------------------------------------------------------------------
section '2. 读失败不 claim；快照写失败释放刚 claim 的锁'

new_case 'reader-fail'
ticket 01-a ready-for-agent
STUB_EFFECTIVE=fail
export RUNTIME_NOW=1700000000
run claim dev 'ready-for-agent|changes-requested' "$PP"
expect_rc 0 '读取失败：写 failure 标记并放行通知 run'
expect_out '读取本次生效图失败' 'stderr 说明读取失败'
expect_out '本轮不 claim' '明确写了不 claim'
expect_out '已写 failure 通知标记' '说明已写标记'
expect_no_out '^claimed' '失败时不打印 claimed'
expect_lock_absent dev '读取失败根本没有创建锁'
expect_eq "$(reader_calls)" 1 '读取失败也只读一次图'
expect_marker dev failure '写的是 failure 标记'
expect_marker_field dev failure kind failure '标记 kind=failure'
expect_marker_field dev failure node dev '标记记的是本节点'
expect_out 'error=probe-failed' 'stderr 带上读取器自己的失败原因'
expect_marker_field dev failure reason '读取生效图失败（effective.sh resolve 退出 1：stub: 探测失败 error=probe-failed）' 'failure 标记带上读取器的原始原因（不只是「未通过」）'
expect_log "$EFFECTIVE_STATE_DIR/effective.jsonl" 'len(rows) == 1 and rows[0]["action"] == "read-failure" and rows[0]["result"] == "pending"' 'effective.jsonl 记一行读失败'
expect_log "$EFFECTIVE_STATE_DIR/effective.jsonl" 'rows[0]["detail"].startswith("读取生效图失败") and "error=probe-failed" in rows[0]["detail"]' 'effective.jsonl 的 detail 也带着原始原因'
bash "$BIN/notify.sh" clear --project "$PP" --node dev --kind failure >/dev/null 2>&1
export RUNTIME_NOW=$((1700000000 + 1800))
run claim dev 'ready-for-agent|changes-requested' "$PP"
expect_rc 1 '通知 run 清掉后，1 小时内第二次不叫醒'
expect_out '1 小时内已发过' '说明去重'
expect_no_marker dev failure '去重期间不写标记'
export RUNTIME_NOW=$((1700000000 + 3600))
run claim dev 'ready-for-agent|changes-requested' "$PP"
expect_rc 0 '满 1 小时后再告警一次'
expect_marker dev failure '重新写了标记'

new_case 'snapshot-invalid'
ticket 01-a ready-for-agent
STUB_EFFECTIVE=badscan
run claim dev 'ready-for-agent|changes-requested' "$PP"
expect_rc 1 '快照字段非法：claim 失败'
expect_out '快照写入失败' 'stderr 说明快照失败'
expect_out '已释放刚 claim 的锁' '提示已释放锁'
expect_no_out '^claimed' '失败时不打印 claimed'
expect_lock_absent dev '锁目录已删除'

new_case 'reader-missing'
ticket 01-a ready-for-agent
rm -f "$BIN/effective.sh"
run claim dev 'ready-for-agent|changes-requested' "$PP"
expect_rc 0 '读取器缺失：按读失败写 failure 标记'
expect_out '找不到运行时读取器' 'stderr 说明缺少读取器'
expect_out '已写 failure 通知标记' '也走同一条告警路径'
expect_no_out '^claimed' '失败时不打印 claimed'
expect_lock_absent dev '读取器缺失不创建锁'
expect_marker dev failure '读取器缺失也写 failure 标记'
expect_marker_field dev failure reason '读取生效图失败（找不到运行时读取器（scripts/effective.sh 或 $ORCA_BIN_DIR/effective.sh））' '标记写明缺的是哪个读取器'

new_case 'failure-recovered'
ticket 01-a ready-for-agent
STUB_EFFECTIVE=fail
export RUNTIME_NOW=1700000000
run claim dev 'ready-for-agent|changes-requested' "$PP"
expect_rc 0 '先制造一次读失败'
expect_marker dev failure 'failure 标记已写'
STUB_EFFECTIVE=yes
run claim dev 'ready-for-agent|changes-requested' "$PP"
expect_rc 0 '读恢复后正常 claim'
expect_out '^claimed dev ' '正常 claim'
expect_no_marker dev failure '读恢复清掉过期 failure 标记'
expect_no_marker dev manual '没有 manual 标记'

# ---------------------------------------------------------------------------
section '3. round 取轮次 id'

new_case 'round-ok'
ticket 01-a ready-for-agent
run claim dev 'ready-for-agent|changes-requested' "$PP"
C="$(json_get dev claimed_at)"
run round dev "$PP"
expect_rc 0 'round 成功'
if [ "$(printf '%s' "$OUT" | tr -d '\n')" = "$C" ]; then
  ok 'round 打印 claimed_at'
else
  bad 'round 打印 claimed_at' "期望 $C 实际 $(printf '%s' "$OUT" | tr '\n' '|')"
fi

new_case 'round-reclaimed'
ticket 01-a ready-for-agent
run claim dev 'ready-for-agent|changes-requested' "$PP"
rm -rf "$(lock_of dev)"
run round dev "$PP"
expect_rc 1 '锁被回收：round 拒绝'
expect_out '本轮已被回收' '提示本轮已被回收'

new_case 'round-no-snapshot'
ticket 01-a ready-for-agent
run claim dev 'ready-for-agent|changes-requested' "$PP"
rm -f "$(lock_of dev)/round.json"
run round dev "$PP"
expect_rc 1 '快照缺失：round 拒绝'
expect_out '本轮已被回收' '提示本轮已被回收'

new_case 'round-expired'
ticket 01-a ready-for-agent
run claim dev 'ready-for-agent|changes-requested' "$PP"
C="$(json_get dev claimed_at)"
SCAN_CLAIM_TTL_SECONDS=5
set_round_time dev "$C" "$((C - 100))"
run round dev "$PP"
expect_rc 1 '心跳超 TTL：round 拒绝'
expect_out '本轮已被回收' '提示本轮已被回收'

# ---------------------------------------------------------------------------
section '4. renew 只改 heartbeat，TTL 按心跳算'

new_case 'renew-extends'
ticket 01-a ready-for-agent
run claim dev 'ready-for-agent|changes-requested' "$PP"
C="$(json_get dev claimed_at)"
printf '%s\n' "$((C - 10000))" > "$(lock_of dev)/started"
HB0="$(json_get dev heartbeat)"
sleep 1.1
run renew --round "$C" dev "$PP"
expect_rc 0 'renew 成功'
expect_snapshot dev "d['claimed_at'] == $C" 'claimed_at 不变'
expect_snapshot dev "d['heartbeat'] > $HB0" 'heartbeat 前进'
run status dev "$PP"
AGE="$(printf '%s' "$OUT" | sed -n 's/.*age=\([0-9][0-9]*\)s.*/\1/p')"
case "$AGE" in
  '' | *[!0-9]*) bad 'status 用 heartbeat 算 age' "无法解析输出：$(printf '%s' "$OUT" | tr '\n' '|')" ;;
  *) if [ "$AGE" -lt 5 ]; then ok 'status 用 heartbeat 算 age（旧 started 不影响）'; else bad 'status 用 heartbeat 算 age' "age=$AGE"; fi ;;
esac

new_case 'renew-mismatch'
ticket 01-a ready-for-agent
run claim dev 'ready-for-agent|changes-requested' "$PP"
C="$(json_get dev claimed_at)"
HB0="$(json_get dev heartbeat)"
run renew --round "$((C + 1))" dev "$PP"
expect_rc 1 '轮次不符：renew 拒绝'
expect_out '轮次不符' '错误写明轮次不符'
expect_snapshot dev "d['heartbeat'] == $HB0" '拒绝时不改 heartbeat'

new_case 'renew-expired'
ticket 01-a ready-for-agent
run claim dev 'ready-for-agent|changes-requested' "$PP"
C="$(json_get dev claimed_at)"
SCAN_CLAIM_TTL_SECONDS=5
set_round_time dev "$C" "$((C - 100))"
run renew --round "$C" dev "$PP"
expect_rc 1 '心跳超 TTL：renew 拒绝'
expect_out '本轮已被回收' '提示本轮已被回收'
expect_snapshot dev "d['heartbeat'] == $((C - 100))" '拒绝时不续心跳'

new_case 'renew-old-round-after-reclaim'
ticket 01-a ready-for-agent
run claim dev 'ready-for-agent|changes-requested' "$PP"
C1="$(json_get dev claimed_at)"
run release dev "$PP"
expect_rc 0 '先释放旧锁'
sleep 1.1
run claim dev 'ready-for-agent|changes-requested' "$PP"
expect_rc 0 '下一轮 claim 成功'
C2="$(json_get dev claimed_at)"
if [ "$C2" != "$C1" ]; then ok '下一轮拿到新 claimed_at'; else bad '下一轮拿到新 claimed_at' "两轮都是 $C1"; fi
run renew --round "$C1" dev "$PP"
expect_rc 1 '旧轮次不能续活下一轮的锁'
expect_out '轮次不符' '错误写明轮次不符'

# ---------------------------------------------------------------------------
section '5. release 的轮次守卫'

new_case 'release-round-match'
ticket 01-a ready-for-agent
run claim dev 'ready-for-agent|changes-requested' "$PP"
C="$(json_get dev claimed_at)"
run release dev "$PP" --round "$C"
expect_rc 0 '轮次匹配：release 成功'
expect_lock_absent dev '锁已删除'

new_case 'release-round-mismatch'
ticket 01-a ready-for-agent
run claim dev 'ready-for-agent|changes-requested' "$PP"
C="$(json_get dev claimed_at)"
run release dev "$PP" --round "$((C + 1))"
expect_rc 1 '轮次不符：release 拒绝'
expect_out '轮次不符' '错误写明轮次不符'
expect_lock_present dev '锁仍在'
expect_snapshot dev "d['claimed_at'] == $C" '快照未被误删'

new_case 'release-legacy'
ticket 01-a ready-for-agent
run claim dev 'ready-for-agent|changes-requested' "$PP"
run release dev "$PP"
expect_rc 0 '无主旧锁不带 --round 的旧形式仍可用'
expect_lock_absent dev '锁已删除'

# item 92：裸 release 安全性（非 owner / 无 session 调用者不误释放）
new_case 'release-bare-non-owner'
ticket 01-a ready-for-agent
run claim dev 'ready-for-agent|changes-requested' "$PP"
C="$(json_get dev claimed_at)"
printf 'ses-owner-bare\n' > "$(lock_of dev)/session"
ORCA_AGENT_SESSION_ID=ses-intruder-bare run release dev "$PP"
expect_rc 1 '裸 release：非 owner session 被拒'
expect_out '锁属于 session ses-owner-bare' '拒绝写明锁主人'
expect_lock_present dev '非 owner 拒绝后锁仍在'
expect_snapshot dev "d['claimed_at'] == $C" '非 owner 拒绝后快照不变'
run release dev "$PP"
expect_rc 1 '裸 release：无 session 的调用者也不误放有主锁'
expect_lock_present dev '无 session 拒绝后锁仍在'
ORCA_AGENT_SESSION_ID=ses-owner-bare run release dev "$PP"
expect_rc 0 '裸 release：owner 本人可释放自己的锁'
expect_lock_absent dev 'owner 释放后锁已删除'

new_case 'release-bare-next-round'
ticket 01-a ready-for-agent
run claim dev 'ready-for-agent|changes-requested' "$PP"
C1="$(json_get dev claimed_at)"
run release dev "$PP" --round "$C1"
expect_rc 0 '先释放第一轮'
sleep 1.1
SCAN_CLAIM_PREFIRE=1 run claim dev 'ready-for-agent|changes-requested' "$PP"
expect_rc 0 '预抢下一轮（无主锁）'
C2="$(json_get dev claimed_at)"
ORCA_AGENT_SESSION_ID=ses-old-round run release dev "$PP"
expect_rc 1 '旧 session 裸 release 不误删下一轮无主锁'
expect_out '无主锁不能用裸 release' '拒绝说明先 round 或带 --round'
expect_lock_present dev '下一轮锁仍在'
expect_snapshot dev "d['claimed_at'] == $C2" '下一轮快照不变'
ORCA_AGENT_SESSION_ID=ses-new-round run round dev "$PP"
expect_rc 0 '新 session 用 round 建立身份并取号'
ORCA_AGENT_SESSION_ID=ses-new-round run release dev "$PP" --round "$C2"
expect_rc 0 '新 session 带 round 释放成功'
expect_lock_absent dev '下一轮锁按轮释放'

new_case 'release-round-no-snapshot'
ticket 01-a ready-for-agent
run claim dev 'ready-for-agent|changes-requested' "$PP"
C="$(json_get dev claimed_at)"
rm -f "$(lock_of dev)/round.json"
run release dev "$PP" --round "$C"
expect_rc 1 '无快照：release 拒绝'
expect_out '快照缺失' '错误写明快照缺失'
expect_lock_present dev '锁仍在'

# ---------------------------------------------------------------------------
section '6. 并发/幂等：锁被占跳过；超龄回收'

new_case 'claim-held'
ticket 01-a ready-for-agent
run claim dev 'ready-for-agent|changes-requested' "$PP"
C="$(json_get dev claimed_at)"
run claim dev 'ready-for-agent|changes-requested' "$PP"
expect_rc 1 '锁被占：第二次 claim 跳过'
expect_out '跳过：上一轮仍在处理' '跳过原因可见'
expect_snapshot dev "d['claimed_at'] == $C" '占用期间快照不变'

new_case 'claim-held-adopt'
ticket 01-a ready-for-agent
run claim dev 'ready-for-agent|changes-requested' "$PP"
C="$(json_get dev claimed_at)"
HB0="$(json_get dev heartbeat)"
sleep 1.1
run claim dev 'ready-for-agent|changes-requested' "$PP"
expect_rc 1 '被派出的 session 再 claim 仍被拒（不重复开工）'
expect_out "round=${C}" '拒绝行带本轮 round'
expect_out "首个动作会自动记下你的 session id" '拒绝行提示首个动作自动记身份（不再要求先 renew）'
expect_no_out "再 renew" '拒绝行不再要求先 renew 再续用'
expect_out "先 round dev" '拒绝行提示先取 round'
expect_out "release dev" '拒绝行提示收工释放'
run renew --round "$C" dev "$PP"
expect_rc 0 '同轮 session 用 renew --round 续用成功'
expect_snapshot dev "d['heartbeat'] > $HB0" '续用后 heartbeat 前进'
run release dev "$PP" --round "$C"
expect_rc 0 '同轮 session 收工 release --round 成功'
run status dev "$PP"
expect_out 'free' 'release 后锁为 free'

new_case 'claim-active-session'
ticket 01-a ready-for-agent
run claim dev 'ready-for-agent|changes-requested' "$PP"
C="$(json_get dev claimed_at)"
printf 'ses-alive-0001\n' > "$(lock_of dev)/session"
printf 'ses-alive-0001 working\n' > "$STUB_ALIVE_FILE"
set_round_time dev "$C" "$((C - 200))"
run claim dev 'ready-for-agent|changes-requested' "$PP"
expect_rc 1 '超龄（≥120s、<TTL）但 session 活着：不回收'
expect_out '活跃 session' '说明活跃 session'
expect_snapshot dev "d['claimed_at'] == $C" '未回收：claimed_at 不变'

# item 91：长跑活跃 session 超 TTL 与硬上限也不被回收；holder done 才回收
new_case 'claim-hard-max'
ticket 01-a ready-for-agent
run claim dev 'ready-for-agent|changes-requested' "$PP"
C="$(json_get dev claimed_at)"
printf 'ses-hard-0001 working\n' > "$STUB_ALIVE_FILE"
printf 'ses-hard-0001\n' > "$(lock_of dev)/session"
SCAN_CLAIM_TTL_SECONDS=5
set_round_time dev "$C" "$((C - 100))"
sleep 1.1
SCAN_CLAIM_HARD_MAX_SECONDS=10 run claim dev 'ready-for-agent|changes-requested' "$PP"
expect_rc 1 '长跑活跃 session 超 TTL 且超硬上限：不回收'
expect_out '活跃 session' '说明活跃 session 未退出'
expect_snapshot dev "d['claimed_at'] == $C" '活跃长跑期间 claimed_at 不变'
printf 'ses-hard-0001 done\n' > "$STUB_ALIVE_FILE"
SCAN_CLAIM_TTL_SECONDS=5 SCAN_CLAIM_HARD_MAX_SECONDS=10 run claim dev 'ready-for-agent|changes-requested' "$PP"
expect_rc 0 'holder session done：回收'
expect_snapshot dev "d['claimed_at'] != $C" 'holder done 回收后新 claimed_at'

# 成本护栏：短龄不调用查活
new_case 'claim-short-no-liveness-call'
ticket 01-a ready-for-agent
run claim dev 'ready-for-agent|changes-requested' "$PP"
C="$(json_get dev claimed_at)"
printf 'ses-short-0001 working\n' > "$STUB_ALIVE_FILE"
printf 'ses-short-0001\n' > "$(lock_of dev)/session"
set_round_time dev "$C" "$((C - 60))"
: > "$STUB_ORCA_CALLS"
run claim dev 'ready-for-agent|changes-requested' "$PP"
expect_rc 1 '短龄：快速拒绝'
CALLS_N="$(wc -l < "$STUB_ORCA_CALLS" | tr -d ' ')"
expect_eq "$CALLS_N" '0' '短龄不调用查活（CLI 调用 0 次）'

# 护栏①：查活不可判定 → 按 TTL
new_case 'claim-unknown-ttl'
ticket 01-a ready-for-agent
run claim dev 'ready-for-agent|changes-requested' "$PP"
C="$(json_get dev claimed_at)"
printf 'ses-weird-0001 weird\n' > "$STUB_ALIVE_FILE"
printf 'ses-weird-0001\n' > "$(lock_of dev)/session"
set_round_time dev "$C" "$((C - 200))"
run claim dev 'ready-for-agent|changes-requested' "$PP"
expect_rc 1 '查活不可判定且未超 TTL：拒绝'
set_round_time dev "$C" "$((C - 800))"
run claim dev 'ready-for-agent|changes-requested' "$PP"
expect_rc 0 '查活不可判定但超 TTL：回收'

# A2：无 renew 动作，round 也自动记身份
new_case 'identity-via-round'
ticket 01-a ready-for-agent
run claim dev 'ready-for-agent|changes-requested' "$PP"
C="$(json_get dev claimed_at)"
[ ! -f "$(lock_of dev)/session" ] && ok '初始无 session 文件' || bad '初始无 session 文件'
ORCA_AGENT_SESSION_ID=ses-auto-round run round dev "$PP"
expect_rc 0 'round 成功'
expect_eq "$(cat "$(lock_of dev)/session" 2>/dev/null)" 'ses-auto-round' 'round 自动写入身份（未 renew）'

new_case 'claim-dead-session'
ticket 01-a ready-for-agent
run claim dev 'ready-for-agent|changes-requested' "$PP"
C="$(json_get dev claimed_at)"
printf 'ses-dead-0002\n' > "$(lock_of dev)/session"
SCAN_CLAIM_TTL_SECONDS=5
set_round_time dev "$C" "$((C - 100))"
sleep 1.1
run claim dev 'ready-for-agent|changes-requested' "$PP"
expect_rc 0 'session 已消失：TTL 回收成功'
expect_snapshot dev "d['claimed_at'] != $C" '回收后新 claimed_at'

new_case 'claim-no-session-file'
ticket 01-a ready-for-agent
run claim dev 'ready-for-agent|changes-requested' "$PP"
C="$(json_get dev claimed_at)"
SCAN_CLAIM_TTL_SECONDS=5
set_round_time dev "$C" "$((C - 100))"
sleep 1.1
run claim dev 'ready-for-agent|changes-requested' "$PP"
expect_rc 0 '旧锁无 session 文件：维持 TTL 回收'
expect_snapshot dev "d['claimed_at'] != $C" '旧锁被回收'

new_case 'renew-records-session'
ticket 01-a ready-for-agent
run claim dev 'ready-for-agent|changes-requested' "$PP"
C="$(json_get dev claimed_at)"
ORCA_AGENT_SESSION_ID=ses-renew-0003 run renew --round "$C" dev "$PP"
expect_rc 0 'renew 成功'
expect_eq "$(cat "$(lock_of dev)/session" 2>/dev/null)" 'ses-renew-0003' 'renew 记下 session id'
printf 'ses-renew-0003 working\n' > "$STUB_ALIVE_FILE"
SCAN_CLAIM_TTL_SECONDS=5
set_round_time dev "$C" "$((C - 100))"
ORCA_AGENT_SESSION_ID=ses-renew-0003 run renew --round "$C" dev "$PP"
run release dev "$PP" --round "$C"
expect_rc 0 'release --round 成功'
[ ! -d "$(lock_of dev)" ] && ok 'release 后锁目录（含 session 文件）清空' || bad 'release 后锁目录（含 session 文件）清空'

for dead_state in done closed weird; do
  new_case "claim-${dead_state}-session"
  ticket 01-a ready-for-agent
  run claim dev 'ready-for-agent|changes-requested' "$PP"
  C="$(json_get dev claimed_at)"
  printf 'ses-%s-0004 %s\n' "$dead_state" "$dead_state" > "$STUB_ALIVE_FILE"
  printf 'ses-%s-0004\n' "$dead_state" > "$(lock_of dev)/session"
  SCAN_CLAIM_TTL_SECONDS=5
  set_round_time dev "$C" "$((C - 100))"
  sleep 1.1
  run claim dev 'ready-for-agent|changes-requested' "$PP"
  expect_rc 0 "session 状态 ${dead_state}：按死处理并回收"
  expect_snapshot dev "d['claimed_at'] != $C" "${dead_state} 回收后新 claimed_at"
done

new_case 'renew-self-after-expiry'
ticket 01-a ready-for-agent
run claim dev 'ready-for-agent|changes-requested' "$PP"
C="$(json_get dev claimed_at)"
printf 'ses-self-0005\n' > "$(lock_of dev)/session"
SCAN_CLAIM_TTL_SECONDS=5
set_round_time dev "$C" "$((C - 100))"
ORCA_AGENT_SESSION_ID=ses-self-0005 run renew --round "$C" dev "$PP"
expect_rc 0 '过期但本人 session：renew 放行'
expect_snapshot dev "d['heartbeat'] > $((C - 100))" '本人续期后 heartbeat 前进'
run round dev "$PP"
expect_rc 0 '本人续期后 round 可取'
expect_out "$C" 'round 输出本轮 claimed_at'

new_case 'round-self-after-expiry'
ticket 01-a ready-for-agent
run claim dev 'ready-for-agent|changes-requested' "$PP"
C="$(json_get dev claimed_at)"
printf 'ses-self-round\n' > "$(lock_of dev)/session"
SCAN_CLAIM_TTL_SECONDS=5
set_round_time dev "$C" "$((C - 100))"
ORCA_AGENT_SESSION_ID=ses-self-round run round dev "$PP"
expect_rc 0 '过期但本人 session：round 放行'
expect_out "$C" 'round 输出本轮 claimed_at'

new_case 'round-expired-other'
ticket 01-a ready-for-agent
run claim dev 'ready-for-agent|changes-requested' "$PP"
C="$(json_get dev claimed_at)"
printf 'ses-holder-round\n' > "$(lock_of dev)/session"
SCAN_CLAIM_TTL_SECONDS=5
set_round_time dev "$C" "$((C - 100))"
ORCA_AGENT_SESSION_ID=ses-someone-else run round dev "$PP"
expect_rc 1 '过期且非本人：round 拒绝'
expect_out 'round 属于另一个 session' '拒绝原因写明归属'

new_case 'round-expired-no-session'
ticket 01-a ready-for-agent
run claim dev 'ready-for-agent|changes-requested' "$PP"
C="$(json_get dev claimed_at)"
SCAN_CLAIM_TTL_SECONDS=5
set_round_time dev "$C" "$((C - 100))"
ORCA_AGENT_SESSION_ID=ses-self-round run round dev "$PP"
expect_rc 1 '过期且无 session 文件：round 拒绝（兼容原行为）'
ORCA_AGENT_SESSION_ID=ses-self-round run identify dev "$PP"
expect_rc 0 '过期无主旧锁 identify 不报错'
[ ! -f "$(lock_of dev)/session" ] && ok '过期无主旧锁：identify 不写 session（维持旧逻辑）' || bad '过期无主旧锁：identify 不写 session（维持旧逻辑）' "$(cat "$(lock_of dev)/session" 2>/dev/null)"

new_case 'round-replaced'
ticket 01-a ready-for-agent
run claim dev 'ready-for-agent|changes-requested' "$PP"
C1="$(json_get dev claimed_at)"
printf 'ses-old\n' > "$(lock_of dev)/session"
SCAN_CLAIM_TTL_SECONDS=5
set_round_time dev "$C1" "$((C1 - 100))"
sleep 1.1
run claim dev 'ready-for-agent|changes-requested' "$PP"
expect_rc 0 '锁被回收换轮'
printf 'ses-new\n' > "$(lock_of dev)/session"
ORCA_AGENT_SESSION_ID=ses-old run round dev "$PP"
expect_rc 1 '锁已换轮：旧 session 取不到新 round'
expect_out 'round 属于另一个 session' '换轮拒绝写明归属'

new_case 'renew-expired-other'
ticket 01-a ready-for-agent
run claim dev 'ready-for-agent|changes-requested' "$PP"
C="$(json_get dev claimed_at)"
printf 'ses-other-0006\n' > "$(lock_of dev)/session"
SCAN_CLAIM_TTL_SECONDS=5
set_round_time dev "$C" "$((C - 100))"
ORCA_AGENT_SESSION_ID=ses-self-0007 run renew --round "$C" dev "$PP"
expect_rc 1 '过期且不是本人：仍拒绝'
expect_out 'round 属于另一个 session' '归属守卫拒绝'

new_case 'renew-expired-no-session-file'
ticket 01-a ready-for-agent
run claim dev 'ready-for-agent|changes-requested' "$PP"
C="$(json_get dev claimed_at)"
SCAN_CLAIM_TTL_SECONDS=5
set_round_time dev "$C" "$((C - 100))"
ORCA_AGENT_SESSION_ID=ses-self-0008 run renew --round "$C" dev "$PP"
expect_rc 1 '过期且无 session 文件：仍拒绝'

new_case 'round-owner-guard'
ticket 01-a ready-for-agent
run claim dev 'ready-for-agent|changes-requested' "$PP"
C="$(json_get dev claimed_at)"
printf 'ses-owner-0009\n' > "$(lock_of dev)/session"
ORCA_AGENT_SESSION_ID=ses-intruder-0010 run round dev "$PP"
expect_rc 1 'round：别人的 session 被拒'
expect_out 'round 属于另一个 session' '拒绝原因写明归属'
ORCA_AGENT_SESSION_ID=ses-owner-0009 run round dev "$PP"
expect_rc 0 'round：本人 session 放行'
ORCA_AGENT_SESSION_ID=ses-intruder-0010 run release dev "$PP" --round "$C"
expect_rc 1 'release --round：别人的 session 被拒'
[ -d "$(lock_of dev)" ] && ok '拒绝后锁仍在' || bad '拒绝后锁仍在'
rm -f "$(lock_of dev)/session"
run round dev "$PP"
expect_rc 0 '无 session 文件的旧锁：round 维持现状放行'

new_case 'watcher-prefire-adopt'
ticket 01-a review-approved
run claim qa 'review-approved' "$PP"
expect_rc 0 'watcher 预抢 qa 锁'
C="$(json_get qa claimed_at)"
[ ! -f "$(lock_of qa)/session" ] && ok '预抢锁初始无 session' || bad '预抢锁初始无 session'
ORCA_AGENT_SESSION_ID=ses-watcher-child run round qa "$PP"
expect_rc 0 'session 用 round 识别本轮'
expect_out "$C" 'round 即预抢的 claimed_at'
expect_eq "$(cat "$(lock_of qa)/session" 2>/dev/null)" 'ses-watcher-child' '首个 round 动作即自动写入 session（未 renew）'
ORCA_AGENT_SESSION_ID=ses-watcher-child run claim qa 'review-approved' "$PP" --adopt
expect_rc 0 '本人身份已建立后 --adopt 幂等成功'
expect_eq "$(json_get qa claimed_at)" "$C" '幂等 --adopt 保留 round 不变'
ORCA_AGENT_SESSION_ID=ses-watcher-child run renew --round "$C" qa "$PP"
expect_rc 0 'session 用 renew 认领'
expect_eq "$(cat "$(lock_of qa)/session" 2>/dev/null)" 'ses-watcher-child' 'session id 已记录'
ORCA_AGENT_SESSION_ID=ses-watcher-child run release qa "$PP" --round "$C"
expect_rc 0 'session 收工 release'
run status qa "$PP"
expect_out 'free' '锁已清空（不留僵尸锁）'

new_case 'prefire-claim-adopt'
ticket 01-a review-approved
run claim qa 'review-approved' "$PP"
expect_rc 0 'watcher 预抢锁'
C="$(json_get qa claimed_at)"
ORCA_AGENT_SESSION_ID=ses-adopt-1 run claim qa 'review-approved' "$PP" --adopt
expect_rc 0 'session 直接 claim 认领无主预抢锁'
expect_out '认领无主预抢锁' '输出写明认领'
expect_eq "$(cat "$(lock_of qa)/session" 2>/dev/null)" 'ses-adopt-1' 'session 已写入'
expect_eq "$(json_get qa claimed_at)" "$C" 'claimed_at/round 保留不变'

new_case 'prefire-claim-concurrent'
ticket 01-a review-approved
run claim qa 'review-approved' "$PP"
C="$(json_get qa claimed_at)"
printf 'ses-race-a working\nses-race-b working\n' > "$STUB_ALIVE_FILE"
D="$WORK/$CASE"
( cd "$PP" && ORCA_AGENT_SESSION_ID=ses-race-a "$BIN/scan-claim.sh" claim qa 'review-approved' "$PP" --adopt >"$D/a.out" 2>&1; echo $? >"$D/a.rc" ) &
( cd "$PP" && ORCA_AGENT_SESSION_ID=ses-race-b "$BIN/scan-claim.sh" claim qa 'review-approved' "$PP" --adopt >"$D/b.out" 2>&1; echo $? >"$D/b.rc" ) &
wait
WIN="$(grep -c '^0$' "$D/a.rc" "$D/b.rc" 2>/dev/null | awk -F: '{s+=$2} END {print s}')"
expect_eq "$WIN" '1' '并发认领恰一个赢家'
HELD="$(cat "$(lock_of qa)/session" 2>/dev/null)"
case "$HELD" in ses-race-a|ses-race-b) ok '锁内是赢家身份' ;; *) bad '锁内是赢家身份' "实际 [$HELD]" ;; esac
expect_eq "$(json_get qa claimed_at)" "$C" '并发认领不改 round'

new_case 'prefire-claim-other-owner'
ticket 01-a review-approved
run claim qa 'review-approved' "$PP"
printf 'ses-owner-x\n' > "$(lock_of qa)/session"
printf 'ses-owner-x working\n' > "$STUB_ALIVE_FILE"
ORCA_AGENT_SESSION_ID=ses-intruder run claim qa 'review-approved' "$PP" --adopt
expect_rc 1 '锁内是别人：拒绝'
expect_out '上一轮仍在处理' '拒绝文案可见'
expect_eq "$(cat "$(lock_of qa)/session")" 'ses-owner-x' '拒绝不改身份'

new_case 'prefire-claim-no-session-env'
ticket 01-a review-approved
run claim qa 'review-approved' "$PP"
run claim qa 'review-approved' "$PP"
expect_rc 1 '无 session id 的 precheck：仍按旧逻辑拒绝'
expect_out '上一轮仍在处理' '旧拒绝文案仍在'

new_case 'prefire-claim-without-adopt'
ticket 01-a review-approved
run claim qa 'review-approved' "$PP"
ORCA_AGENT_SESSION_ID=ses-no-adopt run claim qa 'review-approved' "$PP"
expect_rc 1 '不带 --adopt：仍按旧逻辑拒绝（monitor 安全属性）'
expect_out '上一轮仍在处理' '旧拒绝文案仍在'

# item 79/91：PREFIRE 预抢即使 env 带 session 也不写；非 PREFIRE session 自己 claim 建新锁写身份
new_case 'claim-prefire-env-no-session'
ticket 01-a review-approved
SCAN_CLAIM_PREFIRE=1 ORCA_AGENT_SESSION_ID=ses-watcher-leak run claim qa 'review-approved' "$PP"
expect_rc 0 'PREFIRE 带 session env 的预抢 claim 成功'
[ ! -f "$(lock_of qa)/session" ] && ok 'PREFIRE 新锁不写 session（预抢锁无主）' || bad 'PREFIRE 新锁不写 session（预抢锁无主）' "$(cat "$(lock_of qa)/session" 2>/dev/null)"
C="$(json_get qa claimed_at)"
ORCA_AGENT_SESSION_ID=ses-child-adopt run claim qa 'review-approved' "$PP" --adopt
expect_rc 0 '被派出的 session --adopt 成功'
expect_eq "$(cat "$(lock_of qa)/session" 2>/dev/null)" 'ses-child-adopt' '--adopt 写入新 session'
expect_eq "$(json_get qa claimed_at)" "$C" '--adopt 保留 round 不变'

new_case 'claim-session-new-lock-identity'
ticket 01-a review-approved
ORCA_AGENT_SESSION_ID=ses-self-new run claim qa 'review-approved' "$PP"
expect_rc 0 'session 自 claim 新锁成功'
expect_eq "$(cat "$(lock_of qa)/session" 2>/dev/null)" 'ses-self-new' '非 PREFIRE session 建新锁即写身份（item 91）'

new_case 'inherited-first-action-identity'
ticket 01-a in-review
SCAN_CLAIM_PREFIRE=1 run claim review in-review "$PP"
expect_rc 0 'prefire 预抢 review 锁'
C="$(json_get review claimed_at)"
[ ! -f "$(lock_of review)/session" ] && ok 'prefire 锁无 session' || bad 'prefire 锁无 session'
ORCA_AGENT_SESSION_ID=ses-inherit-first run identify review "$PP" --ticket "$PP/.scratch/demo/issues/01-a.md"
expect_eq "$(cat "$(lock_of review)/session" 2>/dev/null)" 'ses-inherit-first' '继承锁首个动作 identify 写 session'
expect_eq "$(json_get review claimed_at)" "$C" '自动身份不改 round'
ORCA_AGENT_SESSION_ID=ses-other-first run identify review "$PP" --ticket "$PP/.scratch/demo/issues/01-a.md"
expect_eq "$(cat "$(lock_of review)/session" 2>/dev/null)" 'ses-inherit-first' '别的 session 不能覆盖已有身份'

new_case 'ticket-brief-first-action-identity'
ticket 01-a in-review
SCAN_CLAIM_PREFIRE=1 run claim review in-review "$PP"
expect_rc 0 'prefire 预抢 review 锁供 ticket-brief 取证'
C="$(json_get review claimed_at)"
( cd "$PP" && ORCA_AGENT_SESSION_ID=ses-brief-first "$BIN/ticket-brief.sh" 01-a --repo-path "$PP" --for review >/dev/null 2>&1 ) || true
expect_eq "$(cat "$(lock_of review)/session" 2>/dev/null)" 'ses-brief-first' 'ticket-brief 首个动作自动写入继承锁身份'
expect_eq "$(json_get review claimed_at)" "$C" 'ticket-brief 不改 round'

new_case 'ticket-brief-prefire-no-identity'
ticket 01-a in-review
SCAN_CLAIM_PREFIRE=1 run claim review in-review "$PP"
expect_rc 0 'prefire 预抢 review 锁'
( cd "$PP" && SCAN_CLAIM_PREFIRE=1 ORCA_AGENT_SESSION_ID=ses-brief-leak "$BIN/ticket-brief.sh" 01-a --repo-path "$PP" --for review >/dev/null 2>&1 ) || true
[ ! -f "$(lock_of review)/session" ] && ok 'PREFIRE ticket-brief 不写 session' || bad 'PREFIRE ticket-brief 不写 session' "$(cat "$(lock_of review)/session" 2>/dev/null)"

new_case 'claim-reclaim-prefire-no-session'
ticket 01-a review-approved
run claim qa 'review-approved' "$PP"
C="$(json_get qa claimed_at)"
SCAN_CLAIM_TTL_SECONDS=5
set_round_time qa "$C" "$((C - 100))"
sleep 1.1
SCAN_CLAIM_PREFIRE=1 ORCA_AGENT_SESSION_ID=ses-watcher-leak run claim qa 'review-approved' "$PP"
expect_rc 0 '预抢回收超龄锁成功'
[ ! -f "$(lock_of qa)/session" ] && ok '预抢回收后也不写 session' || bad '预抢回收后也不写 session' "$(cat "$(lock_of qa)/session" 2>/dev/null)"
C2="$(json_get qa claimed_at)"
ORCA_AGENT_SESSION_ID=ses-child-adopt2 run claim qa 'review-approved' "$PP" --adopt
expect_rc 0 '预抢回收后的无主锁 --adopt 成功'
expect_eq "$(cat "$(lock_of qa)/session" 2>/dev/null)" 'ses-child-adopt2' '--adopt 写入 session'
expect_eq "$(json_get qa claimed_at)" "$C2" '--adopt 保留回收后的 round'

# item 79：--adopt 遇死 session（done/closed）走 reclaim，不再等 TTL/HARD_MAX
for dead_state in done closed; do
  new_case "adopt-dead-session-${dead_state}"
  ticket 01-a review-approved
  run claim qa 'review-approved' "$PP"
  C="$(json_get qa claimed_at)"
  printf 'ses-dead-%s %s\n' "$dead_state" "$dead_state" > "$STUB_ALIVE_FILE"
  printf 'ses-dead-%s\n' "$dead_state" > "$(lock_of qa)/session"
  sleep 1.1
  ORCA_AGENT_SESSION_ID=ses-rescue run claim qa 'review-approved' "$PP" --adopt
  expect_rc 0 "死 session（${dead_state}）的锁：--adopt 立即回收"
  expect_out '回收死 session 的锁' "输出写明回收死 session 的锁（${dead_state}）"
  if [ "$(json_get qa claimed_at)" != "$C" ]; then ok "${dead_state}：回收后新 round"; else bad "${dead_state}：回收后新 round" "仍是 $C"; fi
  expect_eq "$(cat "$(lock_of qa)/session" 2>/dev/null)" 'ses-rescue' "${dead_state}：回收后写入新 session"
done

new_case 'adopt-active-session-reject'
ticket 01-a review-approved
run claim qa 'review-approved' "$PP"
C="$(json_get qa claimed_at)"
printf 'ses-active-hold working\n' > "$STUB_ALIVE_FILE"
printf 'ses-active-hold\n' > "$(lock_of qa)/session"
ORCA_AGENT_SESSION_ID=ses-intruder-arm run claim qa 'review-approved' "$PP" --adopt
expect_rc 1 '活跃 session 持有：--adopt 仍拒绝（真并行不破坏）'
expect_out '活跃 session' '拒绝说明活跃 session'
expect_eq "$(json_get qa claimed_at)" "$C" '拒绝后 round 不变'
expect_eq "$(cat "$(lock_of qa)/session" 2>/dev/null)" 'ses-active-hold' '拒绝后身份不变'

new_case 'claim-overage-ownerless'
ticket 01-a ready-for-agent
run claim dev 'ready-for-agent|changes-requested' "$PP"
C="$(json_get dev claimed_at)"
rm -f "$(lock_of dev)/session"
sleep 1.1
set_round_time dev "$C" "$((C - 100))"
sleep 1.1
SCAN_CLAIM_TTL_SECONDS=5 ORCA_AGENT_SESSION_ID=ses-new-owner run claim dev 'ready-for-agent|changes-requested' "$PP"
expect_rc 0 '超龄无主锁：回收'
if [ "$(json_get dev claimed_at)" != "$C" ]; then ok '回收后是新 round'; else bad '回收后是新 round'; fi
expect_eq "$(cat "$(lock_of dev)/session" 2>/dev/null)" 'ses-new-owner' '回收后写入新主人身份'

new_case 'renew-non-owner'
ticket 01-a ready-for-agent
run claim dev 'ready-for-agent|changes-requested' "$PP"
C="$(json_get dev claimed_at)"
printf 'ses-owner-y\n' > "$(lock_of dev)/session"
ORCA_AGENT_SESSION_ID=ses-other run renew --round "$C" dev "$PP"
expect_rc 1 'renew 被非主人调用：拒绝'
expect_out 'round 属于另一个 session' '拒绝写明归属'
expect_eq "$(cat "$(lock_of dev)/session")" 'ses-owner-y' 'renew 拒绝不覆盖身份'

new_case 'claim-reclaim-stale'
ticket 01-a ready-for-agent
run claim dev 'ready-for-agent|changes-requested' "$PP"
C1="$(json_get dev claimed_at)"
SCAN_CLAIM_TTL_SECONDS=5
set_round_time dev "$((C1 - 100))" "$((C1 - 100))"
run claim dev 'ready-for-agent|changes-requested' "$PP"
expect_rc 0 '超龄锁被回收，claim 成功'
expect_snapshot dev "d['claimed_at'] != $((C1 - 100))" '新轮次写新的 claimed_at'
run round dev "$PP"
expect_rc 0 '新轮次可被 round 读取'

# item 92：两个并发普通 claim（无 --adopt）同一空锁恰一个赢家
new_case 'claim-concurrent'
ticket 01-a ready-for-agent
D="$WORK/$CASE"
export STUB_RESOLVE_SLEEP=0.4
( cd "$PP" && "$BIN/scan-claim.sh" claim dev 'ready-for-agent|changes-requested' "$PP" >"$D/a.out" 2>&1; echo $? >"$D/a.rc" ) &
( cd "$PP" && "$BIN/scan-claim.sh" claim dev 'ready-for-agent|changes-requested' "$PP" >"$D/b.out" 2>&1; echo $? >"$D/b.rc" ) &
wait
unset STUB_RESOLVE_SLEEP
WIN="$(grep -h -c '^0$' "$D/a.rc" "$D/b.rc" 2>/dev/null | awk '{s+=$1} END {print s+0}')"
expect_eq "$WIN" '1' '并发普通 claim 恰一个赢家'
CLAIMED_N="$(grep -h -c '^claimed dev ' "$D/a.out" "$D/b.out" 2>/dev/null | awk '{s+=$1} END {print s+0}')"
expect_eq "$CLAIMED_N" '1' '只有一个进程打印 claimed'
expect_lock_present dev '并发后留下赢家锁'
expect_eq "$(reader_calls)" 2 '两个并发 claim 各自读图一次'
if cat "$D/a.out" "$D/b.out" | grep -qE '上一轮仍在处理|竞争失败'; then ok '输家 skip 并让出锁'; else bad '输家 skip 并让出锁' "$(cat "$D/a.out" "$D/b.out" | tr '\n' '|')"; fi
run round dev "$PP"
expect_rc 0 '并发赢家的 round 可读'
run release dev "$PP" --round "$OUT"
expect_rc 0 '并发赢家的锁可正常释放'

# ---------------------------------------------------------------------------
section '7. 未配置 HARDCODED 的 write 与 ticket.sh 的 hardcoded_port_target 同口径'

# scan-claim.sh 的 HARDCODED 与 ticket.sh 的 hardcoded_port_target 是同一张写
# 端口表的两份字面副本。这里交叉断言，任一侧漂移都会被这一项抓到。
json_get_port() { # node port
  python3 - "$(lock_of "$1")/round.json" "$2" <<'PY'
import json
import sys
try:
    with open(sys.argv[1], encoding="utf-8") as handle:
        data = json.load(handle)
except Exception:
    print("<missing>")
    raise SystemExit(0)
write = data.get("write") if isinstance(data, dict) else None
value = write.get(sys.argv[2]) if isinstance(write, dict) else None
print("<missing>" if value is None else value)
PY
}

# 只 source 出 ticket.sh，再调用它自己的函数；传 help 让它走 usage 分支，
# 不执行 claim/status 等真实命令。
ticket_port() { # node port
  bash --noprofile --norc -c '
    source "$1" help >/dev/null 2>&1 || exit 90
    command -v hardcoded_port_target >/dev/null 2>&1 || exit 91
    hardcoded_port_target "$2" "$3"
  ' _ "$ROOT/scripts/ticket.sh" "$1" "$2"
}

new_case 'hardcoded-table-parity'
STUB_EFFECTIVE=no
if ! ticket_port dev pass >/dev/null 2>&1; then
  bad '从 ticket.sh 取到 hardcoded_port_target' 'source 失败或函数缺失'
else
  ok '从 ticket.sh 取到 hardcoded_port_target'
  for spec in spec:needs-spec-rework dev:ready-for-agent review:in-review qa:review-approved merge:ready-to-merge; do
    node="${spec%%:*}"
    status="${spec#*:}"
    ticket "parity-$node" "$status"
    run claim "$node" "$status" "$PP"
    if [ "$RC" -ne 0 ]; then
      bad "parity claim $node" "claim 失败：$(printf '%s' "$OUT" | tr '\n' '|')"
      continue
    fi
    for port in pass fail spec; do
      want_rc=0
      want="$(ticket_port "$node" "$port")" || want_rc=$?
      got="$(json_get_port "$node" "$port")"
      if [ "$want_rc" -eq 0 ]; then
        if [ "$got" = "$want" ]; then
          ok "  $node:$port → $want"
        else
          bad "$node:$port 漂移" "ticket.sh=$want scan-claim=$got"
        fi
      elif [ "$got" = "<missing>" ]; then
        ok "  $node:$port 两侧都无目标"
      else
        bad "$node:$port 漂移" "ticket.sh 无目标（rc=${want_rc}）但 scan-claim=$got"
      fi
    done
  done
fi

# ---------------------------------------------------------------------------
section '8. 五个节点都经同一读取器（一次 claim 一次 resolve）'

new_case 'all-five-effective'
for spec in spec:needs-spec-rework dev:ready-for-agent review:in-review qa:review-approved merge:ready-to-merge; do
  node="${spec%%:*}"
  status="${spec#*:}"
  case "$node" in
    spec) want_scan='["needs-spec-rework"]'; want_pass=ready-for-agent ;;
    dev) want_scan='["ready-for-agent","changes-requested"]'; want_pass=review-approved ;;
    review) want_scan='["in-review"]'; want_pass=review-approved ;;
    qa) want_scan='["review-approved"]'; want_pass=ready-to-merge ;;
    merge) want_scan='["ready-to-merge"]'; want_pass=done ;;
  esac
  ticket "all-$node" "$status"
  : > "$STUB_COUNT_FILE"
  run claim "$node" "$status" "$PP"
  expect_rc 0 "claim $node 成功"
  expect_snapshot "$node" 'd["source"] == "effective"' "$node 快照 source=effective"
  expect_snapshot "$node" "d['scan'] == $want_scan" "$node scan 来自 effective"
  expect_snapshot "$node" "d['write']['pass'] == '$want_pass'" "$node write.pass 来自 effective"
  expect_eq "$(reader_calls)" 1 "$node 每次 claim 只读一次图"
done

# ---------------------------------------------------------------------------
section '9. enabled=false：不 claim、不写票，仅 source_hash 变化时记一行'

new_case 'disabled-no-claim'
LOG="$EFFECTIVE_STATE_DIR/effective.jsonl"
ticket 01-a in-review
STUB_EFFECTIVE=disabled
run claim review in-review "$PP"
expect_rc 1 '禁用节点 claim 退出 1'
expect_out '已禁用' '跳过原因可见'
expect_no_out '^claimed' '不打印 claimed'
expect_lock_absent review '禁用节点不抢锁'
expect_eq "$(reader_calls)" 1 '禁用也先读图一次'
expect_log "$LOG" 'len(rows) == 1 and rows[0]["action"] == "disabled" and rows[0]["node"] == "review" and rows[0]["source_hash"] == "sha256:stub"' '记一行 disabled'
run claim review in-review "$PP"
expect_rc 1 '同一版图再 tick 仍退出 1'
expect_eq "$(reader_calls)" 2 '第二次仍先读图'
expect_log "$LOG" 'len(rows) == 1' 'source_hash 未变不重复记'
export STUB_HASH=sha256:next
run claim review in-review "$PP"
expect_rc 1 '新版图仍禁用'
expect_log "$LOG" 'len(rows) == 2 and rows[1]["source_hash"] == "sha256:next"' 'source_hash 变化记新一行'
unset STUB_HASH

new_case 'disabled-after-claim'
LOG="$EFFECTIVE_STATE_DIR/effective.jsonl"
mkdir -p "$EFFECTIVE_STATE_DIR"
printf '%s\n' '{"ts":"2026-12-13T00:00:00Z","bot":"review","node":"review","source":"effective","source_hash":"sha256:stub","ref":"origin/main","ref_commit":"deadbeef","action":"claim","result":"claimed"}' > "$LOG"
ticket 01-a in-review
STUB_EFFECTIVE=disabled
run claim review in-review "$PP"
expect_rc 1 '先 claim 过的同 hash 首次禁用：仍退出 1'
expect_out '已禁用' '跳过原因可见'
expect_no_out '^claimed' '不打印 claimed'
expect_lock_absent review '禁用节点不抢锁'
expect_log "$LOG" 'len(rows) == 2 and rows[0]["action"] == "claim" and rows[-1]["action"] == "disabled" and rows[-1]["source_hash"] == "sha256:stub" and sum(1 for r in rows if r.get("action") == "disabled") == 1' 'claim 行不遮住首条 disabled（必须写 1 行）'
run claim review in-review "$PP"
expect_rc 1 '同一版图再 tick 仍退出 1'
expect_log "$LOG" 'len(rows) == 2 and sum(1 for r in rows if r.get("action") == "disabled") == 1' '同一版图不重复写 disabled'
export STUB_HASH=sha256:next
run claim review in-review "$PP"
expect_rc 1 '新版图仍禁用'
expect_log "$LOG" 'len(rows) == 3 and rows[-1]["action"] == "disabled" and rows[-1]["source_hash"] == "sha256:next"' 'source_hash 变化再写 1 行'
unset STUB_HASH

new_case 'disabled-stale'
ticket 01-a in-progress
STUB_EFFECTIVE=disabled
run claim-stale dev "$PP" 0
expect_rc 1 '禁用节点 claim-stale 退出 1'
expect_out '已禁用' '跳过原因可见'
expect_no_out '^claimed' '不打印 claimed'
expect_lock_absent dev '不抢锁'
expect_log "$EFFECTIVE_STATE_DIR/effective.jsonl" 'len(rows) == 1 and rows[0]["node"] == "dev" and rows[0]["action"] == "disabled"' 'claim-stale 也记一行 disabled'

new_case 'disabled-no-tickets'
STUB_EFFECTIVE=disabled
run claim review in-review "$PP"
expect_rc 1 '没有票：退出 1'
expect_out '没有 Status' '仍是空扫描跳过'
expect_eq "$(reader_calls)" 0 '没有票不读图'
expect_lock_absent review '不抢锁'
if [ -f "$EFFECTIVE_STATE_DIR/effective.jsonl" ]; then
  bad '没有票不写禁用日志' '日志文件不该存在'
else
  ok '没有票不写禁用日志'
fi

# ---------------------------------------------------------------------------
section '10. dev-precheck：worker 闸门先于 claim，且与 claim 共用同一读取结果'

new_case 'dev-precheck-worker-gate'
ticket 01-a ready-for-agent
setup_dev_precheck 2
export DEV_MAX_WORKERS=2
run_dev_precheck
expect_rc 1 '满员：precheck 不唤醒'
expect_out 'dev_wip=2' '跳过原因含有效上限'
expect_out 'workers=2' '跳过原因含本项目活跃 worker 数'
expect_lock_absent dev 'worker 闸门不放行时也不 claim'
expect_eq "$(reader_calls)" 0 'worker 闸门先于读图，不调读取器'

new_case 'dev-precheck-disabled'
ticket 01-a ready-for-agent
setup_dev_precheck 0
export DEV_MAX_WORKERS=2
STUB_EFFECTIVE=disabled
run_dev_precheck
expect_rc 1 'dev 节点禁用：precheck 退出 1'
expect_out '已禁用' '跳过原因可见'
expect_no_out '^claimed' '不打印 claimed'
expect_lock_absent dev '禁用不 claim'
expect_log "$EFFECTIVE_STATE_DIR/effective.jsonl" 'len(rows) == 1 and rows[0]["node"] == "dev" and rows[0]["action"] == "disabled"' 'dev 禁用记一行'

new_case 'dev-precheck-effective'
ticket 01-a ready-for-agent
setup_dev_precheck 0
export DEV_MAX_WORKERS=2
export ORCA_AGENT_SESSION_ID=ses-precheck-leak
run_dev_precheck
unset ORCA_AGENT_SESSION_ID
expect_rc 0 '有票且未满员：precheck 放行'
expect_out '^claimed dev ' '经 claim 打印 claimed 行'
expect_lock_present dev 'claim 抢到锁'
expect_snapshot dev 'd["source"] == "effective"' 'dev-precheck 走的也是同一读取器'
[ ! -f "$(lock_of dev)/session" ] && ok 'dev-precheck 清洗 env + 预抢不写 session' || bad 'dev-precheck 清洗 env + 预抢不写 session' "$(cat "$(lock_of dev)/session" 2>/dev/null)"

# ---------------------------------------------------------------------------
section '11. manual 节点：只写 pending，不 claim、不写快照、不写 Status'

new_case 'manual-due'
ticket 06-x ready-to-merge
STUB_EFFECTIVE=manual
export RUNTIME_NOW=1700000000
run claim merge ready-to-merge "$PP"
expect_rc 0 'manual 提醒到期：放行通知 run'
expect_out 'PENDING kind=manual node=merge' '写了 manual 标记'
expect_out '不 claim' '输出说明不 claim'
expect_no_out '^claimed' '不打印 claimed'
expect_lock_absent merge 'manual 不抢锁'
expect_marker merge manual '标记落在 merge.manual.json'
expect_marker_field merge manual kind manual '标记 kind=manual'
expect_marker_field merge manual ticket 06-x '标记带票号'
expect_marker_field merge manual status ready-to-merge '标记带状态'
expect_ticket_status 06-x ready-to-merge '不写 Status:'
expect_log "$EFFECTIVE_STATE_DIR/effective.jsonl" 'len(rows) == 1 and rows[0]["action"] == "manual-notify" and rows[0]["result"] == "pending"' 'effective.jsonl 记一行 manual 通知'

new_case 'manual-not-due'
ticket 06-x ready-to-merge
STUB_EFFECTIVE=manual
export RUNTIME_NOW=1700000000
run claim merge ready-to-merge "$PP"
bash "$BIN/notify.sh" clear --project "$PP" --node merge >/dev/null 2>&1
run claim merge ready-to-merge "$PP"
expect_rc 1 '24 小时内不重复提醒'
expect_out '提醒未到期' '说明未到期'
expect_no_marker merge manual '不再写标记'
export RUNTIME_NOW=$((1700000000 + 86400))
run claim merge ready-to-merge "$PP"
expect_rc 0 '满 24 小时再提醒一次'
expect_marker merge manual '重新写标记'

new_case 'manual-marker-kept'
ticket 06-x ready-to-merge
STUB_EFFECTIVE=manual
export RUNTIME_NOW=1700000000
run claim merge ready-to-merge "$PP"
expect_rc 0 '第一次写标记'
run claim merge ready-to-merge "$PP"
expect_rc 0 '标记没被清：仍放行 run 去消费'
expect_out 'PENDING-EXISTS' '不重写、不覆盖已有标记'
expect_marker_field merge manual created_at 1700000000 '标记保留原始 created_at'
expect_lock_absent merge '仍然不抢锁'

new_case 'pending-gate-blocks-scan'
ticket 01-a review-approved
STUB_EFFECTIVE=manual
bash "$BIN/notify.sh" pending --project "$PP" --node qa --kind manual --ticket 01-a --status review-approved >/dev/null 2>&1
run claim qa review-approved "$PP"
expect_rc 0 '有 pending：预检放行通知 run（不 claim）'
expect_out 'PENDING-EXISTS' '输出 PENDING-EXISTS 供通知 run 消费'
expect_lock_absent qa '不抢锁'
expect_marker qa manual '标记保留（gate 不误清）'
ORCA_AGENT_SESSION_ID=ses-scan run claim qa review-approved "$PP" --adopt
expect_rc 1 '有 pending：session --adopt 被挡住，不得直接进 SCAN'
expect_out '不得直接进 SCAN' '提示先处理通知'
expect_lock_absent qa '仍不抢锁'
expect_marker qa manual '标记仍保留'
bash "$BIN/notify.sh" clear --project "$PP" --node qa >/dev/null 2>&1
STUB_EFFECTIVE=yes
run claim qa review-approved "$PP"
expect_rc 0 '通知 run clear 后正常 claim 放行'
expect_lock_present qa '拿到锁'

new_case 'manual-multiple-tickets'
ticket 06-x ready-to-merge
ticket 05-y ready-to-merge
STUB_EFFECTIVE=manual
export RUNTIME_NOW=1700000000
run claim merge ready-to-merge "$PP"
expect_rc 0 '多张票时只写一条'
expect_marker_field merge manual ticket 05-y '按票文件顺序取第一张'
bash "$BIN/notify.sh" clear --project "$PP" --node merge >/dev/null 2>&1
run claim merge ready-to-merge "$PP"
expect_rc 0 '清掉后处理下一张'
expect_marker_field merge manual ticket 06-x '下一张票拿到标记'

new_case 'manual-ticket-left-state'
ticket 06-x ready-to-merge
STUB_EFFECTIVE=manual
export RUNTIME_NOW=1700000000
run claim merge ready-to-merge "$PP"
expect_marker merge manual '先写一条标记'
ticket 06-x done
run claim merge ready-to-merge "$PP"
expect_rc 1 '票离开 manual 状态：不再提醒'
expect_out '没有 Status' '按空扫描跳过'
expect_no_marker merge manual '过期标记被清掉'

new_case 'manual-flip-clears-marker'
ticket 06-x ready-to-merge
STUB_EFFECTIVE=manual
export RUNTIME_NOW=1700000000
run claim merge ready-to-merge "$PP"
expect_marker merge manual 'manual 先写一条标记'
STUB_EFFECTIVE=yes
run claim merge ready-to-merge "$PP"
expect_rc 0 '翻回 enabled：claim 成功'
expect_out '^claimed merge ' '正常打印 claimed'
expect_lock_present merge 'enabled claim 抢到锁'
expect_no_marker merge manual 'claim 成功后清掉旧 manual 标记'

new_case 'manual-two-nodes'
ticket 06-x ready-to-merge
ticket 05-y review-approved
STUB_EFFECTIVE=manual
export RUNTIME_NOW=1700000000
run claim qa review-approved "$PP"
expect_rc 0 'qa 写自己的标记'
run claim merge ready-to-merge "$PP"
expect_rc 0 'merge 写自己的标记'
expect_marker qa manual 'qa manual 标记在'
expect_marker merge manual 'merge manual 标记也在（互不覆盖）'
expect_lock_absent qa 'qa 不抢锁'
expect_lock_absent merge 'merge 不抢锁'

# ---------------------------------------------------------------------------
section '7. claim --wait：活跃 session 持锁时短退避重试'

new_case 'wait-busy-then-free'
ticket 01-a ready-for-agent
run claim dev 'ready-for-agent|changes-requested' "$PP"
expect_rc 0 '先占锁'
C1="$(json_get dev claimed_at)"
( sleep 1; rm -rf "$(lock_of dev)" ) &
REL_PID=$!
T0="$(date +%s)"
ORCA_AGENT_SESSION_ID=ses-wait-busy run claim dev 'ready-for-agent|changes-requested' "$PP" --wait 5
T1="$(date +%s)"
wait "$REL_PID" 2>/dev/null || true
expect_rc 0 '--wait：短暂占用释放后 claim 成功（skip_busy 路径）'
expect_out '^claimed dev ' '等待后正常输出 claimed'
expect_out '等待锁释放' 'stderr 记录等待时长'
if [ "$((T1 - T0))" -ge 1 ]; then ok '确实等待了锁释放（≥1s）'; else bad '确实等待了锁释放（≥1s）' "elapsed=$((T1 - T0))"; fi
if [ "$(json_get dev claimed_at)" != "$C1" ]; then ok '等待后拿到新 round'; else bad '等待后拿到新 round' "仍是 $C1"; fi
expect_eq "$(cat "$(lock_of dev)/session" 2>/dev/null)" 'ses-wait-busy' '等待成功后仍写入调用者身份'
expect_eq "$(reader_calls)" 2 '等待重试不重复读图（两次 claim 各读一次）'

new_case 'wait-active-then-reclaim'
ticket 01-a ready-for-agent
run claim dev 'ready-for-agent|changes-requested' "$PP"
C1="$(json_get dev claimed_at)"
printf 'ses-wait-holder\n' > "$(lock_of dev)/session"
printf 'ses-wait-holder working\n' > "$STUB_ALIVE_FILE"
set_round_time dev "$C1" "$((C1 - 200))"
( sleep 1; printf 'ses-wait-holder done\n' > "$STUB_ALIVE_FILE" ) &
REL_PID=$!
ORCA_AGENT_SESSION_ID=ses-wait-reclaim run claim dev 'ready-for-agent|changes-requested' "$PP" --wait 5
expect_rc 0 '--wait：活跃 session 结束后回收锁并 claim 成功（skip_active 路径）'
expect_out '等待锁释放' '等待后成功输出等待说明'
wait "$REL_PID" 2>/dev/null || true
if [ "$(json_get dev claimed_at)" != "$C1" ]; then ok '回收后新 round'; else bad '回收后新 round' "仍是 $C1"; fi
expect_eq "$(cat "$(lock_of dev)/session" 2>/dev/null)" 'ses-wait-reclaim' '回收后写入调用者身份'
expect_snapshot dev 'd["source"] == "effective" and d["heartbeat"] == d["claimed_at"]' '等待后快照/TTL 语义不变'

new_case 'wait-timeout'
ticket 01-a ready-for-agent
run claim dev 'ready-for-agent|changes-requested' "$PP"
C1="$(json_get dev claimed_at)"
printf 'ses-wait-hold\n' > "$(lock_of dev)/session"
printf 'ses-wait-hold working\n' > "$STUB_ALIVE_FILE"
set_round_time dev "$C1" "$((C1 - 200))"
T0="$(date +%s)"
run claim dev 'ready-for-agent|changes-requested' "$PP" --wait 1
T1="$(date +%s)"
expect_rc 1 '--wait 超预算：仍 exit 1'
expect_out '活跃 session ses-wait-hold' '保留原拒绝文案与活跃 session 信息'
expect_out "round=$C1" '拒绝行带本轮 round'
expect_no_out '^claimed' '超时不打印 claimed'
if [ "$((T1 - T0))" -ge 1 ]; then ok '超时按预算等待（≥1s）'; else bad '超时按预算等待（≥1s）' "elapsed=$((T1 - T0))"; fi
if [ "$((T1 - T0))" -le 5 ]; then ok '超时按时退出（≤5s）'; else bad '超时按时退出（≤5s）' "elapsed=$((T1 - T0))"; fi
SKIP_LINES="$(printf '%s\n' "$OUT" | grep -c '^跳过：上一轮仍在处理' || true)"
expect_eq "$SKIP_LINES" 1 '中间重试静默，只输出一次最终原因'
expect_eq "$(json_get dev claimed_at)" "$C1" '超时不改 round'
expect_eq "$(cat "$(lock_of dev)/session")" 'ses-wait-hold' '超时不改锁身份'

new_case 'wait-zero-immediate'
ticket 01-a ready-for-agent
run claim dev 'ready-for-agent|changes-requested' "$PP"
C1="$(json_get dev claimed_at)"
T0="$(date +%s)"
run claim dev 'ready-for-agent|changes-requested' "$PP" --wait 0
T1="$(date +%s)"
expect_rc 1 '--wait 0：立即拒绝（原行为）'
expect_out '上一轮仍在处理' '原拒绝文案不变'
expect_no_out '等待锁释放' '零预算不等待'
if [ "$((T1 - T0))" -le 2 ]; then ok '--wait 0 不额外睡眠'; else bad '--wait 0 不额外睡眠' "elapsed=$((T1 - T0))"; fi
expect_eq "$(json_get dev claimed_at)" "$C1" '--wait 0 不改锁'

new_case 'wait-parse-errors'
ticket 01-a ready-for-agent
run claim dev 'ready-for-agent|changes-requested' "$PP" --wait abc
expect_rc 2 '非法 --wait 秒数：用法错误'
run claim dev 'ready-for-agent|changes-requested' "$PP" --wait
expect_rc 2 '--wait 缺值：用法错误'
expect_lock_absent dev '参数错误不建锁'

new_case 'wait-with-prefire-adopt'
ticket 01-a ready-for-agent
printf 'ses-holder-wait working\n' > "$STUB_ALIVE_FILE"
ORCA_AGENT_SESSION_ID=ses-holder-wait run claim dev 'ready-for-agent|changes-requested' "$PP"
expect_rc 0 '先由他人持有活跃锁'
C1="$(json_get dev claimed_at)"
ORCA_AGENT_SESSION_ID=ses-intruder-wait run claim dev 'ready-for-agent|changes-requested' "$PP" --wait 0 --adopt
expect_rc 1 '--adopt 遇活跃他人锁：--wait 0 仍拒绝且不改变身份'
expect_out '上一轮仍在处理' '拒绝文案不变'
expect_eq "$(json_get dev claimed_at)" "$C1" 'round 保持'
expect_eq "$(cat "$(lock_of dev)/session")" 'ses-holder-wait' '身份保持'
expect_lock_present dev '锁仍在'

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
