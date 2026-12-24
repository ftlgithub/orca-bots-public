#!/usr/bin/env bash
# 校验 assets/bots/ 下的 Bot 图标：命名、格式、正方形、边长。
#
# 用法：
#   ./scripts/check-bot-icons.sh
#
# 退出码：0 = 五个运行中 Bot 全部合格；1 = 有缺失或不合格。
# architect-butler 是规划中角色，缺失只提示，不影响退出码。
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
DIR="$ROOT/assets/bots"

REQUIRED="spec-butler dev-butler review-butler qa-butler merge-butler"
OPTIONAL="architect-butler"
MIN_PX=512

if [ ! -d "$DIR" ]; then
  echo "缺少目录: $DIR" >&2
  exit 1
fi

ok=0
bad=0
missing=0

find_icon() {
  local bot_id="$1"
  local ext
  for ext in png jpg jpeg svg; do
    if [ -f "$DIR/$bot_id.$ext" ]; then
      printf '%s\n' "$DIR/$bot_id.$ext"
      return 0
    fi
  done
  return 1
}

check_one() {
  local bot_id="$1"
  local required="$2"
  local path
  local ext
  local w
  local h

  if ! path=$(find_icon "$bot_id"); then
    if [ "$required" = "1" ]; then
      echo "✗ ${bot_id}: 缺少 ${bot_id}.png 或 ${bot_id}.svg"
      missing=$((missing + 1))
    else
      echo "· ${bot_id}: 未提供（规划中，可选）"
    fi
    return 0
  fi

  ext="${path##*.}"
  if [ "$ext" = "svg" ]; then
    if grep -qi 'viewBox' "$path"; then
      echo "✓ ${bot_id}: SVG 已就位（尺寸由 viewBox 决定，未校验）"
      ok=$((ok + 1))
    else
      echo "✗ ${bot_id}: SVG 缺少 viewBox"
      bad=$((bad + 1))
    fi
    return 0
  fi

  w=$(sips -g pixelWidth "$path" 2>/dev/null | awk '/pixelWidth/{print $2}')
  h=$(sips -g pixelHeight "$path" 2>/dev/null | awk '/pixelHeight/{print $2}')

  if [ -z "${w:-}" ] || [ -z "${h:-}" ]; then
    echo "✗ ${bot_id}: 读不出尺寸，文件可能损坏"
    bad=$((bad + 1))
    return 0
  fi
  if [ "$w" -ne "$h" ]; then
    echo "✗ ${bot_id}: 不是正方形（${w}x${h}）"
    bad=$((bad + 1))
    return 0
  fi
  if [ "$w" -lt "$MIN_PX" ]; then
    echo "✗ ${bot_id}: 边长 ${w}px，小于 ${MIN_PX}px"
    bad=$((bad + 1))
    return 0
  fi

  echo "✓ ${bot_id}: ${w}x${h} $(printf '%s' "$ext" | tr 'a-z' 'A-Z')"
  ok=$((ok + 1))
}

for bot_id in $REQUIRED; do
  check_one "$bot_id" 1
done
for bot_id in $OPTIONAL; do
  check_one "$bot_id" 0
done

echo
echo "汇总: 合格 ${ok} / 不合格 ${bad} / 缺失 ${missing}"

if [ "$bad" -gt 0 ] || [ "$missing" -gt 0 ]; then
  exit 1
fi
