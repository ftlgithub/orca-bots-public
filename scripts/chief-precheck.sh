#!/usr/bin/env bash
# chief-butler 的 precheck：输入有变化、或 plan 缺失/过期时才唤醒。
#
#   exit 0   唤醒（计划该重写、或有新输入）
#   exit 10  跳过本轮（没有变化）
#   exit 2   用法错误
#
# 判断顺序：
#   1. --force / CHIEF_PRECHECK_FORCE=1        → 0
#   2. plan 缺失或 expires_epoch 已过          → 0（该重新规划）
#   3. 输入指纹与上次不同                      → 保存指纹，0
#   4. 指纹不变                                → 10
#
# 指纹包含：
#   - bot-projects.md、override.md 的内容
#   - 每个项目 .scratch 下比上次唤醒更新的 .md 文件（有变更就记一个标记）
#   - 未确认的 intake 文件（<id>.md 没有同名 .ack）
#   - 每个 bot 的 needs-you item 列表（number:version）
#   - 扫描 automation 的 name:enabled 列表（被禁用的扫描器也算变化）
#
# 用法：
#   chief-precheck.sh [--force]
#
# 环境变量（主要给测试用）：
#   PORTFOLIO_DIR       默认 ~/.orca/portfolio
#   PORTFOLIO_PLAN      plan 路径，默认 <PORTFOLIO_DIR>/plan.md
#   PORTFOLIO_OVERRIDE  override 路径，默认 <PORTFOLIO_DIR>/override.md
#   ORCA_BOT_PROJECTS   注册表，默认 ~/.orca/bot-projects.md
#   ORCA_CLI            orca 可执行文件，默认 orca
#   CHIEF_PRECHECK_NOW  覆盖“当前时间”（epoch 秒）
set -uo pipefail

FORCE="${CHIEF_PRECHECK_FORCE:-0}"
[ "${1:-}" = "--force" ] && FORCE=1
case "${1:-}" in "" | --force) ;; *) echo "用法：chief-precheck.sh [--force]" >&2; exit 2 ;; esac

DIR="${PORTFOLIO_DIR:-$HOME/.orca/portfolio}"
PLAN="${PORTFOLIO_PLAN:-$DIR/plan.md}"
OVERRIDE="${PORTFOLIO_OVERRIDE:-$DIR/override.md}"
REGISTRY="${ORCA_BOT_PROJECTS:-$HOME/.orca/bot-projects.md}"
ORCA="${ORCA_CLI:-orca}"
NOW="${CHIEF_PRECHECK_NOW:-$(date +%s)}"
FP_FILE="$DIR/precheck.fingerprint"
STAMP="$DIR/precheck.stamp"

mkdir -p "$DIR" 2>/dev/null || true

[ "$FORCE" = 1 ] && exit 0

# plan 缺失或过期：必须唤醒去重写。
EXP=""
if [ -f "$PLAN" ]; then
  EXP="$(awk -v key="# expires_epoch:" 'index($0, key) == 1 { v = substr($0, length(key) + 1); gsub(/[^0-9]/, "", v); print v; exit }' "$PLAN")"
fi
if [ -z "$EXP" ] || [ "$EXP" -le "$NOW" ]; then
  exit 0
fi

# 基线：上次唤醒的时间；第一次运行用 plan 的 mtime。
BASE="$STAMP"
[ -f "$BASE" ] || BASE="$PLAN"

FP="$(mktemp)"
trap 'rm -f "$FP"' EXIT

{
  echo "== registry"
  [ -f "$REGISTRY" ] && cat "$REGISTRY" || echo missing
  echo "== override"
  [ -f "$OVERRIDE" ] && cat "$OVERRIDE" || echo missing
} >> "$FP"

# 项目票面与 intake：只看比基线新的文件，避免每轮全量读票。
while IFS=$'\t' read -r slug path; do
  [ -n "$slug" ] && [ -n "$path" ] || continue
  if [ -d "$path/.scratch" ]; then
    changed="$(find "$path/.scratch" -type f -name '*.md' -newer "$BASE" -print -quit 2>/dev/null)"
    [ -n "$changed" ] && echo "changed:$slug" >> "$FP"
    while IFS= read -r f; do
      [ -n "$f" ] || continue
      [ -f "${f%.md}.ack" ] || echo "unacked:$slug:$(basename "$f")" >> "$FP"
    done < <(find "$path/.scratch" -type f -path '*/intake/*.md' 2>/dev/null | sort)
  else
    echo "missing:$slug" >> "$FP"
  fi
done < <(awk -F'|' '/^\|/ {
  slug=$2; path=$3
  gsub(/^[ \t]+|[ \t]+$/, "", slug); gsub(/^[ \t]+|[ \t]+$/, "", path)
  if (slug != "" && slug != "slug" && slug !~ /^-+$/) print slug "\t" path
}' "$REGISTRY" 2>/dev/null)

echo "== items" >> "$FP"
if command -v "$ORCA" >/dev/null 2>&1; then
  while IFS= read -r bot; do
    [ -n "$bot" ] || continue
    "$ORCA" bot item list --bot "$bot" --status needs-you --json 2>/dev/null \
      | jq -r --arg b "$bot" '[$b, ([.result.items[]? | "\(.number):\(.version)"] | sort | join(","))] | @tsv' 2>/dev/null \
      >> "$FP" || echo "$bot:unreadable" >> "$FP"
  done < <("$ORCA" bot list --json 2>/dev/null | jq -r '.result.bots[].name' 2>/dev/null)
  echo "== automations" >> "$FP"
  "$ORCA" automations list --json 2>/dev/null \
    | jq -r '.result.automations[]? | "\(.name):\(.enabled)"' 2>/dev/null | sort >> "$FP"
else
  echo "orca-missing" >> "$FP"
fi

if [ -f "$FP_FILE" ] && cmp -s "$FP" "$FP_FILE"; then
  exit 10
fi

cp "$FP" "$FP_FILE" 2>/dev/null || true
touch "$STAMP" 2>/dev/null || true
exit 0
