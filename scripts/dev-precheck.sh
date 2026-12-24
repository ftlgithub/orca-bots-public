#!/usr/bin/env bash
# dev-butler 的 Frontier 扫描 precheck。
#
# 唤醒前先过三道闸门，任一不放行就 exit 1（不动锁）：
#   0. 已有 DEV_MAX_WORKERS 个 worker 在跑            → 满员，叫醒也只能空转
#   1. DAG 门禁：有可派票（frontier > 0）             → 派工
#   2. 无 frontier 时只走 claim-stale 收口兜底
#
# 第 0 条是 2026-12-12 复盘的结论：S1/S2 期间 172 个 dev 会话只派出 44 个 worker，
# 因为只要有 ready 票就每 3 分钟叫醒一次，即使 2 个 worker 都没干完。
#
# 第 1 条是 2026-12-13 的结论（item 28 方案 1）：scan-claim.sh claim 只用 grep 匹配
# **Status:**，不读 Blocked by，于是「ready-for-agent 但 blocker 未 done」的票每个
# tick 都把 dev 唤醒一轮，SCAN 一算 frontier=0 就 release 走人（run 71-83 连续 7 轮
# 空跑，每轮约 20k 上下文）。所以 claim 之前先按 DAG 过滤：对每个
# <repo>/.scratch/*/issues 跑 ticket.sh next --local，复用唯一一份 DAG 解析实现，
# 不在这里重写。next 的 stdout 是整张票，丢掉；stderr 的「skip 09: blocked by ...」
# 是诊断，保留。
#
# 第 2 条是兜底：worker 完成消息曾经因为 chat 没起来而丢过，票会永远卡在 in-progress。
# 它按文件 mtime 判断，是启发式——被误叫醒时看一眼 worker 状态即可，成本约 20k。
#
# 2026-12-13 item 29 选项 1：走第 2 条之前先查活 worker。长任务（in-progress 超过
# MIN_AGE、worker 还在跑）按 mtime 每个 tick 都命中（09 全链路验收 55 分钟期间
# run 132-138 每 2-3 分钟空唤醒一轮）。所以先看超时的 in-progress 票里有没有
# 「没有活 worker」的：全都对应活 worker → exit 1、不抢锁。worker-list 读不到
# 就照旧 claim-stale——宁可多一次空唤醒，也不能让真卡死的票永远不收口。
#
# 退出码契约不变：0 = 允许唤醒，1 = 本轮跳过，2 = 用法错误。
#
# 用法：dev-precheck.sh <repo_path>
#   DEV_MAX_WORKERS    并发上限，默认 2
#   DEV_STALE_SECONDS  视为「卡住」的秒数，默认 600（10 分钟）
#   DEV_RECONCILE_SECONDS  in-progress 票对应 worker 已 exited 且无活 worker 时的
#                      对账加速阈值，默认 0（立即对账）；worker-list 不可用/对不上时
#                      不启用，退回 DEV_STALE_SECONDS
#   ORCA_CLI           orca 可执行文件，默认 orca（测试打桩用）
#   SCAN_CLAIM_BIN     scan-claim.sh 路径，默认 ~/.orca/bin/scan-claim.sh
#   TICKET_SH_BIN      ticket.sh 路径，默认 <repo>/scripts/ticket.sh
#
# 多项目计划（chief-butler）：
#   PORTFOLIO_DIR      默认 ~/.orca/portfolio；读其中的 plan.md 与 override.md
#   PORTFOLIO_PLAN / PORTFOLIO_OVERRIDE  可单独覆盖文件路径
#   ORCA_BOT_PROJECTS  注册表，默认 ~/.orca/bot-projects.md（path → slug）
#   DEV_PRECHECK_NOW   覆盖“当前时间”（epoch 秒），仅测试用
#   plan 缺失、过期或本项目未登记：行为与上面完全一致（老闸门）。
#   plan 有效时：override 的 hold > 本项目 in-progress 上限 > 全局 worker 上限 >
#   更高 rank 的项目是否还有可派票（DAG 实判 + changes-requested 返工票，不按裸状态计数）。
set -uo pipefail

# precheck 不是 chat session：清洗继承的 session/handle 环境，并按预抢标记调用 scan-claim（item 79）。
unset ORCA_AGENT_SESSION_ID ORCA_SESSION_ID ORCA_TERMINAL_HANDLE

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd -P)"
PREDICATES_SH="$SCRIPT_DIR/predicates.sh"
[ -f "$PREDICATES_SH" ] || PREDICATES_SH="${ORCA_BIN_DIR:-$HOME/.orca/bin}/predicates.sh"
[ -f "$PREDICATES_SH" ] || { echo "缺少 predicates.sh（共享 predicate 单一源）；请先 sync-runtime" >&2; exit 2; }
# shellcheck disable=SC1090
. "$PREDICATES_SH"

REPO="${1:-${DEV_PROJECT:-}}"
if [ -z "$REPO" ]; then
  echo "用法：dev-precheck.sh <repo_path>（或设 DEV_PROJECT）" >&2
  exit 2
fi

SC="${SCAN_CLAIM_BIN:-$HOME/.orca/bin/scan-claim.sh}"
MIN_AGE="${DEV_STALE_SECONDS:-600}"
RECONCILE_SECONDS="${DEV_RECONCILE_SECONDS:-0}"
case "$RECONCILE_SECONDS" in '' | *[!0-9]*) RECONCILE_SECONDS=0 ;; esac
MAX_WORKERS="${DEV_MAX_WORKERS:-2}"
ORCA="${ORCA_CLI:-orca}"
TICKET_SH="${TICKET_SH_BIN:-$REPO/scripts/ticket.sh}"

PORTFOLIO_DIR="${PORTFOLIO_DIR:-$HOME/.orca/portfolio}"
PLAN="${PORTFOLIO_PLAN:-$PORTFOLIO_DIR/plan.md}"
OVERRIDE="${PORTFOLIO_OVERRIDE:-$PORTFOLIO_DIR/override.md}"
REGISTRY="${ORCA_BOT_PROJECTS:-$HOME/.orca/bot-projects.md}"
NOW="${DEV_PRECHECK_NOW:-$(date +%s)}"

# 一次 worker-list 同时算满员数、「票号 → 活 worker」映射与「票号 → 已结束 worker」映射：
# 闸门共用一次 CLI。输出 TSV：busy <n> / live <票号> <dispatch> <worktree> /
# exited <票号> <dispatch> <worktree> / noworkspace <n> / error <原因>。
# 解析失败时 busy 记 0：宁可多叫醒一次，也不要因为 orca CLI 抽风让整条流水线停摆。
worker_snapshot() {
  "$ORCA" orchestration worker-list --json 2>/dev/null | python3 -c '
import json, os, sys

def out(*cols):
    print("\t".join(str(c) for c in cols))

try:
    workers = json.load(sys.stdin)["result"]["workers"]
    if not isinstance(workers, list):
        raise TypeError("workers 不是数组")
except Exception:
    out("error", "worker-list 输出不是合法 JSON")
    out("busy", 0)
    raise SystemExit

busy = 0
noworkspace = 0
for w in workers:
    if not isinstance(w, dict):
        continue
    exited = w.get("liveness") == "exited"
    if not exited:
        busy += 1
    ws = w.get("workspace") or ""
    base = os.path.basename(ws.split("::", 1)[-1].rstrip("/"))
    tid = base.split("-", 1)[0]
    mapped = bool(tid) and base.startswith(tid + "-")
    if exited:
        if mapped:
            out("exited", tid, w.get("dispatchId") or "-", base)
        continue
    if not mapped:
        noworkspace += 1
        continue
    out("live", tid, w.get("dispatchId") or "-", base)
out("busy", busy)
out("noworkspace", noworkspace)
' 2>/dev/null
}

# 返工票必须单独放行：ticket.sh next 的 local_startable 只认 ready-for-agent
# （且无 assignee、blocker 全 done），看不见 changes-requested。返工票的 blocker
# 早在上一轮就满足了，只按 next 判定会把返工静默吞掉——dev 再也不会被叫醒去改。
has_rework() {
  local f
  shopt -s nullglob
  for f in "$REPO"/.scratch/*/issues/*.md; do
    if grep -qE '^\*\*Status:\*\*[[:space:]]*changes-requested[[:space:]]*$' "$f" 2>/dev/null; then
      shopt -u nullglob
      return 0
    fi
  done
  shopt -u nullglob
  return 1
}

# DAG 门禁：返回 0 = 有可派票，1 = 没有。
# next 的退出码口径：0 有票、3 无可派、其它视为该目录判定失败（fail-closed，
# 不拿它去 claim），继续看下一个目录，避免一个坏目录把同仓其它项目一起饿死。
frontier_ready() {
  local dir f rc=0 count=0 has_candidate budget deadline
  # 时间预算：扫不完就放弃 frontier，让本轮落到 claim-stale 兜底（automation 60s 超时
  # 会整轮跳过，兜底就永远跑不到）。默认 20s，DEV_FRONTIER_BUDGET_SECONDS 可覆盖。
  budget="${DEV_FRONTIER_BUDGET_SECONDS:-20}"
  case "$budget" in '' | *[!0-9]*) budget=20 ;; esac
  deadline=$(( $(date +%s) + budget ))
  shopt -s nullglob
  for dir in "$REPO"/.scratch/*/issues; do
    [ -d "$dir" ] || continue
    count=$((count + 1))
    # 只对含候选状态的目录跑 ticket.sh next：全 done 的目录不可能派票，省掉串行开销。
    has_candidate=0
    for f in "$dir"/*.md; do
      if grep -qE '^\*\*Status:\*\*[[:space:]]*(ready-for-agent|changes-requested)[[:space:]]*$' "$f" 2>/dev/null; then
        has_candidate=1
        break
      fi
    done
    [ "$has_candidate" -eq 1 ] || continue
    if [ "$(date +%s)" -ge "$deadline" ]; then
      echo "跳过：frontier 扫描超过 ${budget}s 预算，先跑 claim-stale 兜底" >&2
      break
    fi
    "$TICKET_SH" next --local "$dir" >/dev/null || rc=$?
    case "$rc" in
      0)
        shopt -u nullglob
        return 0
        ;;
      3) ;;
      *)
        echo "跳过：$dir 判定失败（ticket.sh next 退出 ${rc}），按无票处理" >&2
        ;;
    esac
    rc=0
  done
  shopt -u nullglob

  if [ "$count" -eq 0 ]; then
    echo "跳过：没有 .scratch/*/issues 目录，没有可派票" >&2
    return 1
  fi
  if has_rework; then
    echo "放行：有 changes-requested 返工票（ticket.sh next 只认 ready-for-agent）" >&2
    return 0
  fi
  echo "跳过：frontier 0（$count 个票目录都没有可派票，也没有 changes-requested 返工票）" >&2
  return 1
}

# 与 scan-claim.sh 的 file_age 同口径：取不到 mtime 当 0（等价于刚动过，不误触发）。
file_age() {
  local f="$1" m
  m="$(stat -f %m "$f" 2>/dev/null || stat -c %Y "$f" 2>/dev/null || echo "")"
  case "$m" in
    '' | *[!0-9]*) echo 0 ;;
    *) echo $(( $(date +%s) - m )) ;;
  esac
}

# claim-stale 之前先查活 worker。选票口径与 scan-claim.sh 的 claim-stale 完全一致：
# **Status:** in-progress 且 file_age >= MIN_AGE。票号取文件名第一段
# （09-full-acceptance.md → 09），活 worker 的 worktree basename 以「票号-」开头
# 才算对应（派工约定 <id>-<slug>）。
# 返回 0 = 超时票全部有活 worker，本轮不唤醒；1 = 照旧 claim-stale。
# worker-list 读不到、无法配对 → 1（多一次空唤醒，也不误杀真卡死的票）。
stale_all_live() {
  local f base id age matched tid disp wbase seen="" files=()

  shopt -s nullglob
  for f in "$REPO"/.scratch/*/issues/*.md; do
    grep -qE '^\*\*Status:\*\*[[:space:]]*in-progress[[:space:]]*$' "$f" 2>/dev/null || continue
    age="$(file_age "$f")"
    [ "$age" -ge "$MIN_AGE" ] || continue
    files+=("$f")
  done
  shopt -u nullglob
  [ "${#files[@]}" -gt 0 ] || return 1

  if [ -n "$DEGRADED" ]; then
    echo "注意：${DEGRADED}，无法判断活 worker，照旧 claim-stale" >&2
    return 1
  fi
  if [ -z "$LIVE_ROWS" ] && [ "$NO_WORKSPACE" -gt 0 ]; then
    echo "注意：worker-list 里 $NO_WORKSPACE 个活 worker 的 workspace 对不上票号，无法判断，照旧 claim-stale" >&2
    return 1
  fi

  for f in "${files[@]}"; do
    base="$(basename "$f" .md)"
    id="${base%%-*}"
    matched=""
    while IFS=$'\t' read -r tid disp wbase; do
      [ "$tid" = "$id" ] || continue
      matched="${matched:+$matched, }${disp}（${wbase}）"
    done <<< "$LIVE_ROWS"
    [ -n "$matched" ] || return 1
    seen="${seen}${seen:+
  }$id → $matched"
  done

  echo "跳过：超时的 in-progress 票都有活 worker，本轮不唤醒：
  $seen" >&2
  return 0
}

# 兜底加速（item 103）：无 frontier 时，in-progress 票对应 worker 已 exited 且
# 没有活 worker 在跑该票 → 视为对账候选，用 RECONCILE_SECONDS（默认 0）调
# claim-stale，不必等 DEV_STALE_SECONDS（600s）。
# worker-list 不可用（DEGRADED）或存在对不上票号的 workspace（NO_WORKSPACE）
# 时退回原逻辑（不启用加速，按 TTL/600s），避免误唤醒。
exited_reconcile_ready() {
  local f base id age found live a b c
  [ -z "$DEGRADED" ] || return 1
  [ "$NO_WORKSPACE" -eq 0 ] || return 1
  [ -n "$EXITED_ROWS" ] || return 1

  shopt -s nullglob
  for f in "$REPO"/.scratch/*/issues/*.md; do
    grep -qE '^\*\*Status:\*\*[[:space:]]*in-progress[[:space:]]*$' "$f" 2>/dev/null || continue
    age="$(file_age "$f")"
    [ "$age" -ge "$RECONCILE_SECONDS" ] || continue
    base="$(basename "$f" .md)"
    id="${base%%-*}"
    found=0
    while IFS=$'\t' read -r a b c; do
      [ "$a" = "$id" ] && { found=1; break; }
    done <<< "$EXITED_ROWS"
    [ "$found" -eq 1 ] || continue
    live=0
    while IFS=$'\t' read -r a b c; do
      [ "$a" = "$id" ] && { live=1; break; }
    done <<< "$LIVE_ROWS"
    if [ "$live" -eq 0 ]; then
      shopt -u nullglob
      echo "对账加速：$id 的 worker 已 exited，按 ${RECONCILE_SECONDS}s 阈值放行（不等 ${MIN_AGE}s）" >&2
      return 0
    fi
  done
  shopt -u nullglob
  return 1
}

# ---------------------------------------------------------------------------
# 多项目计划（plan.md / override.md）：只在 plan 有效时接管并发闸门。
# 任何一项读不到都退回老闸门，绝不让计划文件把流水线卡死。

trim() { printf '%s' "$1" | sed -E 's/^[[:space:]]+|[[:space:]]+$//g'; }

plan_field() { # <key>：读头部 "# key: value"，只保留数字
  [ -f "$PLAN" ] || return 1
  awk -v key="# $1:" 'index($0, key) == 1 { v = substr($0, length(key) + 1); gsub(/[^0-9]/, "", v); print v; exit }' "$PLAN"
}

plan_fresh() {
  local exp
  exp="$(plan_field expires_epoch)" || return 1
  [ -n "$exp" ] && [ "$exp" -gt "$NOW" ]
}

slug_for_path() {
  [ -f "$REGISTRY" ] || return 1
  awk -F'|' -v want="$(trim "$REPO")" '
    /^\|/ {
      slug=$2; path=$3
      gsub(/^[ \t]+|[ \t]+$/, "", slug); gsub(/^[ \t]+|[ \t]+$/, "", path)
      sub(/\/+$/, "", path); sub(/\/+$/, "", want)
      if (slug != "" && slug != "slug" && path == want) { print slug; exit }
    }' "$REGISTRY" 2>/dev/null || true
}

registry_path() { # <slug> → path
  [ -f "$REGISTRY" ] || return 1
  awk -F'|' -v s="$1" '
    /^\|/ {
      slug=$2; path=$3
      gsub(/^[ \t]+|[ \t]+$/, "", slug); gsub(/^[ \t]+|[ \t]+$/, "", path)
      if (slug == s) { print path; exit }
    }' "$REGISTRY" 2>/dev/null
}

plan_row() { # <slug> → "rank<TAB>wip"
  [ -f "$PLAN" ] || return 1
  awk -F'|' -v s="$1" '
    /^\|/ {
      rank=$2; slug=$3; wip=$4
      gsub(/[ \t]/, "", rank); gsub(/[ \t]/, "", slug); gsub(/[ \t]/, "", wip)
      if (slug == s && rank ~ /^[0-9]+$/) { print rank "\t" wip; exit }
    }' "$PLAN"
}

plan_rows() {
  [ -f "$PLAN" ] || return 1
  awk -F'|' '
    /^\|/ {
      rank=$2; slug=$3; wip=$4
      gsub(/[ \t]/, "", rank); gsub(/[ \t]/, "", slug); gsub(/[ \t]/, "", wip)
      if (rank ~ /^[0-9]+$/ && slug != "" && slug != "slug") print rank "\t" slug "\t" wip
    }' "$PLAN" | sort -n
}

override_holds() {
  [ -f "$OVERRIDE" ] || return 1
  awk -v s="$1" '$1 == "hold" && $2 == s { found = 1 } END { exit !found }' "$OVERRIDE"
}

override_global_wip() {
  predicate_global_wip "$OVERRIDE"
}

status_count() { # <project> <状态正则>
  local project="$1" re="$2" n=0 f
  shopt -s nullglob
  for f in "$project"/.scratch/*/issues/*.md; do
    grep -qE "^\*\*Status:\*\*[[:space:]]*(${re})[[:space:]]*$" "$f" 2>/dev/null && n=$((n + 1))
  done
  shopt -u nullglob
  echo "$n"
}

# 更高 rank 项目是否真有可派票：按 DAG 实判（ticket.sh next）+ changes-requested 返工票。
# 不能只数 Status: ready-for-agent —— blocker 未 done 的票在 ticket.sh next 里会被 skip，
# 却会把低 rank 项目一直拦在闸门外（曾出现高 rank 项目的票全被 blocker 挡住、仍算可派，
# 导致低 rank 项目的 changes-requested 每轮被 gate-skip）。
project_has_dispatchable() { # <project_path>
  local project="$1" dir f has_ready
  shopt -s nullglob
  for dir in "$project"/.scratch/*/issues; do
    [ -d "$dir" ] || continue
    has_ready=0
    for f in "$dir"/*.md; do
      if grep -qE '^\*\*Status:\*\*[[:space:]]*changes-requested[[:space:]]*$' "$f" 2>/dev/null; then
        shopt -u nullglob
        return 0
      fi
      if grep -qE '^\*\*Status:\*\*[[:space:]]*ready-for-agent[[:space:]]*$' "$f" 2>/dev/null; then
        has_ready=1
      fi
    done
    if [ "$has_ready" -eq 1 ] && "$TICKET_SH" next --local "$dir" >/dev/null 2>&1; then
      shopt -u nullglob
      return 0
    fi
  done
  shopt -u nullglob
  return 1
}

in_progress_count() { status_count "$1" 'in-progress'; }

# plan 有效时返回 0/1；1 时打印原因。读不到 plan 字段一律算“不生效”。
plan_gate() { # <busy_workers>
  local busy="$1" slug row rank wip exp global per inprog pdir praw pslug pwip pcount
  local top=""

  plan_fresh || return 2

  slug="$(slug_for_path)" || true
  if [ -z "$slug" ]; then
    echo "plan 生效但当前仓库未登记，按老闸门处理：$(trim "$REPO") 不在 $REGISTRY" >&2
    return 2
  fi

  row="$(plan_row "$slug")" || true
  if [ -z "$row" ]; then
    echo "plan 生效但没排到 ${slug}，按老闸门处理" >&2
    return 2
  fi
  rank="${row%%$'\t'*}"
  wip="${row#*$'\t'}"

  if override_holds "$slug"; then
    echo "跳过：$slug 在 override.md 里被 hold"
    return 1
  fi

  inprog="$(in_progress_count "$REPO")"
  # dev_wip=0 表示「此刻满员」，不是「永久暂停」：没有在跑的 worker 时按默认容量放行，
  # 否则 inprog(0) >= per(0) 恒真、只能等 plan 过期。
  # 真正暂停用 override.md 的 hold；语义在共享 predicates.sh 单一源（plan-gate 同口径）。
  per="$(predicate_effective_dev_wip "$wip" "$inprog" "$MAX_WORKERS")"
  if [ "$inprog" -ge "$per" ]; then
    echo "跳过：本项目 in-progress $inprog ≥ dev_wip $per"
    return 1
  fi

  global="$(override_global_wip)"
  if [ "$busy" -ge "$global" ]; then
    echo "跳过：全局 $busy 个 worker 在跑（上限 ${global}）"
    return 1
  fi

  while IFS=$'\t' read -r praw pslug pwip; do
    [ -n "$pslug" ] || continue
    [ "$praw" -lt "$rank" ] || continue
    override_holds "$pslug" && continue
    pdir="$(registry_path "$pslug")" || true
    [ -n "$pdir" ] && [ -d "$pdir" ] || continue
    project_has_dispatchable "$pdir" || continue
    pcount="$(in_progress_count "$pdir")"
    pwip="$(predicate_effective_dev_wip "$pwip" "$pcount" "$MAX_WORKERS")"
    if [ "$pcount" -lt "$pwip" ]; then
      top="$pslug"
      break
    fi
  done < <(plan_rows)

  if [ -n "$top" ]; then
    echo "跳过：先轮到 rank 更高的项目 $top"
    return 1
  fi
  return 0
}

SNAPSHOT="$(worker_snapshot)"
BUSY=0
LIVE_ROWS=""
EXITED_ROWS=""
NO_WORKSPACE=0
DEGRADED=""
while IFS=$'\t' read -r kind a b c; do
  case "$kind" in
    busy) BUSY="$a" ;;
    live) LIVE_ROWS="${LIVE_ROWS}${a}"$'\t'"${b}"$'\t'"${c}"$'\n' ;;
    exited) EXITED_ROWS="${EXITED_ROWS}${a}"$'\t'"${b}"$'\t'"${c}"$'\n' ;;
    noworkspace) NO_WORKSPACE="$a" ;;
    error) DEGRADED="$a" ;;
  esac
done <<< "$SNAPSHOT"
[ -n "$SNAPSHOT" ] || DEGRADED="orca worker-list 解析失败（python3 不可用？）"
case "$BUSY" in '' | *[!0-9]*) BUSY=0 ;; esac
case "$NO_WORKSPACE" in '' | *[!0-9]*) NO_WORKSPACE=0 ;; esac

plan_gate "$BUSY"
GATE=$?
if [ "$GATE" -eq 1 ]; then
  exit 1
fi
if [ "$GATE" -eq 2 ] && [ "$BUSY" -ge "$MAX_WORKERS" ]; then
  echo "跳过：已有 $BUSY 个 worker 在跑（上限 ${MAX_WORKERS}）"
  exit 1
fi

# ticket.sh 缺失或不可执行时不设门禁，退回旧行为：宁可多叫醒一次，
# 也不要因为一个缺失的工具让整条流水线永久不派工。
if [ -x "$TICKET_SH" ]; then
  if ! frontier_ready; then
    if exited_reconcile_ready; then
      SCAN_CLAIM_PREFIRE=1 "$SC" claim-stale dev "$REPO" "$RECONCILE_SECONDS"
      exit $?
    fi
    if stale_all_live; then
      exit 1
    fi
    SCAN_CLAIM_PREFIRE=1 "$SC" claim-stale dev "$REPO" "$MIN_AGE"
    exit $?
  fi
else
  echo "注意：$TICKET_SH 不存在或不可执行，跳过 DAG 门禁，照旧 claim" >&2
fi

SCAN_CLAIM_PREFIRE=1 "$SC" claim dev 'ready-for-agent|changes-requested' "$REPO" && exit 0
SCAN_CLAIM_PREFIRE=1 "$SC" claim-stale dev "$REPO" "$MIN_AGE"
