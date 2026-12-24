#!/usr/bin/env bash
# chief-precheck.sh 的自检：plan 缺失/过期、指纹去重、输入变化、--force。
#
# 用临时 portfolio + 临时注册表 + 桩 orca，不碰真实 ~/.orca。
#
# 用法：./scripts/tests/test-chief-precheck.sh
# 退出码：0 全过；1 有失败。
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
PRECHECK="$ROOT/scripts/chief-precheck.sh"
[ -f "$PRECHECK" ] || { echo "找不到 $PRECHECK" >&2; exit 2; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/chief-precheck-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0
FAILED_NAMES=""
CASE=""
D=""
RC=0
OUT=""

ok() { PASS=$((PASS + 1)); printf '  \033[32m✓\033[0m %s\n' "$1"; }
bad() {
  FAIL=$((FAIL + 1))
  FAILED_NAMES="$FAILED_NAMES
  - $CASE: $1${2:+（$2）}"
  printf '  \033[31m✗\033[0m %s\n' "$1"
  [ -n "${2:-}" ] && printf '      %s\n' "$2"
}
section() { printf '\n\033[1m%s\033[0m\n' "$1"; }

new_case() {
  CASE="$1"
  D="$WORK/$CASE"
  mkdir -p "$D/portfolio" "$D/bin" "$D/repo/.scratch/demo/issues"
  export PORTFOLIO_DIR="$D/portfolio"
  export ORCA_BOT_PROJECTS="$D/bot-projects.md"
  export ORCA_CLI="$D/bin/orca"
  export ITEMS_FILE="$D/items.txt"
  export AUTOS_FILE="$D/autos.txt"
  : > "$ITEMS_FILE"
  printf 'scanner:true\n' > "$AUTOS_FILE"
  printf '| slug | path | remote | default_branch |\n|---|---|---|---|\n| demo | %s | x | main |\n' "$D/repo" > "$ORCA_BOT_PROJECTS"
  cat > "$D/bin/orca" <<'STUB'
#!/usr/bin/env bash
case "$1 $2" in
  "bot list") echo '{"result":{"bots":[{"name":"spec-butler"}]}}' ;;
  "bot item")
    bot=""
    while [ $# -gt 0 ]; do [ "$1" = "--bot" ] && bot="$2"; shift; done
    printf '{"result":{"items":['
    first=1
    while IFS=: read -r n v; do
      [ -n "$n" ] || continue
      [ "$first" = 1 ] || printf ','
      first=0
      printf '{"number":%s,"version":%s,"status":"needs_you","title":"t%s"}' "$n" "$v" "$n"
    done < "$ITEMS_FILE"
    printf ']}}\n'
    ;;
  "automations list") printf '{"result":{"automations":['; first=1
    while IFS=: read -r name enabled; do
      [ -n "$name" ] || continue
      [ "$first" = 1 ] || printf ','
      first=0
      printf '{"name":"%s","enabled":%s}' "$name" "$enabled"
    done < "$AUTOS_FILE"
    printf ']}}\n'
    ;;
  *) echo '{"result":{}}' ;;
esac
STUB
  chmod +x "$D/bin/orca"
  rm -f "$PORTFOLIO_DIR/plan.md" "$PORTFOLIO_DIR/override.md"
}

write_plan() { # <expires_epoch>
  printf '# chief plan v1\n# expires_epoch: %s\n# global_dev_wip: 3\n\n| rank | slug | dev_wip | note |\n|---|---|---|---|\n| 1 | demo | 2 | t |\n' "$1" > "$PORTFOLIO_DIR/plan.md"
}

run_precheck() {
  RC=0
  OUT="$("$PRECHECK" "$@" 2>&1)" || RC=$?
}
expect_rc() {
  if [ "$RC" = "$1" ]; then ok "$2（rc=${RC}）"; else bad "$2" "期望 rc=$1 实际 rc=${RC}；输出：$(printf '%s' "$OUT" | tr '\n' '|')"; fi
}

fresh_epoch() { echo $(( $(date +%s) + 3600 )); }

printf 'chief-precheck.sh 自检（夹具 + 桩）\n'

section '1. plan 缺失或过期必须唤醒'
new_case 'no-plan'
run_precheck
expect_rc 0 'plan 缺失：exit 0'

new_case 'expired-plan'
write_plan 1
run_precheck
expect_rc 0 'plan 过期：exit 0'

section '2. 指纹去重'
new_case 'dedupe'
write_plan "$(fresh_epoch)"
run_precheck
expect_rc 0 '第一次运行：exit 0'
run_precheck
expect_rc 10 '无变化：exit 10'
run_precheck --force
expect_rc 0 '--force：exit 0'
run_precheck
expect_rc 10 '--force 不改变指纹：还是 10'

section '3. 输入变化会唤醒'
new_case 'registry-changed'
write_plan "$(fresh_epoch)"
run_precheck >/dev/null
printf '| other | /tmp/other | x | main |\n' >> "$ORCA_BOT_PROJECTS"
run_precheck
expect_rc 0 '注册表变化：exit 0'

new_case 'override-changed'
write_plan "$(fresh_epoch)"
run_precheck >/dev/null
printf 'hold demo\n' > "$PORTFOLIO_DIR/override.md"
run_precheck
expect_rc 0 'override 变化：exit 0'

new_case 'item-changed'
write_plan "$(fresh_epoch)"
run_precheck >/dev/null
printf '7:1\n' > "$ITEMS_FILE"
run_precheck
expect_rc 0 '新的 needs-you item：exit 0'

new_case 'ticket-changed'
write_plan "$(fresh_epoch)"
run_precheck >/dev/null
printf '# 01\n\n**Status:** ready-for-agent\n' > "$D/repo/.scratch/demo/issues/01-x.md"
touch -t 203001010000 "$D/repo/.scratch/demo/issues/01-x.md"
run_precheck
expect_rc 0 '新票文件：exit 0'

new_case 'intake-unacked'
write_plan "$(fresh_epoch)"
mkdir -p "$D/repo/.scratch/demo/intake"
printf -- '---\nproject: demo\n---\n# 需求\n' > "$D/repo/.scratch/demo/intake/20261214-0900-x.md"
touch -t 203001010000 "$D/repo/.scratch/demo/intake/20261214-0900-x.md"
run_precheck >/dev/null
printf 'claimed-by: spec-butler\n' > "$D/repo/.scratch/demo/intake/20261214-0900-x.ack"
touch -t 203001010001 "$D/repo/.scratch/demo/intake/20261214-0900-x.ack"
run_precheck
expect_rc 0 'intake 被确认：exit 0'

new_case 'automation-disabled'
write_plan "$(fresh_epoch)"
run_precheck >/dev/null
printf 'scanner:false\n' > "$AUTOS_FILE"
run_precheck
expect_rc 0 '扫描器被禁用：exit 0'

printf '\n\033[1m结果：%d 通过，%d 失败\033[0m\n' "$PASS" "$FAIL"
if [ "$FAIL" -gt 0 ]; then
  printf '%s\n' "$FAILED_NAMES"
  exit 1
fi
