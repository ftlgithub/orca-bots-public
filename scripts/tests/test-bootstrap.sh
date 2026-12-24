#!/usr/bin/env bash
# bootstrap.sh 的自检：临时 HOME + 桩 orca / preflight / sync-runtime / install-skills /
# init-global / runtime-health / test-all，验证 help、dry-run 计划、完整流程调用顺序、
# preflight 失败中止、Bot 尚未全部创建时的等待/报错、各步骤失败传播、--demo、--with-tests。
#
# 不碰真实 Orca、真实 ~/.orca、真实 automation / launchd / 进程。
#
# 用法：./scripts/tests/test-bootstrap.sh
# 退出码：0 全过；1 有失败。
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
BOOT="$ROOT/scripts/bootstrap.sh"
[ -f "$BOOT" ] || { echo "找不到 $BOOT" >&2; exit 2; }
. "$ROOT/scripts/model-config.env"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/bootstrap-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0
FAILED_NAMES=""
CASE=""
OUT=""
RC=0

ok() { PASS=$((PASS + 1)); printf '  \033[32m✓\033[0m %s\n' "$1"; }
bad() {
  FAIL=$((FAIL + 1))
  FAILED_NAMES="$FAILED_NAMES
  - $CASE: $1${2:+（$2）}"
  printf '  \033[31m✗\033[0m %s\n' "$1"
  [ -n "${2:-}" ] && printf '      %s\n' "$2"
}
section() { printf '\n\033[1m%s\033[0m\n' "$1"; }
new_case() { CASE="$1"; printf '\n-- %s\n' "$1"; }
expect_out() { if printf '%s' "$OUT" | grep -Fq -- "$1"; then ok "$2"; else bad "$2" "输出里找不到：$1"; fi; }
expect_no_out() { if printf '%s' "$OUT" | grep -Fq -- "$1"; then bad "$2" "输出里不应出现：$1"; else ok "$2"; fi; }

# --- 临时环境 --------------------------------------------------------------
export HOME="$WORK/home"
export STUB_CALLS="$WORK/calls.log"
export STUB_BOTS="$WORK/bots.txt"
export STUB_AUTOS="$WORK/autos.json"
export ORCA_CMD="$WORK/bin/orca"
export BOOTSTRAP_PREFLIGHT_SH="$WORK/bin/preflight-stub"
export BOOTSTRAP_SYNC_RUNTIME_SH="$WORK/bin/sync-runtime-stub"
export BOOTSTRAP_INSTALL_SKILLS_SH="$WORK/bin/install-skills-stub"
export BOOTSTRAP_INIT_GLOBAL_SH="$WORK/bin/init-global-stub"
export BOOTSTRAP_RUNTIME_HEALTH_SH="$WORK/bin/runtime-health-stub"
export BOOTSTRAP_CREATE_DEMO_SH="$WORK/bin/create-demo-stub"
export BOOTSTRAP_INIT_PROJECT_SH="$WORK/bin/init-project-stub"
export BOOTSTRAP_TEST_ALL_SH="$WORK/bin/test-all-stub"
export BOOTSTRAP_POLL_INTERVAL=0
export BOOTSTRAP_WAIT_SECONDS=0
export MODEL_CONFIG="$ROOT/scripts/model-config.env"
mkdir -p "$HOME" "$WORK/bin"

reset_stub() { # [bots...]
  : > "$STUB_CALLS"
  : > "$STUB_BOTS"
  for b in "$@"; do printf '%s\n' "$b" >> "$STUB_BOTS"; done
  printf '%s\n' '{"ok":true,"result":{"automations":[]}}' > "$STUB_AUTOS"
  unset STUB_PREFLIGHT_RC STUB_SYNC_RC STUB_SYNC_CHECK_RC STUB_SKILLS_RC STUB_SKILLS_CHECK_RC
  unset STUB_GLOBAL_RC STUB_HEALTH_RC STUB_HEALTH_OUT STUB_TEST_RC STUB_CREATE_DEMO_RC STUB_INIT_PROJECT_RC
  unset STUB_AUTO_CREATE STUB_CREATE_FAIL_FOR
}

cat > "$WORK/bin/orca" <<'STUB'
#!/usr/bin/env bash
echo "orca $*" >> "$STUB_CALLS"
case "${1:-} ${2:-}" in
  "bot list")
    python3 - "$STUB_BOTS" <<'PY'
import json, sys
names = [l.strip() for l in open(sys.argv[1], encoding="utf-8") if l.strip()]
print(json.dumps({"ok": True, "result": {"bots": [{"name": n} for n in names]}}, ensure_ascii=False))
PY
    exit 0 ;;
  "bot create")
    name=""
    prev=""
    for a in "$@"; do
      if [ "$prev" = "--name" ]; then name="$a"; fi
      prev="$a"
    done
    if [ -n "${STUB_CREATE_FAIL_FOR:-}" ] && [ "$name" = "$STUB_CREATE_FAIL_FOR" ]; then
      echo "offer failed for $name" >&2
      exit 1
    fi
    if [ "${STUB_AUTO_CREATE:-1}" = "1" ] && [ -n "$name" ]; then
      printf '%s\n' "$name" >> "$STUB_BOTS"
    fi
    echo "offered $name"
    exit 0 ;;
  "automations list")
    cat "$STUB_AUTOS"
    exit 0 ;;
esac
echo "stub orca: unexpected args: $*" >&2
exit 9
STUB
chmod +x "$WORK/bin/orca"

make_stub() { # <path> <name> [rc-env]
  local path="$1" name="$2"
  cat > "$path" <<EOF
#!/usr/bin/env bash
echo "${name} \$*" >> "\$STUB_CALLS"
EOF
  chmod +x "$path"
}

cat > "$BOOTSTRAP_PREFLIGHT_SH" <<'STUB'
#!/usr/bin/env bash
echo "preflight $*" >> "$STUB_CALLS"
echo "结果：PASS 3，WARN 0，FAIL 0"
exit "${STUB_PREFLIGHT_RC:-0}"
STUB
chmod +x "$BOOTSTRAP_PREFLIGHT_SH"

cat > "$BOOTSTRAP_SYNC_RUNTIME_SH" <<'STUB'
#!/usr/bin/env bash
echo "sync-runtime $*" >> "$STUB_CALLS"
if [ "${1:-}" = "--check" ]; then
  exit "${STUB_SYNC_CHECK_RC:-0}"
fi
exit "${STUB_SYNC_RC:-0}"
STUB
chmod +x "$BOOTSTRAP_SYNC_RUNTIME_SH"

cat > "$BOOTSTRAP_INSTALL_SKILLS_SH" <<'STUB'
#!/usr/bin/env bash
echo "install-skills $*" >> "$STUB_CALLS"
if [ "${1:-}" = "--check" ]; then
  exit "${STUB_SKILLS_CHECK_RC:-0}"
fi
exit "${STUB_SKILLS_RC:-0}"
STUB
chmod +x "$BOOTSTRAP_INSTALL_SKILLS_SH"

cat > "$BOOTSTRAP_INIT_GLOBAL_SH" <<'STUB'
#!/usr/bin/env bash
echo "init-global $*" >> "$STUB_CALLS"
exit "${STUB_GLOBAL_RC:-0}"
STUB
chmod +x "$BOOTSTRAP_INIT_GLOBAL_SH"

cat > "$BOOTSTRAP_RUNTIME_HEALTH_SH" <<'STUB'
#!/usr/bin/env bash
echo "runtime-health $*" >> "$STUB_CALLS"
echo "${STUB_HEALTH_OUT:-models-check: result=ok drift=0 ok=0 unverifiable=8}"
exit "${STUB_HEALTH_RC:-0}"
STUB
chmod +x "$BOOTSTRAP_RUNTIME_HEALTH_SH"

cat > "$BOOTSTRAP_CREATE_DEMO_SH" <<'STUB'
#!/usr/bin/env bash
echo "create-demo $*" >> "$STUB_CALLS"
exit "${STUB_CREATE_DEMO_RC:-0}"
STUB
chmod +x "$BOOTSTRAP_CREATE_DEMO_SH"
cat > "$BOOTSTRAP_INIT_PROJECT_SH" <<'STUB'
#!/usr/bin/env bash
echo "init-project $*" >> "$STUB_CALLS"
exit "${STUB_INIT_PROJECT_RC:-0}"
STUB
chmod +x "$BOOTSTRAP_INIT_PROJECT_SH"
cat > "$BOOTSTRAP_TEST_ALL_SH" <<'STUB'
#!/usr/bin/env bash
echo "test-all $*" >> "$STUB_CALLS"
exit "${STUB_TEST_RC:-0}"
STUB
chmod +x "$BOOTSTRAP_TEST_ALL_SH"

run_boot() { OUT="$(bash "$BOOT" "$@" 2>&1)"; RC=$?; }
call_lines() { cat "$STUB_CALLS"; }
has_call() { grep -Fq -- "$1" "$STUB_CALLS"; }

ALL_BOTS="spec-butler dev-butler review-butler qa-butler merge-butler architect-butler chief-butler design-butler"

# ===========================================================================
section '1. help 与参数校验'
new_case 'help'
run_boot --help
[ "$RC" -eq 0 ] && ok '--help rc=0' || bad '--help rc=0' "rc=$RC"
expect_out '--dry-run' 'help 提到 --dry-run'
expect_out '--skip-global' 'help 提到 --skip-global'
expect_out '--demo' 'help 提到 --demo'

new_case '未知参数 / --wait 非法'
run_boot --nope
[ "$RC" -eq 2 ] && ok '未知参数 rc=2' || bad '未知参数 rc=2' "rc=$RC"
run_boot --wait abc
[ "$RC" -eq 2 ] && ok '--wait abc rc=2' || bad '--wait abc rc=2' "rc=$RC"

# ===========================================================================
section '2. --dry-run 计划（空环境，无副作用）'
new_case '空 Bot 列表的 dry-run'
reset_stub
run_boot --dry-run
[ "$RC" -eq 0 ] && ok 'dry-run rc=0' || bad 'dry-run rc=0' "rc=$RC"
expect_out 'dry-run' '输出标明 dry-run'
for b in $ALL_BOTS; do
  expect_out "会发出提议：orca bot create --offer --name ${b}" "计划列出缺失 Bot ${b}"
done
expect_out 'preflight' '计划提到 preflight'
expect_out 'sync-runtime' '计划提到 sync-runtime'
expect_out 'install-skills' '计划提到 install-skills'
expect_out 'init-global' '计划提到 init-global'
expect_out 'runtime-health --check' '计划提到 runtime-health --check'
expect_out 'automations list --json' '计划提到 automation 统计'
expect_no_out 'PASS 3' 'dry-run 未实际调用 preflight'
# 桩脚本的实际调用只应有 orca bot list（只读）
if grep -qv '^orca bot list' "$STUB_CALLS"; then
  bad 'dry-run 只做只读查询' "$(call_lines | tr '\n' ';')"
else
  ok 'dry-run 未调用任何变更命令（仅 orca bot list）'
fi
[ "$(wc -l < "$STUB_BOTS" | tr -d ' ')" = 0 ] && ok 'dry-run 未创建 Bot' || bad 'dry-run 未创建 Bot'
[ ! -e "$HOME/.orca" ] && ok 'dry-run 未创建 ~/.orca' || bad 'dry-run 未创建 ~/.orca'

new_case '8 个 Bot 已存在时的 dry-run'
reset_stub $ALL_BOTS
run_boot --dry-run
[ "$RC" -eq 0 ] && ok 'rc=0' || bad 'rc=0' "rc=$RC"
expect_out '已存在：spec-butler' '列出已存在 Bot'
expect_no_out '会发出提议' '不再列提议'

# ===========================================================================
section '3. 完整流程（全部步骤成功）'
new_case '从零创建 8 Bot → 同步 → 技能 → 全局 → 自检'
reset_stub
STUB_AUTO_CREATE=1 run_boot --wait 2
[ "$RC" -eq 0 ] && ok '完整流程 rc=0' || bad '完整流程 rc=0' "rc=$RC"
# 顺序：preflight → orca bot list → 8×(orca bot create) → sync-runtime → sync-runtime --check → ...
ORDER="$(printf '%s\n' "$(call_lines)")"
first="$(printf '%s\n' "$ORDER" | head -1)"
[ "$first" = "preflight " ] && ok '先跑 preflight' || bad '先跑 preflight' "第一行：$first"
[ "$(grep -c '^orca bot create --offer --name ' "$STUB_CALLS")" = 8 ] && ok '发出 8 张 Bot 提议卡片' || bad '发出 8 张 Bot 提议卡片' "$(grep -c '^orca bot create --offer' "$STUB_CALLS") 张"
for b in $ALL_BOTS; do
  has_call "orca bot create --offer --name ${b} " && ok "发出 ${b} 提议" || bad "发出 ${b} 提议"
done
has_call "--name dev-butler --purpose " && has_call "--model $DEV_BOT_MODEL" && ok 'dev-butler 提议带 purpose 与 DEV_BOT_MODEL' || bad 'dev-butler 提议带 purpose 与 DEV_BOT_MODEL'
has_call "--name architect-butler " && ok 'architect-butler 提议' || bad 'architect-butler 提议'
grep -F 'orca bot create' "$STUB_CALLS" | grep -F -- '--name architect-butler ' | grep -Fq -- "--effort $ARCHITECT_BOT_EFFORT" && ok 'architect 带 --effort' || bad 'architect 带 --effort'
grep -F 'orca bot create' "$STUB_CALLS" | grep -F -- '--name design-butler ' | grep -Fq -- "--model $DESIGN_BOT_MODEL" && ok 'design-butler 带 DESIGN_BOT_MODEL' || bad 'design-butler 带 DESIGN_BOT_MODEL'
grep -F 'orca bot create' "$STUB_CALLS" | grep -F -- '--name chief-butler ' | grep -Fq -- '--model' && bad 'chief 未指定 model（CHIEF_BOT_MODEL 为空）' || ok 'chief 未指定 model（CHIEF_BOT_MODEL 为空）'
[ "$(grep -c '^sync-runtime $' "$STUB_CALLS")" = 1 ] && ok '调用 sync-runtime 一次' || bad '调用 sync-runtime 一次'
has_call 'sync-runtime --check' && ok '调用 sync-runtime --check' || bad '调用 sync-runtime --check'
[ "$(grep -c '^install-skills $' "$STUB_CALLS")" = 1 ] && ok '调用 install-skills 一次' || bad '调用 install-skills 一次'
has_call 'install-skills --check' && ok '调用 install-skills --check' || bad '调用 install-skills --check'
[ "$(grep -c '^init-global' "$STUB_CALLS")" = 1 ] && ok '调用 init-global 一次' || bad '调用 init-global 一次'
has_call 'runtime-health --check' && ok '调用 runtime-health --check' || bad '调用 runtime-health --check'
has_call 'orca automations list --json' && ok '统计 automation 数量' || bad '统计 automation 数量'
expect_out '自动化' '输出摘要' 2>/dev/null || true
expect_out '引导完成' '输出完成提示'

new_case '期望步骤顺序'
expected="preflight |orca bot create|sync-runtime \$|sync-runtime --check|install-skills \$|install-skills --check|init-global \$|runtime-health --check|orca automations list"
python3 - "$STUB_CALLS" <<'PY' && ok '步骤顺序正确（preflight → bots → sync → skills → global → health → automations）' || bad '步骤顺序正确'
import re, sys
lines = [l.rstrip("\n") for l in open(sys.argv[1], encoding="utf-8")]
idx = []
for pat in [r"^preflight ", r"^orca bot create", r"^sync-runtime $", r"^sync-runtime --check",
            r"^install-skills $", r"^install-skills --check", r"^init-global ",
            r"^runtime-health --check", r"^orca automations list"]:
    found = next((i for i, l in enumerate(lines) if re.search(pat, l)), None)
    assert found is not None, "缺少步骤: " + pat
    idx.append(found)
assert idx == sorted(idx), idx
PY

# ===========================================================================
section '4. 失败路径'
new_case 'preflight FAIL 中止'
reset_stub
STUB_PREFLIGHT_RC=1 run_boot
[ "$RC" -eq 1 ] && ok 'preflight 失败 rc=1' || bad 'preflight 失败 rc=1' "rc=$RC"
expect_out 'preflight 有 FAIL' '提示 preflight FAIL'
grep -q '^orca bot create' "$STUB_CALLS" && bad 'preflight 失败后不创建 Bot' || ok 'preflight 失败后不创建 Bot'
grep -q '^sync-runtime' "$STUB_CALLS" && bad 'preflight 失败后不同步' || ok 'preflight 失败后不同步'

new_case '--skip-preflight 可跳过体检'
reset_stub
STUB_PREFLIGHT_RC=1 run_boot --skip-preflight --wait 1
[ "$RC" -eq 0 ] && ok '--skip-preflight rc=0' || bad '--skip-preflight rc=0' "rc=$RC"
grep -q '^preflight ' "$STUB_CALLS" && bad '未调用 preflight' || ok '未调用 preflight'

new_case 'Bot 未被确认（--no-wait）报错并给出缺失列表'
reset_stub
STUB_AUTO_CREATE=0 run_boot --no-wait
[ "$RC" -eq 1 ] && ok '未全部创建时 rc=1' || bad '未全部创建时 rc=1' "rc=$RC"
expect_out '还有 Bot 未创建' '提示还有 Bot 未创建'
expect_out 'spec-butler' '列出缺失 Bot'
grep -q '^sync-runtime' "$STUB_CALLS" && bad '缺 Bot 时不继续同步' || ok '缺 Bot 时不继续同步'

new_case '等待超时（wait=0 等价 --no-wait）'
reset_stub
STUB_AUTO_CREATE=0 run_boot --wait 0
[ "$RC" -eq 1 ] && ok '--wait 0 rc=1' || bad '--wait 0 rc=1' "rc=$RC"
expect_out '还有 Bot 未创建' '提示还有 Bot 未创建'

new_case '部分 Bot 存在于列表时只提议缺失的'
reset_stub spec-butler dev-butler
STUB_AUTO_CREATE=1 run_boot --wait 1
[ "$RC" -eq 0 ] && ok 'rc=0' || bad 'rc=0' "rc=$RC"
[ "$(grep -c '^orca bot create' "$STUB_CALLS")" = 6 ] && ok '只为缺失的 6 个 Bot 发提议' || bad '只为缺失的 6 个 Bot 发提议' "$(grep -c '^orca bot create' "$STUB_CALLS") 张"
grep -q -- '--name spec-butler ' "$STUB_CALLS" && bad '不为已有 spec-butler 发提议' || ok '不为已有 spec-butler 发提议'

new_case '某个 Bot 提议失败也继续其余并最终成功（若被创建）'
reset_stub
STUB_AUTO_CREATE=1 STUB_CREATE_FAIL_FOR=qa-butler run_boot --wait 1
[ "$RC" -eq 1 ] && ok 'qa 提议失败且未创建 → rc=1' || bad 'qa 提议失败且未创建 → rc=1' "rc=$RC"
expect_out '无法自动发出「qa-butler」的提议' '提示 qa-butler 提议失败'
expect_out '还有 Bot 未创建：qa-butler' '超时提示仍缺 qa-butler'

new_case 'sync-runtime 失败中止'
reset_stub $ALL_BOTS
STUB_SYNC_RC=1 run_boot
[ "$RC" -eq 1 ] && ok 'sync-runtime 失败 rc=1' || bad 'sync-runtime 失败 rc=1' "rc=$RC"
grep -q '^install-skills' "$STUB_CALLS" && bad 'sync 失败后不装技能' || ok 'sync 失败后不装技能'
grep -q '^init-global' "$STUB_CALLS" && bad 'sync 失败后不做全局初始化' || ok 'sync 失败后不做全局初始化'

new_case 'sync-runtime --check 失败中止'
reset_stub $ALL_BOTS
STUB_SYNC_CHECK_RC=1 run_boot
[ "$RC" -eq 1 ] && ok 'sync --check 失败 rc=1' || bad 'sync --check 失败 rc=1' "rc=$RC"
grep -q '^install-skills' "$STUB_CALLS" && bad 'sync --check 失败后不装技能' || ok 'sync --check 失败后不装技能'

new_case 'install-skills 失败中止'
reset_stub $ALL_BOTS
STUB_SKILLS_RC=1 run_boot
[ "$RC" -eq 1 ] && ok 'install-skills 失败 rc=1' || bad 'install-skills 失败 rc=1' "rc=$RC"
grep -q '^init-global' "$STUB_CALLS" && bad '技能失败后不做全局初始化' || ok '技能失败后不做全局初始化'

new_case 'init-global 失败中止'
reset_stub $ALL_BOTS
STUB_GLOBAL_RC=1 run_boot
[ "$RC" -eq 1 ] && ok 'init-global 失败 rc=1' || bad 'init-global 失败 rc=1' "rc=$RC"

# ===========================================================================
section '5. 可选开关：--skip-* / --demo / --with-tests / runtime-health'
new_case '全部 --skip 时只做自检'
reset_stub $ALL_BOTS
run_boot --skip-preflight --skip-bots --skip-runtime --skip-skills --skip-global
[ "$RC" -eq 0 ] && ok '全 skip rc=0' || bad '全 skip rc=0' "rc=$RC"
for pat in '^preflight ' '^orca bot create' '^sync-runtime ' '^install-skills ' '^init-global '; do
  grep -q "$pat" "$STUB_CALLS" && bad "全 skip 未调用 ${pat}" || ok "全 skip 未调用 ${pat}"
done

new_case '--draw-run 与 --demo 计划' 
reset_stub
run_boot --dry-run --demo /tmp/demo-placeholder
[ "$RC" -eq 0 ] && ok '--dry-run --demo rc=0' || bad '--dry-run --demo rc=0' "rc=$RC"
expect_out 'create-demo' '计划包含 create-demo'
expect_out 'init-project' '计划包含 init-project'

new_case '--demo 真实调用顺序'
reset_stub $ALL_BOTS
run_boot --demo "$WORK/demo"
[ "$RC" -eq 0 ] && ok '--demo rc=0' || bad '--demo rc=0' "rc=$RC"
has_call "create-demo $WORK/demo" && ok '创建 demo 项目' || bad '创建 demo 项目'
has_call "init-project demo $WORK/demo --watcher none" && ok '初始化 demo 项目' || bad '初始化 demo 项目'

new_case '--with-tests 调用 test-all'
reset_stub $ALL_BOTS
run_boot --with-tests
[ "$RC" -eq 0 ] && ok '--with-tests rc=0' || bad '--with-tests rc=0' "rc=$RC"
has_call 'test-all ' && ok '调用全量测试' || bad '调用全量测试'
reset_stub $ALL_BOTS
STUB_TEST_RC=1 run_boot --with-tests
[ "$RC" -eq 1 ] && ok 'test-all 失败 → rc=1' || bad 'test-all 失败 → rc=1' "rc=$RC"

new_case 'runtime-health drift 时自检失败但不可核只警告'
reset_stub $ALL_BOTS
STUB_HEALTH_RC=1 run_boot
[ "$RC" -eq 1 ] && ok 'health drift → rc=1' || bad 'health drift → rc=1' "rc=$RC"
expect_out '模型与 live 不一致' '提示 drift'
reset_stub $ALL_BOTS
STUB_HEALTH_RC=3 STUB_HEALTH_OUT='models-check: result=unverifiable drift=0 ok=0 unverifiable=8' run_boot
[ "$RC" -eq 0 ] && ok 'health unverifiable → 仅警告 rc=0' || bad 'health unverifiable → 仅警告 rc=0' "rc=$RC"
expect_out '部分不可核' '提示不可核'

new_case '--skip-global 时仍可完成'
reset_stub $ALL_BOTS
run_boot --skip-global
[ "$RC" -eq 0 ] && ok '--skip-global rc=0' || bad '--skip-global rc=0' "rc=$RC"
grep -q '^init-global' "$STUB_CALLS" && bad '--skip-global 不调用 init-global' || ok '--skip-global 不调用 init-global'

# ===========================================================================
echo
if [ "$FAIL" -eq 0 ]; then
  printf '\033[1;32m结果：%d 通过，0 失败\033[0m\n' "$PASS"
  exit 0
fi
printf '\033[1;31m结果：%d 通过，%d 失败\033[0m%s\n' "$PASS" "$FAIL" "$FAILED_NAMES"
exit 1
