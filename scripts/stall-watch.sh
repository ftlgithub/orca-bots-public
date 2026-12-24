#!/usr/bin/env bash
# 停滞巡检（只读 watchdog，item 74）：发现「票停在一个状态，但本该接手的人/worker 不在动」。
#
# 只读：不写票、不 claim/release、不碰 ~/.orca/scan-locks，只写自己的日志与去重状态。
# 不调模型。拿不到 CLI 结果时降级为只看 mtime，不误报 flood、不崩。
#
# 用法：
#   stall-watch.sh --once [--dry-run]     跑一轮就退出（自检 / 手工演示）
#   stall-watch.sh [--interval N]         常驻循环（默认 60s）
#   选项：--project <绝对路径>（可多次；默认读注册表全部项目）
#         --registry <file>  --state-dir <dir>  --log <file>
#
# 判定（阈值均可 env 覆盖）：
#   in-progress     期待 dev worker/会话       STALL_PROGRESS_SECONDS（默认 300）
#   in-review       期待 review 会话/锁        STALL_REVIEW_SECONDS（默认 900）
#   review-approved 期待 QA                    STALL_QA_SECONDS（默认 300）
#   changes-requested 期待 dev                 STALL_DEV_SECONDS（默认 300）
#   ready-to-merge  期待 merge                 STALL_MERGE_SECONDS（默认 300）
#   ready-for-agent / hold / needs-* / done → 不巡检（由 plan/人决定）
#
# 去重：同一 (项目,票,状态,原因) 只告警一次（记首次时间）；状态变化或恢复后清记录。
# 告警行：STALL project=… ticket=… status=… idle=…s reason=… hint=…
#
# 环境变量：
#   ORCA_CLI / SCAN_CLAIM_DIR / ORCA_BOT_PROJECTS / STALL_STATE_DIR / STALL_LOG
#   STALL_NOTIFY_CMD     可选：新 STALL（首次去重 key）时调用的命令（bash -c，不含模型；默认无）。
#                        通过环境变量传上下文：STALL_PROJECT STALL_TICKET STALL_STATUS
#                        STALL_IDLE STALL_REASON STALL_HINT STALL_STATE_DIR STALL_LOG STALL_ALERTS_FILE。
#                        同一 key 重复 tick / RECOVERED 不调用；失败/超时只在 stall.log
#                        记一行 NOTIFY fail（不崩、不循环重试）。
#   STALL_NOTIFY_TIMEOUT notify 命令超时秒数（默认 20）
#   STALL_ALERTS_FILE    去重状态文件（默认 $STALL_STATE_DIR/stall-alerts.tsv）；
#                        测试/e2e 应指向临时路径，别写生产 state
#   SCAN_CLAIM_TTL_SECONDS 锁新鲜度 TTL（默认 720）
set -uo pipefail

ORCA="${ORCA_CLI:-orca}"
REGISTRY="${ORCA_BOT_PROJECTS:-$HOME/.orca/bot-projects.md}"
LOCK_ROOT="${SCAN_CLAIM_DIR:-$HOME/.orca/scan-locks}"
STATE_ROOT="${STALL_STATE_DIR:-$HOME/.orca/ticket-watch}"
LOG="${STALL_LOG:-$STATE_ROOT/stall.log}"
ALERTS_FILE="${STALL_ALERTS_FILE:-$STATE_ROOT/stall-alerts.tsv}"
INTERVAL=60
ONCE=0
DRY=0
PROJECTS=()

while [ $# -gt 0 ]; do
  case "$1" in
    --once) ONCE=1 ;;
    --dry-run) DRY=1 ;;
    --interval) INTERVAL="${2:-60}"; shift ;;
    --project) PROJECTS+=("${2:-}"); shift ;;
    --registry) REGISTRY="${2:-}"; shift ;;
    --state-dir) STATE_ROOT="${2:-}"; ALERTS_FILE="$STATE_ROOT/stall-alerts.tsv"; shift ;;
    --log) LOG="${2:-}"; shift ;;
    -h | --help) awk 'NR>1 { if ($0 ~ /^#/) { sub(/^# ?/, ""); print } else exit }' "$0"; exit 0 ;;
    *) echo "未知参数：$1" >&2; exit 2 ;;
  esac
  shift
done

TTL="${SCAN_CLAIM_TTL_SECONDS:-720}"
TH_PROGRESS="${STALL_PROGRESS_SECONDS:-300}"
TH_REVIEW="${STALL_REVIEW_SECONDS:-900}"
TH_QA="${STALL_QA_SECONDS:-300}"
TH_DEV="${STALL_DEV_SECONDS:-300}"
TH_MERGE="${STALL_MERGE_SECONDS:-300}"
NOTIFY_TIMEOUT="${STALL_NOTIFY_TIMEOUT:-20}"
case "$NOTIFY_TIMEOUT" in '' | *[!0-9]*) NOTIFY_TIMEOUT=20 ;; esac

now() { date +%s; }
log_line() {
  local line
  line="$(date '+%Y-%m-%d %H:%M:%S') $*"
  printf '%s\n' "$line"
  if [ "$DRY" -eq 0 ]; then mkdir -p "$(dirname "$LOG")"; printf '%s\n' "$line" >>"$LOG"; fi
}

project_list() {
  local slug path
  if [ "${#PROJECTS[@]}" -gt 0 ]; then printf '%s\n' "${PROJECTS[@]}"; return; fi
  [ -f "$REGISTRY" ] || return 0
  awk -F'|' '/^\|/ { slug=$2; path=$3; gsub(/^[ \t]+|[ \t]+$/, "", slug); gsub(/^[ \t]+|[ \t]+$/, "", path); if (slug != "" && slug != "slug" && path ~ /^\//) print path }' "$REGISTRY"
}

# 一次 worker-list，输出「项目目录名<TAB>worktree 名」；失败时返回 1（调用方降级）。
workers_snapshot() {
  local json
  json="$("$ORCA" orchestration worker-list --json 2>/dev/null)" || return 1
  printf '%s' "$json" | python3 -c '
import json, sys
try:
    workers = json.load(sys.stdin)["result"]["workers"]
except Exception:
    raise SystemExit(1)
for w in workers:
    if w.get("liveness") == "exited":
        continue
    ws = w.get("workspace") or ""
    path = ws.split("::", 1)[1] if "::" in ws else ws
    parts = [p for p in path.split("/") if p]
    if len(parts) >= 2:
        print(parts[-2] + "\t" + parts[-1])
' 2>/dev/null
}

# 锁是否新鲜（只读）：round.json heartbeat，否则 started，再否则不新鲜。
lock_fresh() { # <lock dir>
  local lock="$1" beat started
  if [ -f "$lock/round.json" ]; then
    beat="$(sed -n 's/.*"heartbeat":[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$lock/round.json" | head -n 1)"
    case "$beat" in '' | *[!0-9]*) ;; *) [ $(( $(now) - beat )) -lt "$TTL" ] && return 0 || return 1 ;; esac
  fi
  started="$(cat "$lock/started" 2>/dev/null || true)"
  case "$started" in
    '' | *[!0-9]*) return 1 ;;
    *) [ $(( $(now) - started )) -lt "$TTL" ] ;;
  esac
}

# 该 Bot 在本项目是否有新鲜锁。
bot_active() { # <project> <bot>
  local key lock
  key="$(basename "$1")-$(printf '%s' "$1" | cksum | awk '{print $1}')"
  lock="$LOCK_ROOT/$key/$2.lock"
  [ -d "$lock" ] || return 1
  lock_fresh "$lock"
}

# 票号（文件名的数字前缀）。
ticket_num() { basename "$1" | sed -n 's/^\([0-9][0-9]*\).*/\1/p'; }

# 新 STALL 通知：只在新 key 首次出现时调用一次；失败/超时只记日志。
notify_stall() { # <project> <ticket> <status> <idle> <reason> <hint>
  local project="$1" ticket="$2" status="$3" idle="$4" reason="$5" hint="$6" rc=0
  [ -n "${STALL_NOTIFY_CMD:-}" ] || return 0
  [ "$DRY" -eq 0 ] || return 0
  STALL_PROJECT="$project" STALL_TICKET="$ticket" STALL_STATUS="$status" STALL_IDLE="$idle" \
  STALL_REASON="$reason" STALL_HINT="$hint" STALL_STATE_DIR="$STATE_ROOT" STALL_LOG="$LOG" STALL_ALERTS_FILE="$ALERTS_FILE" \
  python3 - "$STALL_NOTIFY_CMD" "$NOTIFY_TIMEOUT" <<'NOTIFY_PY' || rc=$?
import os, signal, subprocess, sys
cmd, timeout = sys.argv[1], float(sys.argv[2])
try:
    p = subprocess.Popen(["bash", "-c", cmd], start_new_session=True)
except Exception:
    sys.exit(127)
try:
    rc = p.wait(timeout=timeout)
except subprocess.TimeoutExpired:
    try:
        os.killpg(p.pid, signal.SIGKILL)
    except Exception:
        try: p.kill()
        except Exception: pass
    try: p.wait(timeout=2)
    except Exception: pass
    sys.exit(124)
sys.exit(rc if rc >= 0 else 128 - rc)
NOTIFY_PY
  if [ "$rc" -eq 0 ]; then
    log_line "NOTIFY ok project=$project ticket=$ticket status=$status"
  else
    log_line "NOTIFY fail rc=$rc project=$project ticket=$ticket status=$status reason=$reason"
  fi
  return 0
}

# 主巡检：打印/记录告警；维护去重状态。返回本轮新告警数。
scan_once() {
  local workers_ok=1 workers_file current_file key first now project f rel st age th bot want reason idle
  local pname wtnum
  local new_alerts=0
  workers_file="$(mktemp "${TMPDIR:-/tmp}/stall-workers.XXXXXX")"
  if workers_snapshot >"$workers_file"; then workers_ok=1; else workers_ok=0; fi
  current_file="$(mktemp "${TMPDIR:-/tmp}/stall-current.XXXXXX")"

  while IFS= read -r project; do
    [ -n "$project" ] || continue
    pname="$(basename "$project")"
    shopt -s nullglob
    for f in "$project"/.scratch/*/issues/*.md; do
      st="$(grep -m1 -E '^\*\*Status:\*\*' "$f" 2>/dev/null | sed -E 's/^\*\*Status:\*\*[[:space:]]*//; s/[[:space:]]*$//')"
      [ -n "$st" ] || continue
      case "$st" in
        in-progress) th="$TH_PROGRESS"; want="dev worker" ;;
        in-review) th="$TH_REVIEW"; want="review 会话" ;;
        review-approved) th="$TH_QA"; want="QA 会话" ;;
        changes-requested) th="$TH_DEV"; want="dev 会话" ;;
        ready-to-merge) th="$TH_MERGE"; want="merge 会话" ;;
        *) continue ;;
      esac
      now="$(now)"
      age=$(( now - $(stat -f %m "$f" 2>/dev/null || stat -c %Y "$f" 2>/dev/null || echo "$now") ))
      [ "$age" -ge "$th" ] || continue
      rel="${f#"$project"/}"
      case "$st" in
        in-progress)
          wtnum="$(ticket_num "$f")"
          if [ "$workers_ok" -eq 1 ]; then
            if awk -F'\t' -v p="$pname" -v n="$wtnum" '$1==p && $2 ~ ("^" n "-") {found=1} END{exit !found}' "$workers_file"; then
              continue # 有活 worker 在做
            fi
            reason="无活跃 worker"
          else
            reason="worker-list 不可用，仅按 mtime"
          fi
          ;;
        in-review) bot=review; reason="无活跃 review 锁"; bot_active "$project" "$bot" && continue ;;
        review-approved) bot=qa; reason="无活跃 QA 锁"; bot_active "$project" "$bot" && continue ;;
        changes-requested) bot=dev; reason="无活跃 dev 锁"; bot_active "$project" "$bot" && continue ;;
        ready-to-merge) bot=merge; reason="无活跃 merge 锁"; bot_active "$project" "$bot" && continue ;;
      esac
      idle="$age"
      key="$project|$rel|$st|$reason"
      printf '%s\n' "$key" >>"$current_file"
      first="$(awk -F'\t' -v k="$key" '$1==k{print $2; exit}' "$ALERTS_FILE" 2>/dev/null || true)"
      if [ -z "$first" ]; then
        new_alerts=$((new_alerts + 1))
        log_line "STALL project=$pname ticket=$rel status=$st idle=${idle}s reason=$reason hint=唤醒 ${want} 或收口"
        [ "$DRY" -eq 0 ] && printf '%s\t%s\n' "$key" "$now" >>"$ALERTS_FILE"
        notify_stall "$pname" "$rel" "$st" "$idle" "$reason" "唤醒 ${want} 或收口"
      fi
    done
    shopt -u nullglob
  done < <(project_list)

  # 清理已恢复/已变状态的记录（并记一行 RECOVERED）。
  if [ "$DRY" -eq 0 ] && [ -f "$ALERTS_FILE" ]; then
    while IFS=$'\t' read -r key first; do
      [ -n "$key" ] || continue
      if ! grep -qxF "$key" "$current_file"; then
        log_line "RECOVERED ${key}"
      fi
    done <"$ALERTS_FILE"
    awk -F'\t' 'NR==FNR{cur[$0]=1; next} ($1 in cur)' "$current_file" "$ALERTS_FILE" >"$ALERTS_FILE.tmp" \
      && mv "$ALERTS_FILE.tmp" "$ALERTS_FILE"
  fi
  rm -f "$workers_file" "$current_file"
  return "$new_alerts"
}

if [ "$ONCE" -eq 1 ]; then
  scan_once
  exit 0
fi

log_line "停滞巡检启动：每 ${INTERVAL}s 一轮，项目 $(project_list | wc -l | tr -d ' ') 个，dry-run=${DRY}，notify=${STALL_NOTIFY_CMD:-none}（超时 ${NOTIFY_TIMEOUT}s）"
trap 'log_line "收到退出信号，停止巡检"; exit 0' INT TERM
while :; do
  scan_once
  sleep "$INTERVAL"
done
