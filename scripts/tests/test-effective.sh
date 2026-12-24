#!/usr/bin/env bash
# scripts/effective.sh 的自检：临时 git 仓 + 夹具 + 桩程序，验证探测三态、fetch、
# 失败口径与去抖 / 锁。不碰真实 Orca、不碰真实项目、不发 automation。
#
# 用法：
#   ./scripts/tests/test-effective.sh          # 跑全部用例
#   ./scripts/tests/test-effective.sh -v       # 额外打印每个用例
#
# 退出码：0 全过；1 有失败。
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
EFFECTIVE="$ROOT/scripts/effective.sh"
VERBOSE=0
[ "${1:-}" = "-v" ] && VERBOSE=1

[ -x "$EFFECTIVE" ] || { echo "找不到可执行的 $EFFECTIVE" >&2; exit 2; }
REAL_GIT="$(command -v git)"
[ -n "$REAL_GIT" ] || { echo "需要 git" >&2; exit 2; }
export REAL_GIT

WORK="$(mktemp -d "${TMPDIR:-/tmp}/eff-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

STUB_BIN="$WORK/bin"
FIX="$WORK/fixtures"
mkdir -p "$STUB_BIN" "$FIX"

# 桩：pipeline 启动器。记录调用，可强制失败 / 睡眠（超时），否则输出夹具 JSON。
cat > "$STUB_BIN/pipeline" <<'STUB'
#!/usr/bin/env bash
echo "$*" >> "$STUB_CALLS"
if [ -n "${STUB_SLEEP:-}" ]; then exec sleep "$STUB_SLEEP"; fi
if [ -n "${STUB_EXIT:-}" ]; then echo "stub pipeline: configured failure" >&2; exit "$STUB_EXIT"; fi
cat "${STUB_JSON:?STUB_JSON not set}"
STUB

# 桩：git。记录每次调用；可让 fetch 失败；其余转发给真实 git。
cat > "$STUB_BIN/git" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${GIT_CALLS:-/dev/null}"
if [ "${GIT_FAIL_FETCH:-0}" = 1 ]; then
  case " $* " in *" fetch "*) printf 'git shim: fetch blocked\n' >&2; exit 1 ;; esac
fi
exec "${REAL_GIT:?REAL_GIT not set}" "$@"
STUB

chmod +x "$STUB_BIN/pipeline" "$STUB_BIN/git"
PATH_READER="$STUB_BIN:$PATH"

# ---- 夹具 ------------------------------------------------------------------
cat > "$FIX/effective.json" <<'JSON'
{
  "effective_version": 1,
  "source_hash": "sha256:1111111111111111111111111111111111111111111111111111111111111111",
  "project": "demo",
  "nodes": {
    "spec": { "enabled": true, "mode": "auto", "trigger": "human", "scan": ["needs-spec-rework"], "write": { "pass": "ready-for-agent" } },
    "dev": { "enabled": true, "mode": "auto", "trigger": "cron", "scan": ["changes-requested", "ready-for-agent"], "write": { "pass": "in-review", "fail": "ready-for-agent", "spec": "needs-spec-rework" }, "working": "in-progress" },
    "review": { "enabled": false, "mode": "manual", "trigger": "cron", "scan": [], "write": {} },
    "qa": { "enabled": true, "mode": "auto", "trigger": "cron", "scan": ["review-approved"], "write": { "pass": "ready-to-merge", "fail": "changes-requested", "spec": "needs-spec-rework" } },
    "merge": { "enabled": true, "mode": "auto", "trigger": "cron", "scan": ["ready-to-merge"], "write": { "pass": "done", "fail": "changes-requested", "spec": "needs-spec-rework" } }
  },
  "off_graph": ["hold", "needs-decision"],
  "orphan": ["in-review"]
}
JSON

sed 's/"effective_version": 1/"effective_version": 2/' "$FIX/effective.json" > "$FIX/v2.json"

cat > "$FIX/missing-node.json" <<'JSON'
{
  "effective_version": 1,
  "source_hash": "sha256:2222222222222222222222222222222222222222222222222222222222222222",
  "nodes": {
    "dev": { "enabled": true, "mode": "auto", "trigger": "cron", "scan": ["ready-for-agent"], "write": { "pass": "in-review" } }
  }
}
JSON

printf 'this is not json {{{' > "$FIX/invalid.json"

# ---- 断言工具 --------------------------------------------------------------
PASS=0
FAIL=0
FAILED_NAMES=""
ok()  { PASS=$((PASS + 1)); printf '  \033[32m✓\033[0m %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); FAILED_NAMES="$FAILED_NAMES
  - $CASE: $1${2:+（$2）}"; printf '  \033[31m✗\033[0m %s\n' "$1"; [ -n "${2:-}" ] && printf '      %s\n' "$2"; }
section() { printf '\n\033[1m%s\033[0m\n' "$1"; }

CASE=""
new_case() {
  CASE="$1"
  local dir="$WORK/$CASE"
  D="$dir"
  PROJ="$dir/proj"
  STUB_JSON="$FIX/effective.json"
  mkdir -p "$dir/state"
  : > "$dir/calls"
  : > "$dir/git"
  unset STUB_EXIT STUB_SLEEP GIT_FAIL_FETCH LAUNCHER_OVERRIDE EFFECTIVE_CLI_TIMEOUT_SECONDS ORCA_BOT_PROJECTS
  TEST_NOW="$(date +%s)"
  [ "$VERBOSE" = 1 ] && printf '\n--- %s ---\n' "$CASE"
}

# build_repo <branch> <with_config:1|0> <push:1|0> [set_local_origin_head:1|0]
build_repo() {
  local branch="$1" cfg="$2" push="$3" set_head="${4:-1}"
  local remote="$D/remote.git"

  "$REAL_GIT" init -q --bare "$remote"
  "$REAL_GIT" init -q "$PROJ"
  "$REAL_GIT" -C "$PROJ" config user.email t@example.com
  "$REAL_GIT" -C "$PROJ" config user.name test
  "$REAL_GIT" -C "$PROJ" config commit.gpgsign false

  printf 'readme\n' > "$PROJ/README.md"
  if [ "$cfg" = 1 ]; then printf 'version: 2\n' > "$PROJ/pipeline.yaml"; fi
  "$REAL_GIT" -C "$PROJ" add -A
  "$REAL_GIT" -C "$PROJ" commit -q -m init
  "$REAL_GIT" -C "$PROJ" branch -M "$branch"
  "$REAL_GIT" -C "$PROJ" remote add origin "$remote"

  if [ "$push" = 1 ]; then
    "$REAL_GIT" -C "$remote" symbolic-ref HEAD "refs/heads/$branch"
    "$REAL_GIT" -C "$PROJ" push -q -u origin "$branch" >/dev/null 2>&1
    "$REAL_GIT" -C "$PROJ" fetch -q origin >/dev/null 2>&1
  fi
  if [ "$set_head" = 1 ]; then
    "$REAL_GIT" -C "$PROJ" symbolic-ref refs/remotes/origin/HEAD "refs/remotes/origin/$branch"
  fi
}

# run [resolve 参数...]：在夹具里跑读取器，OUT=stdout，RC=退出码，stderr 落盘。
run() {
  local rc=0
  OUT="$( PATH="$PATH_READER" \
    PIPELINE_LAUNCHER="${LAUNCHER_OVERRIDE:-$STUB_BIN/pipeline}" \
    EFFECTIVE_STATE_DIR="$D/state" \
    EFFECTIVE_NOW="${TEST_NOW:-$(date +%s)}" \
    STUB_CALLS="$D/calls" STUB_JSON="$STUB_JSON" \
    STUB_EXIT="${STUB_EXIT:-}" STUB_SLEEP="${STUB_SLEEP:-}" \
    GIT_CALLS="$D/git" GIT_FAIL_FETCH="${GIT_FAIL_FETCH:-0}" \
    "$EFFECTIVE" resolve --project "$PROJ" "$@" 2>"$D/stderr" )" || rc=$?
  RC="$rc"
}

json() { printf '%s' "$OUT" | grep -qF "$1"; }
json_re() { printf '%s' "$OUT" | grep -qE "$1"; }
stderr_has() { grep -qF "$1" "$D/stderr"; }
launcher_calls() { [ -f "$D/calls" ] && wc -l < "$D/calls" | tr -d ' ' || printf '0'; }
fetch_count() { awk '{for(i=1;i<=NF;i++) if($i=="fetch") c++} END{print c+0}' "$D/git" 2>/dev/null; }
ref_commit() { "$REAL_GIT" -C "$PROJ" rev-parse "origin/$1" 2>/dev/null; }

# run_has_config：按 ticket.sh 的真实接缝 source 读取器再调用 effective_has_config。
run_has_config() {
  local rc=0
  HAS_OUT="$( PATH="$PATH_READER" \
    GIT_CALLS="$D/git" GIT_FAIL_FETCH="${GIT_FAIL_FETCH:-0}" \
    bash --noprofile --norc -c '
      source "$1" >/dev/null 2>&1 || exit 70
      command -v effective_has_config >/dev/null 2>&1 || exit 71
      effective_has_config "$2"
    ' _ "$EFFECTIVE" "$PROJ" 2>"$D/has-stderr" )" || rc=$?
  HAS_RC="$rc"
}

expect_rc() { if [ "$RC" = "$1" ]; then ok "退出码 $1"; else bad "退出码" "期望 $1 实际 ${RC}；stderr=$(tr '\n' '|' < "$D/stderr")"; fi; }
expect_err() { if stderr_has "error=$1"; then ok "error=$1"; else bad "error=$1" "stderr=$(tr '\n' '|' < "$D/stderr")"; fi; }
expect_launcher() { local n; n="$(launcher_calls)"; if [ "$n" = "$1" ]; then ok "启动器调用 $1 次"; else bad "启动器调用 $1 次" "实际 $n 次：$(tr '\n' '|' < "$D/calls")"; fi; }
expect_fetch() { local n; n="$(fetch_count)"; if [ "$n" = "$1" ]; then ok "fetch $1 次"; else bad "fetch $1 次" "实际 $n 次（$(tr '\n' '|' < "$D/git")）"; fi; }
expect_has_rc() { if [ "$HAS_RC" = "$1" ]; then ok "effective_has_config 退出码 $1"; else bad "effective_has_config 退出码 $1" "实际 ${HAS_RC}；stderr=$(tr '\n' '|' < "$D/has-stderr")"; fi; }
expect_has_silent() { if [ -z "$HAS_OUT" ]; then ok '无额外输出'; else bad '无额外输出' "stdout=[$HAS_OUT]"; fi; }

printf 'effective 读取器自检（夹具 + 桩）\n'

# ---------------------------------------------------------------------------
section '1. 有配置且 effective 有效：返回节点与来源信息'
new_case 'configured'
build_repo main 1 1
run --node dev
expect_rc 0
json '"source": "effective"' && ok 'source=effective' || bad 'source=effective'
json '"source_hash": "sha256:1111' && ok '带 source_hash' || bad '带 source_hash'
COMMIT="$(ref_commit main)"
json "\"ref_commit\": \"$COMMIT\"" && ok 'ref_commit 等于 ref 的 commit' || bad 'ref_commit 等于 ref 的 commit' "期望 $COMMIT"
json_re '"read_at": "[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z"' && ok 'read_at 是 ISO8601 UTC' || bad 'read_at 是 ISO8601 UTC'
json '"id": "dev"' && ok 'node=dev' || bad 'node=dev'
json '"enabled": true' && ok 'node.enabled=true' || bad 'node.enabled=true'
json '"mode": "auto"' && ok 'node.mode=auto' || bad 'node.mode=auto'
json '"pass": "in-review"' && ok 'node.write.pass=in-review' || bad 'node.write.pass=in-review'
json '"ready-for-agent"' && ok 'node.scan 含 ready-for-agent' || bad 'node.scan 含 ready-for-agent'
json '"nodes": {' && ok '带完整 nodes 表' || bad '带完整 nodes 表'
expect_launcher 1

# 禁用节点透传
new_case 'configured-disabled-node'
build_repo main 1 1
run --node review
expect_rc 0
json '"id": "review"' && ok 'node=review' || bad 'node=review'
json '"enabled": false' && ok 'disabled 节点透传 enabled=false' || bad 'disabled 节点透传 enabled=false'

# ---------------------------------------------------------------------------
section '2. 无配置：0 次 CLI 调用、走硬编码、不 fetch'
new_case 'no-config'
build_repo main 0 1
run --node dev
expect_rc 0
json '"source": "hardcoded"' && ok 'source=hardcoded' || bad 'source=hardcoded'
json '"source_hash": null' && ok 'source_hash 为 null' || bad 'source_hash 为 null'
json '"nodes": null' && ok '不返回节点表（不拿默认图当 fallback）' || bad '不返回节点表'
expect_launcher 0
expect_fetch 0

# ---------------------------------------------------------------------------
section '3. 探测失败：先一次有界 fetch 重探'
# 3a. ref 缺失 → fetch 恢复后成为有配置
new_case 'probe-ref-missing-recover'
build_repo main 1 1
"$REAL_GIT" -C "$PROJ" update-ref -d refs/remotes/origin/main
run --node dev
expect_rc 0
json '"source": "effective"' && ok '有界 fetch 恢复 ref 后读 effective' || bad '有界 fetch 恢复 ref 后读 effective'
json '"id": "dev"' && ok '节点可读' || bad '节点可读'

# 3b. ref 缺失且 fetch 失败 → fail-closed，只重探一次
new_case 'probe-ref-missing-fail'
build_repo main 1 0
run --node dev
expect_rc 1
expect_err 'probe-missingref'
expect_fetch 1
expect_launcher 0

# 3c. 无 origin → 有界 fetch 后仍失败 → fail-closed
new_case 'probe-no-origin'
build_repo main 0 1
"$REAL_GIT" -C "$PROJ" remote remove origin
run --node dev
expect_rc 1
expect_err 'probe-noorigin'
expect_fetch 1
expect_launcher 0

# 3d. 非 git 仓库 → fail-closed
new_case 'probe-not-a-repo'
mkdir -p "$D/plain"
PROJ="$D/plain"
run --node dev
expect_rc 1
expect_err 'probe-norepo'
expect_launcher 0

# 3e. 默认分支无法派生 → 有界 fetch 后仍失败 → fail-closed
new_case 'probe-no-default-branch'
build_repo main 1 1 0
"$REAL_GIT" -C "$PROJ" symbolic-ref --delete refs/remotes/origin/HEAD
mkdir -p "$D/notgit"
"$REAL_GIT" -C "$PROJ" remote set-url origin "$D/notgit"
run --node dev
expect_rc 1
expect_err 'probe-nodefault'
expect_fetch 1
expect_launcher 0

# ---------------------------------------------------------------------------
section '4. 默认分支：注册表 default_branch 优先，其次本地 origin/HEAD / ls-remote'
new_case 'branch-trunk-symbolic'
build_repo trunk 1 1
run --node dev
expect_rc 0
json '"default_branch": "trunk"' && ok '从 origin/HEAD 派生出 trunk' || bad '从 origin/HEAD 派生出 trunk'
json '"ref": "origin/trunk"' && ok 'ref=origin/trunk' || bad 'ref=origin/trunk'

new_case 'branch-registry-authority'
build_repo main 1 1
"$REAL_GIT" -C "$PROJ" checkout -q -b sync/v0.4.2
"$REAL_GIT" -C "$PROJ" push -q origin sync/v0.4.2 >/dev/null 2>&1
"$REAL_GIT" -C "$PROJ" fetch -q origin >/dev/null 2>&1
cat > "$D/registry.md" <<REGEOF
# demo registry

## 项目

| slug | path | remote | default_branch |
|---|---|---|---|
| demo | $PROJ | $D/remote.git | sync/v0.4.2 |
REGEOF
ORCA_BOT_PROJECTS="$D/registry.md" run --node dev
expect_rc 0
json '"default_branch": "sync/v0.4.2"' && ok '注册表 default_branch 优先于 origin/HEAD=main' || bad '未按注册表派生 default_branch'
json '"ref": "origin/sync/v0.4.2"' && ok 'ref 用 origin/sync/v0.4.2' || bad 'ref 不对'
json '"source": "effective"' && ok '从注册表分支读到 effective' || bad '未读到 effective'
expect_launcher 1

new_case 'branch-lsremote-fallback'
build_repo trunk 1 1 0
"$REAL_GIT" -C "$PROJ" symbolic-ref --delete refs/remotes/origin/HEAD
run --node dev
expect_rc 0
json '"default_branch": "trunk"' && ok '无本地 origin/HEAD 时用 ls-remote 派生 trunk' || bad 'ls-remote 派生 trunk'
json '"source": "effective"' && ok '仍读到 effective' || bad '仍读到 effective'

# ---------------------------------------------------------------------------
section '5. 有配置路径的读取失败：全部 fail-closed，不读旧 effective'
# 5a. fetch 失败
new_case 'fetch-failed'
build_repo main 1 1
GIT_FAIL_FETCH=1
export GIT_FAIL_FETCH
run --node dev
unset GIT_FAIL_FETCH
expect_rc 1
expect_err 'fetch-failed'
expect_launcher 0

# 5b. 启动器缺失
new_case 'launcher-missing'
build_repo main 1 1
LAUNCHER_OVERRIDE="$D/no-such-pipeline"
run --node dev
expect_rc 1
expect_err 'launcher-missing'
expect_launcher 0

# 5c. CLI 退出非 0
new_case 'cli-failed'
build_repo main 1 1
STUB_EXIT=1
export STUB_EXIT
run --node dev
unset STUB_EXIT
expect_rc 1
expect_err 'cli-failed'

# 5d. CLI 超时
new_case 'cli-timeout'
build_repo main 1 1
STUB_SLEEP=3
export STUB_SLEEP
EFFECTIVE_CLI_TIMEOUT_SECONDS=1
export EFFECTIVE_CLI_TIMEOUT_SECONDS
run --node dev
unset STUB_SLEEP EFFECTIVE_CLI_TIMEOUT_SECONDS
expect_rc 1
expect_err 'cli-timeout'

# 5e. 非法 JSON
new_case 'invalid-json'
build_repo main 1 1
STUB_JSON="$FIX/invalid.json"
run --node dev
expect_rc 1
expect_err 'invalid-json'

# 5f. effective_version 不支持
new_case 'bad-version'
build_repo main 1 1
STUB_JSON="$FIX/v2.json"
run --node dev
expect_rc 1
expect_err 'unsupported-effective-version'

# 5g. 找不到自己的节点
new_case 'node-not-found'
build_repo main 1 1
STUB_JSON="$FIX/missing-node.json"
run --node qa
expect_rc 1
expect_err 'node-not-found'

# 5h. 节点 id 不在 canonical 集合
new_case 'node-not-canonical'
build_repo main 1 1
run --node bogus
expect_rc 1
expect_err 'node-not-canonical'

# ---------------------------------------------------------------------------
section '6. fetch 60 秒去抖'
new_case 'debounce'
build_repo main 1 1
BASE=1000000
TEST_NOW=$BASE
run --node dev
expect_rc 0
expect_fetch 1
TEST_NOW=$((BASE + 30))
run --node dev
expect_rc 0
expect_fetch 1
TEST_NOW=$((BASE + 61))
run --node dev
expect_rc 0
expect_fetch 2

# ---------------------------------------------------------------------------
section '7. fetch 锁：并发不阻塞、崩溃按 TTL 回收'
# 7a. 别人持锁 → 不 fetch、读现有 ref、不阻塞
new_case 'lock-held'
build_repo main 1 1
BASE=2000000
TEST_NOW=$BASE
mkdir -p "$D/state/fetch.lock"
printf '%s\n' "$BASE" > "$D/state/fetch.lock/started"
run --node dev
expect_rc 0
json '"source": "effective"' && ok '持锁期间仍读到现有 ref' || bad '持锁期间仍读到现有 ref'
expect_fetch 0

# 7b. 锁超龄（崩溃残留）→ TTL 回收后照常 fetch
new_case 'lock-stale'
build_repo main 1 1
BASE=3000000
TEST_NOW=$BASE
mkdir -p "$D/state/fetch.lock"
printf '%s\n' "$((BASE - 120))" > "$D/state/fetch.lock/started"
run --node dev
expect_rc 0
json '"source": "effective"' && ok 'TTL 回收后读到 effective' || bad 'TTL 回收后读到 effective'
expect_fetch 1

# ---------------------------------------------------------------------------
section '8. source 接缝：effective_has_config 码表与 source 安全'

# 8a. 有配置 → 0，且不调 CLI
new_case 'has-config'
build_repo main 1 1
run_has_config
expect_has_rc 0
expect_has_silent
expect_launcher 0

# 8b. ref 存在但没有 pipeline.yaml → 3，且 0 次 CLI 调用
new_case 'has-config-unconfigured'
build_repo main 0 1
run_has_config
expect_has_rc 3
expect_has_silent
expect_launcher 0

# 8c. 探测失败（无 origin，有界 fetch 后仍失败）→ 非 0/3
new_case 'has-config-probe-failed'
build_repo main 0 1
"$REAL_GIT" -C "$PROJ" remote remove origin
run_has_config
expect_has_rc 1
expect_launcher 0

# 8d. ref 不存在且一次有界 fetch 后仍不存在 → 非 0/3，只重探一次
new_case 'has-config-missing-ref'
build_repo main 1 0
run_has_config
expect_has_rc 1
expect_fetch 1
expect_launcher 0

# 8e. source 本身不输出、不退出、不跑 main，函数可被 command -v 找到
new_case 'source-safe'
source_out="$( bash --noprofile --norc -c 'source "$1"' _ "$EFFECTIVE" 2>&1 )"; source_rc=$?
[ "$source_rc" = 0 ] && ok 'source 退出码 0（没有误跑 main）' || bad 'source 退出码 0' "实际 ${source_rc}：${source_out}"
[ -z "$source_out" ] && ok 'source 无输出' || bad 'source 无输出' "stdout/stderr=[$source_out]"
if bash --noprofile --norc -c 'source "$1" >/dev/null 2>&1; command -v effective_has_config >/dev/null' _ "$EFFECTIVE"; then
  ok 'source 后 effective_has_config 可被 command -v 找到'
else
  bad 'source 后 effective_has_config 可被 command -v 找到'
fi

# 8f. source 不改调用方 shell 选项；函数返回 3 不会让调用方整脚本退出
new_case 'source-safe-options'
build_repo main 0 1
opts_out="$( bash --noprofile --norc -c '
  source "$1" >/dev/null 2>&1
  case $- in *e*) exit 11;; esac
  case $- in *u*) exit 12;; esac
  shopt -qo pipefail && exit 13
  effective_has_config "$2"; rc=$?
  [ "$rc" = 3 ] || exit 14
  printf "alive\n"
' _ "$EFFECTIVE" "$PROJ" 2>&1 )"; opts_rc=$?
[ "$opts_rc" = 0 ] && ok 'source 后无 errexit/nounset/pipefail' || bad 'source 选项安全' "rc=$opts_rc out=$opts_out"
[ "$opts_out" = "alive" ] && ok '函数返回 3 后调用方存活' || bad '函数返回 3 后调用方存活' "out=[$opts_out]"

# ---------------------------------------------------------------------------
printf '\n\033[1m结果：%d 通过，%d 失败\033[0m\n' "$PASS" "$FAIL"
if [ "$FAIL" -gt 0 ]; then
  printf '%s\n' "$FAILED_NAMES"
  exit 1
fi
