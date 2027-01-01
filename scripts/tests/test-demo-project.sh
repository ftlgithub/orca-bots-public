#!/usr/bin/env bash
# create-demo-project.sh 的自检：生成物、git/origin、本地票状态机闭环、register-project 兼容。
# 只用临时 HOME / 临时目录，不碰真实 Orca、真实注册表与真实项目。
#
# 用法：./scripts/tests/test-demo-project.sh
# 退出码：0 全过；1 有失败。
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CREATE="$ROOT/scripts/create-demo-project.sh"
TICKET="$ROOT/scripts/ticket.sh"
REGISTER="$ROOT/scripts/register-project.sh"
REVIEW_GATE="$ROOT/scripts/review-gate.sh"
[ -f "$CREATE" ] || { echo "找不到 $CREATE" >&2; exit 2; }
[ -f "$TICKET" ] || { echo "找不到 $TICKET" >&2; exit 2; }
[ -f "$REVIEW_GATE" ] || { echo "找不到 $REVIEW_GATE" >&2; exit 2; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/demo-project-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0
FAILED_NAMES=""
CASE=""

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

export HOME="$WORK/home"
export ORCA_BOT_PROJECTS="$WORK/bot-projects.md"
export ORCA_BOT_PROJECTS_TEMPLATE="$ROOT/templates/bot-projects.md"
export SCAN_CLAIM_DIR="$WORK/scan-locks"
export GIT_CONFIG_NOSYSTEM=1
mkdir -p "$HOME" "$WORK" "$WORK/bin"
export PATH="$WORK/bin:$PATH"
export STUB_ORCA_REPOS_FILE="$WORK/orca-repos.json"
export STUB_ORCA_CALLS="$WORK/orca-calls.log"
printf '{"ok":true,"result":{"repos":[]}}\n' > "$STUB_ORCA_REPOS_FILE"
: > "$STUB_ORCA_CALLS"
cat > "$WORK/bin/orca" <<'STUB'
#!/usr/bin/env bash
python3 - "$@" <<'PY'
import json, os, sys
args = sys.argv[1:]
repos_file = os.environ["STUB_ORCA_REPOS_FILE"]
calls_file = os.environ["STUB_ORCA_CALLS"]
if args[:2] == ["repo", "list"]:
    if os.environ.get("STUB_ORCA_LIST_FAIL") == "1":
        print("list failed", file=sys.stderr)
        sys.exit(1)
    try:
        sys.stdout.write(open(repos_file, encoding="utf-8").read())
    except Exception:
        print('{"ok":true,"result":{"repos":[]}}')
    sys.exit(0)
if args[:2] == ["repo", "add"]:
    with open(calls_file, "a", encoding="utf-8") as fh:
        fh.write("repo-add %s\n" % " ".join(args))
    if os.environ.get("STUB_ORCA_ADD_FAIL") == "1":
        print("add failed", file=sys.stderr)
        sys.exit(1)
    target = args[args.index("--path") + 1] if "--path" in args and args.index("--path") + 1 < len(args) else ""
    try:
        doc = json.load(open(repos_file, encoding="utf-8"))
    except Exception:
        doc = {"ok": True, "result": {"repos": []}}
    repos = doc.setdefault("result", {}).setdefault("repos", [])
    if not any(isinstance(r, dict) and r.get("path") == target for r in repos):
        repos.append({"path": target})
    json.dump(doc, open(repos_file, "w", encoding="utf-8"), ensure_ascii=False)
    print("added " + target)
    sys.exit(0)
print("stub orca unexpected: " + " ".join(args), file=sys.stderr)
sys.exit(9)
PY
STUB
chmod +x "$WORK/bin/orca"

OUT=""
RC=0
run_create() { OUT="$(bash "$CREATE" "$@" 2>&1)"; RC=$?; }
run_ticket() { # <demo-dir> <args...>
  local d="$1"; shift
  OUT="$( (cd "$d" && bash ./scripts/ticket.sh "$@" --local .scratch/demo/issues) 2>&1 )"; RC=$?
}
status_of() { sed -n 's/^\*\*Status:\*\*[[:space:]]*//p' "$1" | head -1; }
badge_of() { awk '/^\*\*Status:\*\*/ { if (NR > 1) print prev; exit } { prev = $0 }' "$1"; }
mr_of() { sed -n 's/^\*\*MR:\*\*[[:space:]]*//p' "$1" | head -1; }

# ---------------------------------------------------------------------------
section '1. 用法与参数校验'
new_case '--help'
run_create --help
[ "$RC" -eq 0 ] && ok '--help exit 0' || bad '--help 应 exit 0' "rc=$RC $OUT"
case "$OUT" in *'用法'*|*'create-demo-project.sh <目录>'*) ok 'help 输出用法' ;; *) bad 'help 应输出用法' "$OUT" ;; esac

new_case '缺参数'
run_create
[ "$RC" -eq 2 ] && ok '无参数 exit 2' || bad '无参数应 exit 2' "rc=$RC $OUT"

new_case '未知参数'
run_create --no-such-flag
[ "$RC" -eq 2 ] && ok '未知参数 exit 2' || bad '未知参数应 exit 2' "rc=$RC $OUT"

new_case '目标已存在且非空时拒绝'
mkdir -p "$WORK/nonempty"
printf 'keep\n' > "$WORK/nonempty/README.md"
run_create "$WORK/nonempty"
[ "$RC" -eq 1 ] && ok '非空目录 exit 1' || bad '非空目录应 exit 1' "rc=$RC $OUT"
[ "$(cat "$WORK/nonempty/README.md")" = 'keep' ] && ok '非空目录原有文件未被覆盖' || bad '非空目录原有文件被改'
[ ! -e "$WORK/nonempty/.git" ] && ok '非空目录未建 git 仓库' || bad '非空目录不应建 git 仓库'

new_case '空目录可复用'
mkdir -p "$WORK/empty-demo"
run_create "$WORK/empty-demo"
[ "$RC" -eq 0 ] && ok '已有空目录 exit 0' || bad '已有空目录应 exit 0' "rc=$RC $OUT"
[ -f "$WORK/empty-demo/.scratch/demo/issues/01-demo-ticket.md" ] && ok '空目录里生成了示例票' || bad '空目录里缺示例票'

# ---------------------------------------------------------------------------
section '2. 生成物与 git 仓库'
DEMO="$WORK/中文 demo"
new_case '生成 demo 项目'
run_create "$DEMO"
[ "$RC" -eq 0 ] && ok 'exit 0' || bad '应 exit 0' "rc=$RC $OUT"
for f in README.md .gitignore docs/agents/handoff.md scripts/ticket.sh scripts/predicates.sh \
         .scratch/demo/issues/01-demo-ticket.md .scratch/demo/issues/02-demo-ticket.md; do
  [ -f "$DEMO/$f" ] && ok "存在 $f" || bad "缺 $f"
done
[ -x "$DEMO/scripts/ticket.sh" ] && ok 'scripts/ticket.sh 可执行' || bad 'scripts/ticket.sh 没有可执行位'
cmp -s "$ROOT/docs/agents/handoff.md" "$DEMO/docs/agents/handoff.md" && ok 'handoff.md 与源一致' || bad 'handoff.md 与源不一致'
cmp -s "$ROOT/scripts/predicates.sh" "$DEMO/scripts/predicates.sh" && ok 'predicates.sh 与源一致' || bad 'predicates.sh 与源不一致'
cmp -s "$ROOT/scripts/ticket.sh" "$DEMO/scripts/ticket.sh" && ok 'ticket.sh 与源一致' || bad 'ticket.sh 与源不一致'

T1="$DEMO/.scratch/demo/issues/01-demo-ticket.md"
T2="$DEMO/.scratch/demo/issues/02-demo-ticket.md"
[ "$(status_of "$T1")" = 'ready-for-agent' ] && ok '01 初始 ready-for-agent' || bad '01 初始状态不对' "$(status_of "$T1")"
[ "$(badge_of "$T1")" = '> 🔵' ] && ok '01 徽章行在 Status 上一行（🔵）' || bad '01 徽章行不对' "$(badge_of "$T1")"
grep -q '^\*\*Blocked by:\*\* 01$' "$T2" && ok '02 blocked by 01' || bad '02 缺 Blocked by: 01'
for _t in "$T1" "$T2"; do
  case "$(mr_of "$_t")" in
    n/a | local) ok "$(basename "$_t") 票面 MR 明确为 n/a/local" ;;
    *) bad "$(basename "$_t") 票面 MR 应为明确 n/a/local" "实际：$(mr_of "$_t")" ;;
  esac
done
grep -q '^\*\*模块:\*\*' "$T1" && grep -q '^\*\*测试 seam:\*\*' "$T1" && ok '票含 模块 / 测试 seam 字段' || bad '票缺 模块 / 测试 seam'
! git -C "$DEMO" check-ignore -q .scratch && ok '.scratch 未被忽略' || bad '.scratch 被 .gitignore 忽略'
git -C "$DEMO" ls-files --error-unmatch .scratch/demo/issues/01-demo-ticket.md >/dev/null 2>&1 && ok '示例票已提交进 git' || bad '示例票未进 git'
[ -z "$(git -C "$DEMO" status --porcelain)" ] && ok '初始工作区干净' || bad '初始工作区不干净' "$(git -C "$DEMO" status --porcelain)"
[ "$(git -C "$DEMO" symbolic-ref --short HEAD 2>/dev/null)" = 'main' ] && ok '默认分支 main' || bad '默认分支不是 main'
[ -n "$(git -C "$DEMO" remote get-url origin 2>/dev/null || true)" ] && ok 'origin remote 存在' || bad '缺 origin remote'
git -C "$DEMO" rev-parse --verify --quiet refs/remotes/origin/main >/dev/null && ok 'origin/main 存在' || bad '缺 origin/main'
DEMO_REAL="$(cd "$DEMO" && pwd -P)"
[ "$(git -C "$DEMO" remote get-url origin 2>/dev/null)" = "$DEMO_REAL" ] && ok 'origin 指向 demo 仓库自身' || bad 'origin 未指向 demo 自身' "$(git -C "$DEMO" remote get-url origin 2>/dev/null)"
[ "$(git -C "$DEMO" config --get receive.denyCurrentBranch 2>/dev/null)" = 'ignore' ] && ok 'receive.denyCurrentBranch=ignore（可本地 push）' || bad '缺 receive.denyCurrentBranch=ignore'
case "$OUT" in *init-project.sh*'demo'*'--watcher none'*) ok '输出提示 init-project 命令' ;; *) bad '输出缺 init-project 提示' "$OUT" ;; esac

new_case 'review-gate 放行生成的 demo（origin 本机路径 + MR n/a）'
for _t in "$T1" "$T2"; do
  OUT="$(bash "$REVIEW_GATE" --ticket "$_t" --repo "$DEMO" 2>&1)"; RC=$?
  [ "$RC" -eq 0 ] && ok "$(basename "$_t") review-gate 放行（rc=0）" || bad "$(basename "$_t") review-gate 应 rc=0" "rc=$RC $OUT"
  case "$OUT" in *'result=ok reason=local-no-mr'*) ok "$(basename "$_t") 输出 result=ok reason=local-no-mr" ;; *) bad "$(basename "$_t") 缺 result=ok reason=local-no-mr" "$OUT" ;; esac
done

new_case '真实托管 remote + MR: n/a 仍拒绝'
HOSTED="$WORK/hosted-demo"
mkdir -p "$HOSTED/.scratch/demo/issues"
git -C "$HOSTED" init -q
git -C "$HOSTED" symbolic-ref HEAD refs/heads/main
git -C "$HOSTED" remote add origin https://github.com/acme/hosted-demo.git
cat > "$HOSTED/.scratch/demo/issues/01-demo-ticket.md" <<'EOF'
# 01: hosted fixture

**Status:** in-review

**MR:** n/a
EOF
OUT="$(bash "$REVIEW_GATE" --ticket "$HOSTED/.scratch/demo/issues/01-demo-ticket.md" --repo "$HOSTED" 2>&1)"; RC=$?
[ "$RC" -eq 2 ] && ok '托管 remote + MR: n/a 仍 rc=2' || bad '托管 remote + MR: n/a 应 rc=2' "rc=$RC $OUT"
case "$OUT" in *'error=no-mr'*) ok '托管 remote 输出 error=no-mr' ;; *) bad '托管 remote 缺 error=no-mr' "$OUT" ;; esac

# ---------------------------------------------------------------------------
section '3. 本地票状态机闭环（不依赖 GitHub / GitLab）'
new_case 'next → claim → status* → close → next'
run_ticket "$DEMO" next
[ "$RC" -eq 0 ] && ok 'next exit 0' || bad 'next 应 exit 0' "rc=$RC $OUT"
case "$OUT" in *'ticket: 01'*) ok 'next 挑出 01' ;; *) bad 'next 应挑出 01' "$OUT" ;; esac

run_ticket "$DEMO" claim 1
[ "$RC" -eq 0 ] && ok 'claim 1 exit 0' || bad 'claim 1 应 exit 0' "rc=$RC $OUT"
[ "$(status_of "$T1")" = 'in-progress' ] && ok 'claim 后 in-progress' || bad 'claim 后状态不对' "$(status_of "$T1")"
[ "$(badge_of "$T1")" = '> 🟡' ] && ok 'claim 徽章 🟡' || bad 'claim 徽章不对' "$(badge_of "$T1")"

run_ticket "$DEMO" next
[ "$RC" -eq 3 ] && ok '01 进行中且 02 被阻塞：next exit 3' || bad 'next 应 exit 3' "rc=$RC $OUT"
case "$OUT" in *'skip 02: blocked by'*) ok 'next 说明 02 被 01 阻塞' ;; *) bad 'next 缺 02 阻塞原因' "$OUT" ;; esac

for state in in-review review-approved ready-to-merge; do
  run_ticket "$DEMO" status 1 "$state"
  [ "$RC" -eq 0 ] && ok "status 1 → $state exit 0" || bad "status 1 → $state 应 exit 0" "rc=$RC $OUT"
  [ "$(status_of "$T1")" = "$state" ] && ok "Status 行 = $state" || bad "Status 行不是 $state" "$(status_of "$T1")"
done
[ "$(badge_of "$T1")" = '> 🚀' ] && ok 'ready-to-merge 徽章 🚀' || bad 'ready-to-merge 徽章不对' "$(badge_of "$T1")"

run_ticket "$DEMO" close 1 --body 'demo: 本地闭环验证'
[ "$RC" -eq 1 ] && ok '验收框未勾时 close exit 1' || bad '验收框未勾时 close 应 exit 1' "rc=$RC $OUT"
case "$OUT" in *'acceptance box'*|*'unchecked'*|*'未勾'*) ok 'close 提示验收框未勾' ;; *) bad 'close 缺验收提示' "$OUT" ;; esac

# 本地 demo：直接勾选验收框（真实流程由 QA 执行并勾选）
python3 - "$T1" <<'PY'
import sys
p = sys.argv[1]
s = open(p, encoding="utf-8").read().replace("- [ ]", "- [x]")
open(p, "w", encoding="utf-8").write(s)
PY
run_ticket "$DEMO" close 1 --body 'demo: 本地闭环验证'
[ "$RC" -eq 0 ] && ok '勾选后 close exit 0' || bad '勾选后 close 应 exit 0' "rc=$RC $OUT"
[ "$(status_of "$T1")" = 'done' ] && ok 'close 后 done' || bad 'close 后状态不对' "$(status_of "$T1")"
[ "$(badge_of "$T1")" = '> 🟢' ] && ok 'close 徽章 🟢' || bad 'close 徽章不对' "$(badge_of "$T1")"
grep -q '^## Outcome' "$T1" && grep -q 'demo: 本地闭环验证' "$T1" && ok 'close 写入 Outcome 证据' || bad 'close 未写 Outcome'

# close 在 local 后端只改工作区；提交并推送到本地 origin，确认 origin 同步
git -C "$DEMO" add -A || bad 'git add 失败'
git -C "$DEMO" -c commit.gpgsign=false commit -qm 'demo: close 01' || bad '提交 close 失败'
git -C "$DEMO" push -q origin main || bad 'push 到本地 origin 失败'
[ "$(git -C "$DEMO" rev-parse origin/main 2>/dev/null)" = "$(git -C "$DEMO" rev-parse HEAD 2>/dev/null)" ] \
  && ok '本地 origin/main 与 HEAD 同步' || bad '本地 origin/main 未同步到 HEAD'
git -C "$DEMO" show origin/main:.scratch/demo/issues/01-demo-ticket.md 2>/dev/null | grep -q '^\*\*Status:\*\* done' \
  && ok 'origin/main 上的 01 为 done 状态' || bad 'origin/main 上 01 不是 done'

run_ticket "$DEMO" next
[ "$RC" -eq 0 ] && ok '01 done 后 next exit 0' || bad '01 done 后 next 应 exit 0' "rc=$RC $OUT"
case "$OUT" in *'ticket: 02'*) ok 'next 轮到 02' ;; *) bad 'next 应轮到 02' "$OUT" ;; esac

run_ticket "$DEMO" claim 2
[ "$RC" -eq 0 ] && ok 'claim 2 exit 0' || bad 'claim 2 应 exit 0' "rc=$RC $OUT"
[ "$(status_of "$T2")" = 'in-progress' ] && ok '02 in-progress' || bad '02 状态不对' "$(status_of "$T2")"

OUT="$( (cd "$DEMO" && bash ./scripts/ticket.sh badge --check .scratch/demo/issues) 2>&1 )"; RC=$?
[ "$RC" -eq 0 ] && ok 'badge --check exit 0' || bad 'badge --check 应 exit 0' "rc=$RC $OUT"

# ---------------------------------------------------------------------------
section '4. register-project 兼容（init-project 的前置校验）'
new_case 'register-project add demo'
: > "$STUB_ORCA_CALLS"
OUT="$( (cd "$ROOT" && bash scripts/register-project.sh add demo "$DEMO" main) 2>&1 )"; RC=$?
[ "$RC" -eq 0 ] && ok 'register-project add exit 0' || bad 'register-project add 应 exit 0' "rc=$RC $OUT"
grep -Fq "| demo | $DEMO |" "$ORCA_BOT_PROJECTS" 2>/dev/null && ok '注册表写入 demo 行' || bad '注册表缺 demo 行' "$(cat "$ORCA_BOT_PROJECTS" 2>/dev/null)"
grep -Fq "repo-add repo add --path $DEMO" "$STUB_ORCA_CALLS" && ok '登记成功后调用 orca repo add --path <绝对路径>' || bad '未调用 orca repo add --path' "$(cat "$STUB_ORCA_CALLS" 2>/dev/null)"
grep -Fq "$DEMO" "$STUB_ORCA_REPOS_FILE" && ok 'stub Orca repo registry 已含项目' || bad 'Orca repo registry 缺项目' "$(cat "$STUB_ORCA_REPOS_FILE")"
OUT="$( (cd "$ROOT" && bash scripts/register-project.sh check demo) 2>&1 )"; RC=$?
[ "$RC" -eq 0 ] && ok 'register-project check demo exit 0' || bad 'register-project check demo 应 exit 0' "rc=$RC $OUT"

new_case 'Orca repo 已存在按 path 匹配跳过'
: > "$STUB_ORCA_CALLS"
OUT="$( (cd "$ROOT" && bash scripts/register-project.sh add demo "$DEMO" main) 2>&1 )"; RC=$?
[ "$RC" -eq 0 ] && ok '重复 add exit 0' || bad '重复 add 应 exit 0' "rc=$RC $OUT"
grep -q '^repo-add' "$STUB_ORCA_CALLS" && bad '已存在时不应再次 orca repo add' "$(cat "$STUB_ORCA_CALLS")" || ok '已存在时跳过 orca repo add'
grep -q '已登记.*跳过' <<<"$OUT" && ok '输出说明已登记跳过' || bad '输出缺跳过说明' "$OUT"

new_case 'register-project --dry-run 打印 orca repo add'
DRY_DEMO="$WORK/dry-demo"
run_create "$DRY_DEMO"
DRY_REAL="$(cd "$DRY_DEMO" && pwd -P)"
: > "$STUB_ORCA_CALLS"
OUT="$( (cd "$ROOT" && bash scripts/register-project.sh add demo-dry "$DRY_DEMO" main --dry-run) 2>&1 )"; RC=$?
[ "$RC" -eq 0 ] && ok 'dry-run add exit 0' || bad 'dry-run add 应 exit 0' "rc=$RC $OUT"
grep -Fq "会执行 orca repo add --path $DRY_DEMO" <<<"$OUT" && ok 'dry-run 打印会执行 orca repo add --path' || bad 'dry-run 缺 orca repo add 提示' "$OUT"
grep -q '^repo-add' "$STUB_ORCA_CALLS" && bad 'dry-run 不应调用 orca repo add' "$(cat "$STUB_ORCA_CALLS")" || ok 'dry-run 未调用 orca repo add'
! grep -q '^| demo-dry |' "$ORCA_BOT_PROJECTS" 2>/dev/null && ok 'dry-run 未写注册表' || bad 'dry-run 写了注册表'

new_case 'orca repo add 失败只 WARN 不破坏注册表步骤'
FAIL_DEMO="$WORK/fail-demo"
run_create "$FAIL_DEMO"
printf '{"ok":true,"result":{"repos":[]}}\n' > "$STUB_ORCA_REPOS_FILE"
: > "$STUB_ORCA_CALLS"
OUT="$( (cd "$ROOT" && STUB_ORCA_ADD_FAIL=1 bash scripts/register-project.sh add demo-fail "$FAIL_DEMO" main) 2>&1 )"; RC=$?
[ "$RC" -eq 0 ] && ok 'orca repo add 失败仍 exit 0' || bad 'orca repo add 失败不应让 add 失败' "rc=$RC $OUT"
grep -q 'WARN' <<<"$OUT" && ok 'orca repo add 失败给 WARN' || bad '缺 WARN' "$OUT"
grep -Fq "orca repo add --path" <<<"$OUT" && ok 'WARN 给出手动命令' || bad '缺手动命令' "$OUT"
grep -Fq "| demo-fail | $FAIL_DEMO |" "$ORCA_BOT_PROJECTS" 2>/dev/null && ok '注册表仍写入成功' || bad '注册表未写入' "$(cat "$ORCA_BOT_PROJECTS" 2>/dev/null)"

new_case 'orca 不可用只 WARN 不破坏注册表步骤'
NO_DEMO="$WORK/no-orca-demo"
run_create "$NO_DEMO"
: > "$STUB_ORCA_CALLS"
OUT="$( (cd "$ROOT" && ORCA_CMD="$WORK/no-such-orca" bash scripts/register-project.sh add demo-no-orca "$NO_DEMO" main) 2>&1 )"; RC=$?
[ "$RC" -eq 0 ] && ok 'orca 不可用仍 exit 0' || bad 'orca 不可用不应让 add 失败' "rc=$RC $OUT"
grep -q 'WARN' <<<"$OUT" && ok 'orca 不可用给 WARN' || bad '缺 WARN' "$OUT"
grep -Fq "orca repo add --path" <<<"$OUT" && ok 'orca 不可用给手动命令' || bad '缺手动命令' "$OUT"
grep -Fq "| demo-no-orca | $NO_DEMO |" "$ORCA_BOT_PROJECTS" 2>/dev/null && ok '注册表仍写入成功' || bad '注册表未写入' "$(cat "$ORCA_BOT_PROJECTS" 2>/dev/null)"

section '5. ~ 展开与只读隔离'
new_case '~/demo-under-temp-home'
run_create '~/orca-demo-tilde'
[ "$RC" -eq 0 ] && ok '~ 路径 exit 0' || bad '~ 路径应 exit 0' "rc=$RC $OUT"
[ -f "$HOME/orca-demo-tilde/.scratch/demo/issues/01-demo-ticket.md" ] && ok '生成在 $HOME 下' || bad '~ 未展开到 HOME'
[ ! -e "$WORK/orca-demo-tilde" ] && ok '未在当前目录生成字面 ~ 目录' || bad '误建了字面 ~ 目录'

# ---------------------------------------------------------------------------
printf '\n\033[1m结果：%d 通过，%d 失败\033[0m\n' "$PASS" "$FAIL"
if [ "$FAIL" -gt 0 ]; then
  printf '%s\n' "$FAILED_NAMES"
  exit 1
fi
exit 0
