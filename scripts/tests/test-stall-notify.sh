#!/usr/bin/env bash
# stall-notify.sh 自检：限频、失败日志、配置读取（item 77）。
#   1 成功：调用 orca automations run <id> --json 一次，写 last 时间戳 + NOTIFY triggered 行
#   2 限频：窗口内第二次只记 NOTIFY throttled，不调 orca；窗口过后再调
#   3 orca 失败：exit 1 + stall.log 记 NOTIFY fail 行（带 rc）
#   4 未配置 automation：exit 1 + NOTIFY fail rc=2 automation=missing
#   5 配置文件：注释/空白/双引号可读
#   6 conf 阈值键忽略
#   7 enabled=true：先 show 再 run，沿用原逻辑
#   8 enabled=false：只记 NOTIFY skipped，exit 0，不 run、不写 last
#   9 show 失败/非 JSON/ok=false/error/无 automation：记 NOTIFY skip，exit 1，不 run
#  10 限频窗口内不调 show
#
# 用法：./scripts/tests/test-stall-notify.sh
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck disable=SC1091
. "$ROOT/scripts/tests/test_isolation_lib.sh"
PROD_HOME="$HOME"
NOTIFY="$ROOT/scripts/stall-notify.sh"
[ -x "$NOTIFY" ] || [ -f "$NOTIFY" ] || { echo "找不到 $NOTIFY" >&2; exit 2; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/stall-notify-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
export HOME="$WORK/home"
mkdir -p "$HOME"
case "$HOME" in "$WORK"/*) ;; *) echo "测试隔离失败：HOME 不在临时目录：$HOME" >&2; exit 2 ;; esac
PROD_BEFORE="$(prod_state_snapshot "$PROD_HOME")"
PASS=0
FAIL=0
FAILED_NAMES=""
CASE=""
OUT=""
RC=0

ok() { PASS=$((PASS + 1)); printf '  \033[32m✓\033[0m %s\n' "$1"; }
bad() {
  FAIL=$((FAIL + 1))
  FAILED_NAMES="$FAILED_NAMES
  - $CASE: $1${2:+（$2）}"
  printf '  \033[31m✗\033[0m %s\n' "$1"
}
note() { printf '  \033[36m·\033[0m %s\n' "$1"; }
section() { printf '\n\033[1m%s\033[0m\n' "$1"; }

new_case() {
  CASE="$1"
  local d="$WORK/$CASE"
  B="$d/bin"; S="$d/state"
  mkdir -p "$B" "$S"
  cat >"$B/orca" <<'STUB'
#!/usr/bin/env bash
echo "$*" >>"$STUB_ORCA_LOG"
if [ "$1 $2" = 'automations show' ]; then
  if [ "${STUB_SHOW_FAIL:-0}" = 1 ]; then
    echo '{"ok":false,"error":{"message":"show boom"}}'
    exit 1
  fi
  if [ "${STUB_SHOW_BADJSON:-0}" = 1 ]; then
    echo 'not json'
    exit 0
  fi
  if [ "${STUB_SHOW_OKFALSE:-0}" = 1 ]; then
    echo '{"ok":false,"result":{"automation":{"enabled":true}}}'
    exit 0
  fi
  if [ "${STUB_SHOW_ERROR:-0}" = 1 ]; then
    echo '{"ok":true,"error":{"message":"denied"},"result":{"automation":{"enabled":true}}}'
    exit 0
  fi
  if [ "${STUB_SHOW_NOAUTO:-0}" = 1 ]; then
    echo '{"ok":true,"result":{}}'
    exit 0
  fi
  if [ "${STUB_SHOW_DISABLED:-0}" = 1 ]; then
    echo '{"ok":true,"result":{"automation":{"enabled":false}}}'
    exit 0
  fi
  echo '{"ok":true,"result":{"automation":{"enabled":true}}}'
  exit 0
fi
if [ "${STUB_ORCA_FAIL:-0}" = 1 ]; then
  echo '{"ok":false,"error":{"message":"boom"}}'
  exit 1
fi
if [ "${STUB_ORCA_BADJSON:-0}" = 1 ]; then
  echo 'not json'
  exit 0
fi
echo '{"ok":true,"result":{"runId":"run_test"}}'
exit 0
STUB
  chmod +x "$B/orca"
  export ORCA_CLI="$B/orca" STALL_STATE_DIR="$S" STALL_CONF="$d/stall.conf" STALL_LOG="$S/stall.log"
  export STALL_ALERTS_FILE="$S/stall-alerts.tsv"
  case "$STALL_STATE_DIR" in "$WORK"/*) ;; *) echo "测试隔离失败：STALL_STATE_DIR 不在临时目录：$STALL_STATE_DIR" >&2; exit 2 ;; esac
  case "$STALL_LOG" in "$WORK"/*) ;; *) echo "测试隔离失败：STALL_LOG 不在临时目录：$STALL_LOG" >&2; exit 2 ;; esac
  case "$STALL_ALERTS_FILE" in "$WORK"/*) ;; *) echo "测试隔离失败：STALL_ALERTS_FILE 不在临时目录：$STALL_ALERTS_FILE" >&2; exit 2 ;; esac
  export STUB_ORCA_LOG="$d/orca-calls.log"
  unset STALL_ALERT_AUTOMATION STALL_NOTIFY_MIN_INTERVAL STALL_NOTIFY_NOW STUB_ORCA_FAIL STUB_ORCA_BADJSON \
    STUB_SHOW_FAIL STUB_SHOW_BADJSON STUB_SHOW_OKFALSE STUB_SHOW_ERROR STUB_SHOW_NOAUTO STUB_SHOW_DISABLED
  printf 'automation=auto-test-123\nmin_interval=60\n' >"$STALL_CONF"
  printf '\n--- %s ---\n' "$CASE"
}

run_notify() {
  OUT="$(bash "$NOTIFY" 2>&1)"
  RC=$?
}
haslog() { grep -q -- "$1" "$STALL_LOG" 2>/dev/null && ok "$2" || bad "$2" "$(tail -2 "$STALL_LOG" 2>/dev/null)"; }
orcacalls() { if [ -f "$STUB_ORCA_LOG" ]; then grep -c '^automations run ' "$STUB_ORCA_LOG"; else echo 0; fi; }
showcalls() { if [ -f "$STUB_ORCA_LOG" ]; then grep -c '^automations show ' "$STUB_ORCA_LOG"; else echo 0; fi; }
show_before_run() {
  local s r
  s="$(grep -n '^automations show ' "$STUB_ORCA_LOG" 2>/dev/null | head -1 | cut -d: -f1)"
  r="$(grep -n '^automations run ' "$STUB_ORCA_LOG" 2>/dev/null | head -1 | cut -d: -f1)"
  [ -n "$s" ] && [ -n "$r" ] && [ "$s" -lt "$r" ]
}

printf 'stall-notify.sh 自检\n'

section '1. 成功：调用 automation 一次，写 last + NOTIFY triggered'
new_case 'success'
export STALL_NOTIFY_NOW=1000 STALL_PROJECT=proj STALL_TICKET=.scratch/demo/issues/01-a.md STALL_STATUS=in-progress
run_notify
[ "$RC" = 0 ] && ok '退出码 0' || bad '退出码 0' "rc=$RC"
[ "$(orcacalls)" = 1 ] && ok '调 orca 一次' || bad '调 orca 一次' "$(cat "$STUB_ORCA_LOG" 2>/dev/null)"
grep -q '^automations run auto-test-123 --json$' "$STUB_ORCA_LOG" && ok '命令参数正确（automations run <id> --json）' || bad '命令参数正确' "$(cat "$STUB_ORCA_LOG")"
haslog 'NOTIFY triggered automation=auto-test-123 project=proj ticket=.scratch/demo/issues/01-a.md status=in-progress' '日志有 NOTIFY triggered'
[ "$(cat "$STALL_STATE_DIR/stall-notify.last" 2>/dev/null)" = 1000 ] && ok 'last 时间戳已写' || bad 'last 时间戳已写' "$(cat "$STALL_STATE_DIR/stall-notify.last" 2>/dev/null)"

section '2. 限频：窗口内第二次只记 throttled 不调 orca；窗口过后再调'
export STALL_NOTIFY_NOW=1030
run_notify
[ "$RC" = 0 ] && ok '窗口内退出 0' || bad '窗口内退出 0' "rc=$RC"
[ "$(orcacalls)" = 1 ] && ok '窗口内不再调 orca' || bad '窗口内不再调 orca' "calls=$(orcacalls)"
haslog 'NOTIFY throttled automation=auto-test-123 waited=30s window=60s' '日志有 NOTIFY throttled'
export STALL_NOTIFY_NOW=1061
run_notify
[ "$RC" = 0 ] && ok '窗口过后退出 0' || bad '窗口过后退出 0' "rc=$RC"
[ "$(orcacalls)" = 2 ] && ok '窗口过后再调 orca' || bad '窗口过后再调 orca' "calls=$(orcacalls)"
[ "$(cat "$STALL_STATE_DIR/stall-notify.last" 2>/dev/null)" = 1061 ] && ok 'last 更新为 1061' || bad 'last 更新为 1061'

section '3. orca 失败：exit 1 + stall.log 有 NOTIFY fail 行'
new_case 'orca-fail'
export STUB_ORCA_FAIL=1 STALL_NOTIFY_NOW=2000 STALL_PROJECT=proj STALL_TICKET=.scratch/demo/issues/02-b.md STALL_STATUS=in-review
run_notify
[ "$RC" = 1 ] && ok '退出码 1' || bad '退出码 1' "rc=$RC"
haslog 'NOTIFY fail rc=1 automation=auto-test-123 project=proj ticket=.scratch/demo/issues/02-b.md status=in-review error=' '日志有 NOTIFY fail rc=1'
[ ! -f "$STALL_STATE_DIR/stall-notify.last" ] && ok '失败不写 last（下一轮可重试）' || bad '失败不写 last'

section '4. 未配置 automation：exit 1 + rc=2 automation=missing'
new_case 'missing-config'
rm -f "$STALL_CONF"
export STALL_NOTIFY_NOW=3000 STALL_PROJECT=proj STALL_TICKET=.scratch/demo/issues/03-c.md
run_notify
[ "$RC" = 1 ] && ok '退出码 1' || bad '退出码 1' "rc=$RC"
haslog 'NOTIFY fail rc=2 automation=missing' '日志有 automation=missing'
[ "$(orcacalls)" = 0 ] && ok '未调 orca' || bad '未调 orca' "calls=$(orcacalls)"

section '5. 配置：注释 / 空白 / 双引号'
new_case 'conf-parse'
cat >"$STALL_CONF" <<'CONF'
# 停滞告警 automation
  automation = "auto-quoted-456"  
# min_interval 缺省 60
CONF
export STALL_NOTIFY_NOW=4000
run_notify
[ "$RC" = 0 ] && ok '配置可解析（退出 0）' || bad '配置可解析（退出 0）' "rc=$RC out=$OUT"
grep -q '^automations run auto-quoted-456 --json$' "$STUB_ORCA_LOG" 2>/dev/null && ok '读到带引号的 automation' || bad '读到带引号的 automation' "$(cat "$STUB_ORCA_LOG" 2>/dev/null)"
haslog 'NOTIFY triggered automation=auto-quoted-456' '日志记 triggered'

section '6. conf 含五个阈值键：notify 仍只按 min_interval 限频，行为不变'
new_case 'conf-threshold-keys'
cat >"$STALL_CONF" <<'CONF'
automation=auto-test-123
min_interval=60
progress_seconds=123
review_seconds=456
qa_seconds=789
dev_seconds=111
merge_seconds=222
renotify_seconds=900
CONF
export STALL_NOTIFY_NOW=5000 STALL_PROJECT=proj STALL_TICKET=.scratch/demo/issues/01-a.md STALL_STATUS=in-progress
run_notify
[ "$RC" = 0 ] && ok '退出码 0' || bad '退出码 0' "rc=$RC"
[ "$(orcacalls)" = 1 ] && ok '首次调 orca 一次' || bad '首次调 orca 一次' "$(orcacalls)"
haslog 'NOTIFY triggered automation=auto-test-123 project=proj' '阈值键不干扰 automation（仍 triggered）'
export STALL_NOTIFY_NOW=5030
run_notify
[ "$RC" = 0 ] && ok '窗口内退出 0' || bad '窗口内退出 0' "rc=$RC"
[ "$(orcacalls)" = 1 ] && ok '窗口内不调 orca（仍按 min_interval=60）' || bad '窗口内不调 orca' "$(orcacalls)"
haslog 'NOTIFY throttled automation=auto-test-123 waited=30s window=60s' '阈值键不改变限频窗口（仍 window=60s）'

section '7. enabled=true：先 show 再 run，沿用原逻辑'
new_case 'enabled-true'
export STALL_NOTIFY_NOW=6000 STALL_PROJECT=proj STALL_TICKET=.scratch/demo/issues/07-g.md STALL_STATUS=in-progress
run_notify
[ "$RC" = 0 ] && ok '退出码 0' || bad '退出码 0' "rc=$RC out=$OUT"
[ "$(showcalls)" = 1 ] && ok '调 show 一次' || bad '调 show 一次' "$(cat "$STUB_ORCA_LOG" 2>/dev/null)"
grep -q '^automations show auto-test-123 --json$' "$STUB_ORCA_LOG" && ok 'show 参数正确（automations show <id> --json）' || bad 'show 参数正确' "$(cat "$STUB_ORCA_LOG")"
show_before_run && ok '先 show 后 run' || bad '先 show 后 run' "$(cat "$STUB_ORCA_LOG")"
[ "$(orcacalls)" = 1 ] && ok '调 run 一次' || bad '调 run 一次' "$(cat "$STUB_ORCA_LOG")"
haslog 'NOTIFY triggered automation=auto-test-123 project=proj ticket=.scratch/demo/issues/07-g.md status=in-progress' '日志有 NOTIFY triggered'
[ "$(cat "$STALL_STATE_DIR/stall-notify.last" 2>/dev/null)" = 6000 ] && ok 'last 时间戳已写' || bad 'last 时间戳已写' "$(cat "$STALL_STATE_DIR/stall-notify.last" 2>/dev/null)"

section '8. enabled=false：只记 skipped，exit 0，不 run、不写 last'
new_case 'enabled-false'
export STUB_SHOW_DISABLED=1 STALL_NOTIFY_NOW=7000 STALL_PROJECT=proj STALL_TICKET=.scratch/demo/issues/08-h.md STALL_STATUS=in-review
run_notify
[ "$RC" = 0 ] && ok '退出码 0' || bad '退出码 0' "rc=$RC out=$OUT"
[ "$(showcalls)" = 1 ] && ok '调 show 一次' || bad '调 show 一次' "$(cat "$STUB_ORCA_LOG" 2>/dev/null)"
[ "$(orcacalls)" = 0 ] && ok '不调 run' || bad '不调 run' "$(cat "$STUB_ORCA_LOG" 2>/dev/null)"
haslog 'NOTIFY skipped automation=auto-test-123 project=proj ticket=.scratch/demo/issues/08-h.md status=in-review reason=automation disabled' '日志有 NOTIFY skipped ... reason=automation disabled'
[ ! -f "$STALL_STATE_DIR/stall-notify.last" ] && ok '不写 last' || bad '不写 last' "$(cat "$STALL_STATE_DIR/stall-notify.last" 2>/dev/null)"

section '9. show 失败/非 JSON/ok=false/error/无 automation：skip + exit 1，不 run'
for show_case in fail badjson okfalse error noauto; do
  case "$show_case" in
    fail) var=STUB_SHOW_FAIL ;;
    badjson) var=STUB_SHOW_BADJSON ;;
    okfalse) var=STUB_SHOW_OKFALSE ;;
    error) var=STUB_SHOW_ERROR ;;
    noauto) var=STUB_SHOW_NOAUTO ;;
  esac
  new_case "show-$show_case"
  export "$var=1" STALL_NOTIFY_NOW=8000 STALL_PROJECT=proj STALL_TICKET=".scratch/demo/issues/09-$show_case.md" STALL_STATUS=in-progress
  run_notify
  [ "$RC" = 1 ] && ok "show ${show_case}：退出码 1" || bad "show ${show_case}：退出码 1" "rc=$RC out=$OUT"
  [ "$(orcacalls)" = 0 ] && ok "show ${show_case}：不调 run" || bad "show ${show_case}：不调 run" "$(cat "$STUB_ORCA_LOG" 2>/dev/null)"
  haslog "NOTIFY skip automation=auto-test-123 project=proj ticket=.scratch/demo/issues/09-$show_case.md status=in-progress reason=无法确认 automation 启用状态" "show ${show_case}：日志有 NOTIFY skip ... reason=无法确认 automation 启用状态"
  [ ! -f "$STALL_STATE_DIR/stall-notify.last" ] && ok "show ${show_case}：不写 last" || bad "show ${show_case}：不写 last"
done

section '10. 限频窗口内不调 show'
new_case 'throttle-no-show'
export STALL_NOTIFY_NOW=9000 STALL_PROJECT=proj STALL_TICKET=.scratch/demo/issues/10-i.md STALL_STATUS=in-progress
run_notify
[ "$RC" = 0 ] && [ "$(showcalls)" = 1 ] && ok '首次调 show 一次' || bad '首次调 show 一次' "rc=$RC showcalls=$(showcalls)"
export STALL_NOTIFY_NOW=9030
run_notify
[ "$RC" = 0 ] && ok '窗口内退出 0' || bad '窗口内退出 0' "rc=$RC"
[ "$(showcalls)" = 1 ] && ok '窗口内不再调 show' || bad '窗口内不再调 show' "showcalls=$(showcalls)"
[ "$(orcacalls)" = 1 ] && ok '窗口内不再调 run' || bad '窗口内不再调 run' "calls=$(orcacalls)"
haslog 'NOTIFY throttled automation=auto-test-123 waited=30s window=60s' '日志有 NOTIFY throttled'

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
