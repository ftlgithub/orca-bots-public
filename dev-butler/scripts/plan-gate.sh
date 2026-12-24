#!/usr/bin/env bash
# plan-gate.sh <project_abs_path>
#
# 只读检查：当前项目此刻能不能派新工（portfolio plan 闸门，item 42 / B 层）。
# 任何唤醒路径的会话在进入 DISPATCH 之前跑一次；MONITOR / 收口 / 返工收口不受影响。
#
# 判定（与 dev-precheck.sh 的 plan_gate 同口径，但只读、不 claim、不调 precheck）：
#   - plan 缺失 / 无 expires_epoch / 已过期 / 无本项目行 → 放行（fail-open）
#   - 有效 plan：override.md 里 `hold <slug>`，或本项目 in-progress 票数 ≥ 表内 dev_wip → 拦
#
# 输出（一行）：plan-gate: <slug> dev_wip=<n> (hold=<yes|no>, in-progress=<n>) → proceed|block
#   或 fail-open 时：plan-gate: <slug> fail-open (<原因>)
#
# 退出码：0 = proceed（含 fail-open）；1 = block；2 = 用法错误。
#
# 环境变量：
#   PORTFOLIO_PLAN      plan 文件路径（默认 ${PORTFOLIO_DIR:-~/.orca/portfolio}/plan.md）
#   PORTFOLIO_DIR       默认 ~/.orca/portfolio
#   PORTFOLIO_OVERRIDE  override.md 路径（默认 plan 同目录 override.md）
#   ORCA_BOT_PROJECTS   项目注册表（默认 ~/.orca/bot-projects.md，用于把路径映射成 slug）
#   PLAN_GATE_NOW       覆盖当前 epoch 秒（测试用，默认 date +%s）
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

if [ ! -f "$PLAN" ]; then
  echo "plan-gate: $SLUG fail-open (plan missing: $PLAN)"
  exit 0
fi

EXP="$(awk 'index($0, "# expires_epoch:") == 1 { v = substr($0, length("# expires_epoch:") + 1); gsub(/[^0-9]/, "", v); print v; exit }' "$PLAN" 2>/dev/null || true)"
case "$EXP" in
  '' | *[!0-9]*)
    echo "plan-gate: $SLUG fail-open (plan has no expires_epoch)"
    exit 0
    ;;
esac
if [ "$EXP" -le "$NOW" ]; then
  echo "plan-gate: $SLUG fail-open (plan expired: expires_epoch=$EXP ≤ now=$NOW)"
  exit 0
fi

WIP="$(awk -F'|' -v s="$SLUG" '
  /^\|/ {
    rank=$2; slug=$3; wip=$4
    gsub(/[ \t]/, "", rank); gsub(/[ \t]/, "", slug); gsub(/[ \t]/, "", wip)
    if (slug == s && rank ~ /^[0-9]+$/) { print wip; exit }
  }' "$PLAN" 2>/dev/null || true)"
if [ -z "$WIP" ]; then
  echo "plan-gate: $SLUG fail-open (no row in plan)"
  exit 0
fi

HOLD=no
if [ -f "$OVERRIDE" ] && awk -v s="$SLUG" '$1 == "hold" && $2 == s { f = 1 } END { exit !f }' "$OVERRIDE" 2>/dev/null; then
  HOLD=yes
fi

INPROG=0
shopt -s nullglob
for f in "$REPO"/.scratch/*/issues/*.md; do
  grep -qE '^\*\*Status:\*\*[[:space:]]*in-progress[[:space:]]*$' "$f" 2>/dev/null && INPROG=$((INPROG + 1))
done
shopt -u nullglob

blocked=0
[ "$HOLD" = yes ] && blocked=1
# 与 dev-precheck.sh 同口径（共享 predicates.sh）：dev_wip=0 且 in-progress=0 按默认容量放行；
# in-progress>0 仍拦；真正暂停用 override.md 的 hold。
EFF_WIP="$(predicate_effective_dev_wip "$WIP" "$INPROG")"
if [ "$INPROG" -ge "$EFF_WIP" ]; then
  blocked=1
fi

if [ "$blocked" -eq 1 ]; then
  echo "plan-gate: $SLUG dev_wip=$WIP (hold=$HOLD, in-progress=$INPROG) → block"
  exit 1
fi
echo "plan-gate: $SLUG dev_wip=$WIP (hold=$HOLD, in-progress=$INPROG) → proceed"
exit 0
