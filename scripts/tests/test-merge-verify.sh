#!/usr/bin/env bash
# merge-verify.sh 的兄弟仓 env 透传自检：注入生效 / 调用方已设不覆盖 /
# 探测不到不注入也不失败（结论行仍按原格式）；linked worktree 按主检出找兄弟仓；
# MERGE_VERIFY_SIBLING_ENVS 显式映射。
#
# 夹具：临时主检出（带 origin）+ 临时兄弟目录 + 临时 HOME 注册表；用 --sha
# 模式绕开 gh/glab 与网络，不碰真实 ~/.orca/bot-projects.md 与真实兄弟仓。
#
# 用法：./scripts/tests/test-merge-verify.sh
# 退出码：0 全过；1 有失败。
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
MERGE_VERIFY="$ROOT/merge-butler/scripts/merge-verify.sh"
[ -f "$MERGE_VERIFY" ] || { echo "找不到 $MERGE_VERIFY" >&2; exit 2; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/merge-verify-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0
FAILED_NAMES=""
CASE=""
OUT=""
RC=0
MAIN=""
HOME_DIR=""
CAPTURE=""
OUT_ENV=""
SHA=""

ok() { PASS=$((PASS + 1)); printf '  \033[32m✓\033[0m %s\n' "$1"; }
bad() {
  FAIL=$((FAIL + 1))
  FAILED_NAMES="$FAILED_NAMES
  - $CASE: $1${2:+（$2）}"
  printf '  \033[31m✗\033[0m %s\n' "$1"
  [ -n "${2:-}" ] && printf '      %s\n' "$2"
}
section() { printf '\n\033[1m%s\033[0m\n' "$1"; }

# 临时主检出 + 临时注册表（test_cmd 把三个 env 写进 CAPTURE_OUT 后退出 0）
new_case() { # <用例名>
  CASE="$1"
  local d="$WORK/$CASE"
  MAIN="$d/proj/main"
  HOME_DIR="$d/home"
  CAPTURE="$d/capture.sh"
  OUT_ENV="$d/capture.env"
  mkdir -p "$MAIN" "$HOME_DIR/.orca"
  git -C "$MAIN" init -q -b main
  git -C "$MAIN" config user.email test@example.com
  git -C "$MAIN" config user.name "merge-verify test"
  git -C "$MAIN" config commit.gpgsign false
  printf 'demo\n' > "$MAIN/README.md"
  git -C "$MAIN" add -A
  git -C "$MAIN" commit -q -m init
  git -C "$MAIN" remote add origin https://github.com/acme/demo.git
  SHA="$(git -C "$MAIN" rev-parse HEAD)"
  cat > "$CAPTURE" <<'CAP'
#!/usr/bin/env bash
{
  printf 'PIPELINE_PLUGIN_DIR=%s\n' "${PIPELINE_PLUGIN_DIR:-<unset>}"
  printf 'PROJECTS_VIEWER_DIR=%s\n' "${PROJECTS_VIEWER_DIR:-<unset>}"
  printf 'NANOBOT_DIR=%s\n' "${NANOBOT_DIR:-<unset>}"
  printf 'PWD=%s\n' "$PWD"
} > "${CAPTURE_OUT:?}"
echo '# pass 1'
exit 0
CAP
  chmod +x "$CAPTURE"
  printf '%s\n' \
    '| slug | path | remote | default_branch | test_cmd |' \
    '|---|---|---|---|---|' \
    "| demo | $MAIN | https://github.com/acme/demo.git | main | bash '$CAPTURE' |" \
    > "$HOME_DIR/.orca/bot-projects.md"
  printf '\n--- %s ---\n' "$CASE"
}

# 只建指定的兄弟目录，其余不建（覆盖「探测不到」）
make_siblings() {
  local name
  for name in "$@"; do
    case "$name" in
      plugin) mkdir -p "$WORK/$CASE/proj/acme-plugin" ;;
      viewer) mkdir -p "$WORK/$CASE/gitlab/acme-api" ;;
      nanobot) mkdir -p "$WORK/$CASE/ai-model/acme-lib" ;;
    esac
  done
}

# 不带三个同名 env 跑：测「探测 + 注入」
run_clean() {
  local repo="${1:-$MAIN}"
  OUT="$(env -u PIPELINE_PLUGIN_DIR -u PROJECTS_VIEWER_DIR -u NANOBOT_DIR \
    -u MERGE_VERIFY_SIBLING_ENVS \
    HOME="$HOME_DIR" CAPTURE_OUT="$OUT_ENV" \
    bash "$MERGE_VERIFY" --sha "$SHA" "$repo" 2>&1)"
  RC=$?
}

# 带调用方 env 跑：测「已设不覆盖」/ 显式映射
run_with() { # <VAR=value>...
  OUT="$(env -u PIPELINE_PLUGIN_DIR -u PROJECTS_VIEWER_DIR -u NANOBOT_DIR \
    -u MERGE_VERIFY_SIBLING_ENVS "$@" \
    HOME="$HOME_DIR" CAPTURE_OUT="$OUT_ENV" \
    bash "$MERGE_VERIFY" --sha "$SHA" "$MAIN" 2>&1)"
  RC=$?
}

realpath_dir() { (cd "$1" 2>/dev/null && pwd -P); }

expect_rc() {
  if [ "$RC" = "$1" ]; then ok "$2（rc=${RC}）"; else bad "$2" "期望 rc=$1 实际 rc=${RC}，输出：$(printf '%s' "$OUT" | tr '\n' '|')"; fi
}
expect_out() {
  if printf '%s' "$OUT" | grep -qE "$1"; then ok "$2"; else bad "$2" "输出里没有 /$1/：$(printf '%s' "$OUT" | tr '\n' '|')"; fi
}
expect_no_out() {
  if printf '%s' "$OUT" | grep -qE "$1"; then bad "$2" "输出里不该有 /$1/：$(printf '%s' "$OUT" | tr '\n' '|')"; else ok "$2"; fi
}

# 断言 test_cmd 里看到的某个 env 值（<unset> 表示没注入；@前缀 = 按 -P 归一目录）
expect_seen() { # <VAR> <期望值|@<目录>>
  local got want="$2"
  case "$want" in
    @*) want="$(realpath_dir "${want#@}")" ;;
  esac
  got="$(sed -n "s/^$1=//p" "$OUT_ENV" 2>/dev/null)"
  if [ "$got" = "$want" ]; then
    ok "test_cmd 里 $1=$want"
  else
    bad "test_cmd 里 $1=$want" "实际 ${got:-<无>}（capture：$(tr '\n' '|' < "$OUT_ENV" 2>/dev/null)）"
  fi
}

expect_no_leftover_worktree() {
  local n
  n="$(git -C "$MAIN" worktree list 2>/dev/null | wc -l | tr -d ' ')"
  if [ "$n" = 1 ]; then ok '临时 worktree 已清理（主检出只剩自己）'; else bad '临时 worktree 已清理（主检出只剩自己）' "worktree list 有 $n 条"; fi
}

printf 'merge-verify.sh 兄弟仓 env 透传自检（临时仓 + 临时 HOME）\n'

# ---------------------------------------------------------------------------
section '1. 三个兄弟仓都在：注入生效，结论行格式不变'

new_case 'inject-all'
make_siblings plugin viewer nanobot
run_clean
expect_rc 0 '复测退出 0（结论 PASS）'
expect_out '^VERIFY PASS sha=[0-9a-f]{8} cmd=' 'VERIFY PASS 结论行格式不变'
expect_seen PIPELINE_PLUGIN_DIR "@$WORK/$CASE/proj/acme-plugin"
expect_seen PROJECTS_VIEWER_DIR "@$WORK/$CASE/gitlab/acme-api"
expect_seen NANOBOT_DIR "@$WORK/$CASE/ai-model/acme-lib"
expect_out '^VERIFY ENV .*PIPELINE_PLUGIN_DIR=' 'VERIFY ENV 行列出生效的 PIPELINE_PLUGIN_DIR'
expect_out '^VERIFY ENV .*PROJECTS_VIEWER_DIR=' 'VERIFY ENV 行列出生效的 PROJECTS_VIEWER_DIR'
expect_out '^VERIFY ENV .*NANOBOT_DIR=' 'VERIFY ENV 行列出生效的 NANOBOT_DIR'
expect_no_leftover_worktree
if [ "$(sed -n 's/^PWD=//p' "$OUT_ENV")" != "$(realpath_dir "$MAIN")" ]; then
  ok 'test_cmd 仍跑在临时 worktree（不是主检出）'
else
  bad 'test_cmd 仍跑在临时 worktree（不是主检出）' 'capture 的 PWD 等于主检出'
fi

# ---------------------------------------------------------------------------
section '2. 调用方已设：不覆盖，也不在 VERIFY ENV 里重复列'

new_case 'preserve-caller'
make_siblings plugin viewer nanobot
CUSTOM="$WORK/$CASE/custom-plugin"
mkdir -p "$CUSTOM"
run_with PIPELINE_PLUGIN_DIR="$CUSTOM"
expect_rc 0 '复测退出 0'
expect_out '^VERIFY PASS sha=[0-9a-f]{8} cmd=' 'VERIFY PASS 结论行格式不变'
expect_seen PIPELINE_PLUGIN_DIR "$CUSTOM"
expect_seen PROJECTS_VIEWER_DIR "@$WORK/$CASE/gitlab/acme-api"
expect_seen NANOBOT_DIR "@$WORK/$CASE/ai-model/acme-lib"
expect_no_out '^VERIFY ENV .*PIPELINE_PLUGIN_DIR=' 'VERIFY ENV 不再列调用方已设的 PIPELINE_PLUGIN_DIR'
expect_out '^VERIFY ENV .*NANOBOT_DIR=' 'VERIFY ENV 仍列本轮注入的 NANOBOT_DIR'

# ---------------------------------------------------------------------------
section '3. 探测不到：不注入、不失败，结论只按 test_cmd 自身'

new_case 'no-siblings'
run_clean
expect_rc 0 '没有兄弟仓也不失败（rc=0）'
expect_out '^VERIFY PASS sha=[0-9a-f]{8} cmd=' '结论仍是 VERIFY PASS'
expect_seen PIPELINE_PLUGIN_DIR '<unset>'
expect_seen PROJECTS_VIEWER_DIR '<unset>'
expect_seen NANOBOT_DIR '<unset>'
expect_no_out '^VERIFY ENV' '没有实际注入时不打 VERIFY ENV'

# ---------------------------------------------------------------------------
section '4. 只探到一部分：只注入探到的那个'

new_case 'partial-siblings'
make_siblings plugin
run_clean
expect_rc 0 '部分兄弟仓：退出 0'
expect_seen PIPELINE_PLUGIN_DIR "@$WORK/$CASE/proj/acme-plugin"
expect_seen PROJECTS_VIEWER_DIR '<unset>'
expect_seen NANOBOT_DIR '<unset>'
expect_out '^VERIFY ENV .*PIPELINE_PLUGIN_DIR=' 'VERIFY ENV 列出探到的 PIPELINE_PLUGIN_DIR'
expect_no_out '^VERIFY ENV .*NANOBOT_DIR=' 'VERIFY ENV 不列没探到的 NANOBOT_DIR'

# ---------------------------------------------------------------------------
section '5. linked worktree：仍按主检出的 git-common-dir 找兄弟仓'

new_case 'linked-worktree'
LINKED="$WORK/$CASE/linked"
git -C "$MAIN" worktree add -q -b linked "$LINKED"
make_siblings plugin viewer nanobot
run_clean "$LINKED"
expect_rc 0 'linked worktree 复测退出 0'
expect_out '^VERIFY PASS sha=[0-9a-f]{8} cmd=' 'VERIFY PASS 结论行格式不变'
expect_seen PIPELINE_PLUGIN_DIR "@$WORK/$CASE/proj/acme-plugin"
expect_seen PROJECTS_VIEWER_DIR "@$WORK/$CASE/gitlab/acme-api"
expect_seen NANOBOT_DIR "@$WORK/$CASE/ai-model/acme-lib"
expect_out '^VERIFY ENV .*PIPELINE_PLUGIN_DIR=' 'linked worktree 也列 VERIFY ENV'

# ---------------------------------------------------------------------------
section '6. 显式 MERGE_VERIFY_SIBLING_ENVS：按配置映射注入（相对路径按主检出）'

new_case 'explicit-envs'
mkdir -p "$MAIN/alt-plugin"
run_with "MERGE_VERIFY_SIBLING_ENVS=PIPELINE_PLUGIN_DIR=alt-plugin"
expect_rc 0 '显式映射复测退出 0'
expect_out '^VERIFY PASS sha=[0-9a-f]{8} cmd=' 'VERIFY PASS 结论行格式不变'
expect_seen PIPELINE_PLUGIN_DIR "@$MAIN/alt-plugin"
expect_seen PROJECTS_VIEWER_DIR '<unset>'
expect_seen NANOBOT_DIR '<unset>'
expect_out '^VERIFY ENV .*PIPELINE_PLUGIN_DIR=' 'VERIFY ENV 列出显式映射注入的 env'
expect_no_out '^VERIFY ENV .*NANOBOT_DIR=' '显式映射时不注入未列出的默认 env'

# ---------------------------------------------------------------------------
printf '\n\033[1m结果：%d 通过，%d 失败\033[0m\n' "$PASS" "$FAIL"
if [ "$FAIL" -gt 0 ]; then
  printf '%s\n' "$FAILED_NAMES"
  exit 1
fi
