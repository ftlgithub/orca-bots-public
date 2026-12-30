#!/usr/bin/env bash
# scripts/scan-compare.sh 的自检：临时项目仓 + 临时注册表 + 临时 PATH 桩 node。
# 覆盖显式 --board-cli / BOARD_CLI、默认 slug 自动定位、--plugin-slug /
# BOARD_PLUGIN_SLUG 覆盖、--registry / BOARD_REGISTRY 生效、缺 CLI / 缺
# board.ts → exit 2，以及双源比对 rc 0/1、--json、脏工作树警告。
# 不读写真实 ~/.orca、不碰真实项目仓。
#
# 用法：
#   ./scripts/tests/test-scan-compare.sh          # 跑全部用例
#   ./scripts/tests/test-scan-compare.sh -v       # 额外打印每个用例
#
# 退出码：0 全过；1 有失败。
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
SCAN="$ROOT/scripts/scan-compare.sh"
VERBOSE=0
[ "${1:-}" = "-v" ] && VERBOSE=1

[ -x "$SCAN" ] || { echo "找不到可执行的 $SCAN" >&2; exit 2; }
REAL_GIT="$(command -v git)"
[ -n "$REAL_GIT" ] || { echo "需要 git" >&2; exit 2; }
export REAL_GIT

WORK="$(mktemp -d "${TMPDIR:-/tmp}/scan-compare-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

STUB_BIN="$WORK/bin"
FIX="$WORK/fixtures"
HOME_FAKE="$WORK/home"
mkdir -p "$STUB_BIN" "$FIX" "$HOME_FAKE"

# 桩：node。记录被调用的 CLI 路径与全部参数，输出夹具 JSON。
cat > "$STUB_BIN/node" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "${NODE_STUB_LOG:-/dev/null}"
printf '%s\n' "$*" >> "${NODE_STUB_ARGS:-/dev/null}"
if [ -n "${NODE_STUB_EXIT:-}" ]; then
  echo "stub node: configured failure" >&2
  exit "$NODE_STUB_EXIT"
fi
cat "${NODE_STUB_JSON:?NODE_STUB_JSON not set}"
STUB
chmod +x "$STUB_BIN/node"
PATH_READER="$STUB_BIN:$PATH"

# ---- 夹具 ------------------------------------------------------------------
cat > "$FIX/match.json" <<'JSON'
{"tickets": [{"key": "feature/001", "status": "ready-for-agent"}], "errors": []}
JSON

cat > "$FIX/diff.json" <<'JSON'
{"tickets": [{"key": "feature/001", "status": "in-progress"}], "errors": []}
JSON

cat > "$FIX/empty.json" <<'JSON'
{"tickets": [], "errors": []}
JSON

cat > "$FIX/extra.json" <<'JSON'
{"tickets": [{"key": "feature/001", "status": "ready-for-agent"}, {"key": "other/002", "status": "done"}], "errors": []}
JSON

PROJ="$WORK/acme-api"
mkdir -p "$PROJ/.scratch/feature/issues"
cat > "$PROJ/.scratch/feature/issues/001-first.md" <<'MD'
# 001 first

**Status:** ready-for-agent
MD
"$REAL_GIT" init -q "$PROJ"
"$REAL_GIT" -C "$PROJ" config user.email t@example.com
"$REAL_GIT" -C "$PROJ" config user.name test
"$REAL_GIT" -C "$PROJ" config commit.gpgsign false
"$REAL_GIT" -C "$PROJ" add -A
"$REAL_GIT" -C "$PROJ" commit -q -m init

PLUGIN_DIR="$WORK/acme-plugin"
CUSTOM_DIR="$WORK/custom-plugin"
NOCLI_DIR="$WORK/no-cli-plugin"
EXPLICIT_DIR="$WORK/explicit-cli"
mkdir -p "$PLUGIN_DIR/cli" "$CUSTOM_DIR/cli" "$NOCLI_DIR" "$EXPLICIT_DIR"
printf '// acme plugin board\n' > "$PLUGIN_DIR/cli/board.ts"
printf '// custom plugin board\n' > "$CUSTOM_DIR/cli/board.ts"
printf '// explicit board\n' > "$EXPLICIT_DIR/board.ts"
EXPLICIT_CLI="$EXPLICIT_DIR/board.ts"

REG="$WORK/registry.md"
cat > "$REG" <<REGEOF
# 测试注册表

| slug | path | remote |
|---|---|---|
| acme-api | $PROJ | none |
| acme-plugin | $PLUGIN_DIR | none |
| custom-plugin | $CUSTOM_DIR | none |
| no-cli-plugin | $NOCLI_DIR | none |
| empty-path |  | none |
REGEOF

ALT_REG="$WORK/alt-registry.md"
cat > "$ALT_REG" <<REGEOF
# 另一份注册表

| slug | path | remote |
|---|---|---|
| alt-project | $PROJ | none |
| acme-plugin | $PLUGIN_DIR | none |
REGEOF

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
  D="$WORK/case-$CASE"
  mkdir -p "$D"
  : > "$D/calls"
  : > "$D/args"
  NODE_JSON="$FIX/match.json"
  unset BOARD_CLI BOARD_REGISTRY BOARD_PLUGIN_SLUG NODE_STUB_EXIT
  [ "$VERBOSE" = 1 ] && printf '\n--- %s ---\n' "$CASE"
}

# run_scan <参数...>：stdout 存 OUT，rc 存 RC，stderr 落盘。
run_scan() {
  local rc=0
  OUT="$( PATH="$PATH_READER" \
    HOME="$HOME_FAKE" \
    NODE_STUB_LOG="$D/calls" NODE_STUB_ARGS="$D/args" \
    NODE_STUB_JSON="$NODE_JSON" NODE_STUB_EXIT="${NODE_STUB_EXIT:-}" \
    "$SCAN" "$@" 2>"$D/stderr" )" || rc=$?
  RC="$rc"
}

stdout_has() { printf '%s' "$OUT" | grep -qF "$1"; }
stderr_has() { grep -qF -- "$1" "$D/stderr"; }
calls_count() { if [ -f "$D/calls" ]; then wc -l < "$D/calls" | tr -d ' '; else printf '0'; fi; }
first_cli() { head -1 "$D/calls" 2>/dev/null; }
expect_rc() { if [ "$RC" = "$1" ]; then ok "退出码 $1"; else bad "退出码" "期望 $1 实际 ${RC}；stderr=$(tr '\n' '|' < "$D/stderr")"; fi; }
expect_cli() { local got; got="$(first_cli)"; if [ "$got" = "$1" ]; then ok "调用 CLI 路径正确"; else bad "调用 CLI 路径" "期望 $1 实际 ${got}"; fi; }
expect_calls() { local n; n="$(calls_count)"; if [ "$n" = "$1" ]; then ok "node 调用 $1 次"; else bad "node 调用 $1 次" "实际 ${n} 次"; fi; }
expect_usage_hint() {
  if stderr_has '--board-cli <path/to/board.ts>' && stderr_has '--plugin-slug <slug>'; then
    ok 'stderr 提示 --board-cli / --plugin-slug'
  else
    bad 'stderr 提示 --board-cli / --plugin-slug' "stderr=$(tr '\n' '|' < "$D/stderr")"
  fi
}

printf 'scan-compare 自检（夹具 + 桩 node）\n'

# ---------------------------------------------------------------------------
section '1. 显式 CLI 优先（--board-cli / BOARD_CLI）'
new_case 'explicit-flag'
run_scan "$PROJ" --board-cli "$EXPLICIT_CLI" --registry "$REG"
expect_rc 0
expect_calls 1
expect_cli "$EXPLICIT_CLI"
stdout_has '两源一致' && ok '输出两源一致' || bad '输出两源一致' "stdout=$OUT"
if [ -s "$D/stderr" ]; then bad 'stderr 为空' "stderr=$(tr '\n' '|' < "$D/stderr")"; else ok 'stderr 为空'; fi

new_case 'explicit-env'
export BOARD_CLI="$EXPLICIT_CLI"
run_scan "$PROJ" --registry "$REG"
unset BOARD_CLI
expect_rc 0
expect_calls 1
expect_cli "$EXPLICIT_CLI"

new_case 'explicit-missing'
run_scan "$PROJ" --registry "$REG" --board-cli "$WORK/no-such-board.ts"
expect_rc 2
expect_calls 0
expect_usage_hint
stderr_has 'no-such-board.ts' && ok 'stderr 指出缺失的 CLI 路径' || bad 'stderr 指出缺失的 CLI 路径' "stderr=$(tr '\n' '|' < "$D/stderr")"

# ---------------------------------------------------------------------------
section '2. 未给 CLI：默认 slug 自动定位'
new_case 'auto-default-slug'
run_scan "$PROJ" --registry "$REG"
expect_rc 0
expect_calls 1
expect_cli "$PLUGIN_DIR/cli/board.ts"
stdout_has '两源一致' && ok '输出两源一致' || bad '输出两源一致' "stdout=$OUT"

# ---------------------------------------------------------------------------
section '3. 插件 slug 可配置（--plugin-slug / BOARD_PLUGIN_SLUG）'
new_case 'flag-plugin-slug'
run_scan "$PROJ" --registry "$REG" --plugin-slug custom-plugin
expect_rc 0
expect_cli "$CUSTOM_DIR/cli/board.ts"

new_case 'env-plugin-slug'
export BOARD_PLUGIN_SLUG='custom-plugin'
run_scan "$PROJ" --registry "$REG"
unset BOARD_PLUGIN_SLUG
expect_rc 0
expect_cli "$CUSTOM_DIR/cli/board.ts"

new_case 'flag-overrides-env-slug'
export BOARD_PLUGIN_SLUG='custom-plugin'
run_scan "$PROJ" --registry "$REG" --plugin-slug acme-plugin
unset BOARD_PLUGIN_SLUG
expect_rc 0
expect_cli "$PLUGIN_DIR/cli/board.ts"

# ---------------------------------------------------------------------------
section '4. 注册表参数对项目查找与自动定位同时生效'
new_case 'registry-flag'
run_scan alt-project --registry "$ALT_REG"
expect_rc 0
expect_cli "$PLUGIN_DIR/cli/board.ts"
stdout_has '项目 alt-project' && ok '按注册表查到项目 alt-project' || bad '按注册表查到项目 alt-project' "stdout=$OUT"
grep -qF -- "--registry $ALT_REG" "$D/args" && ok '注册表路径透传给 board CLI' || bad '注册表路径透传给 board CLI' "args=$(tr '\n' '|' < "$D/args")"

new_case 'registry-env'
export BOARD_REGISTRY="$ALT_REG"
run_scan alt-project
unset BOARD_REGISTRY
expect_rc 0
expect_cli "$PLUGIN_DIR/cli/board.ts"
stdout_has '项目 alt-project' && ok 'BOARD_REGISTRY 生效' || bad 'BOARD_REGISTRY 生效' "stdout=$OUT"

# ---------------------------------------------------------------------------
section '5. 缺插件 / 缺 board.ts / 路径为空 → exit 2'
new_case 'missing-plugin'
run_scan "$PROJ" --registry "$REG" --plugin-slug absent-plugin
expect_rc 2
expect_calls 0
expect_usage_hint
stderr_has 'absent-plugin' && ok 'stderr 带出插件 slug' || bad 'stderr 带出插件 slug' "stderr=$(tr '\n' '|' < "$D/stderr")"

new_case 'missing-board-ts'
run_scan "$PROJ" --registry "$REG" --plugin-slug no-cli-plugin
expect_rc 2
expect_calls 0
expect_usage_hint

new_case 'empty-plugin-path'
run_scan "$PROJ" --registry "$REG" --plugin-slug empty-path
expect_rc 2
expect_calls 0
expect_usage_hint

new_case 'missing-registry'
run_scan "$PROJ" --registry "$WORK/no-such-registry.md"
expect_rc 2
expect_calls 0
expect_usage_hint

# ---------------------------------------------------------------------------
section '6. 双源比对语义：rc 0 / rc 1、只在一侧、--json、脏工作树警告'
new_case 'status-diff'
NODE_JSON="$FIX/diff.json"
run_scan "$PROJ" --registry "$REG"
expect_rc 1
stdout_has '状态不一致' && ok '列出状态不一致' || bad '列出状态不一致' "stdout=$OUT"
stdout_has 'feature/001' && stdout_has 'grep=ready-for-agent' && stdout_has 'board=in-progress' \
  && ok '状态差异内容正确' || bad '状态差异内容正确' "stdout=$OUT"
stdout_has '有差异，先别切扫描' && ok '差异提示正确' || bad '差异提示正确' "stdout=$OUT"

new_case 'only-grep'
NODE_JSON="$FIX/empty.json"
run_scan "$PROJ" --registry "$REG"
expect_rc 1
stdout_has '只在 grep' && stdout_has 'feature/001' && ok '列出只在 grep 的票' || bad '列出只在 grep 的票' "stdout=$OUT"

new_case 'only-board'
NODE_JSON="$FIX/extra.json"
run_scan "$PROJ" --registry "$REG"
expect_rc 1
stdout_has '只在 board' && stdout_has 'other/002' && ok '列出只在 board 的票' || bad '列出只在 board 的票' "stdout=$OUT"

new_case 'json-diff'
NODE_JSON="$FIX/diff.json"
run_scan "$PROJ" --registry "$REG" --json
expect_rc 1
if python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["slug"] == "acme-api", d
assert d["grepCount"] == 1 and d["boardCount"] == 1, d
assert d["onlyGrep"] == [] and d["onlyBoard"] == [], d
assert d["statusDiff"] == [{"key": "feature/001", "grep": "ready-for-agent", "board": "in-progress"}], d
assert d["ok"] is False, d
' "$OUT" 2>"$D/json-err"; then
  ok '--json 输出结构正确'
else
  bad '--json 输出结构正确' "$(tr '\n' '|' < "$D/json-err")"
fi

new_case 'json-match'
run_scan "$PROJ" --registry "$REG" --json
expect_rc 0
if python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["ok"] is True, d
assert d["onlyGrep"] == [] and d["onlyBoard"] == [] and d["statusDiff"] == [], d
' "$OUT" 2>"$D/json-err"; then
  ok '--json 一致时 ok=true'
else
  bad '--json 一致时 ok=true' "$(tr '\n' '|' < "$D/json-err")"
fi

new_case 'dirty-worktree'
printf '\n<!-- dirty -->\n' >> "$PROJ/.scratch/feature/issues/001-first.md"
run_scan "$PROJ" --registry "$REG"
"$REAL_GIT" -C "$PROJ" checkout -q -- .scratch/feature/issues/001-first.md
expect_rc 0
stderr_has '警告' && ok '脏工作树打印警告' || bad '脏工作树打印警告' "stderr=$(tr '\n' '|' < "$D/stderr")"
stdout_has '两源一致' && ok '脏工作树仍完成比对' || bad '脏工作树仍完成比对' "stdout=$OUT"

# ---------------------------------------------------------------------------
printf '\n\033[1m结果：%d 通过，%d 失败\033[0m\n' "$PASS" "$FAIL"
if [ "$FAIL" -gt 0 ]; then
  printf '%s\n' "$FAILED_NAMES"
  exit 1
fi
