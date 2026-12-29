#!/usr/bin/env bash
# scripts/predicates.sh 自检：dev 并发上限单一源。
#
# 覆盖：
#   - override `dev_wip <slug> <n>` 解析：同 slug 多行取最后一行、0 标记硬暂停、非法行整行忽略
#   - 有效上限三元组：override > plan > 默认（DEV_MAX_WORKERS，缺省 2）+ 来源 + 暂停标志
#   - 全局上限只认 override 的 global_dev_wip；没写 = 不封顶（不是 3）
#   - 活跃 worker 按 workspace 父目录名分桶；liveness=exited 不计；解析不出记 unknown
#   - worker-list 失败 / 坏 JSON / 非 UTF-8 返回 degraded；每项目 in-progress 票数作为降级近似
#   - 既有函数（默认容量 / 软满员 dev_wip=0 / dev_wip_blocks / global_wip）语义不变
#   - N2：被 $(...) 取值的函数 stdout 只有结果，诊断走 stderr
#
# 纯函数 + 临时 fixture；不读真实 ~/.orca/portfolio、不调 orca CLI。
#
# 用法：bash scripts/tests/test-predicates.sh
# 退出码：0 全过；1 有失败。
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
PREDICATES="${PREDICATES_SH:-$ROOT/scripts/predicates.sh}"
[ -f "$PREDICATES" ] || { echo "找不到 $PREDICATES" >&2; exit 2; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/predicates-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# 隔离：临时 HOME / PORTFOLIO_DIR / 注册表；本测试只用显式传入的 fixture 路径。
export HOME="$WORK/home"
export PORTFOLIO_DIR="$WORK/portfolio"
export ORCA_BOT_PROJECTS="$WORK/bot-projects.md"
mkdir -p "$HOME" "$PORTFOLIO_DIR"

PASS=0
FAIL=0
FAILED_NAMES=""
OUT=""
ERR=""
RC=0
section() { printf '\n\033[1m%s\033[0m\n' "$1"; }
ok() { PASS=$((PASS + 1)); printf '  \033[32m✓\033[0m %s\n' "$1"; }
bad() {
  FAIL=$((FAIL + 1))
  FAILED_NAMES="$FAILED_NAMES
  - $1${2:+（$2）}"
  printf '  \033[31m✗\033[0m %s\n' "$1"
  [ -n "${2:-}" ] && printf '      %s\n' "$2"
}
expect_eq() { # <label> <expected> <actual>
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "期望 [$2] 实得 [$3]"; fi
}
expect_rc() { # <label> <expected> <actual>
  if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "期望 rc=$2 实得 rc=$3"; fi
}
expect_nonempty() { # <label> <value>
  if [ -n "$2" ]; then ok "$1"; else bad "$1" '为空'; fi
}
run_capture() { # <cmd...> → OUT / ERR / RC
  OUT="$("$@" 2>"$WORK/.stderr")"
  RC=$?
  ERR="$(cat "$WORK/.stderr")"
}

# shellcheck disable=SC1090
. "$PREDICATES"

NOW=1700000000
TAB=$'\t'

case "$HOME" in
  "$WORK"/*) ok '测试 HOME 隔离到临时目录' ;;
  *) bad '测试 HOME 隔离到临时目录' "实得 $HOME" ;;
esac

# ---------------------------------------------------------------------------
section '1. 既有函数语义不变（默认容量 / 软满员 / dev_wip_blocks / global_wip）'
unset DEV_MAX_WORKERS
expect_eq 'predicate_default_dev_capacity 缺省 2' '2' "$(predicate_default_dev_capacity)"
expect_eq 'predicate_default_dev_capacity DEV_MAX_WORKERS=4' '4' "$(DEV_MAX_WORKERS=4 predicate_default_dev_capacity)"
expect_eq 'predicate_default_dev_capacity 非法值回落 2' '2' "$(DEV_MAX_WORKERS=abc predicate_default_dev_capacity)"

expect_eq 'effective_dev_wip 软满员 0 + inprog=0 → 默认 2' '2' "$(predicate_effective_dev_wip 0 0)"
expect_eq 'effective_dev_wip 软满员 0 + inprog=1 → 0' '0' "$(predicate_effective_dev_wip 0 1)"
expect_eq 'effective_dev_wip 合法值原样返回' '5' "$(predicate_effective_dev_wip 5 3)"
expect_eq 'effective_dev_wip 非法值走显式默认' '3' "$(predicate_effective_dev_wip abc 2 3)"
expect_eq 'effective_dev_wip 软满员 0 + inprog=0 走显式默认' '3' "$(predicate_effective_dev_wip 0 0 3)"

predicate_dev_wip_blocks 2 2; expect_eq 'dev_wip_blocks 2>=2 拦' '0' "$?"
predicate_dev_wip_blocks 2 1; expect_eq 'dev_wip_blocks 1<2 放' '1' "$?"
predicate_dev_wip_blocks 0 0; expect_eq 'dev_wip_blocks 软满员无 worker 放' '1' "$?"
predicate_dev_wip_blocks 0 1; expect_eq 'dev_wip_blocks 软满员有 worker 拦' '0' "$?"
predicate_dev_wip_blocks '' 1; expect_eq 'dev_wip_blocks 非法 wip + 1 worker 按默认 2 放行' '1' "$?"
predicate_dev_wip_blocks '' 3; expect_eq 'dev_wip_blocks 非法 wip + 3 worker 按默认 2 拦' '0' "$?"

expect_eq 'predicate_global_wip 缺省仍是 3（既有函数不动）' '3' "$(predicate_global_wip "$WORK/no-such-override.md")"
OLD_GW="$WORK/old-global.md"
printf 'global_dev_wip 2\nglobal_dev_wip 4\n' >"$OLD_GW"
expect_eq 'predicate_global_wip 旧口径保持首行命中' '2' "$(predicate_global_wip "$OLD_GW")"

# ---------------------------------------------------------------------------
section '2. override dev_wip <slug> <n> 解析'
OV="$WORK/override.md"
cat >"$OV" <<'EOF'
# 注释行
hold acme-plugin
first acme-plugin
dev_wip acme-api 1
dev_wip acme-plugin 2
dev_wip acme-api 3
dev_wip acme-api abc
dev_wip acme-api 1000
dev_wip acme-api -1
dev_wip acme-api +2
dev_wip acme-api 2.0
dev_wip acme-api
dev_wip
EOF
expect_eq '同 slug 多行取最后一行（后面的非法行整行忽略）' '3' "$(predicate_override_dev_wip "$OV" acme-api)"
expect_eq '其它 slug 不受影响' '2' "$(predicate_override_dev_wip "$OV" acme-plugin)"
predicate_override_dev_wip "$OV" nosuch >/dev/null 2>&1
expect_rc '无该 slug 行返回非零' '1' "$?"
predicate_override_dev_wip "$OV" '' >/dev/null 2>&1
expect_rc '空 slug 返回非零' '1' "$?"
predicate_override_dev_wip "$WORK/no-such-override.md" acme-api >/dev/null 2>&1
expect_rc 'override 文件缺失返回非零' '1' "$?"

OV_ZERO="$WORK/override-zero.md"
printf 'dev_wip acme-api 0\n' >"$OV_ZERO"
expect_eq 'dev_wip <slug> 0 解析为 0' '0' "$(predicate_override_dev_wip "$OV_ZERO" acme-api)"

OV_BAD="$WORK/override-bad.md"
cat >"$OV_BAD" <<'EOF'
dev_wip acme-api abc
dev_wip acme-api 1000
dev_wip acme-api -1
dev_wip acme-api
dev_wip 3
EOF
predicate_override_dev_wip "$OV_BAD" acme-api >/dev/null 2>&1
expect_rc '全部非法行 = 无该 slug（返回非零）' '1' "$?"

OV_EDGE="$WORK/override-edge.md"
cat >"$OV_EDGE" <<'EOF'
# dev_wip acme-api 9
  dev_wip	acme-plugin	100
dev_wip acme-lib 999
dev_wip acme-api 4 备注
EOF
expect_eq '值 100 合法（契约域 0–999）' '100' "$(predicate_override_dev_wip "$OV_EDGE" acme-plugin)"
expect_eq '值 999 合法（契约域上限）' '999' "$(predicate_override_dev_wip "$OV_EDGE" acme-lib)"
expect_eq '行尾多 token 忽略（仍取第三个字段）' '4' "$(predicate_override_dev_wip "$OV_EDGE" acme-api)"
expect_eq '前导/制表符空白按空白切字段' '100' "$(predicate_override_dev_wip "$OV_EDGE" acme-plugin)"

OV_MID="$WORK/override-mid.md"
cat >"$OV_MID" <<'EOF'
dev_wip acme-api 5
dev_wip acme-api abc
dev_wip acme-api 1000
dev_wip acme-plugin 1
dev_wip acme-api 6
dev_wip acme-api -1
EOF
expect_eq '非法行夹在中间不影响前后合法行' '6' "$(predicate_override_dev_wip "$OV_MID" acme-api)"
expect_eq '中间非法行不污染其它 slug' '1' "$(predicate_override_dev_wip "$OV_MID" acme-plugin)"

run_capture predicate_override_dev_wip "$OV" acme-api
expect_eq 'N2: override 解析 stdout 只有结果' '3' "$OUT"
expect_eq 'N2: override 解析 rc=0' '0' "$RC"
expect_eq 'N2: override 解析 stderr 为空（非法行静默忽略）' '' "$ERR"

# ---------------------------------------------------------------------------
section '3. plan 解析与有效上限三元组（cap / source / pause）'
PLAN="$WORK/plan.md"
cat >"$PLAN" <<EOF
# chief plan v1
# expires_epoch:   $((NOW + 3600))
# global_dev_wip: 3

| rank | slug | dev_wip | note |
|---|---|---|---|
| 1 | acme-api | 1 | override 覆盖 plan |
| 2 | acme-plugin | 4 | plan 生效 |
| 3 | acme-lib | 0 | 软满员 |
| 4 | badval | abc | 非法值落默认 |
| 5 | too-big | 1000 | 越界 |
| 6 | neg | -1 | 负数 |
| 7 | huge | 100 | 契约域上限内 |
| 8 | max | 999 | 契约域上限 |
EOF
expect_eq 'plan 解析普通值' '4' "$(predicate_plan_dev_wip "$PLAN" acme-plugin "$NOW")"
expect_eq 'plan 解析 0（软满员）' '0' "$(predicate_plan_dev_wip "$PLAN" acme-lib "$NOW")"
expect_eq 'plan 解析 100 合法' '100' "$(predicate_plan_dev_wip "$PLAN" huge "$NOW")"
expect_eq 'plan 解析 999 合法' '999' "$(predicate_plan_dev_wip "$PLAN" max "$NOW")"
predicate_plan_dev_wip "$PLAN" badval "$NOW" >/dev/null 2>&1
expect_rc 'plan 值 abc 非法' '1' "$?"
predicate_plan_dev_wip "$PLAN" too-big "$NOW" >/dev/null 2>&1
expect_rc 'plan 值 1000 越界' '1' "$?"
predicate_plan_dev_wip "$PLAN" neg "$NOW" >/dev/null 2>&1
expect_rc 'plan 值 -1 非法' '1' "$?"
predicate_plan_dev_wip "$PLAN" nosuch "$NOW" >/dev/null 2>&1
expect_rc 'plan 无本项目行' '1' "$?"
predicate_plan_dev_wip "$PLAN" '' "$NOW" >/dev/null 2>&1
expect_rc 'plan 空 slug' '1' "$?"
predicate_plan_dev_wip "$WORK/no-such-plan.md" acme-api "$NOW" >/dev/null 2>&1
expect_rc 'plan 文件缺失' '1' "$?"
predicate_plan_dev_wip "$PLAN" acme-plugin 'abc' >/dev/null 2>&1
expect_rc 'plan now 非法' '1' "$?"

PLAN_BADRANK="$WORK/plan-badrank.md"
cat >"$PLAN_BADRANK" <<EOF
# expires_epoch: $((NOW + 3600))

| rank | slug | dev_wip | note |
|---|---|---|---|
| x | acme-api | 4 | rank 非数字 |
EOF
predicate_plan_dev_wip "$PLAN_BADRANK" acme-api "$NOW" >/dev/null 2>&1
expect_rc 'plan rank 非数字行忽略' '1' "$?"

PLAN_OLD="$WORK/plan-old.md"
cat >"$PLAN_OLD" <<EOF
# expires_epoch: $((NOW - 1))

| rank | slug | dev_wip | note |
|---|---|---|---|
| 1 | acme-lib | 5 | 过期 plan |
EOF
predicate_plan_dev_wip "$PLAN_OLD" acme-lib "$NOW" >/dev/null 2>&1
expect_rc 'plan 过期返回非零' '1' "$?"

PLAN_NOW="$WORK/plan-now.md"
cat >"$PLAN_NOW" <<EOF
# expires_epoch: $NOW

| rank | slug | dev_wip | note |
|---|---|---|---|
| 1 | acme-lib | 5 | 刚好到期 |
EOF
predicate_plan_dev_wip "$PLAN_NOW" acme-lib "$NOW" >/dev/null 2>&1
expect_rc 'plan expires_epoch == now 视为过期' '1' "$?"

PLAN_NOEXP="$WORK/plan-noexp.md"
cat >"$PLAN_NOEXP" <<'EOF'
| rank | slug | dev_wip | note |
|---|---|---|---|
| 1 | acme-lib | 5 | 无 expires_epoch |
EOF
predicate_plan_dev_wip "$PLAN_NOEXP" acme-lib "$NOW" >/dev/null 2>&1
expect_rc 'plan 无 expires_epoch 返回非零' '1' "$?"

OV_NONE="$WORK/override-none.md"
printf '# 无 dev_wip 指令\nhold acme-plugin\n' >"$OV_NONE"

expect_eq 'override > plan（值取 override）' "3${TAB}override${TAB}no" "$(predicate_resolve_dev_cap "$OV" "$PLAN" acme-api "$NOW")"
expect_eq 'override > plan（另一个 slug）' "2${TAB}override${TAB}no" "$(predicate_resolve_dev_cap "$OV" "$PLAN" acme-plugin "$NOW")"
expect_eq '无 override 行时用 plan 值' "4${TAB}plan${TAB}no" "$(predicate_resolve_dev_cap "$OV_NONE" "$PLAN" acme-plugin "$NOW")"
expect_eq 'plan 100 生效' "100${TAB}plan${TAB}no" "$(predicate_resolve_dev_cap "$OV_NONE" "$PLAN" huge "$NOW")"
expect_eq 'plan 999 生效' "999${TAB}plan${TAB}no" "$(predicate_resolve_dev_cap "$OV_NONE" "$PLAN" max "$NOW")"
expect_eq 'plan dev_wip=0 返回 0/plan/no（软满员由既有函数解释）' "0${TAB}plan${TAB}no" "$(predicate_resolve_dev_cap "$OV_NONE" "$PLAN" acme-lib "$NOW")"
expect_eq 'plan 值非法落默认 2/default' "2${TAB}default${TAB}no" "$(predicate_resolve_dev_cap "$OV_NONE" "$PLAN" badval "$NOW")"
expect_eq 'plan 值越界落默认' "2${TAB}default${TAB}no" "$(predicate_resolve_dev_cap "$OV_NONE" "$PLAN" too-big "$NOW")"
expect_eq '无本项目行落默认' "2${TAB}default${TAB}no" "$(predicate_resolve_dev_cap "$OV_NONE" "$PLAN" nosuch "$NOW")"
expect_eq '空 slug 落默认' "2${TAB}default${TAB}no" "$(predicate_resolve_dev_cap "$OV_NONE" "$PLAN" '' "$NOW")"
expect_eq '显式默认容量参数生效' "7${TAB}default${TAB}no" "$(predicate_resolve_dev_cap "$OV_NONE" "$PLAN" nosuch "$NOW" 7)"
expect_eq 'DEV_MAX_WORKERS 决定默认容量' "6${TAB}default${TAB}no" "$(DEV_MAX_WORKERS=6 predicate_resolve_dev_cap "$OV_NONE" "$PLAN" nosuch "$NOW")"
expect_eq 'plan 过期落默认（不再用表内值）' "2${TAB}default${TAB}no" "$(predicate_resolve_dev_cap "$OV_NONE" "$PLAN_OLD" acme-lib "$NOW")"
expect_eq 'plan 刚好到期落默认' "2${TAB}default${TAB}no" "$(predicate_resolve_dev_cap "$OV_NONE" "$PLAN_NOW" acme-lib "$NOW")"
expect_eq 'plan 无 expires_epoch 落默认' "2${TAB}default${TAB}no" "$(predicate_resolve_dev_cap "$OV_NONE" "$PLAN_NOEXP" acme-lib "$NOW")"
expect_eq 'plan 缺失落默认' "2${TAB}default${TAB}no" "$(predicate_resolve_dev_cap "$OV_NONE" "$WORK/no-such-plan.md" acme-lib "$NOW")"

expect_eq 'override dev_wip 0 标记硬暂停' "0${TAB}override${TAB}yes" "$(predicate_resolve_dev_cap "$OV_ZERO" "$PLAN" acme-api "$NOW")"
expect_eq '硬暂停不受 plan 过期影响' "0${TAB}override${TAB}yes" "$(predicate_resolve_dev_cap "$OV_ZERO" "$PLAN_OLD" acme-api "$NOW")"
expect_eq 'override 非法行整行忽略，回落 plan' "1${TAB}plan${TAB}no" "$(predicate_resolve_dev_cap "$OV_BAD" "$PLAN" acme-api "$NOW")"
expect_eq 'override 非法行 + 过期 plan 落默认' "2${TAB}default${TAB}no" "$(predicate_resolve_dev_cap "$OV_BAD" "$PLAN_OLD" acme-api "$NOW")"

expect_eq 'plan 0 经既有 effective_dev_wip 在无 worker 时按默认放行' '2' \
  "$(predicate_effective_dev_wip "$(predicate_plan_dev_wip "$PLAN" acme-lib "$NOW")" 0)"
expect_eq 'plan 0 + 有 worker 仍为 0（软满员）' '0' \
  "$(predicate_effective_dev_wip "$(predicate_plan_dev_wip "$PLAN" acme-lib "$NOW")" 1)"

run_capture predicate_resolve_dev_cap "$OV_BAD" "$PLAN" acme-api "$NOW"
expect_eq 'N2: resolve stdout 只有三元组' "1${TAB}plan${TAB}no" "$OUT"
expect_eq 'N2: resolve rc=0' '0' "$RC"
expect_eq 'N2: resolve stderr 为空' '' "$ERR"

# ---------------------------------------------------------------------------
section '4. 全局上限只认 override 的 global_dev_wip'
GV="$WORK/global.md"
printf 'global_dev_wip 1\n' >"$GV"
expect_eq 'override global_dev_wip 1 → 1' '1' "$(predicate_global_dev_cap "$GV")"
printf 'global_dev_wip 0\n' >"$GV"
expect_eq 'override global_dev_wip 0 → 0（全局暂停）' '0' "$(predicate_global_dev_cap "$GV")"
printf 'global_dev_wip 100\n' >"$GV"
expect_eq 'global_dev_wip 100 合法' '100' "$(predicate_global_dev_cap "$GV")"
printf 'global_dev_wip 999\n' >"$GV"
expect_eq 'global_dev_wip 999 合法' '999' "$(predicate_global_dev_cap "$GV")"
printf 'global_dev_wip 1000\n' >"$GV"
expect_eq 'global_dev_wip 1000 非法 → unlimited' 'unlimited' "$(predicate_global_dev_cap "$GV")"
printf 'global_dev_wip abc\n' >"$GV"
expect_eq 'override global_dev_wip 非法 → unlimited' 'unlimited' "$(predicate_global_dev_cap "$GV")"
printf 'global_dev_wip -1\n' >"$GV"
expect_eq 'global_dev_wip -1 非法 → unlimited' 'unlimited' "$(predicate_global_dev_cap "$GV")"
printf 'global_dev_wip +2\n' >"$GV"
expect_eq 'global_dev_wip +2 非法 → unlimited' 'unlimited' "$(predicate_global_dev_cap "$GV")"
printf 'global_dev_wip 2.0\n' >"$GV"
expect_eq 'global_dev_wip 2.0 非法 → unlimited' 'unlimited' "$(predicate_global_dev_cap "$GV")"
printf 'global_dev_wip\n' >"$GV"
expect_eq 'global_dev_wip 缺值 → unlimited' 'unlimited' "$(predicate_global_dev_cap "$GV")"
printf 'global_dev_wip 2\nglobal_dev_wip 4\n' >"$GV"
expect_eq 'override global_dev_wip 多行取最后一行' '4' "$(predicate_global_dev_cap "$GV")"
printf 'global_dev_wip 4\nglobal_dev_wip 1000\n' >"$GV"
expect_eq 'global_dev_wip 末尾非法行不清空前面合法值' '4' "$(predicate_global_dev_cap "$GV")"
printf 'global_dev_wip 2 备注\n' >"$GV"
expect_eq 'global_dev_wip 行尾多 token 忽略' '2' "$(predicate_global_dev_cap "$GV")"
printf '  global_dev_wip\t3  \n' >"$GV"
expect_eq 'global_dev_wip 前导/制表符空白' '3' "$(predicate_global_dev_cap "$GV")"
expect_eq 'override 没有 global_dev_wip → unlimited（不是 3）' 'unlimited' "$(predicate_global_dev_cap "$OV_NONE")"
expect_eq 'override 文件缺失 → unlimited' 'unlimited' "$(predicate_global_dev_cap "$WORK/no-such-override.md")"
expect_eq 'plan 头部 # global_dev_wip 注释不生效' 'unlimited' "$(predicate_global_dev_cap "$PLAN")"
PLAN_COLON="$WORK/plan-colon.md"
printf 'global_dev_wip: 3\n' >"$PLAN_COLON"
expect_eq 'plan 风格 global_dev_wip: 3 不生效' 'unlimited' "$(predicate_global_dev_cap "$PLAN_COLON")"

run_capture predicate_global_dev_cap "$GV"
expect_eq 'N2: global cap stdout 只有结果' '3' "$OUT"
expect_eq 'N2: global cap stderr 为空' '' "$ERR"

# ---------------------------------------------------------------------------
section '5. 活跃 worker 按 workspace 父目录名分桶'
JSON="$WORK/workers.json"
cat >"$JSON" <<'EOF'
{"ok":true,"result":{"workers":[
  {"liveness":"live","workspace":"e816f9ba-676a::/home/x/orca/workspaces/acme-api/01-foo"},
  {"liveness":"live","workspace":"78c7b515-7259::/home/x/orca/workspaces/acme-api/02-bar"},
  {"liveness":"live","workspace":"1e608e08-7cc5::/home/x/orca/workspaces/acme-plugin/01-baz"},
  {"liveness":"live","workspace":"aa111111-2222::/home/x/orca/workspaces/acme-lib/01-qux/"},
  {"liveness":"exited","workspace":"aaaa1111-2222::/home/x/orca/workspaces/acme-api/03-gone"},
  {"liveness":"exited","workspace":""},
  {"liveness":"starting","workspace":"bb222222-3333::/home/x/orca/workspaces/acme-lib/02-new"},
  {"liveness":"live","workspace":"just-a-uuid"},
  {"liveness":"live","workspace":""},
  {"liveness":"live"}
]}}
EOF
run_capture predicate_worker_buckets "$JSON"
buckets="$OUT"
expect_eq 'N2: 正常快照 stderr 为空' '' "$ERR"
expect_eq 'N2: 正常快照 rc=0' '0' "$RC"
expect_eq '全局活跃 worker 数（含 unknown，exited 不计）' "global${TAB}8" "$(printf '%s\n' "$buckets" | grep -E '^global' | head -1)"
expect_eq 'acme-api 桶 2（exited 不计）' "bucket${TAB}acme-api${TAB}2" "$(printf '%s\n' "$buckets" | grep -E '^bucket.*acme-api' | head -1)"
expect_eq 'acme-plugin 桶 1' "bucket${TAB}acme-plugin${TAB}1" "$(printf '%s\n' "$buckets" | grep -E '^bucket.*acme-plugin' | head -1)"
expect_eq 'acme-lib 桶 2（liveness=starting 仍算活跃）' "bucket${TAB}acme-lib${TAB}2" "$(printf '%s\n' "$buckets" | grep -E '^bucket.*acme-lib' | head -1)"
expect_eq '路径解析不出记 unknown=3' "unknown${TAB}3" "$(printf '%s\n' "$buckets" | grep -E '^unknown' | head -1)"
expect_eq 'bucket 行按 slug 排序' "$(printf 'bucket\tacme-api\t2\nbucket\tacme-lib\t2\nbucket\tacme-plugin\t1')" \
  "$(printf '%s\n' "$buckets" | grep -E '^bucket' )"
if printf '%s\n' "$buckets" | grep -qE '^bucket.*gone'; then
  bad 'exited worker 不建桶' '出现了 bucket gone'
else
  ok 'exited worker 不建桶'
fi
expect_eq '默认从 stdin 读快照' "$buckets" "$(cat "$JSON" | predicate_worker_buckets)"

JSON_TOP="$WORK/workers-top.json"
printf '{"workers":[{"liveness":"live","workspace":"u::/w/workspaces/acme-api/01-x"}]}\n' >"$JSON_TOP"
expect_eq '顶层 workers 数组也接受' "$(printf 'global\t1\nunknown\t0\nbucket\tacme-api\t1')" "$(predicate_worker_buckets "$JSON_TOP")"

JSON_EMPTY="$WORK/workers-empty.json"
printf '{"result":{"workers":[]}}\n' >"$JSON_EMPTY"
expect_eq '空 workers 数组 → global 0 / unknown 0' "$(printf 'global\t0\nunknown\t0')" "$(predicate_worker_buckets "$JSON_EMPTY")"

JSON_NONDICT="$WORK/workers-nondict.json"
printf '{"workers":[1,"x",null,{"liveness":"live","workspace":"u::/w/workspaces/acme-api/01-x"}]}\n' >"$JSON_NONDICT"
expect_eq '非对象 worker 条目跳过' "$(printf 'global\t1\nunknown\t0\nbucket\tacme-api\t1')" "$(predicate_worker_buckets "$JSON_NONDICT")"

# ---------------------------------------------------------------------------
section '6. 降级标志 + 非 UTF-8 + in-progress 近似'
BADJSON="$WORK/bad.json"
printf 'not json at all\n' >"$BADJSON"
run_capture predicate_worker_buckets "$BADJSON"
expect_eq '坏 JSON → stdout 只有 degraded 标志' 'degraded' "$OUT"
expect_eq '坏 JSON → rc=0（降级是结果不是崩溃）' '0' "$RC"
expect_nonempty '坏 JSON → 降级原因走 stderr' "$ERR"
if printf '%s\n' "$OUT" | grep -qE '^(global|bucket|unknown)'; then
  bad '降级时不猜 worker 数' "$OUT"
else
  ok '降级时不猜 worker 数'
fi

run_capture predicate_worker_buckets "$WORK/no-such-workers.json"
expect_eq '快照文件缺失 → stdout 只有 degraded' 'degraded' "$OUT"
expect_nonempty '快照文件缺失 → 原因走 stderr' "$ERR"

ERRFILE="$WORK/err.json"
printf '{"ok":false,"error":"boom"}\n' >"$ERRFILE"
expect_eq 'worker-list 失败载荷（合法 JSON 无 workers）→ degraded' 'degraded' "$(predicate_worker_buckets "$ERRFILE" 2>/dev/null)"
printf '[1,2,3]\n' >"$ERRFILE"
expect_eq '顶层不是对象 → degraded' 'degraded' "$(predicate_worker_buckets "$ERRFILE" 2>/dev/null)"
printf '{"result":"nope"}\n' >"$ERRFILE"
expect_eq 'result 不是对象 → degraded' 'degraded' "$(predicate_worker_buckets "$ERRFILE" 2>/dev/null)"
printf '{"result":{"workers":"nope"}}\n' >"$ERRFILE"
expect_eq 'workers 不是数组 → degraded' 'degraded' "$(predicate_worker_buckets "$ERRFILE" 2>/dev/null)"
expect_eq '空 stdin → degraded' 'degraded' "$(printf '' | predicate_worker_buckets 2>/dev/null)"

BADUTF8="$WORK/bad-utf8.json"
printf '\377\376{"workers":[]}\n' >"$BADUTF8"
run_capture predicate_worker_buckets "$BADUTF8"
expect_eq '非 UTF-8 文件 → stdout 只有 degraded' 'degraded' "$OUT"
expect_nonempty '非 UTF-8 文件 → 原因走 stderr' "$ERR"
run_capture bash -c '. "$2"; cat "$1" | predicate_worker_buckets' _ "$BADUTF8" "$PREDICATES"
expect_eq '非 UTF-8 stdin → stdout 只有 degraded' 'degraded' "$OUT"
expect_nonempty '非 UTF-8 stdin → 原因走 stderr' "$ERR"

PROJ="$WORK/proj-acme"
mkdir -p "$PROJ/.scratch/acme-api/issues" "$PROJ/.scratch/acme-plugin/issues"
printf '**Status:** in-progress\n' >"$PROJ/.scratch/acme-api/issues/01-a.md"
printf '**Status:** in-progress   \n' >"$PROJ/.scratch/acme-api/issues/02-b.md"
printf '**Status:** ready-for-agent\n' >"$PROJ/.scratch/acme-api/issues/03-c.md"
printf '**Status:** in-progress-extra\n' >"$PROJ/.scratch/acme-api/issues/04-d.md"
printf '**Status:** in-progress\n' >"$PROJ/.scratch/acme-plugin/issues/05-e.md"
printf '**Status:** in-progress\n' >"$PROJ/.scratch/acme-api/issues/notes.txt"
run_capture predicate_inprogress_count "$PROJ"
expect_eq '降级近似：本项目 in-progress 票数（含尾随空白）' '3' "$OUT"
expect_eq 'N2: in-progress 计数 stderr 为空' '' "$ERR"
expect_eq 'N2: in-progress 计数 rc=0' '0' "$RC"
expect_eq '项目目录缺失时近似值 0' '0' "$(predicate_inprogress_count "$WORK/no-such-project")"
EMPTYPROJ="$WORK/proj-empty"
mkdir -p "$EMPTYPROJ"
expect_eq '空项目目录近似值 0' '0' "$(predicate_inprogress_count "$EMPTYPROJ")"
expect_eq '空参数近似值 0' '0' "$(predicate_inprogress_count '')"

# ---------------------------------------------------------------------------
printf '\n\033[1m结果：%d 通过，%d 失败\033[0m\n' "$PASS" "$FAIL"
if [ "$FAIL" -gt 0 ]; then
  printf '%s\n' "$FAILED_NAMES"
  exit 1
fi
