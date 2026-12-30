#!/usr/bin/env bash
# test-acceptance.sh §5 的夹具自检：兄弟仓解析（sibling_dir）+ 四状态输出与退出码。
#   - 未检出（环境未同步）：公开可选语义 note + 跳过，rc=0，不误报漂移；
#   - 已检出但副本缺失 / sha 漂移：按副本漂移失败 rc=1，给 cp 命令，且不跳过另一份文件比较；
#   - 已检出且一致：ok + sha note，rc=0；
#   - 主检出 / linked worktree / detached worktree 三种 cwd 解析一致。
# 全程在临时目录里跑：临时仓库副本 + 临时兄弟仓 + 临时 HOME，不碰真实兄弟仓与生产 ~/.orca。
#
# 用法：./scripts/tests/test-acceptance-siblings.sh
# 退出码：0 全过；1 有失败。
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/acceptance-siblings-test.XXXXXX")"
WORK="$(cd "$WORK" && pwd -P)"
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0
FAILED_NAMES=""
CASE=""
OUTF="$WORK/out.txt"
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
new_case() { CASE="$1"; printf '\n--- %s ---\n' "$1"; }

# --- 临时仓库副本（带当前工作区改动，独立 commit 后供 linked/detached worktree 使用）---
TREPO="$WORK/github/orca-bots-public"
mkdir -p "$TREPO"
( cd "$ROOT" && git ls-files -z | tar --null -T - -cf - ) | tar -xf - -C "$TREPO"
git -C "$TREPO" init -q -b main
git -C "$TREPO" config user.email acceptance-siblings@example.invalid
git -C "$TREPO" config user.name acceptance-siblings
git -C "$TREPO" config commit.gpgsign false
git -C "$TREPO" add -A
git -C "$TREPO" commit -qm 'fixture snapshot'
if [ ! -x "$TREPO/scripts/tests/test-acceptance.sh" ]; then
  chmod +x "$TREPO/scripts/tests/test-acceptance.sh" 2>/dev/null || true
fi
PLUGIN="$WORK/github/acme-plugin"
VIEWER="$WORK/gitlab/acme-api"
ACME_LIB="$WORK/ai-model/acme-lib"
FIX_HOME="$WORK/home"
mkdir -p "$FIX_HOME"

# 临时 pipeline CLI 桩：只让 §6 文档命令通过，不读写生产 ~/.orca。
make_pipeline_stub() {
  local plugin="$1"
  mkdir -p "$plugin/bin" "$plugin/.scratch/runtime-effective"
  cat > "$plugin/bin/pipeline" <<'PIPE'
#!/usr/bin/env bash
sub="${1:-}"
[ "$#" -gt 0 ] && shift
for a in "$@"; do
  [ "$a" = "--help" ] && exit 0
done
args=("$@")
project=""
effective=0
json=0
i=0
while [ "$i" -lt "${#args[@]}" ]; do
  case "${args[$i]}" in
    --project) i=$((i + 1)); project="${args[$i]:-}" ;;
    --effective) effective=1 ;;
    --json) json=1 ;;
  esac
  i=$((i + 1))
done
if [ "$sub" = "show" ] && [ "$effective" = "1" ] && [ "$json" = "1" ]; then
  exit 2
fi
if [ "$sub" = "init" ]; then
  target="${project:-$PWD}"
  mkdir -p "$target"
  : > "$target/pipeline.yaml"
  exit 0
fi
exit 0
PIPE
  chmod +x "$plugin/bin/pipeline"
  printf '# fixture spec\n\n`pipeline show --project <acme-api>`\n' > "$plugin/.scratch/runtime-effective/spec.md"
  printf '# fixture runbook\n\n`pipeline validate --project <acme-api>`\n' > "$plugin/.scratch/runtime-effective/runbook.md"
}

make_copy_repo() { # <dir>
  local dir="$1"
  mkdir -p "$dir/scripts"
  cp "$TREPO/scripts/ticket.sh" "$dir/scripts/ticket.sh"
  cp "$TREPO/scripts/predicates.sh" "$dir/scripts/predicates.sh"
}

make_plugin_repo() {
  make_copy_repo "$PLUGIN"
  make_pipeline_stub "$PLUGIN"
}

reset_all_siblings() {
  rm -rf "$PLUGIN" "$VIEWER" "$ACME_LIB"
  make_plugin_repo
  make_copy_repo "$VIEWER"
  make_copy_repo "$ACME_LIB"
}

remove_all_siblings() {
  rm -rf "$PLUGIN" "$VIEWER" "$ACME_LIB"
}

run_acceptance() { # <cwd> [VAR=val ...]
  local cwd="$1"
  shift
  ( cd "$cwd" && env -u PIPELINE_PLUGIN_DIR -u PROJECTS_VIEWER_DIR -u NANOBOT_DIR \
      -u ACCEPTANCE_SKIP_MISSING_COPIES -u PIPELINE_BIN -u ACCEPTANCE_PLUGIN_SUITE_DONE \
      HOME="$FIX_HOME" ACCEPTANCE_PLUGIN_SUITE_DONE=1 "$@" \
      bash "$cwd/scripts/tests/test-acceptance.sh" ) >"$OUTF" 2>&1
  RC=$?
}

has_out() { grep -Fq -- "$1" "$OUTF"; }
has_not_out() { ! grep -Fq -- "$1" "$OUTF"; }
tail_out() { tail -20 "$OUTF" | tr '\n' '|'; }

expect_rc() { if [ "$RC" = "$1" ]; then ok "$2（rc=${RC}）"; else bad "$2" "期望 rc=$1 实际 rc=${RC}；out=$(tail_out)"; fi; }
expect_out() { if has_out "$1"; then ok "$2"; else bad "$2" "输出缺少：$1"; fi; }
expect_not_out() { if has_not_out "$1"; then ok "$2"; else bad "$2" "输出不应出现：$1"; fi; }

section '1. 已检出且一致：主检出 / linked worktree / detached worktree'
new_case 'consistent-main'
reset_all_siblings
run_acceptance "$TREPO"
expect_rc 0 '主检出全链路通过'
expect_out '四份 ticket.sh sha256 一致' 'ticket.sh 一致 ok'
expect_out "ticket.sh 四份 sha256 一致：" 'ticket.sh 输出 sha note'
expect_out '四份 predicates.sh sha256 一致（共享 predicate 单一源）' 'predicates.sh 一致 ok'
expect_out 'predicates.sh 四份 sha256 一致：' 'predicates.sh 输出 sha note'
expect_not_out '副本漂移' '一致时无漂移'
expect_not_out '兄弟仓未检出' '一致时无未检出提示'

new_case 'consistent-linked-worktree'
LINKED="$WORK/wt/linked"
git -C "$TREPO" worktree add -q -b fixture-linked "$LINKED" HEAD
run_acceptance "$LINKED"
expect_rc 0 'linked worktree 全链路通过'
expect_out '四份 ticket.sh sha256 一致' 'linked worktree 解析到主检出兄弟仓（ticket.sh）'
expect_out '四份 predicates.sh sha256 一致（共享 predicate 单一源）' 'linked worktree 解析到主检出兄弟仓（predicates.sh）'
expect_not_out '兄弟仓未检出' 'linked worktree 不误报未检出'
expect_not_out '副本漂移' 'linked worktree 不误报漂移'

new_case 'consistent-detached-worktree'
DETACHED="$WORK/wt/detached"
git -C "$TREPO" worktree add -q --detach "$DETACHED" HEAD
run_acceptance "$DETACHED"
expect_rc 0 'detached worktree 全链路通过'
expect_out '四份 ticket.sh sha256 一致' 'detached worktree 解析到主检出兄弟仓（ticket.sh）'
expect_out '四份 predicates.sh sha256 一致（共享 predicate 单一源）' 'detached worktree 解析到主检出兄弟仓（predicates.sh）'
expect_not_out '兄弟仓未检出' 'detached worktree 不误报未检出'
expect_not_out '副本漂移' 'detached worktree 不误报漂移'

new_case 'explicit-env-priority'
# 默认兄弟仓里的 acme-lib 副本被改坏；显式 NANOBOT_DIR 指向一致副本，应优先且不报漂移。
printf '\n# drift\n' >> "$ACME_LIB/scripts/ticket.sh"
ALT_LIB="$WORK/alt/acme-lib"
make_copy_repo "$ALT_LIB"
run_acceptance "$TREPO" NANOBOT_DIR="$ALT_LIB"
expect_rc 0 '显式 NANOBOT_DIR 覆盖默认兄弟仓'
expect_not_out '副本漂移' '显式 env 指向一致副本时不报默认副本漂移'
MISSING_ALT="$WORK/alt/missing-lib"
reset_all_siblings
run_acceptance "$TREPO" NANOBOT_DIR="$MISSING_ALT"
expect_rc 0 '显式 NANOBOT_DIR 指向未检出目录仍按可选跳过'
expect_out "$MISSING_ALT" '输出显示使用显式 env 路径'
expect_out 'NANOBOT_DIR=<本机检出>' '显式未检出同样给 env 命令'

section '2. 兄弟仓未检出（环境未同步）：公开可选语义 note + 跳过'
new_case 'uncheckout-main'
remove_all_siblings
run_acceptance "$TREPO"
expect_rc 0 '未检出兄弟仓时主检出仍 rc=0（公开可选语义）'
expect_out '兄弟仓未检出（环境未同步' '未检出单独报环境未同步'
expect_out 'PIPELINE_PLUGIN_DIR=<本机检出>' '给出 PIPELINE_PLUGIN_DIR 下一条命令'
expect_out 'PROJECTS_VIEWER_DIR=<本机检出>' '给出 PROJECTS_VIEWER_DIR 下一条命令'
expect_out 'NANOBOT_DIR=<本机检出>' '给出 NANOBOT_DIR 下一条命令'
expect_out '三个兄弟仓检出（可选检出未检出，已跳过）' '输出跳过 ok'
expect_out 'ticket.sh：已检出副本与源一致；有兄弟仓未检出' 'ticket.sh note 说明未误报漂移'
expect_out 'predicates.sh：已检出副本与源一致；有兄弟仓未检出' 'predicates.sh note 说明未误报漂移'
expect_not_out '副本漂移' '未检出不算副本漂移'

new_case 'uncheckout-skip-env'
run_acceptance "$TREPO" ACCEPTANCE_SKIP_MISSING_COPIES=1
expect_rc 0 'ACCEPTANCE_SKIP_MISSING_COPIES=1 仍 rc=0'
expect_out 'ACCEPTANCE_SKIP_MISSING_COPIES=1 降级为备注' '设环境变量时同样降级为 note'
expect_not_out '副本漂移' '跳过开关下无漂移误报'

new_case 'uncheckout-linked-worktree'
run_acceptance "$LINKED"
expect_rc 0 'linked worktree 未检出兄弟仓仍 rc=0'
expect_out '兄弟仓未检出（环境未同步' 'linked worktree 同样报未检出'
expect_not_out '副本漂移' 'linked worktree 无漂移误报'

section '3. 已检出但副本缺失：按副本漂移失败并给 cp 命令，不跳过另一份比较'
new_case 'missing-copy'
reset_all_siblings
rm -f "$VIEWER/scripts/ticket.sh"
run_acceptance "$TREPO"
expect_rc 1 'acme-api 缺 ticket.sh 副本 → 整体 rc=1'
expect_out '副本漂移（真不一致，以 orca-bots 源为准）' '副本缺失归入副本漂移'
expect_out 'acme-api  （副本缺失）' '表格标明副本缺失仓库'
expect_out "cp \"$TREPO/scripts/ticket.sh\" \"$VIEWER/scripts/ticket.sh\"" '给出按源 cp 命令'
expect_out '四份 predicates.sh sha256 一致（共享 predicate 单一源）' 'ticket.sh 缺失不跳过 predicates.sh 比较'
expect_out 'predicates.sh 四份 sha256 一致：' 'predicates.sh 仍输出 sha note'

new_case 'missing-copy-skip-env-not-swallow-drift'
run_acceptance "$TREPO" ACCEPTANCE_SKIP_MISSING_COPIES=1
expect_rc 1 'ACCEPTANCE_SKIP_MISSING_COPIES=1 不吞掉已检出副本缺失'
expect_out 'acme-api  （副本缺失）' '跳过开关下仍列出缺失副本'
expect_out '四份 predicates.sh sha256 一致（共享 predicate 单一源）' '跳过开关下另一份仍比较'

section '4. 已检出副本 sha 漂移：ticket.sh / predicates.sh 独立断言'
new_case 'drift-ticket-only'
reset_all_siblings
printf '\n# drift\n' >> "$VIEWER/scripts/ticket.sh"
run_acceptance "$TREPO"
expect_rc 1 'ticket.sh 漂移 → 整体 rc=1'
expect_out '副本漂移（真不一致，以 orca-bots 源为准）' '报副本漂移'
expect_out "$TREPO/scripts/ticket.sh" '表格含 orca-bots 路径与源'
expect_out "$PLUGIN/scripts/ticket.sh" '表格含 acme-plugin 路径'
expect_out "$VIEWER/scripts/ticket.sh" '表格含 acme-api 路径（漂移）'
expect_out "$ACME_LIB/scripts/ticket.sh" '表格含 acme-lib 路径'
expect_out "cp \"$TREPO/scripts/ticket.sh\" \"$VIEWER/scripts/ticket.sh\"    # acme-api：sha 不一致" '给 acme-api 的 cp 命令'
expect_out '四份 predicates.sh sha256 一致（共享 predicate 单一源）' 'ticket.sh 漂移时 predicates.sh 仍独立通过'
expect_out 'predicates.sh 四份 sha256 一致：' 'predicates.sh 独立输出 sha note'

new_case 'drift-predicates-only'
reset_all_siblings
printf '\n# drift\n' >> "$ACME_LIB/scripts/predicates.sh"
run_acceptance "$TREPO"
expect_rc 1 'predicates.sh 漂移 → 整体 rc=1'
expect_out '副本漂移（真不一致，以 orca-bots 源为准）' '报副本漂移'
expect_out "cp \"$TREPO/scripts/predicates.sh\" \"$ACME_LIB/scripts/predicates.sh\"    # acme-lib：sha 不一致" '给 acme-lib 的 cp 命令'
expect_out '四份 ticket.sh sha256 一致' 'predicates.sh 漂移时 ticket.sh 仍独立通过'
expect_out 'ticket.sh 四份 sha256 一致：' 'ticket.sh 独立输出 sha note'

section '5. 部分未检出但已检出副本一致 / 部分未检出但真漂移'
new_case 'partial-uncheckout-consistent'
reset_all_siblings
rm -rf "$ACME_LIB"
run_acceptance "$TREPO"
expect_rc 0 '部分兄弟仓未检出且已检出副本一致 → rc=0'
expect_out '兄弟仓未检出（环境未同步' '报未检出'
expect_out 'NANOBOT_DIR=<本机检出>' '给未检出兄弟仓的 env 命令'
expect_out 'ticket.sh：已检出副本与源一致；有兄弟仓未检出' 'ticket.sh 不误报漂移'
expect_out 'predicates.sh：已检出副本与源一致；有兄弟仓未检出' 'predicates.sh 不误报漂移'
expect_not_out '副本漂移' '部分未检出不算漂移'

new_case 'partial-uncheckout-with-drift'
reset_all_siblings
rm -rf "$ACME_LIB"
printf '\n# drift\n' >> "$PLUGIN/scripts/predicates.sh"
run_acceptance "$TREPO"
expect_rc 1 '部分未检出但已检出副本漂移 → 整体 rc=1'
expect_out 'acme-lib：兄弟仓未检出（环境未同步）' '未检出仍单独说明'
expect_out "cp \"$TREPO/scripts/predicates.sh\" \"$PLUGIN/scripts/predicates.sh\"    # acme-plugin：sha 不一致" '未检出不跳过其它已检出副本的漂移与 cp 命令'

printf '\n\033[1m结果：%d 通过，%d 失败\033[0m\n' "$PASS" "$FAIL"
if [ "$FAIL" -gt 0 ]; then
  printf '%s\n' "$FAILED_NAMES"
  exit 1
fi
