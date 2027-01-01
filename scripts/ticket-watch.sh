#!/usr/bin/env bash
# 监听 `.scratch` 里票的 `**Status:**` 变化，状态一改就立刻触发下游 Bot 的 automation。
#
# 为什么需要它：五个 Bot 共用同一个本地 checkout，票状态是在这台机器上改的，
# 但 Orca 的事件源里没有 GitLab、也没有文件变更。定时扫描每 3 分钟一轮，
# 事件监听可以把「评审完 → 立刻叫 QA」这类流转从分钟级压到秒级。
#
# 定位：**加速器，不是唯一通道**。定时扫描继续保留，负责兜底和跨机器变更。
#
# 用法：
#   ./scripts/ticket-watch.sh --config ~/.orca/ticket-watch/acme-api.conf
#   ./scripts/ticket-watch.sh --config <cfg> --dry-run     # 只打印，不触发
#   ./scripts/ticket-watch.sh --config <cfg> --once        # 扫一遍就退出（自检用）
#
# 配置文件（每项目一份，`key=value`）：
#   project=/Users/me/work/acme-api
#   dev=<automation uuid>
#   review=<automation uuid>
#   qa=<automation uuid>
#   merge=<automation uuid>
#   spec=<automation uuid>   # 可选：关注 needs-spec-rework
#   default_branch=<name>    # 可选：非 main 默认分支项目显式指定（覆盖 origin/HEAD；env TICKET_DEFAULT_BRANCH 优先）
#   interval=2          # 可选，轮询秒数，默认 2
#   log=<path>          # 可选，日志文件
#
# 行为：
# - 共享 checkout 不在默认分支时整轮跳过并告警：工作树是分支视角，用它触发会把别的
#   Bot 从一条未合并的状态上叫起来（2026-12-08 的事故）。先切回默认分支。
# - 只对**已提交**的票文件触发：有未提交改动就跳过，等它 commit，审计链先于触发。
# - 只在新状态「变成」触发状态时触发，重复保存同一状态不会重复触发。
# - 首次运行（没有状态文件）只记录现状，不补触发历史票。
# - 触发前先跑 scan-claim.sh claim 抢锁；抢不到（已有 session 在处理）就**不吞这次变化**：
#   保留该票旧状态，下一轮接着重试（2026-12-09 事故：锁被卡死的 session 握着，事件被丢弃，
#   而 3 分钟兜底扫描用同一把锁，两条通道一起静默 11 分钟）。
#   等待期间只在首次与每 60s 记一行，超过 900s 记一次 ALERT。
# - 触发失败会立刻释放锁，避免白等 12 分钟 TTL。
# - dev 路由先过 dev-precheck.sh 闸门（plan 的 dev_wip / 并发 / DAG frontier 都算）：闸门
#   不放行就把这次变化按已消费处理、只记一行 gate-skip，交给定时扫描（≤3 分钟）接手；
#   放行时 precheck 已抢到锁，fire() 不再重复 claim（2026-12-14 item 39：manual run 不跑
#   precheck，plan 的 dev_wip=0 被 watcher 旁路，派出了本应暂停的票）。
#   pending-gate 按 TICKET_WATCH_GATE_RETRY_SECONDS（默认 60s）重试；等待超过
#   TICKET_WATCH_GATE_ALERT_SECONDS（默认 900s）记一次 ALERT，不停止重试（item 92）。
# - 票状态从非 done 变为 done（已提交、非首次 seed）时做两件互相独立的事，任一失败
#   都只记日志、不阻止 status.tsv 落盘：
#   ① 回流兜底：取票号、票面 **MR:** 链接（归一为 iid）与票面 done 提交 sha，调用
#      post-merge-followup.sh notify --trigger watch --project <项目> --ticket <NN>
#      [--mr <iid>] [--commit <sha>] --ticket-file <票文件>；发送/去重/去重账本只在
#      post-merge-followup.sh
#      （merge-butler 已发过时评估器返回 duplicate；失败留 pending，记 FOLLOWUP-WARN）。
#   ② 解阻塞候选扫描：本轮有票变 done 且本轮尚未发生过 dev 路由
#      触发时，用 ticket.sh next --local 找可派候选，找到则走既有 dev_gate + fire dev；
#      闸门拦截或锁忙都记 pending-gate（key 为候选票路径 + ready-for-agent，由既有
#      retry_gated 补触发）、无候选静默；不解析票面阻塞关系。
#      TICKET_WATCH_DONE_UNBLOCK=0 一键关闭此项
#      （默认开启），不影响第 ① 项。
# - 每轮 pass() 调一次 post-merge-followup.sh retry-pending --project <项目> 处理到期的
#   pending 行；无 pending/无到期行时静默（no-due 不写日志、不调 orca）。
# - 日志行：FOLLOWUP ... / FOLLOWUP-WARN ... / DONE-UNBLOCK ... / DONE-UNBLOCK-WARN ...
#   均走既有 log()。
# - 相关环境变量：TICKET_WATCH_DONE_UNBLOCK（默认 1；0 关闭候选扫描）、
#   TICKET_SH_BIN（覆盖 ticket.sh 路径；默认 <项目>/scripts/ticket.sh）、
#   POST_MERGE_FOLLOWUP_BIN（覆盖评估器路径；默认同目录 post-merge-followup.sh）。
# - 注意：修改本脚本后需 sync-runtime 并按本机项目配置逐个重启常驻 ticket-watch watcher 才生效。
set -uo pipefail

# watcher 永远不是 chat session：清掉从启动者继承的 session/handle 环境，
# 避免预抢锁被写成「有主锁」导致被派出的 session --adopt 被拒（item 79）。
unset ORCA_AGENT_SESSION_ID ORCA_SESSION_ID ORCA_TERMINAL_HANDLE

PROJECT=""
CONFIG=""
DRY_RUN=0
ONCE=0
INTERVAL=""
LOG=""
DEV_AUTO=""
REVIEW_AUTO=""
QA_AUTO=""
MERGE_AUTO=""
SPEC_AUTO=""
CONF_DEFAULT_BRANCH=""

usage() {
  sed -n '2,/^set -uo pipefail$/p' "$0" | sed -e '/^set -uo pipefail$/d' -e 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
  case "$1" in
    --config) [ $# -ge 2 ] || { echo "--config 需要参数" >&2; exit 2; }; CONFIG="$2"; shift ;;
    --project) [ $# -ge 2 ] || { echo "--project 需要参数" >&2; exit 2; }; PROJECT="$2"; shift ;;
    --dry-run) DRY_RUN=1 ;;
    --once) ONCE=1 ;;
    --interval) [ $# -ge 2 ] || { echo "--interval 需要参数" >&2; exit 2; }; INTERVAL="$2"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "未知参数：$1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

if [ -z "$CONFIG" ] && [ -z "$PROJECT" ]; then
  echo "需要 --config <file> 或 --project <path>" >&2
  exit 2
fi

if [ -n "$CONFIG" ]; then
  [ -f "$CONFIG" ] || { echo "配置文件不存在：$CONFIG" >&2; exit 2; }
  while IFS='=' read -r k v; do
    case "$k" in
      ''|\#*) continue ;;
      project) PROJECT="$v" ;;
      dev) DEV_AUTO="$v" ;;
      review) REVIEW_AUTO="$v" ;;
      qa) QA_AUTO="$v" ;;
      merge) MERGE_AUTO="$v" ;;
      spec) SPEC_AUTO="$v" ;;
      default_branch) CONF_DEFAULT_BRANCH="$v" ;;
      interval) [ -n "$INTERVAL" ] || INTERVAL="$v" ;;
      log) LOG="$v" ;;
      *) echo "配置里有未知键：$k" >&2 ;;
    esac
  done < "$CONFIG"
fi

[ -n "$PROJECT" ] || { echo "配置里缺 project=" >&2; exit 2; }
[ -d "$PROJECT/.scratch" ] || { echo "项目没有 .scratch/：$PROJECT" >&2; exit 2; }
INTERVAL="${INTERVAL:-2}"
# 非 main 默认分支：conf default_branch= 优先（init/sync 按注册表写入），导出 TICKET_DEFAULT_BRANCH 供子 run 继承；
# 无 conf 时保留外部 TICKET_DEFAULT_BRANCH，再回落 origin/HEAD > main。
if [ -n "$CONF_DEFAULT_BRANCH" ]; then
  export TICKET_DEFAULT_BRANCH="$CONF_DEFAULT_BRANCH"
fi

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
SCAN_CLAIM="${SCAN_CLAIM_BIN:-$HOME/.orca/bin/scan-claim.sh}"
DEV_PRECHECK="${DEV_PRECHECK_BIN:-$HOME/.orca/bin/dev-precheck.sh}"
FOLLOWUP="${POST_MERGE_FOLLOWUP_BIN:-${TICKET_WATCH_FOLLOWUP_BIN:-$SELF_DIR/post-merge-followup.sh}}"
STATE_ROOT="${TICKET_WATCH_STATE:-$HOME/.orca/ticket-watch}"
KEY="$(basename "$PROJECT")-$(printf '%s' "$PROJECT" | cksum | awk '{print $1}')"
STATE_DIR="$STATE_ROOT/$KEY"
STATE_FILE="$STATE_DIR/status.tsv"
PENDING_FILE="$STATE_DIR/pending.tsv"
# gate-skip 的重试记录：ticket<TAB>status<TAB>首次<TAB>上次尝试<TAB>是否已告警；条件恢复后补触发。
GATE_PENDING_FILE="$STATE_DIR/pending-gate.tsv"
GATE_RETRY="${TICKET_WATCH_GATE_RETRY_SECONDS:-60}"
case "$GATE_RETRY" in '' | *[!0-9]*) GATE_RETRY=60 ;; esac
GATE_ALERT="${TICKET_WATCH_GATE_ALERT_SECONDS:-900}"
case "$GATE_ALERT" in '' | *[!0-9]*) GATE_ALERT=900 ;; esac
mkdir -p "$STATE_DIR"

log() {
  local line
  line="$(date '+%Y-%m-%d %H:%M:%S') $*"
  echo "$line"
  [ -n "$LOG" ] && { mkdir -p "$(dirname "$LOG")"; echo "$line" >> "$LOG"; }
}

# 抢锁失败时的重试记录：ticket<TAB>次数<TAB>首次时间<TAB>上次记录时间<TAB>是否已告警
defer_get() {
  [ -f "$PENDING_FILE" ] && awk -F'\t' -v k="$1" '$1==k{print; exit}' "$PENDING_FILE"
}

defer_note() {
  local rel="$1" line count first last alerted now
  now="$(date +%s)"
  line="$(defer_get "$rel")"
  if [ -z "$line" ]; then
    printf '%s\t%s\t%s\t%s\t%s\n' "$rel" 1 "$now" "$now" 0 >> "$PENDING_FILE"
    log "defer ${rel#*/}：锁在别人手里，下一轮重试"
    return 0
  fi

  count="$(printf '%s' "$line" | cut -f2)"
  first="$(printf '%s' "$line" | cut -f3)"
  last="$(printf '%s' "$line" | cut -f4)"
  alerted="$(printf '%s' "$line" | cut -f5)"
  count=$((count + 1))
  alerted="${alerted:-0}"

  if [ $((now - first)) -ge 900 ] && [ "$alerted" = 0 ]; then
    log "ALERT ${rel#*/}：锁被占已 $((now - first))s（第 ${count} 次重试），检查持锁 session 是否卡死"
    alerted=1
  elif [ $((now - last)) -ge 60 ]; then
    log "defer ${rel#*/}：仍被锁占着（已等 $((now - first))s，第 ${count} 次重试）"
    last="$now"
  else
    last="$last"
  fi

  awk -F'\t' -v k="$rel" -v c="$count" -v l="$last" -v a="$alerted" \
    'BEGIN{OFS="\t"} { if ($1==k) { $2=c; $4=l; $5=a } print }' \
    "$PENDING_FILE" > "$PENDING_FILE.tmp" && mv "$PENDING_FILE.tmp" "$PENDING_FILE"
  return 0
}

defer_clear() {
  [ -f "$PENDING_FILE" ] || return 0
  awk -F'\t' -v k="$1" '$1!=k' "$PENDING_FILE" > "$PENDING_FILE.tmp" \
    && mv "$PENDING_FILE.tmp" "$PENDING_FILE"
  return 0
}

gate_note() { # rel status
  local now
  now="$(date +%s)"
  if ! awk -F'\t' -v k="$1" '$1==k{found=1} END{exit !found}' "$GATE_PENDING_FILE" 2>/dev/null; then
    printf '%s\t%s\t%s\t%s\t%s\n' "$1" "$2" "$now" "$now" 0 >>"$GATE_PENDING_FILE"
  else
    awk -F'\t' -v k="$1" -v s="$2" -v l="$now" 'BEGIN{OFS="\t"} $1==k{$2=s; $4=l; if (NF<5) $5=0} {print}' "$GATE_PENDING_FILE" >"$GATE_PENDING_FILE.tmp" \
      && mv "$GATE_PENDING_FILE.tmp" "$GATE_PENDING_FILE"
  fi
}

# 本轮是否已发生过 dev 路由触发（reset 在 pass() 开头；done 解阻塞扫描据此不重复派工）。
ROUND_DEV_TRIGGERED=0

# 每个 tick 先看 pending-gate：状态没再变且到重试间隔就再跑一次闸门，放行即补触发。
retry_gated() {
  [ -f "$GATE_PENDING_FILE" ] || return 0
  local now rel st first last alerted route_out bot auto rc f tmp
  now="$(date +%s)"
  tmp="$GATE_PENDING_FILE.$$"
  : >"$tmp"
  while IFS=$'\t' read -r rel st first last alerted; do
    [ -n "$rel" ] || continue
    f="$PROJECT/$rel"
    if [ ! -f "$f" ] || [ "$(status_of "$f")" != "$st" ]; then
      continue
    fi
    case "$first" in '' | *[!0-9]*) first="$now" ;; esac
    case "$last" in '' | *[!0-9]*) last="$now" ;; esac
    alerted="${alerted:-0}"
    if [ $((now - first)) -ge "$GATE_ALERT" ] && [ "$alerted" != 1 ]; then
      log "ALERT ${rel#*/}：pending-gate 已等 $((now - first))s（状态 ${st}；闸门仍拦住，继续按重试间隔重试）"
      alerted=1
    fi
    if [ $((now - last)) -lt "$GATE_RETRY" ]; then
      printf '%s\t%s\t%s\t%s\t%s\n' "$rel" "$st" "$first" "$last" "$alerted" >>"$tmp"
      continue
    fi
    route_out="$(route "$st")"
    bot="${route_out%%|*}"
    auto="${route_out#*|}"
    [ "$bot" = dev ] && ROUND_DEV_TRIGGERED=1
    fire "$bot" "$auto" "$st" "$rel"
    rc=$?
    case "$rc" in
      0) log "gate 恢复：补触发 ${rel#*/}（等了 $((now - first))s）" ;;
      3) printf '%s\t%s\t%s\t%s\t%s\n' "$rel" "$st" "$first" "$now" "$alerted" >>"$tmp" ;;
      *) printf '%s\t%s\t%s\t%s\t%s\n' "$rel" "$st" "$first" "$last" "$alerted" >>"$tmp" ;;
    esac
  done <"$GATE_PENDING_FILE"
  mv "$tmp" "$GATE_PENDING_FILE"
}

# 优先级：conf default_branch=（已导出为 env）> 外部 TICKET_DEFAULT_BRANCH env > 本地 origin/HEAD > main。
default_branch_of() {
  local name="${TICKET_DEFAULT_BRANCH:-}"
  if [ -z "$name" ]; then
    name="$(git -C "$PROJECT" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null | sed 's|^origin/||')"
  fi
  printf '%s' "${name:-main}"
}

PROJECT_BRANCH=""
BRANCH_NOTICE_AT=0
DIRTY_NOTE_PATH=""

checkout_is_default() {
  git -C "$PROJECT" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0
  local current default now
  current="$(git -C "$PROJECT" rev-parse --abbrev-ref HEAD 2>/dev/null)"
  default="$(default_branch_of)"
  [ "$current" = "$default" ] && { PROJECT_BRANCH=""; return 0; }
  now="$(date +%s)"
  if [ "$current" != "$PROJECT_BRANCH" ] || [ $((now - BRANCH_NOTICE_AT)) -ge 300 ]; then
    log "共享 checkout 在 ${current}，不是 ${default}；本轮跳过（分支视角会误触发）。请切回 ${default}"
    PROJECT_BRANCH="$current"
    BRANCH_NOTICE_AT="$now"
  fi
  return 1
}

# 票状态只有提交之后才算数：未提交的编辑先跳过，等 commit 的那一轮再触发。
is_committed() {
  local rel="$1"
  git -C "$PROJECT" rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0
  git -C "$PROJECT" ls-files --error-unmatch -- "$rel" >/dev/null 2>&1 || return 1
  git -C "$PROJECT" diff --quiet -- "$rel" 2>/dev/null &&
    git -C "$PROJECT" diff --cached --quiet -- "$rel" 2>/dev/null
}

# 票里的 Status 值；取不到就输出空。
status_of() {
  grep -m1 -E '^\*\*Status:\*\*' "$1" 2>/dev/null \
    | sed -E 's/^\*\*Status:\*\*[[:space:]]*//; s/[[:space:]]*$//'
}

# 状态 → 下游 Bot 与 automation id；空表示不触发。
route() {
  case "$1" in
    ready-for-agent|changes-requested) echo "dev|${DEV_AUTO}"; return ;;
    in-review) echo "review|${REVIEW_AUTO}"; return ;;
    review-approved) echo "qa|${QA_AUTO}"; return ;;
    ready-to-merge) echo "merge|${MERGE_AUTO}"; return ;;
    needs-spec-rework) echo "spec|${SPEC_AUTO}"; return ;;
  esac
  echo ""
}

# claim 用的状态模式，和 automation 的 precheck 保持一致。
claim_pattern() {
  case "$1" in
    dev) echo 'ready-for-agent|changes-requested' ;;
    *) echo "$2" ;;
  esac
}

# dev 路由的闸门：plan / 并发 / DAG 统一交给 dev-precheck.sh 判定。
# 返回 0 = 放行（precheck 已抢到锁，调用方不要再 claim）；1 = 本次变化按已消费吞掉。
# precheck 的 stderr 第一行是原因（「跳过：…」），只留它，别把整段诊断刷进日志。
dev_gate() {
  local rel="$1" reason rc
  if [ ! -x "$DEV_PRECHECK" ]; then
    log "gate-skip dev for ${rel#*/}：dev-precheck 不可执行（${DEV_PRECHECK}）"
    return 1
  fi
  # 原因行有的走 stderr、有的走 stdout（plan 闸门的「跳过：…」是 stdout），一起收。
  reason="$("$DEV_PRECHECK" "$PROJECT" 2>&1)"
  rc=$?
  [ "$rc" -eq 0 ] && return 0
  reason="$(printf '%s\n' "$reason" | sed -n '/[^[:space:]]/p' | head -n 1)"
  [ -n "$reason" ] || reason="dev-precheck 退出 $rc"
  log "gate-skip dev for ${rel#*/}：$reason"
  return 1
}

# 返回码：0 = 已触发（或无需触发）；2 = 抢锁失败，保留旧状态下一轮重试；
# 3 = dev 闸门拦住，记 pending-gate 等条件恢复后补触发。
fire() {
  local bot="$1" auto="$2" status="$3" rel="$4" pattern claimed=0
  pattern="$(claim_pattern "$bot" "$status")"

  if [ "$DRY_RUN" = 1 ]; then
    log "[dry] would trigger $bot for ${rel#*/} (status: $status)"
    return 0
  fi

  if [ -z "$auto" ]; then
    log "skip ${bot}：配置里没有 ${bot}= automation id"
    return 1
  fi

  if [ "$bot" = dev ]; then
    dev_gate "$rel" || return 3
    claimed=1
  fi

  if [ "$claimed" -eq 0 ] && ! SCAN_CLAIM_PREFIRE=1 "$SCAN_CLAIM" claim "$bot" "$pattern" "$PROJECT" >/dev/null 2>&1; then
    return 2
  fi

  if env -u ORCA_AGENT_SESSION_ID -u ORCA_SESSION_ID -u ORCA_TERMINAL_HANDLE orca automations run "$auto" >/dev/null 2>&1; then
    log "triggered $bot for ${rel#*/} (status: $status)"
    return 0
  fi

  "$SCAN_CLAIM" release "$bot" "$PROJECT" >/dev/null 2>&1
  log "FAILED to trigger $bot for ${rel#*/}；已释放锁"
  return 1
}

# 票号：文件名前缀优先（01-xxx.md），否则取首行 # NN。
ticket_no_of() {
  local f="$1" n
  n="$(basename "$f" | sed -n -E 's/^([0-9]+).*/\1/p')"
  if [ -z "$n" ]; then
    n="$(sed -n -E 's/^#[[:space:]]*([0-9]+).*/\1/p' "$f" | head -n 1)"
  fi
  [ -n "$n" ] || { printf ''; return 0; }
  printf '%02d' "$((10#$n))"
}

# 票面 **MR:** 链接归一为 iid（URL 的 pull/merge_requests/N、!N/#N 或纯数字）。
mr_iid_of() {
  local f="$1" line iid
  line="$(grep -m1 -E '^\*\*MR:\*\*' "$f" 2>/dev/null | sed -E 's/^\*\*MR:\*\*[[:space:]]*//')"
  [ -n "$line" ] || { printf ''; return 0; }
  iid="$(printf '%s' "$line" | sed -n -E 's#.*(pull|merge_requests)/([0-9]+).*#\2#p')"
  [ -n "$iid" ] || iid="$(printf '%s' "$line" | sed -n -E 's/.*[!#]([0-9]+).*/\1/p')"
  [ -n "$iid" ] || iid="$(printf '%s' "$line" | sed -n -E 's/^[[:space:]]*([0-9]+)[[:space:]]*$/\1/p')"
  printf '%s' "$iid"
}

# 票面 done 提交 sha：最后一次改动该票文件的提交（无 git / 未提交时为空）。
done_commit_of() {
  local rel="$1" sha=""
  sha="$(git -C "$PROJECT" log -1 --format=%H -- "$rel" 2>/dev/null)"
  case "$sha" in *[!0-9a-f]*) sha="" ;; esac
  printf '%s' "$sha"
}

# done 事件 ①：回流兜底。只调用评估器 notify（发送/去重/重试都在 post-merge-followup.sh）。
# 任何失败只记 FOLLOWUP-WARN，不改变 status.tsv 落盘。
followup_done_notify() {
  local f="$1" rel="$2" no mr sha out rc followup reason first
  no="$(ticket_no_of "$f")"
  if [ -z "$no" ]; then
    log "FOLLOWUP-WARN notify ${rel#*/}：无法从票文件推出票号"
    return 0
  fi
  if [ ! -x "$FOLLOWUP" ]; then
    log "FOLLOWUP-WARN notify ${rel#*/}：评估器不可执行（${FOLLOWUP}）；handoff 发送与去重只在 post-merge-followup.sh"
    return 0
  fi
  mr="$(mr_iid_of "$f")"
  sha="$(done_commit_of "$rel")"
  set -- notify --trigger watch --project "$PROJECT" --ticket "$no"
  [ -n "$mr" ] && set -- "$@" --mr "$mr"
  [ -n "$sha" ] && set -- "$@" --commit "$sha"
  set -- "$@" --ticket-file "$f"
  out="$("$FOLLOWUP" "$@" 2>&1)"
  rc=$?
  followup="$(printf '%s\n' "$out" | sed -n 's/^followup=//p' | head -n 1)"
  reason="$(printf '%s\n' "$out" | sed -n 's/^reason=//p' | head -n 1)"
  if [ "$rc" -ne 0 ]; then
    first="$(printf '%s\n' "$out" | sed -n '/[^[:space:]]/p' | head -n 1)"
    log "FOLLOWUP-WARN notify ${rel#*/}：评估器退出 ${rc}${first:+：${first}}"
    return 0
  fi
  case "$followup" in
    pending|error)
      first="$(printf '%s\n' "$out" | grep -m1 -E '^(warn=|ALERT )' || true)"
      log "FOLLOWUP-WARN notify ${rel#*/}：followup=${followup} reason=${reason:--}${first:+；${first}}"
      ;;
    *)
      log "FOLLOWUP notify ${rel#*/}：followup=${followup:-unknown} reason=${reason:--}"
      ;;
  esac
  return 0
}

# 每轮 pass 调一次 retry-pending 处理到期 pending 行；no-due 静默，不刷额外日志。
followup_retry_pending() {
  local out rc first summary
  if [ ! -x "$FOLLOWUP" ]; then
    log "FOLLOWUP-WARN retry-pending：评估器不可执行（${FOLLOWUP}）"
    return 0
  fi
  out="$("$FOLLOWUP" retry-pending --project "$PROJECT" 2>&1)"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    first="$(printf '%s\n' "$out" | sed -n '/[^[:space:]]/p' | head -n 1)"
    log "FOLLOWUP-WARN retry-pending：评估器退出 ${rc}${first:+：${first}}"
    return 0
  fi
  [ -n "$out" ] || return 0
  if printf '%s\n' "$out" | grep -q '^followup=noop$' && printf '%s\n' "$out" | grep -q '^reason=no-due$'; then
    return 0
  fi
  summary="$(printf '%s\n' "$out" | grep -E '^(followup=|reason=|state=|ALERT |warn=)' | head -n 3 | tr '\n' ' ' | sed -E 's/[[:space:]]+$//')"
  [ -n "$summary" ] || summary="$(printf '%s\n' "$out" | sed -n '/[^[:space:]]/p' | head -n 1)"
  case "$summary" in
    *followup=pending*|*followup=error*|*ALERT*|*warn=*)
      log "FOLLOWUP-WARN retry-pending：${summary}" ;;
    *)
      log "FOLLOWUP retry-pending：${summary}" ;;
  esac
  return 0
}

# done 事件 ②：本轮有票变 done 且尚无 dev 路由触发时，
# 通过 ticket.sh next --local 找可派候选，走既有 dev_gate + fire dev。
# 不解析票面阻塞关系；无候选静默；TICKET_WATCH_DONE_UNBLOCK=0 关闭。
done_unblock_scan() {
  local unblock="${TICKET_WATCH_DONE_UNBLOCK:-1}" tsh dir out rc cand="" rel
  [ "$unblock" = "0" ] && return 0
  tsh="${TICKET_SH_BIN:-$PROJECT/scripts/ticket.sh}"
  if [ ! -x "$tsh" ] && [ -x "$SELF_DIR/ticket.sh" ]; then
    tsh="$SELF_DIR/ticket.sh"
  fi
  if [ ! -x "$tsh" ]; then
    log "DONE-UNBLOCK-WARN 候选扫描跳过：ticket.sh 不可执行（${tsh}）"
    return 0
  fi
  shopt -s nullglob
  for dir in "$PROJECT"/.scratch/*/issues; do
    [ -d "$dir" ] || continue
    out="$("$tsh" next --local "$dir" 2>/dev/null)"
    rc=$?
    case "$rc" in
      0)
        cand="$(printf '%s\n' "$out" | awk '/^path: /{print substr($0,7); exit}')"
        if [ -n "$cand" ]; then break; fi
        ;;
      3) ;;
      *)
        log "DONE-UNBLOCK-WARN ticket.sh next ${dir#*/} 退出 ${rc}，跳过该目录"
        ;;
    esac
  done
  shopt -u nullglob
  [ -n "$cand" ] || return 0
  case "$cand" in
    "$PROJECT"/*) rel="${cand#$PROJECT/}" ;;
    *) rel="$cand" ;;
  esac
  log "DONE-UNBLOCK 候选 ${rel#*/}（done 解除阻塞）"
  fire dev "$DEV_AUTO" ready-for-agent "$rel"
  rc=$?
  case "$rc" in
    0) log "DONE-UNBLOCK triggered dev for ${rel#*/}" ;;
    2)
      log "DONE-UNBLOCK 锁忙：候选 ${rel#*/} 记 pending-gate，下一轮重试"
      gate_note "$rel" "ready-for-agent"
      ;;
    3) gate_note "$rel" "ready-for-agent" ;;
    *) log "DONE-UNBLOCK-WARN trigger dev for ${rel#*/} 失败（rc=${rc}）" ;;
  esac
  return 0
}

pass() {
  checkout_is_default || return 0
  ROUND_DEV_TRIGGERED=0
  retry_gated

  local snapshot="$STATE_FILE.$$"
  : > "$snapshot"
  local seeded=0 fired=0 rel st prev route_out bot auto fire_rc done_seen=0

  while IFS= read -r f; do
    [ -n "$f" ] || continue
    rel="${f#$PROJECT/}"
    st="$(status_of "$f")"
    [ -n "$st" ] || continue
    if ! is_committed "$rel"; then
      if [ "$DIRTY_NOTE_PATH" != "$rel" ]; then
        log "skip ${rel#*/}：票文件有未提交改动，等提交后再触发"
        DIRTY_NOTE_PATH="$rel"
      fi
      continue
    fi

    prev=""
    [ -f "$STATE_FILE" ] && prev="$(awk -F'\t' -v k="$rel" '$1==k{print $2; exit}' "$STATE_FILE")"

    if [ ! -f "$STATE_FILE" ]; then
      printf '%s\t%s\n' "$rel" "$st" >> "$snapshot"
      seeded=$((seeded + 1))
      continue
    fi
    [ "$prev" = "$st" ] && { printf '%s\t%s\n' "$rel" "$st" >> "$snapshot"; continue; }

    if [ "$st" = "done" ]; then
      done_seen=1
      if [ "$DRY_RUN" = 1 ]; then
        log "[dry] FOLLOWUP would notify ${rel#*/}"
      else
        followup_done_notify "$f" "$rel"
      fi
      defer_clear "$rel"
      printf '%s\t%s\n' "$rel" "$st" >> "$snapshot"
      continue
    fi

    route_out="$(route "$st")"
    if [ -z "$route_out" ]; then
      defer_clear "$rel"
      printf '%s\t%s\n' "$rel" "$st" >> "$snapshot"
      continue
    fi
    bot="${route_out%%|*}"
    auto="${route_out#*|}"
    [ "$bot" = dev ] && ROUND_DEV_TRIGGERED=1

    fire "$bot" "$auto" "$st" "$rel"
    fire_rc=$?
    if [ "$fire_rc" -eq 2 ]; then
      # 锁在别人手里：这次变化不落盘，保留旧状态，下一轮重试。
      if [ -n "$prev" ]; then
        printf '%s\t%s\n' "$rel" "$prev" >> "$snapshot"
      else
        printf '%s\t\n' "$rel" >> "$snapshot"
      fi
      defer_note "$rel"
      continue
    fi
    if [ "$fire_rc" -eq 3 ]; then
      # dev 闸门拦住：这次变化先落盘，但记 pending-gate，闸门放行后补触发。
      gate_note "$rel" "$st"
      printf '%s\t%s\n' "$rel" "$st" >> "$snapshot"
      continue
    fi
    rm -f "$GATE_PENDING_FILE.tmp"
    [ -f "$GATE_PENDING_FILE" ] && awk -F'\t' -v k="$rel" '$1!=k' "$GATE_PENDING_FILE" >"$GATE_PENDING_FILE.tmp" && mv "$GATE_PENDING_FILE.tmp" "$GATE_PENDING_FILE"

    defer_clear "$rel"
    printf '%s\t%s\n' "$rel" "$st" >> "$snapshot"
    fired=$((fired + 1))
  done < <(find "$PROJECT/.scratch" -path '*/issues/*.md' -type f 2>/dev/null | sort)

  mv "$snapshot" "$STATE_FILE"

  if [ "$DRY_RUN" != 1 ]; then
    followup_retry_pending
    if [ "$done_seen" -eq 1 ] && [ "$ROUND_DEV_TRIGGERED" -eq 0 ]; then
      done_unblock_scan
    fi
  fi

  if [ ! -f "$STATE_DIR/.seeded" ]; then
    : > "$STATE_DIR/.seeded"
    log "seeded $seeded 张票的现状；之后只对状态变化触发"
  elif [ "$fired" -gt 0 ]; then
    log "本轮处理 $fired 个状态变化"
  fi
}

if [ "$ONCE" = 1 ]; then
  pass
  exit 0
fi

log "监听 $PROJECT/.scratch（每 ${INTERVAL}s 一轮，dry-run=${DRY_RUN}）"
trap 'log "收到退出信号，停止监听"; exit 0' INT TERM
while :; do
  pass
  sleep "$INTERVAL"
done
