#!/usr/bin/env bash
# report-classify.sh [file|-]
#
# 按 worker 回报正文的 `status:` 行分类（不按信封类型；question 信封里的 status: done 仍走 done）。
# 纯脚本、无模型；输出 key=val（每行一项）：
#   class=done|question|blocked|failed|unknown
#   route=close|question|escalate|reject
#   reply=forbidden|allowed
#   reason=status: <值>
# 路由：done|succeeded → close（禁止 reply）；question → question（查/问人）；
#       blocked|failed → escalate（升级）；缺失/未知 → reject（拒绝收口并提示）。
#
# 退出码：0 = 识别到有效 status；1 = status 缺失/未知（reject）；2 = 用法/无输入。
set -uo pipefail

SRC="${1:--}"
if [ "$SRC" = "-" ]; then
  BODY="$(cat 2>/dev/null || true)"
elif [ -f "$SRC" ]; then
  BODY="$(cat "$SRC")"
else
  echo "usage: report-classify.sh [file|-]（读不到 ${SRC}）" >&2
  exit 2
fi
BODY="$(printf '%s' "$BODY" | tr -d '\r')"
if [ -z "$BODY" ]; then
  echo "usage: report-classify.sh [file|-]（没有输入）" >&2
  exit 2
fi

STATUS_LINE="$(printf '%s\n' "$BODY" | grep -m1 -E '^[[:space:]]*status[[:space:]]*:' || true)"
word=""
if [ -n "$STATUS_LINE" ]; then
  raw="${STATUS_LINE#*:}"
  raw="$(printf '%s' "$raw" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
  word="$(printf '%s' "$raw" | tr '[:upper:]' '[:lower:]' | sed -E 's/[[:space:]]*(—|–|-|（|\(|,|;|:|\.).*$//; s/[[:space:]]+$//')"
fi

class="unknown"
route="reject"
reply="forbidden"
rc=1
reason="status 行缺失"
if [ -n "$STATUS_LINE" ]; then
  case "$word" in
    done | succeeded)
      class="done"; route="close"; reply="forbidden"; rc=0
      reason="status: ${word}"
      ;;
    question)
      class="question"; route="question"; reply="allowed"; rc=0
      reason="status: ${word}"
      ;;
    blocked)
      class="blocked"; route="escalate"; reply="allowed"; rc=0
      reason="status: ${word}"
      ;;
    failed)
      class="failed"; route="escalate"; reply="allowed"; rc=0
      reason="status: ${word}"
      ;;
    *)
      class="unknown"; route="reject"; reply="forbidden"; rc=1
      reason="无法识别的 status: ${word:-<空>}"
      ;;
  esac
fi

printf 'class=%s\nroute=%s\nreply=%s\nreason=%s\n' "$class" "$route" "$reply" "$reason"
if [ "$rc" -ne 0 ]; then
  echo "拒绝收口：${reason}（只有 status: done|succeeded 才可走收口；question 查/问人；blocked/failed 升级）" >&2
fi
exit "$rc"
