#!/usr/bin/env bash
# report-check.sh [file|-]
#
# 校验 worker 完成回报 body 里的核心字段（item 63；item 108 改为 tdd；item 128 收窄）。
# 收口只要求（也是唯一落票的核心字段）：
#   tdd:          <按票面 **测试 seam:** 的红→绿证据/跳过原因；纯 n/a 票写 n/a>
#   design-delta: <逐项 通过/偏差/未覆盖…；Design 为 n/a 时写 n/a>
# `tests:` 摘要可选；status/branch/mr/acceptance/risks/questions 仍可出现在回报 body 里
# （status 供分类），但不要求、也不原样落票。
#
# 从参数文件（默认 stdin）读取，逐行找 `field:` 前缀；值为空、或仍是 `<...>` 占位、
# 或字段整行缺失 → 不合格。
#
# 退出码：0 = 两字段齐全且非空；1 = 有不合格字段（stdout 每行 `missing: <字段>` 或
# `empty: <字段>`，供票面交接直接抄）；2 = 用法错误（读不到文件 / 无输入）。
set -uo pipefail

SRC="${1:--}"
if [ "$SRC" = "-" ]; then
  BODY="$(cat 2>/dev/null || true)"
elif [ -f "$SRC" ]; then
  BODY="$(cat "$SRC")"
else
  echo "usage: report-check.sh [file|-]（读不到 ${SRC}）" >&2
  exit 2
fi
if [ -z "$BODY" ]; then
  echo "usage: report-check.sh [file|-]（没有输入）" >&2
  exit 2
fi

rc=0
check_field() { # <字段名>
  local name="$1" value
  value="$(printf '%s\n' "$BODY" | sed -n "s/^${name}:[[:space:]]*//p" | head -n 1)"
  if ! printf '%s\n' "$BODY" | grep -qE "^${name}:"; then
    echo "missing: ${name}"
    rc=1
    return
  fi
  case "$value" in
    '' | '<'*'>'*)
      echo "empty: ${name}"
      rc=1
      ;;
  esac
}
check_field tdd
check_field design-delta

# 收口分类校验（item 87）：按 body 的 status: 行路由；只有 done|succeeded 可收口。
# report-classify.sh 在仓内 ../scripts/ 或运行时 ~/.orca/bin/；缺则 fail-closed。
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)"
CLASSIFIER="${REPORT_CLASSIFY_BIN:-}"
if [ -z "$CLASSIFIER" ]; then
  for candidate in "$SCRIPT_DIR/../../scripts/report-classify.sh" "$SCRIPT_DIR/report-classify.sh" "${ORCA_BIN_DIR:-$HOME/.orca/bin}/report-classify.sh"; do
    if [ -f "$candidate" ]; then CLASSIFIER="$candidate"; break; fi
  done
fi
if [ -z "$CLASSIFIER" ] || [ ! -f "$CLASSIFIER" ]; then
  echo "missing: report-classify.sh（无法做收口分类校验）"
  exit 1
fi
CLASS_OUT="$(printf '%s\n' "$BODY" | "$CLASSIFIER" - 2>&1)"
CLASS_RC=$?
CLASS_ROUTE="$(printf '%s\n' "$CLASS_OUT" | sed -n 's/^route=//p' | head -n 1)"
if [ "$CLASS_RC" -ne 0 ] || [ "$CLASS_ROUTE" != "close" ]; then
  printf '%s\n' "$CLASS_OUT" | sed 's/^/classify: /'
  echo "reject: body status 不是 done|succeeded（依据 report-classify.sh 路由处理；done 才可收口）"
  rc=1
fi
exit "$rc"
