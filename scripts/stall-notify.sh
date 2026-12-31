#!/usr/bin/env bash
# stall-notify.sh — 停滞告警通知出口（无模型脚本，item 77）。
#
# 由 stall-watch.sh 通过 STALL_NOTIFY_CMD 调用：只在 stall-watch 真正写一行 STALL 时一次
# （DEFER / PAUSED / RECOVERED 不调）。**按票冷却的唯一主人是 stall-watch.sh**：
# 同一张票的 900s 冷却、PAUSED / RECOVERED 账本都由它在 stall-cooldown.tsv 里管；
# 本脚本只有全局 min_interval 安全阀，不做第二份按票状态、不写按票账本。
#
# 读取配置（STALL_CONF，默认 ~/.orca/ticket-watch/stall.conf）：
#   automation=<chief 停滞告警 automation uuid>   # 必填；STALL_ALERT_AUTOMATION 可覆盖
#   min_interval=60                              # 全局限频窗口秒；STALL_NOTIFY_MIN_INTERVAL 可覆盖
#
# 注意：同一份 stall.conf 里的 progress_seconds / review_seconds / qa_seconds /
#       dev_seconds / merge_seconds / renotify_seconds 归 stall-watch.sh（阈值与票级冷却）；
#       本脚本不读这些键，静默忽略，不影响限频。这份 conf 不是 ticket-watch.sh --config 的配置。
#
# 行为：
#   - 限频：窗口内记 NOTIFY throttled 并 exit 0（不查启用状态、不调 run）；
#   - 启用检查（限频之后、run 之前）：调 `orca automations show <id> --json` 读 result.automation.enabled；
#     enabled=false：只记 NOTIFY skipped ... reason=automation disabled，exit 0，不调 run、不写 last；
#     show 失败 / 输出不可解析 / ok=false / error / 无 automation：记 NOTIFY skip ... reason=无法确认 automation 启用状态，exit 1，不调 run；
#   - enabled=true：调 `orca automations run <id> --json`；成功写 stall-notify.last 时间戳，stall.log 记 NOTIFY triggered ...，exit 0；
#   - run 失败 / 输出非 ok：stall.log 记 NOTIFY fail rc=<rc> ...，exit 1；
#   - 未配置 automation：stall.log 记 NOTIFY fail rc=2 automation=missing ...，exit 1。
#
# 环境变量：
#   ORCA_CLI（默认 orca）、STALL_CONF、STALL_ALERT_AUTOMATION、STALL_NOTIFY_MIN_INTERVAL、
#   STALL_STATE_DIR（默认 ~/.orca/ticket-watch）、STALL_LOG（默认 $STALL_STATE_DIR/stall.log）、
#   STALL_NOTIFY_NOW（epoch 秒，测试/手工用；默认 date +%s）、
#   STALL_PROJECT / STALL_TICKET / STALL_STATUS / STALL_IDLE / STALL_REASON（来自 stall-watch，仅透传写日志）
set -uo pipefail

ORCA="${ORCA_CLI:-orca}"
STATE_DIR="${STALL_STATE_DIR:-$HOME/.orca/ticket-watch}"
CONF="${STALL_CONF:-$STATE_DIR/stall.conf}"
LOG="${STALL_LOG:-$STATE_DIR/stall.log}"
AUTOMATION="${STALL_ALERT_AUTOMATION:-}"
MIN_INTERVAL="${STALL_NOTIFY_MIN_INTERVAL:-}"

# 读简单 key=value 配置（忽略空行与 # 注释，去掉首尾空白与成对双引号）。
conf_value() {
  local key="$1" file="$2" line k v
  [ -f "$file" ] || return 0
  while IFS= read -r line || [ -n "$line" ]; do
    line="${line#"${line%%[![:space:]]*}"}"
    case "$line" in '' | '#'*) continue ;; *=*) ;; *) continue ;; esac
    k="${line%%=*}"
    k="${k%"${k##*[![:space:]]}"}"
    [ "$k" = "$key" ] || continue
    v="${line#*=}"
    v="${v#"${v%%[![:space:]]*}"}"
    v="${v%"${v##*[![:space:]]}"}"
    v="${v%\"}"
    v="${v#\"}"
    printf '%s' "$v"
    return 0
  done <"$file"
}

[ -n "$AUTOMATION" ] || AUTOMATION="$(conf_value automation "$CONF")"
[ -n "$MIN_INTERVAL" ] || MIN_INTERVAL="$(conf_value min_interval "$CONF")"
[ -n "$MIN_INTERVAL" ] || MIN_INTERVAL=60
case "$MIN_INTERVAL" in '' | *[!0-9]*) MIN_INTERVAL=60 ;; esac
NOW="${STALL_NOTIFY_NOW:-$(date +%s)}"
case "$NOW" in '' | *[!0-9]*) NOW="$(date +%s)" ;; esac

log_line() {
  local line
  line="$(date '+%Y-%m-%d %H:%M:%S') $*"
  mkdir -p "$(dirname "$LOG")" 2>/dev/null || true
  printf '%s\n' "$line" >>"$LOG" 2>/dev/null || true
}

CTX="project=${STALL_PROJECT:-} ticket=${STALL_TICKET:-} status=${STALL_STATUS:-}"

if [ -z "$AUTOMATION" ]; then
  log_line "NOTIFY fail rc=2 automation=missing conf=$CONF $CTX reason=未配置 automation"
  exit 1
fi

mkdir -p "$STATE_DIR" 2>/dev/null || true
STATE_FILE="$STATE_DIR/stall-notify.last"
LAST="$(cat "$STATE_FILE" 2>/dev/null || true)"
case "$LAST" in '' | *[!0-9]*) LAST=0 ;; esac
if [ "$LAST" -gt 0 ] && [ $((NOW - LAST)) -lt "$MIN_INTERVAL" ]; then
  log_line "NOTIFY throttled automation=$AUTOMATION waited=$((NOW - LAST))s window=${MIN_INTERVAL}s $CTX"
  exit 0
fi

# 先查 automation 是否启用；关闭时不触发，避免绕开 enabled 状态
STATE_JSON="$("$ORCA" automations show "$AUTOMATION" --json 2>&1)"
STATE_RC=$?
ENABLED="$(printf '%s' "$STATE_JSON" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    raise SystemExit(1)
a = (d.get("result") or {}).get("automation") or {}
if d.get("ok") is False or d.get("error") or not a:
    raise SystemExit(1)
print("1" if a.get("enabled") is True else "0")
' 2>/dev/null)"

if [ "$STATE_RC" -ne 0 ] || [ -z "$ENABLED" ]; then
  log_line "NOTIFY skip automation=$AUTOMATION $CTX reason=无法确认 automation 启用状态"
  exit 1
fi

if [ "$ENABLED" != "1" ]; then
  log_line "NOTIFY skipped automation=$AUTOMATION $CTX reason=automation disabled"
  exit 0
fi

OUT="$("$ORCA" automations run "$AUTOMATION" --json 2>&1)"
RC=$?
OK=0
if [ "$RC" -eq 0 ]; then
  printf '%s' "$OUT" | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    raise SystemExit(1)
if d.get("ok", True) is False or d.get("error"):
    raise SystemExit(1)
' 2>/dev/null && OK=1
fi
if [ "$OK" -ne 1 ]; then
  [ "$RC" -ne 0 ] || RC=1
  ERR="$(printf '%s' "$OUT" | tr '\n' ' ' | cut -c1-240)"
  log_line "NOTIFY fail rc=$RC automation=$AUTOMATION $CTX error=$ERR"
  exit 1
fi

printf '%s\n' "$NOW" >"$STATE_FILE.tmp" 2>/dev/null && mv "$STATE_FILE.tmp" "$STATE_FILE" 2>/dev/null || true
log_line "NOTIFY triggered automation=$AUTOMATION $CTX"
exit 0
