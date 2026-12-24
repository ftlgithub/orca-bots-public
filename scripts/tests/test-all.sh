#!/usr/bin/env bash
# 全量测试入口（scripts/tests/）：串行跑全部 scripts/tests/test-*.sh；另可选跑插件仓库全量入口。
#
# 串行是刻意的：scene / runtime 用例在并行负载下会抖动，收口用串行复跑。
# 每一套独立子进程，打印 PASS/FAIL 与通过数；任一失败 exit 1（失败项 = 发布阻断项）。
# test-acceptance.sh 是本入口的最后一环，且反向不调用本脚本；acme-plugin 全量
# 只跑一次（acceptance 收到 ACCEPTANCE_PLUGIN_SUITE_DONE=1，不重复跑）。
#
# 用法：
#   ./scripts/tests/test-all.sh
#   ./scripts/tests/test-all.sh 2>&1 | tail -25
#
# 环境变量：
#   PIPELINE_PLUGIN_DIR   acme-plugin 检出，默认 <repo>/../acme-plugin
#   其余（PROJECTS_VIEWER_DIR / PIPELINE_BIN / ACCEPTANCE_SKIP_MISSING_COPIES）
#   原样传给 test-acceptance.sh。
#
# 退出码：0 全过；1 有失败。
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"

# 默认按仓库的兄弟目录找 acme-plugin；linked worktree（如 Orca）退回主检出的兄弟目录。
main_checkout_root() {
  local common
  common="$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || return 1
  case "$common" in
    */.git) printf '%s' "${common%/.git}" ;;
    *) return 1 ;;
  esac
}
MAIN_ROOT="$(main_checkout_root || true)"
PLUGIN_DIR="${PIPELINE_PLUGIN_DIR:-$ROOT/../acme-plugin}"
if [ -n "$MAIN_ROOT" ] && [ ! -d "$PLUGIN_DIR" ] && [ -d "$MAIN_ROOT/../acme-plugin" ]; then
  PLUGIN_DIR="$MAIN_ROOT/../acme-plugin"
fi
export PIPELINE_PLUGIN_DIR="$PLUGIN_DIR"
LOG_DIR="$(mktemp -d "${TMPDIR:-/tmp}/orca-bots-test-all.XXXXXX")"
trap 'rm -rf "$LOG_DIR"' EXIT

SUITES_PASS=0
SUITES_FAIL=0
ITEMS_PASS=0
ITEMS_FAIL=0
FAILED_SUITES=""

result_of() { # log -> "N M"（N 通过，M 失败）；无汇总行时留空
  local log="$1" n m
  n="$(sed -nE 's/.*结果：([0-9]+) 通过，([0-9]+) 失败.*/\1/p' "$log" | tail -1)"
  m="$(sed -nE 's/.*结果：([0-9]+) 通过，([0-9]+) 失败.*/\2/p' "$log" | tail -1)"
  if [ -n "$n" ]; then printf '%s %s\n' "$n" "$m"; return 0; fi
  n="$(sed -nE 's/.*全部 ([0-9]+) 项通过.*/\1/p' "$log" | tail -1)"
  if [ -n "$n" ]; then printf '%s 0\n' "$n"; return 0; fi
  n="$(grep -E '^# pass [0-9]+' "$log" | awk '{s += $3} END {print s + 0}')"
  m="$(grep -E '^# fail [0-9]+' "$log" | awk '{s += $3} END {print s + 0}')"
  if [ -n "$n" ] && [ "${n:-0}" -gt 0 ]; then printf '%s %s\n' "$n" "$m"; return 0; fi
  return 1
}

run_suite() { # <label> <retry 0|1> <cmd...>
  local label="$1"
  local retry="$2"
  shift 2
  local log="$LOG_DIR/${label//\//_}.log"
  local rc=0
  printf '\n== %s\n' "$label"
  "$@" >"$log" 2>&1 || rc=$?
  local items first
  items="$(result_of "$log" || true)"
  if [ "$rc" -ne 0 ] && [ "$retry" = "1" ]; then
    first="$(grep -nE '^not ok |^# fail [1-9]' "$log" | head -3)"
    local retry_log="$LOG_DIR/${label//\//_}.retry.log"
    local rc2=0
    "$@" >"$retry_log" 2>&1 || rc2=$?
    if [ "$rc2" -eq 0 ]; then
      items="$(result_of "$retry_log" || true)"
      SUITES_PASS=$((SUITES_PASS + 1))
      if [ -n "$items" ]; then
        ITEMS_PASS=$((ITEMS_PASS + ${items% *}))
        ITEMS_FAIL=$((ITEMS_FAIL + ${items#* }))
      fi
      printf '  \033[32mPASS\033[0m %s（串行复跑通过；首次 rc=%s）\n' "$label" "$rc"
      printf '  \033[33mRETRY\033[0m 首次失败行：%s\n' "${first:-（无 not ok 行）}"
      return 0
    fi
    rc="$rc2"
    log="$retry_log"
    items="$(result_of "$log" || true)"
  fi
  if [ "$rc" -eq 0 ]; then
    SUITES_PASS=$((SUITES_PASS + 1))
    if [ -n "$items" ]; then
      ITEMS_PASS=$((ITEMS_PASS + ${items% *}))
      ITEMS_FAIL=$((ITEMS_FAIL + ${items#* }))
      printf '  \033[32mPASS\033[0m %s（%s 通过，%s 失败）\n' "$label" "${items% *}" "${items#* }"
    else
      printf '  \033[32mPASS\033[0m %s（exit 0）\n' "$label"
    fi
  else
    SUITES_FAIL=$((SUITES_FAIL + 1))
    FAILED_SUITES="$FAILED_SUITES
  - ${label}（rc=${rc}）"
    if [ -n "$items" ]; then
      ITEMS_PASS=$((ITEMS_PASS + ${items% *}))
      ITEMS_FAIL=$((ITEMS_FAIL + ${items#* }))
      printf '  \033[31mFAIL\033[0m %s（%s 通过，%s 失败，rc=%s）\n' "$label" "${items% *}" "${items#* }" "$rc"
    else
      printf '  \033[31mFAIL\033[0m %s（rc=%s）\n' "$label" "$rc"
    fi
    printf '  ---- 首个失败 ----\n'
    grep -nE '^not ok |^# fail [1-9]|^Error|error:' "$log" | head -10 | sed 's/^/  /'
    printf '  ---- tail -40 ----\n'
    tail -40 "$log" | sed 's/^/  /'
    printf '  ------------------\n'
  fi
}

# 可选插件仓库全量：检出存在才跑，不存在跳过（不阻断公开仓库测试）。
PLUGIN_SUITE_RAN=0
if [ -d "$PLUGIN_DIR" ] && [ -f "$PLUGIN_DIR/scripts/test.sh" ]; then
  run_suite 'acme-plugin/scripts/test.sh' 1 bash "$PLUGIN_DIR/scripts/test.sh"
  PLUGIN_SUITE_RAN=1
else
  printf '\n== acme-plugin/scripts/test.sh\n  \033[36mSKIP\033[0m 未找到可选插件检出 %s（可用 PIPELINE_PLUGIN_DIR 指定）\n' "$PLUGIN_DIR"
fi

# orca-bots 的 scripts/tests/test-*.sh（acceptance 放最后显式跑）。
for file in "$ROOT"/scripts/tests/test-*.sh; do
  [ -f "$file" ] || continue
  base="$(basename "$file")"
  [ "$base" = "test-acceptance.sh" ] && continue
  [ "$base" = "test-all.sh" ] && continue
  run_suite "$base" 0 bash "$file"
done

if [ -f "$ROOT/scripts/tests/test-acceptance.sh" ]; then
  if [ "$PLUGIN_SUITE_RAN" = 1 ]; then export ACCEPTANCE_PLUGIN_SUITE_DONE=1; else unset ACCEPTANCE_PLUGIN_SUITE_DONE; fi
  run_suite 'test-acceptance.sh' 0 bash "$ROOT/scripts/tests/test-acceptance.sh"
  unset ACCEPTANCE_PLUGIN_SUITE_DONE
else
  SUITES_FAIL=$((SUITES_FAIL + 1))
  FAILED_SUITES="$FAILED_SUITES
  - test-acceptance.sh（缺失）"
  printf '\n== test-acceptance.sh\n  \033[31mFAIL\033[0m 找不到 %s\n' "$ROOT/scripts/tests/test-acceptance.sh"
fi

printf '\n\033[1m结果：%d 套通过，%d 套失败（断言 %d 通过，%d 失败）\033[0m\n' \
  "$SUITES_PASS" "$SUITES_FAIL" "$ITEMS_PASS" "$ITEMS_FAIL"
if [ "$SUITES_FAIL" -gt 0 ]; then
  printf '\033[31m发布阻断：失败套件%s\n\033[0m' "$FAILED_SUITES"
  exit 1
fi
exit 0
