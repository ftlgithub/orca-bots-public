#!/usr/bin/env bash
# 停滞巡检（只读 watchdog，item 74）：发现「票停在一个状态，但本该接手的人/worker 不在动」。
#
# 只读：不写票、不 claim/release、不碰 ~/.orca/scan-locks，只写自己的日志与状态文件。
# 不调模型。拿不到 CLI 结果时降级为只看 mtime，不误报 flood、不崩。
#
# 用法：
#   stall-watch.sh --once [--dry-run]     跑一轮就退出（自检 / 手工演示）
#   stall-watch.sh [--interval N]         常驻循环（默认 60s）
#   选项：--project <绝对路径>（可多次；默认读注册表全部项目）
#         --registry <file>  --state-dir <dir>  --log <file>
#
# 项目枚举：
#   默认只扫注册表（--registry，缺省 $ORCA_BOT_PROJECTS 或 ~/.orca/bot-projects.md）里路径
#   确实存在的项目；不存在的路径跳过（--dry-run 时 stderr 一行 SKIP），不告警、不崩。
#   显式 --project 信任调用方、不查注册表（既有测试 / e2e 用未登记的临时项目）：
#   临时项目必须配临时 state（--state-dir / STALL_LOG / STALL_ALERTS_FILE /
#   STALL_COOLDOWN_FILE），否则临时项目的 key 会写进生产 ~/.orca/ticket-watch。
#   启动时注册表缺失 / 不可读且没带 --project → stall.log 记 ERROR registry_missing；
#   --once 以 exit 2 退出，常驻模式只记一次并继续（注册表可能稍后出现）。
#
# 数据卫生：
#   idle 为负按 0 记、超过 2592000s（30 天）按 2592000 记；STALL 行里的 idle= 用钳制后的值。
#   WARN anomalous_idle 按「每票每异常 episode」限频：只记首次一行（含 project/ticket/raw/clamped），
#   状态持久化在 stall-anomalies.tsv；age 回正常区间或票消失时清该票 episode，再异常重新记一次。
#   worker-list 不可用时每轮最多一条 WARN workers_unavailable（票级原因照旧）。
#   automations list 不可用时每轮一条 WARN automations_unavailable，告警原因降级为原样；
#   对应扫描 automation 未启用/未找到时，STALL reason 追加「（待评审/待验收/待合并扫描 · <项目> 未启用|未找到）」。
#   每轮 stderr 里未归类的错误逐行以 ERROR 前缀追加进 stall.log（仍打到 stderr）；
#   DEFER / dry-run 说明是诊断行，只走 stderr，不进 stall.log。
#   --once 遇到 critical 失败（如 state / STALL_ALERTS_FILE 不可写）退出码非 0。
#
# 判定（阈值优先级：env > stall.conf > 默认）：
#   in-progress       期待 dev worker/会话  STALL_PROGRESS_SECONDS / progress_seconds（默认 600）
#   in-review         期待 review 会话/锁   STALL_REVIEW_SECONDS   / review_seconds（默认 600）
#   review-approved   期待 QA               STALL_QA_SECONDS       / qa_seconds（默认 900）
#   changes-requested 期待 dev              STALL_DEV_SECONDS      / dev_seconds（默认 600）
#   ready-to-merge    期待 merge            STALL_MERGE_SECONDS    / merge_seconds（默认 900）
#   ready-for-agent / hold / needs-* / done → 不巡检（由 plan/人决定）
#   新 STALL 的判据 = idle 超该状态阈值 + 接手方缺席 + 票级冷却已过（或这是新 episode）。
#   0 / 非整数 / 负数都不作开关：回落默认值并 WARN conf_invalid；要放宽某状态就把阈值设大。
#
# 状态机（每张票每轮归入一个状态）：
#   STALL     超阈值且接手方缺席 → 写 STALL 行 + notify（受票级冷却约束）
#   DEFER     同票同状态在冷却期内复发 → 不写 STALL、不 notify，stderr 一行诊断
#   PAUSED    超阈值但接手方在场（活 worker / 新鲜锁）→ 只在从 STALL/DEFER 进入时写一次，
#             删 stall-alerts 的 key，保留冷却账本（first_seen / last_notify 不变）
#   RECOVERED idle 回落 / 票文件消失 / 状态变成不巡检 → 写 RECOVERED，删 key；
#             idle 回落保留冷却账本，票消失与出巡检状态删账本行
#
# 去重：
#   stall-alerts.tsv  两列 key<TAB>first_epoch，key = project|rel|status|reason；
#                     首列是该 episode 首次告警时间（格式与语义未变）。
#   stall-cooldown.tsv 票级冷却账本，列 project<TAB>rel<TAB>status<TAB>first_seen<TAB>last_notify<TAB>last_idle；
#                     冷却键是 (project, rel)（不含 status）。同票同状态冷却内抑制、冷却到期重报、
#                     状态变化立即重报；PAUSED / idle 回落保留账本，只有票消失或出巡检状态清行。
#                     账本缺失但 stall-alerts.tsv 已有同 key（升级）时按「已告过」补账本，不补通知。
#   按票冷却是本脚本单点负责；stall-notify.sh 只有全局 min_interval，不做第二份按票状态。
#   stall-anomalies.tsv anomalous_idle 每票每 episode 限频状态，列 project<TAB>rel<TAB>raw<TAB>clamped；
#                     age 回正常区间或票消失时清该票行，再异常重新记一次 WARN。
#
# 告警行：STALL project=… ticket=… status=… idle=…s reason=… hint=…
#
# 环境变量：
#   ORCA_CLI / SCAN_CLAIM_DIR / ORCA_BOT_PROJECTS / STALL_STATE_DIR / STALL_LOG
#   STALL_NOTIFY_CMD     可选：新 STALL 时调用的命令（bash -c，不含模型；默认无）。
#                        通过环境变量传上下文：STALL_PROJECT STALL_TICKET STALL_STATUS
#                        STALL_IDLE STALL_REASON STALL_HINT STALL_STATE_DIR STALL_LOG STALL_ALERTS_FILE。
#                        DEFER / PAUSED / RECOVERED 不调用；失败/超时只在 stall.log
#                        记一行 NOTIFY fail（不崩、不循环重试）。
#   STALL_NOTIFY_TIMEOUT notify 命令超时秒数（默认 20）
#   STALL_ALERTS_FILE    去重状态文件（默认 $STALL_STATE_DIR/stall-alerts.tsv）；
#                        测试/e2e 应指向临时路径，别写生产 state
#   STALL_COOLDOWN_FILE  冷却账本（默认 $STALL_STATE_DIR/stall-cooldown.tsv）
#   STALL_ANOMALIES_FILE anomalous_idle 限频状态（默认 $STALL_STATE_DIR/stall-anomalies.tsv）
#   STALL_CONF           阈值/冷却配置文件（默认 $STALL_STATE_DIR/stall.conf）；
#                        读 progress_seconds / review_seconds / qa_seconds / dev_seconds /
#                        merge_seconds / renotify_seconds，优先级 env > conf > 默认。
#                        非法阈值（非整数/负数/0）回落默认并启动时记一条 WARN conf_invalid；
#                        automation / min_interval / 未知键静默忽略（automation、min_interval 归 stall-notify.sh）。
#                        这份 conf 只属于 stall-watch / stall-notify，不是 ticket-watch.sh --config 的配置。
#   STALL_RENOTIFY_SECONDS 票级冷却窗口秒数（env 覆盖 conf renotify_seconds，默认 900）；
#                        0 / 非法值回落 900，不表示关闭冷却
#   STALL_NOW            epoch 秒，仅测试/手工用（缺省 date +%s）；固定后不等待真实时间即可验证冷却
#   SCAN_CLAIM_TTL_SECONDS 锁新鲜度 TTL（默认 720）
#   STALL_LOCK_DIR       单实例锁目录（默认 $STALL_STATE_DIR/.stall-watch.lock）：同一 state dir
#                        同一时刻只允许一个实例写 state / notify，第二个实例（含 --dry-run）
#                        启动即退出，stderr 一行 `stall-watch: another instance holds <lock> (pid=N)`，
#                        --once 退出码 2；PID 仍活时一律按占锁处理（不看锁目录 mtime）。
#                        锁存在但 pid 不可读/半写（空文件、非数字、刚 mkdir 尚未落盘）先有界等待，
#                        仍不可读按占锁退出 rc=2（不写 state、不 notify、不 fail-open）。
#                        持锁进程已死 → WARN stale_lock 后接管：接管 guard + 原子 rename 残锁目录，
#                        只有一个竞争者成功替换，并发接管不互删锁。
#                        只有 state 目录/锁目录明确不可建（无主）才 WARN lock_unavailable 后继续巡检；
#                        lock_take 写 pid/started 失败会清理锁目录并按占锁失败退出（不置 LOCK_HELD）。
#                        --dry-run 同样受锁约束；EXIT / INT / TERM 释放锁，SIGKILL 残锁走接管。
set -uo pipefail
# fd 3 = 真实 stderr：DEFER / dry-run 说明这类诊断行走 fd 3，不被「错误收编」逻辑当成 ERROR。
exec 3>&2
CRITICAL=0

ORCA="${ORCA_CLI:-orca}"
REGISTRY="${ORCA_BOT_PROJECTS:-$HOME/.orca/bot-projects.md}"
LOCK_ROOT="${SCAN_CLAIM_DIR:-$HOME/.orca/scan-locks}"
STATE_ROOT="${STALL_STATE_DIR:-$HOME/.orca/ticket-watch}"
LOG="${STALL_LOG:-$STATE_ROOT/stall.log}"
ALERTS_FILE="${STALL_ALERTS_FILE:-$STATE_ROOT/stall-alerts.tsv}"
COOLDOWN_FILE="${STALL_COOLDOWN_FILE:-$STATE_ROOT/stall-cooldown.tsv}"
ANOMALIES_FILE="${STALL_ANOMALIES_FILE:-$STATE_ROOT/stall-anomalies.tsv}"
NOW_OVERRIDE="${STALL_NOW:-}"
case "$NOW_OVERRIDE" in '' | *[!0-9]*) NOW_OVERRIDE="" ;; esac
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
    --state-dir)
      STATE_ROOT="${2:-}"
      ALERTS_FILE="$STATE_ROOT/stall-alerts.tsv"
      COOLDOWN_FILE="$STATE_ROOT/stall-cooldown.tsv"
      ANOMALIES_FILE="$STATE_ROOT/stall-anomalies.tsv"
      shift
      ;;
    --log) LOG="${2:-}"; shift ;;
    -h | --help) awk 'NR>1 { if ($0 ~ /^#/) { sub(/^# ?/, ""); print } else exit }' "$0"; exit 0 ;;
    *) echo "未知参数：$1" >&2; exit 2 ;;
  esac
  shift
done

TTL="${SCAN_CLAIM_TTL_SECONDS:-720}"
NOTIFY_TIMEOUT="${STALL_NOTIFY_TIMEOUT:-20}"
case "$NOTIFY_TIMEOUT" in '' | *[!0-9]*) NOTIFY_TIMEOUT=20 ;; esac

# 所有「现在」的唯一来源：STALL_NOW 固定后整轮时间一致，测试/手工可跳过冷却。
now() { printf '%s' "${NOW_OVERRIDE:-$(date +%s)}"; }
log_line() {
  local line
  line="$(date '+%Y-%m-%d %H:%M:%S') $*"
  printf '%s\n' "$line"
  if [ "$DRY" -eq 0 ]; then mkdir -p "$(dirname "$LOG")"; printf '%s\n' "$line" >>"$LOG"; fi
}

# ---- 单实例守卫：同一 state dir 同一时刻只允许一个实例 ----
# mkdir 原子创建，不用 flock（macOS 无该命令）；macOS / Linux 语义一致。
# 取不到锁：stderr 指认持锁 PID 后退出，不写 state、不 notify、不忙等重试。
# 锁存在但 pid 不可读/半写：有界等待后按占锁退出；只有锁明确不可建（无主）才 fail-open WARN。
LOCK_DIR="${STALL_LOCK_DIR:-$STATE_ROOT/.stall-watch.lock}"
LOCK_GUARD_DIR="${LOCK_DIR}.takeover"
LOCK_STATUS=held
LOCK_HELD=0
LOCK_GUARD_HELD=0
LOCK_OWNER_PID=""
LOCK_REASON=""

lock_read_pid() { cat "$LOCK_DIR/pid" 2>/dev/null || true; }

# 取锁：0=得到锁；1=锁路径已被占用；2=锁目录明确不可建（无主）；3=写 pid/started 失败（已清理）。
lock_take() {
  mkdir -p "$STATE_ROOT" 2>/dev/null || true
  if ! mkdir "$LOCK_DIR" 2>/dev/null; then
    if [ -e "$LOCK_DIR" ]; then return 1; fi
    return 2
  fi
  if ! printf '%s\n' "$$" >"$LOCK_DIR/pid" 2>/dev/null; then
    rm -rf "$LOCK_DIR" 2>/dev/null || true
    return 3
  fi
  if ! printf '%s\n' "$(now)" >"$LOCK_DIR/started" 2>/dev/null; then
    rm -rf "$LOCK_DIR" 2>/dev/null || true
    return 3
  fi
  LOCK_HELD=1
  LOCK_STATUS=held
  return 0
}

# 接管互斥：并发竞争者只有一个能拿到 guard 并替换残锁，落选者不会删对方的新锁。
lock_guard_take() {
  mkdir "$LOCK_GUARD_DIR" 2>/dev/null || return 1
  if ! printf '%s\n' "$$" >"$LOCK_GUARD_DIR/pid" 2>/dev/null; then
    rm -rf "$LOCK_GUARD_DIR" 2>/dev/null || true
    return 1
  fi
  if ! printf '%s\n' "$(now)" >"$LOCK_GUARD_DIR/started" 2>/dev/null; then
    rm -rf "$LOCK_GUARD_DIR" 2>/dev/null || true
    return 1
  fi
  LOCK_GUARD_HELD=1
  return 0
}

lock_guard_release() {
  [ "$LOCK_GUARD_HELD" -eq 1 ] || return 0
  if [ "$(cat "$LOCK_GUARD_DIR/pid" 2>/dev/null || true)" = "$$" ]; then
    rm -rf "$LOCK_GUARD_DIR" 2>/dev/null || true
  fi
  LOCK_GUARD_HELD=0
}

# mkdir 与写 pid 之间有极短窗口：竞争者先等持锁方把 pid 落盘，再判断。
lock_acquire() {
  local pid i rc stale curpid gpid wait_i gone
  i=0
  while [ "$i" -lt 20 ]; do
    i=$((i + 1))
    lock_take
    rc=$?
    case "$rc" in
      0) return 0 ;;
      2)
        LOCK_STATUS=unavailable
        LOCK_REASON=lock_uncreatable
        return 2
        ;;
      3)
        LOCK_OWNER_PID=unknown
        LOCK_STATUS=busy
        return 1
        ;;
    esac
    # rc=1：锁路径已存在；有界等待持锁方把 pid 落盘。
    pid=""
    wait_i=0
    gone=0
    while [ "$wait_i" -lt 10 ]; do
      if [ ! -e "$LOCK_DIR" ]; then gone=1; break; fi
      pid="$(lock_read_pid)"
      case "$pid" in
        '' | *[!0-9]*) wait_i=$((wait_i + 1)); sleep 0.05 ;;
        *) break ;;
      esac
    done
    if [ "$gone" -eq 1 ]; then continue; fi
    case "$pid" in
      '' | *[!0-9]*)
        LOCK_OWNER_PID=unreadable
        LOCK_STATUS=busy
        return 1
        ;;
    esac
    if kill -0 "$pid" 2>/dev/null; then
      LOCK_OWNER_PID="$pid"
      LOCK_STATUS=busy
      return 1
    fi
    # pid 已死：拿 guard 后才替换残锁；拿到后复核 pid 仍是那个死者。
    if lock_guard_take; then
      if [ "$(cat "$LOCK_GUARD_DIR/pid" 2>/dev/null || true)" != "$$" ]; then
        LOCK_GUARD_HELD=0
        sleep 0.05
        continue
      fi
      curpid="$(lock_read_pid)"
      if [ "$curpid" = "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
        log_line "WARN stale_lock lock=$LOCK_DIR pid=$pid"
        stale="${LOCK_DIR}.stale.$$.$i"
        if mv "$LOCK_DIR" "$stale" 2>/dev/null; then
          rm -rf "$stale" 2>/dev/null || true
        fi
        lock_take
        rc=$?
        if [ "$rc" -eq 0 ]; then
          lock_guard_release
          return 0
        fi
        lock_guard_release
        case "$rc" in
          2)
            LOCK_STATUS=unavailable
            LOCK_REASON=lock_uncreatable
            return 2
            ;;
          3)
            LOCK_OWNER_PID=unknown
            LOCK_STATUS=busy
            return 1
            ;;
          *) continue ;;
        esac
      fi
      lock_guard_release
      continue
    fi
    sleep 0.05
    gpid="$(cat "$LOCK_GUARD_DIR/pid" 2>/dev/null || true)"
    case "$gpid" in
      '' | *[!0-9]*) ;;
      *)
        if ! kill -0 "$gpid" 2>/dev/null; then
          if mv "$LOCK_GUARD_DIR" "${LOCK_GUARD_DIR}.stale.$$.$i" 2>/dev/null; then
            rm -rf "${LOCK_GUARD_DIR}.stale.$$.$i" 2>/dev/null || true
          fi
        fi
        ;;
    esac
  done
  LOCK_OWNER_PID=unknown
  LOCK_STATUS=busy
  return 1
}

lock_release() {
  lock_guard_release
  [ "$LOCK_HELD" -eq 1 ] || return 0
  if [ "$(lock_read_pid)" = "$$" ]; then rm -rf "$LOCK_DIR" 2>/dev/null || true; fi
  LOCK_HELD=0
}

lock_acquire
case "$LOCK_STATUS" in
  busy)
    printf 'stall-watch: another instance holds %s (pid=%s)\n' "$LOCK_DIR" "$LOCK_OWNER_PID" >&2
    exit 2
    ;;
  unavailable) log_line "WARN lock_unavailable lock=$LOCK_DIR reason=$LOCK_REASON" ;;
esac
trap lock_release EXIT

# ---- 分状态阈值（env > stall.conf > 默认；非法值回落默认并 WARN 一次） ----
CONF="${STALL_CONF:-$STATE_ROOT/stall.conf}"

# 读简单 key=value 配置：忽略空行与 # 注释，去首尾空白与成对双引号（与 stall-notify.sh 同口径）。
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

# 正整数阈值：env 优先，其次 conf，最后默认；非整数/负数/0/前导零回落默认并记 WARN。
# 结果放全局 RESOLVED（WARN 走 log_line，不能塞进命令替换，否则会被当成阈值）。
th_pick() { # <env_name> <env_value> <conf_key> <default>
  local env_name="$1" v="$2" key="$3" def="$4" src="$3"
  if [ -z "$v" ]; then v="$(conf_value "$key" "$CONF")"; else src="$env_name"; fi
  case "$v" in
    '') RESOLVED="$def"; return 0 ;;
    [1-9] | [1-9][0-9]*) RESOLVED="$v"; return 0 ;;
  esac
  log_line "WARN conf_invalid key=$src value=$v using=$def"
  RESOLVED="$def"
}

RESOLVED=""
th_pick STALL_PROGRESS_SECONDS "${STALL_PROGRESS_SECONDS:-}" progress_seconds 600; TH_PROGRESS="$RESOLVED"
th_pick STALL_REVIEW_SECONDS "${STALL_REVIEW_SECONDS:-}" review_seconds 600; TH_REVIEW="$RESOLVED"
th_pick STALL_QA_SECONDS "${STALL_QA_SECONDS:-}" qa_seconds 900; TH_QA="$RESOLVED"
th_pick STALL_DEV_SECONDS "${STALL_DEV_SECONDS:-}" dev_seconds 600; TH_DEV="$RESOLVED"
th_pick STALL_MERGE_SECONDS "${STALL_MERGE_SECONDS:-}" merge_seconds 900; TH_MERGE="$RESOLVED"
th_pick STALL_RENOTIFY_SECONDS "${STALL_RENOTIFY_SECONDS:-}" renotify_seconds 900; RENOTIFY="$RESOLVED"

# 诊断行（DEFER / dry-run 说明）：只走真实 stderr，不进 stall.log。
diag() { printf '%s\n' "$*" >&3; }

# 显式错误：stall.log 记一行 ERROR，stderr 同时保留；标记本轮 critical 让 --once 退出非 0。
error_line() {
  CRITICAL=1
  log_line "ERROR $*"
  printf 'ERROR %s\n' "$*" >&3
}

project_list() {
  local slug path
  if [ "${#PROJECTS[@]}" -gt 0 ]; then printf '%s\n' "${PROJECTS[@]}"; return; fi
  [ -f "$REGISTRY" ] || return 0
  while IFS=$'\t' read -r slug path; do
    if [ ! -d "$path" ]; then
      [ "$DRY" -eq 1 ] && diag "SKIP registry_path_missing project=$slug path=$path"
      continue
    fi
    printf '%s\n' "$path"
  done < <(awk -F'|' '/^\|/ { slug=$2; path=$3; gsub(/^[ \t]+|[ \t]+$/, "", slug); gsub(/^[ \t]+|[ \t]+$/, "", path); if (slug != "" && slug != "slug" && path ~ /^\//) print slug"\t"path }' "$REGISTRY")
}

registry_gate() {
  [ "${#PROJECTS[@]}" -gt 0 ] && return 0
  if [ ! -f "$REGISTRY" ] || [ ! -r "$REGISTRY" ]; then
    error_line "registry_missing path=$REGISTRY"
    return 1
  fi
  return 0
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

# 一次 automations list，输出「name<TAB>enabled(1/0)」；失败返回 1（调用方降级）。
automations_snapshot() {
  local json
  json="$("$ORCA" automations list --json 2>/dev/null)" || return 1
  printf '%s' "$json" | python3 -c '
import json, sys
try:
    autos = json.load(sys.stdin)["result"]["automations"]
except Exception:
    raise SystemExit(1)
if not isinstance(autos, list):
    raise SystemExit(1)
for a in autos:
    name = (a.get("name") or "").replace("\t", " ").replace("\n", " ")
    if not name:
        continue
    print(name + "\t" + ("1" if a.get("enabled") is True else "0"))
' 2>/dev/null
}

# 对应扫描 automation 未启用/未找到时给告警原因补一句；空输出表示无需补充。
automation_note() { # <auto_file> <status> <project-name>
  local file="$1" st="$2" slug="$3" label
  case "$st" in
    in-review) label="待评审扫描" ;;
    review-approved) label="待验收扫描" ;;
    ready-to-merge) label="待合并扫描" ;;
    *) return 0 ;;
  esac
  awk -F'\t' -v label="$label" -v slug="$slug" '
    $1 == label " · " slug { found=1; if ($2 != "1") disabled=1 }
    END {
      if (disabled) printf "（%s · %s 未启用）", label, slug
      else if (!found) printf "（%s · %s 未找到）", label, slug
    }
  ' "$file"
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

# ---- 冷却账本（stall-cooldown.tsv；票级键 = project + rel） ----
# 载入并校验：每行 6 列、后 3 列是数字；非法行跳过并记一次 WARN。
cool_load() {
  : >"$COOL_WORK"
  [ -f "$COOLDOWN_FILE" ] || return 0
  local bad
  bad="$(awk -F'\t' 'NF!=6 || $4 !~ /^[0-9]+$/ || $5 !~ /^[0-9]+$/ || $6 !~ /^[0-9]+$/ {c++} END{print c+0}' "$COOLDOWN_FILE")"
  case "$bad" in '' | *[!0-9]*) bad=0 ;; esac
  [ "$bad" -gt 0 ] && log_line "WARN cooldown_row_invalid file=$COOLDOWN_FILE rows=$bad"
  awk -F'\t' 'NF==6 && $4 ~ /^[0-9]+$/ && $5 ~ /^[0-9]+$/ && $6 ~ /^[0-9]+$/' "$COOLDOWN_FILE" >"$COOL_WORK"
}

# 该票的账本行（status<TAB>first_seen<TAB>last_notify<TAB>last_idle），无则空。
cool_get() {
  awk -F'\t' -v p="$1" -v r="$2" '$1==p && $2==r {print $3"\t"$4"\t"$5"\t"$6; exit}' "$COOL_WORK"
}

# 覆盖写一行（保留其他票），原子替换工作文件。
cool_set() { # <project> <rel> <status> <first_seen> <last_notify> <last_idle>
  local tmp="$COOL_WORK.tmp"
  awk -F'\t' -v p="$1" -v r="$2" -v s="$3" -v f="$4" -v n="$5" -v i="$6" '
    BEGIN { OFS="\t" }
    !($1==p && $2==r) { print }
    END { print p, r, s, f, n, i }
  ' "$COOL_WORK" >"$tmp" && mv "$tmp" "$COOL_WORK"
}

# 删该票账本行（票消失 / 出巡检状态）。
cool_del() { # <project> <rel>
  local tmp="$COOL_WORK.tmp"
  awk -F'\t' -v p="$1" -v r="$2" '!($1==p && $2==r)' "$COOL_WORK" >"$tmp" && mv "$tmp" "$COOL_WORK"
}

# ---- stall-alerts.tsv（episode 首次告警时间；格式与语义未变） ----
alerts_first() { awk -F'\t' -v k="$1" '$1==k {print $2; exit}' "$ALERTS_FILE" 2>/dev/null || true; }

# 保证某 key 在 alerts 里；已存在则不重复写（first 保持原值）。
alerts_ensure() { # <key> <first>
  [ "$DRY" -eq 0 ] || return 0
  if [ ! -f "$ALERTS_FILE" ]; then
    mkdir -p "$(dirname "$ALERTS_FILE")" 2>/dev/null || true
    : >"$ALERTS_FILE" 2>/dev/null || { error_line "alerts_unwritable path=$ALERTS_FILE"; return 1; }
  fi
  if awk -F'\t' -v k="$1" '$1==k {found=1} END {exit !found}' "$ALERTS_FILE"; then return 0; fi
  printf '%s\t%s\n' "$1" "$2" >>"$ALERTS_FILE" 2>/dev/null \
    || { error_line "alerts_unwritable path=$ALERTS_FILE"; return 1; }
}

# 本票在 alerts 里的所有 key（key 首两段 = project|rel）。
alerts_keys_ticket() { # <project> <rel>
  awk -F'\t' -v p="$1" -v r="$2" '{split($1,a,"|"); if (a[1]==p && a[2]==r) print $1}' "$ALERTS_FILE" 2>/dev/null
}

# 删本票在 alerts 里的所有 key（状态变化 / PAUSED / RECOVERED）。
alerts_del_ticket() { # <project> <rel>
  [ "$DRY" -eq 0 ] || return 0
  [ -f "$ALERTS_FILE" ] || return 0
  local tmp="$ALERTS_FILE.tmp"
  awk -F'\t' -v p="$1" -v r="$2" '{split($1,a,"|"); if (!(a[1]==p && a[2]==r)) print}' "$ALERTS_FILE" >"$tmp" \
    && mv "$tmp" "$ALERTS_FILE"
}

# ---- stall-anomalies.tsv（anomalous_idle 每票每 episode 限频） ----
# 行格式：project<TAB>rel<TAB>raw<TAB>clamped；只记录本轮仍处于异常 episode 的票。
anom_load() {
  : >"$ANOM_WORK"
  [ -f "$ANOMALIES_FILE" ] || return 0
  awk -F'\t' 'NF>=2 && $1!="" && $2!=""' "$ANOMALIES_FILE" >"$ANOM_WORK" 2>/dev/null || true
}

anom_has() { # <project> <rel>
  awk -F'\t' -v p="$1" -v r="$2" '$1==p && $2==r {found=1} END{exit !found}' "$ANOM_WORK"
}

anom_add() { # <project> <rel> <raw> <clamped>
  printf '%s\t%s\t%s\t%s\n' "$1" "$2" "$3" "$4" >>"$ANOM_WORK"
}

# 新 STALL 通知：只在真正写 STALL 行时调用一次；失败/超时只记日志。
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

# 处理一张「已超过阈值」的票：PAUSED / STALL / DEFER 三选一。
# 全局：NEW_ALERTS 累加告警数；COOL_WORK / ALERTS_FILE 承载状态。
handle_watched_ticket() { # <project> <pname> <rel> <status> <age> <handoff> <reason> <want> <now>
  local project="$1" pname="$2" rel="$3" st="$4" age="$5" handoff="$6" reason="$7" want="$8" at="$9"
  local key row lstatus lfirst llast first
  key="$project|$rel|$st|$reason"
  if [ "$handoff" -eq 1 ]; then
    # 接手方在场：只从 STALL/DEFER（alerts 仍有 key）进入时写一次 PAUSED。
    if [ -n "$(alerts_keys_ticket "$project" "$rel")" ]; then
      log_line "PAUSED project=$pname ticket=$rel status=$st reason=$reason"
      alerts_del_ticket "$project" "$rel"
    fi
    return 0
  fi
  row="$(cool_get "$project" "$rel")"
  if [ -z "$row" ]; then
    # 升级兼容：账本缺失但 alerts 已有同 key → 按「已告过」补账本，不补通知。
    first="$(alerts_first "$key")"
    if [ -n "$first" ]; then
      cool_set "$project" "$rel" "$st" "$first" "$first" "$age"
      return 0
    fi
    log_line "STALL project=$pname ticket=$rel status=$st idle=${age}s reason=$reason hint=唤醒 ${want} 或收口"
    alerts_del_ticket "$project" "$rel"
    alerts_ensure "$key" "$at"
    cool_set "$project" "$rel" "$st" "$at" "$at" "$age"
    notify_stall "$pname" "$rel" "$st" "$age" "$reason" "唤醒 ${want} 或收口"
    NEW_ALERTS=$((NEW_ALERTS + 1))
    return 0
  fi
  lstatus="${row%%$'\t'*}"
  row="${row#*$'\t'}"
  lfirst="${row%%$'\t'*}"
  row="${row#*$'\t'}"
  llast="${row%%$'\t'*}"
  if [ "$lstatus" != "$st" ]; then
    # 状态变化是本轮新 episode：立即告警，first_seen / last_notify 一起前移。
    log_line "STALL project=$pname ticket=$rel status=$st idle=${age}s reason=$reason hint=唤醒 ${want} 或收口"
    alerts_del_ticket "$project" "$rel"
    alerts_ensure "$key" "$at"
    cool_set "$project" "$rel" "$st" "$at" "$at" "$age"
    notify_stall "$pname" "$rel" "$st" "$age" "$reason" "唤醒 ${want} 或收口"
    NEW_ALERTS=$((NEW_ALERTS + 1))
    return 0
  fi
  case "$llast" in '' | *[!0-9]*) llast=0 ;; esac
  if [ $((at - llast)) -ge "$RENOTIFY" ]; then
    # 冷却到期：重报一次，first_seen 不变（reason 变化时替换旧 key，避免同票挂两条）。
    log_line "STALL project=$pname ticket=$rel status=$st idle=${age}s reason=$reason hint=唤醒 ${want} 或收口"
    alerts_del_ticket "$project" "$rel"
    alerts_ensure "$key" "$lfirst"
    cool_set "$project" "$rel" "$st" "$lfirst" "$at" "$age"
    notify_stall "$pname" "$rel" "$st" "$age" "$reason" "唤醒 ${want} 或收口"
    NEW_ALERTS=$((NEW_ALERTS + 1))
    return 0
  fi
  # 同票同状态、冷却内：只更新观测，不写 STALL、不 notify，诊断走 stderr。
  printf 'DEFER project=%s ticket=%s status=%s waited=%ss cooldown=%ss\n' \
    "$pname" "$rel" "$st" $((at - llast)) "$RENOTIFY" >&3
  alerts_del_ticket "$project" "$rel"
  alerts_ensure "$key" "$lfirst"
  cool_set "$project" "$rel" "$st" "$lfirst" "$llast" "$age"
  return 0
}

# 记一行 RECOVERED、删本票 alerts key；mode=del 时同时清账本行。
recover_ticket() { # <project> <pname> <rel> <keep|del> [fallback_status]
  local project="$1" rel="$3" mode="$4" fb="${5:-unknown}" keys k
  keys="$(alerts_keys_ticket "$project" "$rel")"
  if [ -n "$keys" ]; then
    while IFS= read -r k; do
      [ -n "$k" ] || continue
      log_line "RECOVERED ${k}"
    done <<<"$keys"
  else
    log_line "RECOVERED ${project}|${rel}|${fb}|reason=recovered"
  fi
  alerts_del_ticket "$project" "$rel"
  [ "$mode" = del ] && cool_del "$project" "$rel"
  return 0
}

# 主巡检：每张票每轮归入 STALL / DEFER / PAUSED / RECOVERED。返回本轮新告警数。
scan_once() {
  local workers_ok=1 autos_ok=1 workers_file autos_file obs_file present_file cand_file cool_dir
  local anom_now_file anom_dir
  local NOW pname project f rel st age raw_age mtime handoff reason want th wtnum note
  local cproject crel cpname obs ostatus oage oth
  workers_file="$(mktemp "${TMPDIR:-/tmp}/stall-workers.XXXXXX")"
  autos_file="$(mktemp "${TMPDIR:-/tmp}/stall-autos.XXXXXX")"
  obs_file="$(mktemp "${TMPDIR:-/tmp}/stall-obs.XXXXXX")"
  present_file="$(mktemp "${TMPDIR:-/tmp}/stall-present.XXXXXX")"
  cand_file="$(mktemp "${TMPDIR:-/tmp}/stall-cand.XXXXXX")"
  anom_now_file="$(mktemp "${TMPDIR:-/tmp}/stall-anom-now.XXXXXX")"
  cool_dir="$(dirname "$COOLDOWN_FILE")"
  mkdir -p "$cool_dir" 2>/dev/null || true
  COOL_WORK="$(mktemp "$cool_dir/.stall-cooldown.XXXXXX" 2>/dev/null || mktemp "${TMPDIR:-/tmp}/stall-cooldown.XXXXXX")"
  anom_dir="$(dirname "$ANOMALIES_FILE")"
  mkdir -p "$anom_dir" 2>/dev/null || true
  ANOM_WORK="$(mktemp "$anom_dir/.stall-anomalies.XXXXXX" 2>/dev/null || mktemp "${TMPDIR:-/tmp}/stall-anomalies.XXXXXX")"
  if workers_snapshot >"$workers_file"; then
    workers_ok=1
  else
    workers_ok=0
    log_line "WARN workers_unavailable reason=worker-list 失败，仅按 mtime"
  fi
  if automations_snapshot >"$autos_file"; then
    autos_ok=1
  else
    autos_ok=0
    log_line "WARN automations_unavailable reason=automations list 失败，告警原因不含 automation 状态"
  fi
  cool_load
  anom_load
  NOW="$(now)"
  NEW_ALERTS=0

  while IFS= read -r project; do
    [ -n "$project" ] || continue
    pname="$(basename "$project")"
    shopt -s nullglob
    for f in "$project"/.scratch/*/issues/*.md; do
      rel="${f#"$project"/}"
      st="$(grep -m1 -E '^\*\*Status:\*\*' "$f" 2>/dev/null | sed -E 's/^\*\*Status:\*\*[[:space:]]*//; s/[[:space:]]*$//')"
      mtime="$(stat -f %m "$f" 2>/dev/null || stat -c %Y "$f" 2>/dev/null || echo "$NOW")"
      case "$mtime" in '' | *[!0-9]*) mtime="$NOW" ;; esac
      age=$(( NOW - mtime ))
      if [ "$age" -lt 0 ] || [ "$age" -gt 2592000 ]; then
        raw_age="$age"
        if [ "$age" -lt 0 ]; then age=0; else age=2592000; fi
        printf '%s\t%s\n' "$project" "$rel" >>"$anom_now_file"
        if ! anom_has "$project" "$rel"; then
          log_line "WARN anomalous_idle project=$pname ticket=$rel raw=${raw_age}s clamped=${age}s"
          anom_add "$project" "$rel" "$raw_age" "$age"
        fi
      fi
      handoff=0
      reason=""
      want=""
      th=""
      case "$st" in
        in-progress)
          th="$TH_PROGRESS"; want="dev worker"
          wtnum="$(ticket_num "$f")"
          if [ "$workers_ok" -eq 1 ]; then
            if awk -F'\t' -v p="$pname" -v n="$wtnum" '$1==p && $2 ~ ("^" n "-") {found=1} END{exit !found}' "$workers_file"; then
              handoff=1
            else
              reason="无活跃 worker"
            fi
          else
            reason="worker-list 不可用，仅按 mtime"
          fi
          ;;
        in-review) th="$TH_REVIEW"; want="review 会话"; reason="无活跃 review 锁"; bot_active "$project" review && handoff=1 ;;
        review-approved) th="$TH_QA"; want="QA 会话"; reason="无活跃 QA 锁"; bot_active "$project" qa && handoff=1 ;;
        changes-requested) th="$TH_DEV"; want="dev 会话"; reason="无活跃 dev 锁"; bot_active "$project" dev && handoff=1 ;;
        ready-to-merge) th="$TH_MERGE"; want="merge 会话"; reason="无活跃 merge 锁"; bot_active "$project" merge && handoff=1 ;;
        *) th="" ;;
      esac
      [ "$handoff" -eq 1 ] && reason="接手方在场"
      if [ "$handoff" -eq 0 ] && [ "$autos_ok" -eq 1 ]; then
        case "$st" in
          in-review | review-approved | ready-to-merge)
            note="$(automation_note "$autos_file" "$st" "$pname")"
            [ -n "$note" ] && reason="${reason}${note}"
            ;;
        esac
      fi
      printf '%s\t%s\t%s\t%s\t%s\n' "$project" "$rel" "$st" "$age" "${th:-}" >>"$obs_file"
      [ -n "$th" ] || continue
      [ "$age" -ge "$th" ] || continue
      printf '%s\t%s\n' "$project" "$rel" >>"$present_file"
      handle_watched_ticket "$project" "$pname" "$rel" "$st" "$age" "$handoff" "$reason" "$want" "$NOW"
    done
    shopt -u nullglob
  done < <(project_list)

  # anomalous_idle 去重：只保留本轮仍异常的票，age 回正常区间或票消失即清该票 episode。
  if [ "$DRY" -eq 0 ]; then
    awk -F'\t' 'FILENAME==ARGV[1] {keep[$1"\t"$2]=1; next} keep[$1"\t"$2]' "$anom_now_file" "$ANOM_WORK" >"${ANOM_WORK}.tmp" \
      && mv "${ANOM_WORK}.tmp" "$ANOM_WORK"
  fi

  # 恢复/清理：alerts 或账本里有记录的票，本轮不在停摆集合里逐个判定。
  if [ "$DRY" -eq 0 ]; then
    {
      if [ -f "$ALERTS_FILE" ]; then
        awk -F'\t' '{split($1,a,"|"); if (a[1]!="" && a[2]!="") print a[1]"\t"a[2]}' "$ALERTS_FILE"
      fi
      awk -F'\t' 'NF==6 {print $1"\t"$2}' "$COOL_WORK"
    } | awk -F'\t' '!seen[$0]++' >"$cand_file"

    while IFS=$'\t' read -r cproject crel; do
      [ -n "$cproject" ] || continue
      if awk -F'\t' -v p="$cproject" -v r="$crel" '$1==p && $2==r {found=1} END{exit !found}' "$present_file"; then
        continue
      fi
      obs="$(awk -F'\t' -v p="$cproject" -v r="$crel" '$1==p && $2==r {print $3"\t"$4"\t"$5; exit}' "$obs_file")"
      cpname="$(basename "$cproject")"
      if [ -z "$obs" ]; then
        # 票文件消失：RECOVERED + 删 key + 删账本行。
        recover_ticket "$cproject" "$cpname" "$crel" del
        continue
      fi
      ostatus="${obs%%$'\t'*}"
      obs="${obs#*$'\t'}"
      oage="${obs%%$'\t'*}"
      oth="${obs#*$'\t'}"
      if [ -n "$oth" ] && [ "$oage" -lt "$oth" ]; then
        # idle 回落（票面推进）：RECOVERED + 删 key + 保留账本行。
        recover_ticket "$cproject" "$cpname" "$crel" keep "$ostatus"
      elif [ -z "$oth" ]; then
        # 状态变成不巡检的值：RECOVERED + 删 key + 删账本行。
        recover_ticket "$cproject" "$cpname" "$crel" del "$ostatus"
      fi
    done <"$cand_file"
  fi

  if [ "$DRY" -eq 0 ]; then
    if [ ! -f "$COOLDOWN_FILE" ] || ! cmp -s "$COOL_WORK" "$COOLDOWN_FILE"; then
      mv "$COOL_WORK" "$COOLDOWN_FILE" 2>/dev/null || error_line "cooldown_write path=$COOLDOWN_FILE"
    fi
    rm -f "$COOL_WORK"
    if [ -f "$ANOMALIES_FILE" ] || [ -s "$ANOM_WORK" ]; then
      if [ ! -f "$ANOMALIES_FILE" ] || ! cmp -s "$ANOM_WORK" "$ANOMALIES_FILE"; then
        mkdir -p "$(dirname "$ANOMALIES_FILE")" 2>/dev/null || true
        mv "$ANOM_WORK" "$ANOMALIES_FILE" 2>/dev/null || error_line "anomalies_write path=$ANOMALIES_FILE"
      fi
    fi
  else
    rm -f "$COOL_WORK"
  fi
  rm -f "$ANOM_WORK" "${ANOM_WORK}.tmp"
  rm -f "$workers_file" "$autos_file" "$obs_file" "$present_file" "$cand_file" "$anom_now_file"
  return "$NEW_ALERTS"
}

# 跑一轮：scan_once 的 stderr 收进临时文件，非空则逐行以 ERROR 前缀落 stall.log，
# 同时仍打到真实 stderr（常驻进程的 stall.out 不丢）。
run_round() {
  local err_file rc line
  err_file="$(mktemp "${TMPDIR:-/tmp}/stall-stderr.XXXXXX")"
  scan_once 2>"$err_file"
  rc=$?
  if [ -s "$err_file" ]; then
    while IFS= read -r line; do
      [ -n "$line" ] || continue
      log_line "ERROR $line"
    done <"$err_file"
    cat "$err_file" >&3
  fi
  rm -f "$err_file"
  return "$rc"
}

if [ "$ONCE" -eq 1 ]; then
  registry_gate || exit 2
  run_round
  [ "$CRITICAL" -eq 0 ] || exit 1
  exit 0
fi

registry_gate || true
log_line "停滞巡检启动：每 ${INTERVAL}s 一轮，项目 $(project_list | wc -l | tr -d ' ') 个，dry-run=${DRY}，notify=${STALL_NOTIFY_CMD:-none}（超时 ${NOTIFY_TIMEOUT}s），阈值 progress=${TH_PROGRESS}s review=${TH_REVIEW}s qa=${TH_QA}s dev=${TH_DEV}s merge=${TH_MERGE}s（env > conf > 默认；conf=${CONF}），冷却=${RENOTIFY}s"
trap 'log_line "收到退出信号，停止巡检"; exit 0' INT TERM
while :; do
  run_round
  sleep "$INTERVAL"
done
