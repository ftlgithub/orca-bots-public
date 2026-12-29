#!/usr/bin/env bash
# dev-butler 的 Frontier 扫描 precheck。
#
# 唤醒前先过闸门，任一不放行就 exit 1（不动锁）：
#   0. 项目桶满员：本项目活跃 worker 数 vs 本项目有效并发上限（override > plan > 默认 2）
#      全局上限只在 override 写了 global_dev_wip 时叠加
#   1. DAG 门禁：有可派票（frontier > 0）             → 派工
#   2. 无 frontier 时只走 claim-stale 收口兜底
#
# 第 0 条最初（2026-12-12 复盘）是「全局 busy ≥ 2 就跳」：S1/S2 期间 172 个 dev 会话
# 只派出 44 个 worker，因为只要有 ready 票就每 3 分钟叫醒一次，即使 2 个 worker 都没
# 干完。2026-12 起这是「本项目桶」的闸门，A 项目满员不再拖住 B 项目。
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
#   plan 缺失、过期、没排到本项目、项目未登记：每项目默认 DEV_MAX_WORKERS、全局不封顶、
#   不参与 rank；override 的 hold / dev_wip 0 仍生效。
#   plan 有效时另加：更高 rank 的项目是否还有可派票（DAG 实判 + changes-requested 返工票，
#   不按裸状态计数；比较用对方项目的有效上限）。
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
case "$MAX_WORKERS" in '' | *[!0-9]*) MAX_WORKERS=2 ;; esac
ORCA="${ORCA_CLI:-orca}"
TICKET_SH="${TICKET_SH_BIN:-$REPO/scripts/ticket.sh}"

PORTFOLIO_DIR="${PORTFOLIO_DIR:-$HOME/.orca/portfolio}"
PLAN="${PORTFOLIO_PLAN:-$PORTFOLIO_DIR/plan.md}"
OVERRIDE="${PORTFOLIO_OVERRIDE:-$PORTFOLIO_DIR/override.md}"
REGISTRY="${ORCA_BOT_PROJECTS:-$HOME/.orca/bot-projects.md}"
NOW="${DEV_PRECHECK_NOW:-$(date +%s)}"

# 一次 worker-list 同时算「票号 → 活 worker」映射、「票号 → 已结束 worker」映射与
# 项目桶计数：闸门共用同一份快照（分桶走 predicates 单一源）。
# 输入：worker-list --json 的原始输出（stdin）。输出 TSV：
# live <票号> <dispatch> <worktree> / exited <票号> <dispatch> <worktree> /
# noworkspace <n> / error <原因>。
# 解析失败时只报 error：调用方（降级路径）改用 in-progress 近似，不当作零 worker 放行。
worker_snapshot() {
  python3 -c '
import json, os, sys

def out(*cols):
    print("\t".join(str(c) for c in cols))

try:
    workers = json.load(sys.stdin)["result"]["workers"]
    if not isinstance(workers, list):
        raise TypeError("workers 不是数组")
except Exception:
    out("error", "worker-list 输出不是合法 JSON")
    raise SystemExit

noworkspace = 0
for w in workers:
    if not isinstance(w, dict):
        continue
    exited = w.get("liveness") == "exited"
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
# 并发闸门（plan.md / override.md）：按项目桶计数，全局上限只认 override.md。
# 有效上限、来源、全局上限、分桶与降级近似全部取自 predicates.sh 单一源，
# 这里只做比较与诊断，不另写一套 plan 回落规则。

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

bucket_count() { # <slug>：worker-list 快照里该项目的活跃 worker 数
  printf '%s\n' "$BUCKETS" | awk -F'\t' -v s="$1" '$1 == "bucket" && $2 == s { n = $3 } END { print n + 0 }'
}

# 本项目活跃 worker 数。快照不可用或任何 workspace 解析不出项目（DEGRADED / unknown>0）
# 时按本项目 in-progress 票数近似（宁可少派；全局数仍用快照的精确值）。
project_active_workers() { # <slug> <project_path>
  if [ -n "$DEGRADED" ] || [ "$UNKNOWN" -gt 0 ]; then
    predicate_inprogress_count "$2"
    return 0
  fi
  bucket_count "$1"
}

# 项目桶闸门：0 = 放行，1 = 本轮跳过。每条结论打一行到 stdout。
capacity_gate() {
  local slug registered=0 row rank triple cap src pause bucket eff
  local global_cap gdisp note soft top ptriple pcap prest ppause pdir pcount peff
  local praw pslug pwip

  slug="$(slug_for_path)" || true
  if [ -n "$slug" ]; then
    registered=1
  else
    slug="$(basename "${REPO%/}")"
  fi

  bucket="$(project_active_workers "$slug" "$REPO")"
  note=""
  if [ -n "$DEGRADED" ] || [ "$UNKNOWN" -gt 0 ]; then
    note="，degraded=本项目按 in-progress 票数近似"
  fi

  triple="$(predicate_resolve_dev_cap "$OVERRIDE" "$PLAN" "$slug" "$NOW" "$MAX_WORKERS")"
  cap="${triple%%$'\t'*}"
  triple="${triple#*$'\t'}"
  src="${triple%%$'\t'*}"
  pause="${triple#*$'\t'}"

  global_cap="$(predicate_global_dev_cap "$OVERRIDE")"
  if [ "$global_cap" = unlimited ]; then
    gdisp="unlimited"
  elif [ -n "$GLOBAL_COUNT" ]; then
    gdisp="$GLOBAL_COUNT"
  else
    gdisp="unknown"
  fi

  if override_holds "$slug"; then
    echo "跳过：${slug} 在 override.md 里被 hold（dev_wip=${cap}，src=${src}，workers=${bucket}，global=${gdisp}）"
    return 1
  fi

  if [ "$pause" = yes ]; then
    echo "跳过：${slug} 在 override.md 里 dev_wip=0（暂停派新工，src=override，workers=${bucket}，global=${gdisp}${note}）"
    return 1
  fi

  # plan 表 dev_wip=0 是「此刻满员」的软满员，不是暂停：无活跃 worker 时按默认容量放行
  # （解释在 predicates.sh 的 effective_dev_wip）。
  eff="$(predicate_effective_dev_wip "$cap" "$bucket" "$MAX_WORKERS")"
  soft=""
  if [ "$cap" = 0 ] && [ "$eff" != 0 ]; then
    soft="，soft-full=无活跃 worker 按默认容量"
  fi
  if [ "$bucket" -ge "$eff" ]; then
    echo "跳过：${slug} 活跃 worker ${bucket} ≥ dev_wip=${eff}（src=${src}，workers=${bucket}，global=${gdisp}${note}${soft}）"
    return 1
  fi

  if [ "$global_cap" != unlimited ]; then
    if [ -z "$GLOBAL_COUNT" ]; then
      echo "注意：worker 快照不可用，本轮不判定 global_dev_wip=${global_cap}，等 CLI 恢复" >&2
    elif [ "$GLOBAL_COUNT" -ge "$global_cap" ]; then
      echo "跳过：全局活跃 worker ${GLOBAL_COUNT} ≥ global_dev_wip=${global_cap}（dev_wip=${eff}，src=${src}，workers=${bucket}，global=${GLOBAL_COUNT}${note}）"
      return 1
    fi
  fi

  # rank 只在 plan 有效、项目已登记且排进了 plan 时参与；比较对方项目的有效上限。
  top=""
  row=""
  if [ "$registered" -eq 1 ] && plan_fresh; then
    row="$(plan_row "$slug")" || true
  fi
  if [ -z "$row" ] && [ "$registered" -eq 1 ] && plan_fresh; then
    echo "注意：plan 生效但没排到 ${slug}，按每项目默认上限处理" >&2
  fi
  if [ -n "$row" ]; then
    rank="${row%%$'\t'*}"
    while IFS=$'\t' read -r praw pslug pwip; do
      [ -n "$pslug" ] || continue
      [ "$praw" -lt "$rank" ] || continue
      override_holds "$pslug" && continue
      pdir="$(registry_path "$pslug")" || true
      [ -n "$pdir" ] && [ -d "$pdir" ] || continue
      project_has_dispatchable "$pdir" || continue
      ptriple="$(predicate_resolve_dev_cap "$OVERRIDE" "$PLAN" "$pslug" "$NOW" "$MAX_WORKERS")"
      pcap="${ptriple%%$'\t'*}"
      prest="${ptriple#*$'\t'}"
      ppause="${prest#*$'\t'}"
      [ "$ppause" = yes ] && continue
      pcount="$(project_active_workers "$pslug" "$pdir")"
      peff="$(predicate_effective_dev_wip "$pcap" "$pcount" "$MAX_WORKERS")"
      if [ "$pcount" -lt "$peff" ]; then
        top="$pslug"
        break
      fi
    done <<< "$(plan_rows)"
  fi

  if [ -n "$top" ]; then
    echo "跳过：先轮到 rank 更高的项目 ${top}（dev_wip=${eff}，src=${src}，workers=${bucket}，global=${gdisp}${note}）"
    return 1
  fi

  echo "放行：${slug} 活跃 worker ${bucket} < dev_wip=${eff}（src=${src}，workers=${bucket}，global=${gdisp}${note}${soft}）"
  return 0
}

WORKER_JSON="$("$ORCA" orchestration worker-list --json 2>/dev/null || true)"
SNAPSHOT="$(printf '%s' "$WORKER_JSON" | worker_snapshot)"
BUCKETS="$(printf '%s' "$WORKER_JSON" | predicate_worker_buckets -)"

LIVE_ROWS=""
EXITED_ROWS=""
NO_WORKSPACE=0
DEGRADED=""
while IFS=$'\t' read -r kind a b c; do
  case "$kind" in
    live) LIVE_ROWS="${LIVE_ROWS}${a}"$'\t'"${b}"$'\t'"${c}"$'\n' ;;
    exited) EXITED_ROWS="${EXITED_ROWS}${a}"$'\t'"${b}"$'\t'"${c}"$'\n' ;;
    noworkspace) NO_WORKSPACE="$a" ;;
    error) DEGRADED="$a" ;;
  esac
done <<< "$SNAPSHOT"

GLOBAL_COUNT=""
UNKNOWN=0
while IFS=$'\t' read -r kind a b; do
  case "$kind" in
    global) GLOBAL_COUNT="$a" ;;
    unknown) UNKNOWN="$a" ;;
    degraded)
      if [ -n "$a" ]; then
        DEGRADED="$a"
      elif [ -z "$DEGRADED" ]; then
        DEGRADED="worker-list 降级"
      fi
      ;;
  esac
done <<< "$BUCKETS"

[ -n "$SNAPSHOT" ] || DEGRADED="orca worker-list 解析失败（python3 不可用？）"
case "$NO_WORKSPACE" in '' | *[!0-9]*) NO_WORKSPACE=0 ;; esac
case "$UNKNOWN" in '' | *[!0-9]*) UNKNOWN=0 ;; esac
case "$GLOBAL_COUNT" in '' | *[!0-9]*) GLOBAL_COUNT="" ;; esac

capacity_gate || exit 1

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
