#!/usr/bin/env bash
# plan-gate.sh <project_abs_path>
#
# 只读检查：当前项目此刻能不能派新工（portfolio plan 闸门，item 42 / B 层）。
# 任何唤醒路径的会话在进入 DISPATCH 之前跑一次；MONITOR / 收口 / 返工收口不受影响。
#
# 判定（与 dev-precheck.sh 共用 scripts/predicates.sh 的同一份解析，只读、不 claim、不调 precheck）：
#   - 有效上限：override.md `dev_wip <slug> <n>` > plan 表 `dev_wip` > 默认 DEV_MAX_WORKERS（2）。
#     override 的 0 = 硬暂停（永远 block）；plan 的 0 = 软满员（本项目无活跃 worker 时按默认容量放行）。
#   - plan 缺失 / 无 expires_epoch / 已过期 / 无本项目行 / 项目未登记 → 按每项目默认 2 判定
#     （src=default、全局不封顶、不参与 rank），不再 fail-open。
#   - override 里 `hold <slug>` 命中仍拦截。
#   - 项目活跃 worker 按项目桶计数（workspace 父目录名 = slug）；全局上限只认 override 的
#     `global_dev_wip <n>`（没写 = 不封顶）。
#   - 只有脚本缺失 / 用法错误（退出码 2）才 fail-open。
#
# 输出（stdout 一行；软满员 / 降级 / 暂停等诊断走 stderr，不污染 $(...) 取值）：
#   plan-gate: <slug> dev_wip=<n> src=<override|plan|default> (hold=<yes|no>, workers=<n>, global=<n|unlimited>) → proceed|block
#
# 退出码：0 = proceed；1 = block；2 = 用法错误 / 缺 predicates.sh（调用方 fail-open）。
#
# 环境变量：
#   PORTFOLIO_PLAN      plan 文件路径（默认 ${PORTFOLIO_DIR:-~/.orca/portfolio}/plan.md）
#   PORTFOLIO_DIR       默认 ~/.orca/portfolio
#   PORTFOLIO_OVERRIDE  override.md 路径（默认 plan 同目录 override.md）
#   ORCA_BOT_PROJECTS   项目注册表（默认 ~/.orca/bot-projects.md，用于把路径映射成 slug）
#   PLAN_GATE_NOW       覆盖当前 epoch 秒（测试用，默认 date +%s）
#   ORCA_CLI            orca CLI（默认 orca；测试可换成桩）
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd -P)"
PREDICATES_SH=""
for candidate in "$SCRIPT_DIR/predicates.sh" "$SCRIPT_DIR/../../scripts/predicates.sh" "${ORCA_BIN_DIR:-$HOME/.orca/bin}/predicates.sh"; do
  if [ -f "$candidate" ]; then PREDICATES_SH="$candidate"; break; fi
done
[ -n "$PREDICATES_SH" ] || { echo "plan-gate: 缺少 predicates.sh（共享 predicate 单一源）" >&2; exit 2; }
# shellcheck disable=SC1090
. "$PREDICATES_SH"

REPO="${1:-}"
[ -n "$REPO" ] || { echo "用法：plan-gate.sh <project_abs_path>" >&2; exit 2; }
[ -d "$REPO" ] || { echo "项目目录不存在：$REPO" >&2; exit 2; }
REPO="${REPO%/}"

PLAN="${PORTFOLIO_PLAN:-${PORTFOLIO_DIR:-$HOME/.orca/portfolio}/plan.md}"
OVERRIDE="${PORTFOLIO_OVERRIDE:-$(dirname "$PLAN")/override.md}"
REG="${ORCA_BOT_PROJECTS:-$HOME/.orca/bot-projects.md}"
NOW="${PLAN_GATE_NOW:-$(date +%s)}"
ORCA="${ORCA_CLI:-orca}"

SLUG="$(basename "$REPO")"
if [ -f "$REG" ]; then
  mapped="$(awk -F'|' -v want="$REPO" '
    /^\|/ {
      slug=$2; path=$3
      gsub(/^[ \t]+|[ \t]+$/, "", slug); gsub(/^[ \t]+|[ \t]+$/, "", path)
      sub(/\/+$/, "", path); sub(/\/+$/, "", want)
      if (slug != "" && slug != "slug" && path == want) { print slug; exit }
    }' "$REG" 2>/dev/null || true)"
  [ -n "$mapped" ] && SLUG="$mapped"
fi

# ---- 有效上限：override > plan > 默认（共享 predicate 三元组） ----
CAP_SRC="$(predicate_resolve_dev_cap "$OVERRIDE" "$PLAN" "$SLUG" "$NOW")"
CAP="${CAP_SRC%%$'\t'*}"
SRC="${CAP_SRC#*$'\t'}"
SRC="${SRC%%$'\t'*}"
PAUSE="${CAP_SRC##*$'\t'}"
case "$CAP" in '' | *[!0-9]*) CAP="$(predicate_default_dev_capacity)" ;; esac
case "$SRC" in override | plan | default) ;; *) SRC=default ;; esac
case "$PAUSE" in yes | no) ;; *) PAUSE=no ;; esac

# ---- 活跃 worker：按项目桶计数；坏快照降级为 in-progress 近似 ----
WORKERS_JSON="$("$ORCA" orchestration worker-list --json 2>/dev/null)" || WORKERS_JSON=""
BUCKETS="$(printf '%s' "$WORKERS_JSON" | predicate_worker_buckets -)"
GLOBAL_N=0
UNKNOWN=0
WORKERS=0
DEGRADED=""
DEGRADED_REASON=""
while IFS=$'\t' read -r kind a b; do
  case "${kind:-}" in
    degraded)
      DEGRADED=1
      DEGRADED_REASON="${a:-worker-list 不可用}"
      ;;
    global) GLOBAL_N="${a:-0}" ;;
    unknown) UNKNOWN="${a:-0}" ;;
    bucket) [ "${a:-}" = "$SLUG" ] && WORKERS="${b:-0}" ;;
  esac
done <<EOF
$BUCKETS
EOF
case "$GLOBAL_N" in '' | *[!0-9]*) GLOBAL_N=0 ;; esac
case "$UNKNOWN" in '' | *[!0-9]*) UNKNOWN=0 ;; esac
case "$WORKERS" in '' | *[!0-9]*) WORKERS=0 ;; esac
if [ -n "$DEGRADED" ] || [ "$UNKNOWN" -gt 0 ]; then
  WORKERS="$(predicate_inprogress_count "$REPO")"
  case "$WORKERS" in '' | *[!0-9]*) WORKERS=0 ;; esac
  if [ -n "$DEGRADED" ]; then
    printf 'plan-gate: %s 活跃 worker 计数 degraded（%s），本桶按 in-progress=%s 近似\n' \
      "$SLUG" "$DEGRADED_REASON" "$WORKERS" >&2
  else
    printf 'plan-gate: %s 活跃 worker 计数 degraded（%s 个 worker 解析不出项目），本桶按 in-progress=%s 近似\n' \
      "$SLUG" "$UNKNOWN" "$WORKERS" >&2
  fi
fi

# ---- 全局上限：只认 override 的 global_dev_wip；没写 = unlimited ----
GCAP="$(predicate_global_dev_cap "$OVERRIDE")"
[ -n "$GCAP" ] || GCAP=unlimited

HOLD=no
if [ -f "$OVERRIDE" ] && awk -v s="$SLUG" '$1 == "hold" && $2 == s { f = 1 } END { exit !f }' "$OVERRIDE" 2>/dev/null; then
  HOLD=yes
fi

blocked=0
[ "$HOLD" = yes ] && blocked=1
if [ "$PAUSE" = yes ]; then
  blocked=1
  printf 'plan-gate: %s 已暂停派新工（override dev_wip 0）\n' "$SLUG" >&2
fi
# 软满员（plan dev_wip=0）：无活跃 worker 时按默认容量；有活跃 worker 时仍拦。
EFF_WIP="$(predicate_effective_dev_wip "$CAP" "$WORKERS")"
if [ "$WORKERS" -ge "$EFF_WIP" ]; then
  blocked=1
fi
if [ "$CAP" -eq 0 ] && [ "$PAUSE" = no ] && [ "$WORKERS" -eq 0 ]; then
  printf 'plan-gate: %s 软满员（dev_wip=0，本项目无活跃 worker），按默认容量 %s 放行\n' "$SLUG" "$EFF_WIP" >&2
fi
if [ "$GCAP" != unlimited ] && [ "$GLOBAL_N" -ge "$GCAP" ]; then
  blocked=1
  printf 'plan-gate: %s 全局已满（global_dev_wip=%s，全局活跃 worker=%s）\n' "$SLUG" "$GCAP" "$GLOBAL_N" >&2
fi

if [ "$blocked" -eq 1 ]; then
  echo "plan-gate: $SLUG dev_wip=$CAP src=$SRC (hold=$HOLD, workers=$WORKERS, global=$GCAP) → block"
  exit 1
fi
echo "plan-gate: $SLUG dev_wip=$CAP src=$SRC (hold=$HOLD, workers=$WORKERS, global=$GCAP) → proceed"
exit 0
