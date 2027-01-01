#!/usr/bin/env bash
# init-project.sh 的自检：用临时 HOME + 桩 orca / sync-runtime / register-project / ticket-watch，
# 验证准备、登记、五条 automation、ticket-watch 配置、zshrc / launchd 两种 watcher 与幂等。
#
# 不碰真实 Orca、真实注册表、真实项目与真实 ~/.orca。
#
# 用法：./scripts/tests/test-init-project.sh
# 退出码：0 全过；1 有失败。
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
INIT="$ROOT/scripts/init-project.sh"
# 模型单一源（item 90）
. "$ROOT/scripts/model-config.env"
[ -f "$INIT" ] || { echo "找不到 $INIT" >&2; exit 2; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/init-project-test.XXXXXX")"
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
plist_detail() { # <file>：失败时给出实际内容，文件缺失时给出目录清单而不是空串
  if [ -f "$1" ]; then cat "$1"; else printf '（缺 %s；目录：%s）' "$1" "$(ls -1 "$ORCA_LAUNCH_AGENTS_DIR" 2>/dev/null | tr '\n' ' ')"; fi
}

# --- 临时环境 --------------------------------------------------------------
export HOME="$WORK/home"
export ORCA_BIN_DIR="$HOME/.orca/bin"
export ORCA_TICKET_WATCH_DIR="$HOME/.orca/ticket-watch"
export ORCA_LAUNCH_AGENTS_DIR="$HOME/Library/LaunchAgents"
export ORCA_ZSH_GATEWAY_FILE="$HOME/.zshrc"
mkdir -p "$HOME" "$ORCA_BIN_DIR" "$WORK/bin" "$WORK/stub"
: > "$ORCA_ZSH_GATEWAY_FILE"

export STUB_CALLS="$WORK/calls.log"
export STUB_STATE="$WORK/orca-state.json"
export STUB_REPOS_FILE="$WORK/orca-repos.json"
: > "$STUB_CALLS"
printf '{"ok":true,"result":{"automations":[]}}\n' > "$STUB_STATE"
printf '{"ok":true,"result":{"repos":[]}}\n' > "$STUB_REPOS_FILE"

# 桩 orca：automations list --json / automations create
cat > "$WORK/bin/orca" <<'STUB'
#!/usr/bin/env bash
python3 - "$@" <<'PY'
import json, os, sys

args = sys.argv[1:]
state_path = os.environ["STUB_STATE"]
calls_path = os.environ["STUB_CALLS"]
try:
    state = json.load(open(state_path, encoding="utf-8"))
except Exception:
    state = {"ok": True, "result": {"automations": []}}
autos = state["result"]["automations"]

if args[:2] == ["repo", "list"]:
    try:
        print(open(os.environ["STUB_REPOS_FILE"], encoding="utf-8").read().strip())
    except Exception:
        print(json.dumps({"ok": True, "result": {"repos": []}}))
    sys.exit(0)

if args[:2] == ["repo", "add"]:
    path = ""
    i = 2
    while i < len(args):
        if args[i] == "--path" and i + 1 < len(args):
            path = args[i + 1]
            i += 2
        else:
            i += 1
    repos_path = os.environ["STUB_REPOS_FILE"]
    try:
        doc = json.load(open(repos_path, encoding="utf-8"))
    except Exception:
        doc = {"ok": True, "result": {"repos": []}}
    repos = doc.setdefault("result", {}).setdefault("repos", [])
    if not any(r.get("path") == path for r in repos if isinstance(r, dict)):
        repos.append({"path": path})
    json.dump(doc, open(repos_path, "w", encoding="utf-8"), ensure_ascii=False)
    with open(calls_path, "a", encoding="utf-8") as fh:
        fh.write("repo-add\t%s\n" % path)
    print("added " + path)
    sys.exit(0)

if args[:2] == ["automations", "list"]:
    print(json.dumps(state, ensure_ascii=False))
    sys.exit(0)

if args[:2] == ["automations", "create"]:
    val = {}
    i = 2
    while i < len(args):
        a = args[i]
        if a.startswith("--") and i + 1 < len(args) and not args[i + 1].startswith("--"):
            val[a] = args[i + 1]
            i += 2
        else:
            val[a] = True
            i += 1
    name = val.get("--name", "")
    if any(a.get("name") == name for a in autos):
        print("already exists: " + name, file=sys.stderr)
        sys.exit(1)
    auto = {
        "id": "auto-%d" % (len(autos) + 1),
        "name": name,
        "precheck": {"command": val.get("--precheck", "")},
        "bot": {"agentSetup": {"launch": {"model": val.get("--model", "")}}},
        "rrule": val.get("--trigger", ""),
        "prompt": val.get("--prompt", ""),
    }
    autos.append(auto)
    json.dump(state, open(state_path, "w", encoding="utf-8"), ensure_ascii=False)
    with open(calls_path, "a", encoding="utf-8") as fh:
        fh.write("create\t%s\t%s\t%s\t%s\n" % (
            name, val.get("--bot", ""), val.get("--model", ""), val.get("--precheck", "")
        ))
    print("created " + name)
    sys.exit(0)

if args[:2] == ["automations", "edit"]:
    aid = args[2]
    val = {}
    i = 3
    while i < len(args):
        a = args[i]
        if a.startswith("--") and i + 1 < len(args) and not args[i + 1].startswith("--"):
            val[a] = args[i + 1]
            i += 2
        else:
            val[a] = True
            i += 1
    target = next((a for a in autos if a.get("id") == aid), None)
    if target is None:
        print("no such automation: " + aid, file=sys.stderr)
        sys.exit(1)
    target["prompt"] = val.get("--prompt", target.get("prompt", ""))
    target["precheck"] = {"command": val.get("--precheck", target.get("precheck", {}).get("command", ""))}
    target.setdefault("bot", {}).setdefault("agentSetup", {}).setdefault("launch", {})["model"] = val.get(
        "--model", target.get("bot", {}).get("agentSetup", {}).get("launch", {}).get("model", "")
    )
    json.dump(state, open(state_path, "w", encoding="utf-8"), ensure_ascii=False)
    with open(calls_path, "a", encoding="utf-8") as fh:
        fh.write("edit\t%s\t%s\t%s\n" % (target.get("name", ""), val.get("--model", ""), val.get("--precheck", "")))
    print("edited " + aid)
    sys.exit(0)

print("stub orca: unexpected args: " + " ".join(args), file=sys.stderr)
sys.exit(9)
PY
STUB
chmod +x "$WORK/bin/orca"

cat > "$WORK/stub/sync-runtime.sh" <<'STUB'
#!/usr/bin/env bash
echo "sync $*" >> "$STUB_CALLS"
exit 0
STUB
cat > "$WORK/stub/register-project.sh" <<'STUB'
#!/usr/bin/env bash
echo "register $*" >> "$STUB_CALLS"
# 模拟真实 register-project.sh：add 写注册表成功后登记 Orca repo（dry-run 只打印）
if [ "${1:-}" = "add" ]; then
  path="${3:-}"
  dry=0
  for a in "$@"; do [ "$a" = "--dry-run" ] && dry=1; done
  if [ "$dry" -eq 1 ]; then
    echo "  → （dry-run）会执行 orca repo add --path $path"
  elif command -v orca >/dev/null 2>&1; then
    if ! orca repo list --json 2>/dev/null | python3 -c '
import json, os, sys
p = sys.argv[1]
try:
    doc = json.load(sys.stdin)
except Exception:
    sys.exit(2)
for r in (doc.get("result") or {}).get("repos") or []:
    if isinstance(r, dict) and isinstance(r.get("path"), str) and os.path.realpath(r["path"]) == os.path.realpath(p):
        sys.exit(0)
sys.exit(1)
' "$path"; then
      orca repo add --path "$path" >/dev/null 2>&1 || true
    fi
  fi
fi
exit 0
STUB
cat > "$WORK/stub/ticket-watch.sh" <<'STUB'
#!/usr/bin/env bash
case " $* " in
  *" --once "*) exit 0 ;;
esac
echo "watch $*" >> "$STUB_CALLS"
exit 0
STUB
cat > "$WORK/bin/launchctl" <<'STUB'
#!/usr/bin/env bash
echo "launchctl $*" >> "$STUB_CALLS"
exit 0
STUB
chmod +x "$WORK/stub/"*.sh "$WORK/bin/launchctl"
export INIT_SYNC_RUNTIME="$WORK/stub/sync-runtime.sh"
export INIT_REGISTER_PROJECT="$WORK/stub/register-project.sh"
export INIT_TICKET_WATCH="$WORK/stub/ticket-watch.sh"
for t in scan-claim.sh scan-claim-json.py predicates.sh dev-precheck.sh chief-precheck.sh ticket-brief.sh effective.sh \
         runtime-health.sh runtime-rollback.sh notify.sh zombie-reap.sh shadow-watch.sh ticket-watch.sh stall-watch.sh stall-notify.sh pipeline; do
  printf '#!/usr/bin/env bash\nexit 0\n' > "$ORCA_BIN_DIR/$t"
  chmod +x "$ORCA_BIN_DIR/$t"
done
cp "$WORK/stub/ticket-watch.sh" "$ORCA_BIN_DIR/ticket-watch.sh"
chmod +x "$ORCA_BIN_DIR/ticket-watch.sh"

# 临时项目
mkproj() { # <dir>
  mkdir -p "$1/.scratch" "$1/docs/agents"
  git -C "$1" init -q
  git -C "$1" config user.email t@example.com
  git -C "$1" config user.name t
  printf 'x\n' > "$1/README.md"
  git -C "$1" add README.md
  git -C "$1" commit -qm init
}
PROJ="$WORK/repo/demo-proj"
mkdir -p "$(dirname "$PROJ")"
mkproj "$PROJ"

run() { OUT="$(PATH="$WORK/bin:$PATH" "$INIT" "$@" 2>&1)"; RC=$?; }
calls() { cat "$STUB_CALLS" 2>/dev/null; }

# --- 用法 ------------------------------------------------------------------
section '用法与参数'
new_case '缺少参数'
run
[ "$RC" -eq 2 ] && ok '无参数 exit 2' || bad '无参数应 exit 2' "rc=$RC"
new_case '非法 slug'
run 'Bad Slug' "$PROJ"
[ "$RC" -eq 2 ] && ok '非法 slug exit 2' || bad '非法 slug 应 exit 2' "rc=$RC"
new_case 'help'
PATH="$WORK/bin:$PATH" "$INIT" --help >/dev/null 2>&1
[ $? -eq 0 ] && ok '--help exit 0' || bad '--help 应 exit 0'

# --- dry-run ---------------------------------------------------------------
section 'dry-run 不产生副作用'
new_case 'dry-run'
: > "$STUB_CALLS"
run demo-proj "$PROJ" --dry-run
[ "$RC" -eq 0 ] && ok 'dry-run exit 0' || bad 'dry-run exit 0' "rc=$RC $OUT"
[ -f "$ORCA_TICKET_WATCH_DIR/demo-proj.conf" ] && bad 'dry-run 不应写 conf' || ok 'dry-run 未写 conf'
grep -q '^sync .*--dry-run' "$STUB_CALLS" && ok 'dry-run 给 sync-runtime 传了 --dry-run' || bad 'dry-run 应给 sync-runtime 传 --dry-run'
grep -q '^register .*--dry-run' "$STUB_CALLS" && ok 'dry-run 给 register 传了 --dry-run' || bad 'dry-run 应给 register 传 --dry-run'
grep -q '^create' "$STUB_CALLS" && bad 'dry-run 不应建 automation' || ok 'dry-run 未建 automation'
grep -q '会执行 orca repo add --path' <<<"$OUT" && ok 'dry-run 提示会执行 orca repo add --path' || bad 'dry-run 缺 orca repo add 提示' "$OUT"
[ "$(grep -c '会执行 orca repo add --path' <<<"$OUT")" -eq 1 ] && ok 'dry-run 只提示一次 orca repo add（无重复调用）' || bad 'dry-run orca repo add 提示重复' "$OUT"
grep -q '^repo-add' "$STUB_CALLS" && bad 'dry-run 不应调用 orca repo add' || ok 'dry-run 未调用 orca repo add'
[ "$(grep -c '^register add demo-proj ' "$STUB_CALLS")" -eq 1 ] && ok 'dry-run 只调用一次 register-project add' || bad 'dry-run 应只调用一次 register-project add' "$(calls)"
[ -e "$ORCA_LAUNCH_AGENTS_DIR/local.orca.ticket-watch.demo-proj.plist" ] && bad 'dry-run 不应写 plist' "$(plist_detail "$ORCA_LAUNCH_AGENTS_DIR/local.orca.ticket-watch.demo-proj.plist")" || ok 'dry-run 未写 plist'

# --- 真实运行（--no-start）--------------------------------------------------
section '真实运行：5 条 automation + conf + zshrc 网关'
new_case '首次初始化'
: > "$STUB_CALLS"
run demo-proj "$PROJ" --watcher zshrc --no-start
[ "$RC" -eq 0 ] && ok '退出 0' || bad '应 exit 0' "rc=$RC $OUT"
grep -q "^sync .*--project $PROJ" "$STUB_CALLS" && ok '调用 sync-runtime --project' || bad '应调用 sync-runtime --project'
grep -q "^register .*add demo-proj $PROJ" "$STUB_CALLS" && ok '调用 register-project add' || bad '应调用 register-project add'
for n in 'Frontier 扫描 · demo-proj' '待评审扫描 · demo-proj' '待验收扫描 · demo-proj' '待合并扫描 · demo-proj' '退回票分诊 · demo-proj'; do
  grep -q "^create	$n	" "$STUB_CALLS" && ok "已建 $n" || bad "应建 $n"
done
grep -q "^create	Frontier 扫描 · demo-proj	dev-butler	$FRONTIER_SCAN_MODEL	" "$STUB_CALLS" \
  && ok 'Frontier 默认模型来自单一源 FRONTIER_SCAN_MODEL' || bad 'Frontier 默认模型与单一源不一致' "$(grep '^create	Frontier' "$STUB_CALLS" | head -1)"
grep -q "^create	待评审扫描 · demo-proj	review-butler	$REVIEW_SCAN_MODEL	" "$STUB_CALLS" \
  && ok 'review 默认模型来自单一源 REVIEW_SCAN_MODEL' || bad 'review 默认模型与单一源不一致' "$(grep '^create	待评审' "$STUB_CALLS" | head -1)"
grep -q "^create	待验收扫描 · demo-proj	qa-butler	$QA_SCAN_MODEL	" "$STUB_CALLS" \
  && ok 'qa 默认模型来自单一源 QA_SCAN_MODEL' || bad 'qa 默认模型与单一源不一致' "$(grep '^create	待验收' "$STUB_CALLS" | head -1)"
grep -q "^create	待合并扫描 · demo-proj	merge-butler	$MERGE_SCAN_MODEL	" "$STUB_CALLS" \
  && ok 'merge 默认模型来自单一源 MERGE_SCAN_MODEL' || bad 'merge 默认模型与单一源不一致' "$(grep '^create	待合并' "$STUB_CALLS" | head -1)"
grep -q "^create	退回票分诊 · demo-proj	spec-butler	$SPEC_SCAN_MODEL	" "$STUB_CALLS" \
  && ok 'spec 默认模型来自单一源 SPEC_SCAN_MODEL' || bad 'spec 默认模型与单一源不一致' "$(grep '^create	退回票' "$STUB_CALLS" | head -1)"
CONF="$ORCA_TICKET_WATCH_DIR/demo-proj.conf"
[ -f "$CONF" ] && ok '已写 watcher conf' || bad '缺 watcher conf'
grep -qx "project=$PROJ" "$CONF" 2>/dev/null && ok 'conf project 行' || bad 'conf project 不对'
grep -qx 'dev=auto-1' "$CONF" 2>/dev/null && ok 'conf dev UUID' || bad 'conf dev UUID 不对' "$(cat "$CONF" 2>/dev/null)"
grep -qx 'spec=auto-5' "$CONF" 2>/dev/null && ok 'conf spec UUID' || bad 'conf spec UUID 不对'
grep -qx 'interval=2' "$CONF" 2>/dev/null && ok 'conf interval=2' || bad 'conf 缺 interval=2'
grep -q '^log=' "$CONF" 2>/dev/null && ok 'conf log 行' || bad 'conf 缺 log 行'
grep -qx 'default_branch=main' "$CONF" 2>/dev/null && ok 'conf 默认写 default_branch' || bad 'conf 缺 default_branch 行'
grep -q 'orca ticket-watch gateway' "$ORCA_ZSH_GATEWAY_FILE" && ok '追加 zshrc 网关块' || bad '应追加 zshrc 网关块'
grep -Fq "\"$WORK/stub/ticket-watch.sh\" --config" "$ORCA_ZSH_GATEWAY_FILE" && ok 'zshrc 网关指向当前 WATCH_BIN' || bad 'zshrc 网关未指向当前脚本' "$(grep -n 'ticket-watch.sh' "$ORCA_ZSH_GATEWAY_FILE")"
grep -q '^watch ' "$STUB_CALLS" && bad '--no-start 不应启动 watcher' || ok '--no-start 未启动 watcher'
grep -qx 'autostart=0' "$CONF" 2>/dev/null && ok '--no-start conf 写 autostart=0' || bad '--no-start conf 缺 autostart=0' "$(cat "$CONF" 2>/dev/null)"
grep -q "^repo-add	$PROJ$" "$STUB_CALLS" && ok '登记后调用 orca repo add --path' || bad '未调用 orca repo add --path' "$(calls)"
[ "$(grep -c '^repo-add' "$STUB_CALLS")" -eq 1 ] && ok 'orca repo add 只调用一次（init-project 不重复登记）' || bad 'orca repo add 被重复调用' "$(grep '^repo-add' "$STUB_CALLS")"
grep -q "$PROJ" "$STUB_REPOS_FILE" 2>/dev/null && ok 'Orca repo registry 已含项目路径' || bad 'Orca repo registry 缺项目' "$(cat "$STUB_REPOS_FILE" 2>/dev/null)"

section '幂等重跑'
new_case '第二次运行'
BEFORE="$(grep -c '^create' "$STUB_CALLS")"
REPO_BEFORE="$(grep -c '^repo-add' "$STUB_CALLS")"
# 篡改已有 gateway 块为旧脚本路径，验证重跑是「原位更新」而不是跳过/追加
python3 - "$ORCA_ZSH_GATEWAY_FILE" "$WORK/stub/ticket-watch.sh" <<'PY'
import sys
p, cur = sys.argv[1], sys.argv[2]
s = open(p, encoding='utf-8').read()
s = s.replace(cur, '/old/bin/ticket-watch.sh')
open(p, 'w', encoding='utf-8').write(s)
PY
run demo-proj "$PROJ" --watcher zshrc --no-start
[ "$RC" -eq 0 ] && ok '重跑 exit 0' || bad '重跑 exit 0' "rc=$RC $OUT"
AFTER="$(grep -c '^create' "$STUB_CALLS")"
[ "$BEFORE" -eq "$AFTER" ] && ok '已存在的 automation 不重复创建' || bad "跳过已有 automation（${BEFORE} → ${AFTER}）"
[ "$(grep -c '^# >>> orca ticket-watch gateway' "$ORCA_ZSH_GATEWAY_FILE")" -eq 1 ] && ok 'zshrc 网关块不重复追加' || bad 'zshrc 网关块重复'
grep -Fq "\"$WORK/stub/ticket-watch.sh\" --config" "$ORCA_ZSH_GATEWAY_FILE" && ok '重跑更新 gateway 指向当前脚本' || bad '重跑未更新 gateway 脚本路径'
grep -q '/old/bin/ticket-watch.sh' "$ORCA_ZSH_GATEWAY_FILE" && bad 'gateway 旧路径已清掉' || ok 'gateway 旧路径已清掉'
grep -q '已更新 .*ticket-watch 网关块' <<<"$OUT" && ok '输出写明原位更新 gateway 块' || bad '输出应写明更新 gateway 块' "$OUT"
[ "$(grep -c '^repo-add' "$STUB_CALLS")" -eq "$REPO_BEFORE" ] && ok 'Orca repo 已存在时跳过再次 add' || bad 'Orca repo 已存在时不应重复 add' "$(grep '^repo-add' "$STUB_CALLS")"

# --- 网关块只喂 ticket-watch 该吃的 conf --------------------------------------
section '网关块跳过 stall.conf'
new_case '生成的网关块'
GW_BLOCK="$(python3 - "$ORCA_ZSH_GATEWAY_FILE" <<'PY'
import sys
text = open(sys.argv[1], encoding='utf-8').read()
start = '# >>> orca ticket-watch gateway (init-project.sh) >>>'
end = '# <<< orca ticket-watch gateway <<<'
i, j = text.find(start), text.find(end)
sys.stdout.write(text[i:j + len(end)] if i >= 0 and j > i else '')
PY
)"
grep -Eq '\$\{_tw_conf:t\}[[:space:]]*==[[:space:]]*stall\.conf.*continue' <<<"$GW_BLOCK" \
  && ok '块内按 basename 判定跳过 stall.conf' || bad '块内缺 stall.conf 跳过判定' "$GW_BLOCK"
grep -q 'stall-watch' <<<"$GW_BLOCK" \
  && ok '跳过处有注释说明归 stall-watch' || bad '跳过处缺解释注释' "$GW_BLOCK"
grep -Fq "grep -qE '^autostart=0$'" <<<"$GW_BLOCK" \
  && ok '块内按行精确匹配 ^autostart=0$' || bad '块内缺统一 ^autostart=0$ 精确匹配' "$GW_BLOCK"
GW_LEAK="$(printf '%s\n' "$GW_BLOCK" | grep -F -- '--config' | grep -F 'stall.conf')"
[ -z "$GW_LEAK" ] && ok '块内没有把 stall.conf 传给 --config 的形态' || bad '块内把 stall.conf 传给 --config' "$GW_LEAK"

new_case 'zsh 实跑生成的块'
GW_WATCH="$WORK/gw-bin/ticket-watch.sh"
mkdir -p "$WORK/gw-bin"
cat > "$GW_WATCH" <<'STUB'
#!/usr/bin/env bash
case " $* " in
  *" --once "*) exit 0 ;;
esac
printf '%s\n' "$*" >> "$GW_CALLS"
exit 0
STUB
chmod +x "$GW_WATCH"
GW_GATEWAY="$WORK/gw-zshrc"
GW_PROJ="$WORK/repo/gw-proj"
mkproj "$GW_PROJ"
OUT="$(PATH="$WORK/bin:$PATH" ORCA_ZSH_GATEWAY_FILE="$GW_GATEWAY" INIT_TICKET_WATCH="$GW_WATCH" \
  "$INIT" gw-proj "$GW_PROJ" --watcher zshrc --no-start 2>&1)"; RC=$?
[ "$RC" -eq 0 ] && ok '生成网关块 exit 0' || bad '生成网关块应 exit 0' "rc=$RC $OUT"
GW_HOME="$WORK/gw-home"
mkdir -p "$GW_HOME/.orca/ticket-watch"
printf 'project=%s\n' "$GW_PROJ" > "$GW_HOME/.orca/ticket-watch/demo.conf"
printf 'project=%s\nautostart=0\n' "$GW_PROJ" > "$GW_HOME/.orca/ticket-watch/auto-off.conf"
printf 'project=%s\n# autostart=0\n' "$GW_PROJ" > "$GW_HOME/.orca/ticket-watch/comment-off.conf"
printf 'project=%s\nautostart=0 # 行内注释\n' "$GW_PROJ" > "$GW_HOME/.orca/ticket-watch/inline-off.conf"
printf 'project=%s\n autostart=0\n' "$GW_PROJ" > "$GW_HOME/.orca/ticket-watch/spaced-off.conf"
printf 'renotify_seconds=1800\n' > "$GW_HOME/.orca/ticket-watch/stall.conf"
GW_CALLS="$WORK/gw-calls.log"
: > "$GW_CALLS"
GW_CALLS="$GW_CALLS" TERM_PROGRAM=Orca HOME="$GW_HOME" zsh -f "$GW_GATEWAY" >"$WORK/gw-zsh.log" 2>&1
for _i in 1 2 3 4 5 6 7 8 9 10; do grep -q 'demo\.conf' "$GW_CALLS" 2>/dev/null && break; sleep 0.2; done
sleep 0.3
grep -q 'demo\.conf' "$GW_CALLS" && ok '普通项目 conf 仍被拉起' || bad '普通项目 conf 未被拉起' "$(cat "$GW_CALLS" 2>/dev/null; cat "$WORK/gw-zsh.log")"
grep -q 'stall\.conf' "$GW_CALLS" && bad 'stall.conf 不应被拉起' "$(cat "$GW_CALLS")" || ok 'stall.conf 未被拉起'
grep -q 'auto-off\.conf' "$GW_CALLS" && bad 'autostart=0 的 conf 不应被拉起' "$(cat "$GW_CALLS")" || ok 'autostart=0 的 conf 未被拉起'
for _c in comment-off inline-off spaced-off; do
  for _i in 1 2 3 4 5 6 7 8 9 10; do grep -q "${_c}\.conf" "$GW_CALLS" 2>/dev/null && break; sleep 0.2; done
  grep -q "${_c}\.conf" "$GW_CALLS" && ok "$_c.conf（注释/行内注释/前导空格）不被误判为 autostart=0" || bad "$_c.conf 被误判为 autostart=0" "$(cat "$GW_CALLS" 2>/dev/null; cat "$WORK/gw-zsh.log")"
done
[ "$(grep -c '^# >>> orca ticket-watch gateway' "$GW_GATEWAY")" -eq 1 ] && ok '生成的块标记齐全（可原位更新）' || bad '生成的块标记缺失'
for _pid in $(pgrep -f "ticket-watch.sh --config $GW_HOME" 2>/dev/null || true); do kill "$_pid" 2>/dev/null || true; done

# --- --nightly / --model 覆盖 ------------------------------------------------
section '--nightly 与模型覆盖'
new_case 'nightly'
: > "$STUB_CALLS"
run demo-nightly "$PROJ" --nightly --model opencode-go/custom-model --spec-model opencode/custom-spec --no-start
[ "$RC" -eq 0 ] && ok 'exit 0' || bad 'exit 0' "rc=$RC $OUT"
grep -q '^create	夜间回归 · demo-nightly	qa-butler	opencode-go/custom-model	' "$STUB_CALLS" && ok '建了夜间回归' || bad '应建夜间回归'
grep -q '^create	Frontier 扫描 · demo-nightly	dev-butler	opencode-go/custom-model	' "$STUB_CALLS" && ok '--model 覆盖生效' || bad '--model 覆盖未生效'
grep -q '^create	退回票分诊 · demo-nightly	spec-butler	opencode/custom-spec	' "$STUB_CALLS" && ok '--spec-model 覆盖生效' || bad '--spec-model 覆盖未生效'
[ "$(grep -c '^create' "$STUB_CALLS")" -eq 6 ] && ok '共 6 条' || bad '应有 6 条 automation'

# --- TCC 路径自动选 zshrc / 非 TCC 选 launchd --------------------------------
section 'watcher 模式'
new_case 'launchd'
: > "$STUB_CALLS"
# slug 带本次 run 的 PID：label 与 plist 文件名不跨 run 共享，同机并发不会互相覆盖。
LAUNCH_SLUG="launch-proj-$$"
LAUNCH_PROJ="$WORK/repo/$LAUNCH_SLUG"
mkproj "$LAUNCH_PROJ"
run "$LAUNCH_SLUG" "$LAUNCH_PROJ" --watcher launchd --no-start
[ "$RC" -eq 0 ] && ok 'exit 0' || bad 'exit 0' "rc=$RC $OUT"
PLIST="$ORCA_LAUNCH_AGENTS_DIR/local.orca.ticket-watch.$LAUNCH_SLUG.plist"
[ -f "$PLIST" ] && ok '已写 plist' || bad '缺 plist' "$(plist_detail "$PLIST")"
grep -qF "<string>local.orca.ticket-watch.$LAUNCH_SLUG</string>" "$PLIST" 2>/dev/null && ok 'plist Label' || bad 'plist Label 不对' "$(plist_detail "$PLIST")"
grep -qF "$ORCA_TICKET_WATCH_DIR/$LAUNCH_SLUG.conf" "$PLIST" 2>/dev/null && ok 'plist 指向 conf' || bad 'plist 未指向 conf' "$(plist_detail "$PLIST")"
grep -Fq "<string>$WORK/stub/ticket-watch.sh</string>" "$PLIST" 2>/dev/null && ok 'plist 指向当前 WATCH_BIN' || bad 'plist 未指向当前脚本' "$(plist_detail "$PLIST")"
grep -qF '<key>RunAtLoad</key><false/>' "$PLIST" 2>/dev/null && ok '--no-start 的 plist 禁用 RunAtLoad' || bad 'plist 仍 RunAtLoad=true（登录会绕过 autostart=0）' "$(plist_detail "$PLIST")"
grep -qF '<key>KeepAlive</key><false/>' "$PLIST" 2>/dev/null && ok '--no-start 的 plist 禁用 KeepAlive' || bad 'plist 仍 KeepAlive=true' "$(plist_detail "$PLIST")"
grep -qE '<key>(RunAtLoad|KeepAlive)</key><true/>' "$PLIST" 2>/dev/null && bad '--no-start 的 plist 不应含自启键' "$(plist_detail "$PLIST")" || ok '--no-start 的 plist 无自启键'
grep -qx 'autostart=0' "$ORCA_TICKET_WATCH_DIR/$LAUNCH_SLUG.conf" 2>/dev/null && ok '--no-start 的 conf 写 autostart=0' || bad 'conf 缺 autostart=0' "$(cat "$ORCA_TICKET_WATCH_DIR/$LAUNCH_SLUG.conf" 2>/dev/null)"
grep -q '^launchctl bootstrap' "$STUB_CALLS" && bad '--no-start 不应 bootstrap' || ok '--no-start 未 bootstrap'
PLIST_SHA1="$(shasum -a 256 "$PLIST" | awk '{print $1}')"
run "$LAUNCH_SLUG" "$LAUNCH_PROJ" --watcher launchd --no-start
[ "$RC" -eq 0 ] && ok 'launchd 重跑 exit 0' || bad 'launchd 重跑 exit 0' "rc=$RC"
PLIST_SHA2="$(shasum -a 256 "$PLIST" | awk '{print $1}')"
[ "$PLIST_SHA1" = "$PLIST_SHA2" ] && ok '重复跑 plist 内容不变（幂等）' || bad '重复跑 plist 内容变了' "sha1=$PLIST_SHA1 sha2=$PLIST_SHA2 $(plist_detail "$PLIST")"
grep -q 'plist 已是最新' <<<"$OUT" && ok '重复跑提示 plist 已是最新' || bad '重复跑应提示 plist 已是最新' "$OUT"
# 脚本路径变更时 plist 要原位更新到当前脚本
ALT_TW="$WORK/stub/ticket-watch-alt.sh"
cp "$WORK/stub/ticket-watch.sh" "$ALT_TW"; chmod +x "$ALT_TW"
OUT="$(PATH="$WORK/bin:$PATH" INIT_TICKET_WATCH="$ALT_TW" "$INIT" "$LAUNCH_SLUG" "$LAUNCH_PROJ" --watcher launchd --no-start 2>&1)"; RC=$?
[ "$RC" -eq 0 ] && ok '换脚本路径重跑 exit 0' || bad '换脚本路径重跑 exit 0' "rc=$RC"
grep -Fq "<string>$ALT_TW</string>" "$PLIST" 2>/dev/null && ok 'plist 原位更新到当前脚本' || bad 'plist 未更新到当前脚本' "$(plist_detail "$PLIST")"
grep -Fq "<string>$WORK/stub/ticket-watch.sh</string>" "$PLIST" 2>/dev/null && bad 'plist 旧脚本路径已清掉' "$(plist_detail "$PLIST")" || ok 'plist 旧脚本路径已清掉'

new_case 'launchd 正常模式写自启 plist；再 --no-start 改为禁自启'
: > "$STUB_CALLS"
LAUNCH_ON_SLUG="launch-on-proj-$$"
LAUNCH_ON_PROJ="$WORK/repo/$LAUNCH_ON_SLUG"
mkproj "$LAUNCH_ON_PROJ"
run "$LAUNCH_ON_SLUG" "$LAUNCH_ON_PROJ" --watcher launchd
[ "$RC" -eq 0 ] && ok '正常 launchd exit 0' || bad '正常 launchd 应 exit 0' "rc=$RC $OUT"
ON_PLIST="$ORCA_LAUNCH_AGENTS_DIR/local.orca.ticket-watch.$LAUNCH_ON_SLUG.plist"
grep -qF '<key>RunAtLoad</key><true/>' "$ON_PLIST" 2>/dev/null && ok '正常 launchd plist RunAtLoad=true' || bad '正常 launchd plist 缺 RunAtLoad=true' "$(plist_detail "$ON_PLIST")"
grep -qF '<key>KeepAlive</key><true/>' "$ON_PLIST" 2>/dev/null && ok '正常 launchd plist KeepAlive=true' || bad '正常 launchd plist 缺 KeepAlive=true' "$(plist_detail "$ON_PLIST")"
grep -q '^launchctl bootstrap' "$STUB_CALLS" && ok '正常 launchd 调用了 bootstrap' || bad '正常 launchd 应 bootstrap' "$(calls)"
grep -qx 'autostart=0' "$ORCA_TICKET_WATCH_DIR/$LAUNCH_ON_SLUG.conf" 2>/dev/null && bad '正常 launchd 不应写 autostart=0' "$(cat "$ORCA_TICKET_WATCH_DIR/$LAUNCH_ON_SLUG.conf")" || ok '正常 launchd conf 无 autostart=0'
: > "$STUB_CALLS"
run "$LAUNCH_ON_SLUG" "$LAUNCH_ON_PROJ" --watcher launchd --no-start
[ "$RC" -eq 0 ] && ok '同 slug --no-start exit 0' || bad '同 slug --no-start 应 exit 0' "rc=$RC $OUT"
grep -qF '<key>RunAtLoad</key><false/>' "$ON_PLIST" 2>/dev/null && ok '--no-start 把已有自启 plist 改为 RunAtLoad=false' || bad '--no-start 未禁用已有 plist' "$(plist_detail "$ON_PLIST")"
grep -qF '<key>KeepAlive</key><false/>' "$ON_PLIST" 2>/dev/null && ok '--no-start 把已有自启 plist 改为 KeepAlive=false' || bad '--no-start 未禁用 KeepAlive' "$(plist_detail "$ON_PLIST")"
grep -q '^launchctl bootstrap' "$STUB_CALLS" && bad '--no-start 不应重新 bootstrap' "$(calls)" || ok '--no-start 未重新 bootstrap'
grep -q '^launchctl bootout' "$STUB_CALLS" && ok '--no-start 卸载既有自启 launchd 任务' || bad '--no-start 应 bootout 既有任务' "$(calls)"

new_case 'TCC auto'
: > "$STUB_CALLS"
TCC_PROJ="$HOME/Documents/tcc-proj"
mkproj "$TCC_PROJ"
run tcc-proj "$TCC_PROJ" --no-start
[ "$RC" -eq 0 ] && ok 'exit 0' || bad 'exit 0' "rc=$RC $OUT"
grep -q 'watcher 模式：zshrc' <<<"$OUT" && ok 'Documents 下自动选 zshrc' || bad '应自动选 zshrc' "$(grep 'watcher 模式' <<<"$OUT")"

new_case 'watcher none'
STALE_NONE_PLIST="$ORCA_LAUNCH_AGENTS_DIR/local.orca.ticket-watch.none-proj.plist"
mkdir -p "$ORCA_LAUNCH_AGENTS_DIR"
printf '<?xml version="1.0"?><plist version="1.0"><dict><key>RunAtLoad</key><true/><key>KeepAlive</key><true/></dict></plist>\n' > "$STALE_NONE_PLIST"
: > "$STUB_CALLS"
run none-proj "$PROJ" --no-watcher
[ "$RC" -eq 0 ] && ok 'exit 0' || bad 'exit 0' "rc=$RC $OUT"
[ -f "$ORCA_TICKET_WATCH_DIR/none-proj.conf" ] && ok '仍写 conf' || bad '应写 conf'
grep -qx 'autostart=0' "$ORCA_TICKET_WATCH_DIR/none-proj.conf" 2>/dev/null && ok '--no-watcher conf 写 autostart=0' || bad '--no-watcher conf 缺 autostart=0' "$(cat "$ORCA_TICKET_WATCH_DIR/none-proj.conf" 2>/dev/null)"
grep -q '^watch ' "$STUB_CALLS" && bad '--no-watcher 不应启动' || ok '--no-watcher 未启动'
[ ! -e "$STALE_NONE_PLIST" ] && ok '--no-watcher 移除已有 launchd 自启 plist' || bad '--no-watcher 仍留有 launchd plist（登录会补起）' "$(plist_detail "$STALE_NONE_PLIST")"
grep -q '^launchctl bootstrap' "$STUB_CALLS" && bad '--no-watcher 不应 bootstrap' "$(calls)" || ok '--no-watcher 未 bootstrap'
grep -q '^launchctl bootout' "$STUB_CALLS" && ok '--no-watcher 卸载既有自启 launchd 任务' || bad '--no-watcher 应 bootout 既有任务' "$(calls)"

new_case 'watcher auto 不写 autostart=0'
: > "$STUB_CALLS"
AUTO_PROJ="$WORK/repo/auto-proj"
mkproj "$AUTO_PROJ"
run auto-proj "$AUTO_PROJ"
[ "$RC" -eq 0 ] && ok 'auto watcher exit 0' || bad 'auto watcher exit 0' "rc=$RC $OUT"
AUTO_CONF="$ORCA_TICKET_WATCH_DIR/auto-proj.conf"
grep -qx 'autostart=0' "$AUTO_CONF" 2>/dev/null && bad 'auto watcher 不应写 autostart=0' "$(cat "$AUTO_CONF")" || ok 'auto watcher conf 无 autostart=0'

new_case '--sync 保留既有 autostart=0 且不拉起'
PRESERVE_PROJ="$WORK/repo/preserve-proj"
mkproj "$PRESERVE_PROJ"
run preserve-proj "$PRESERVE_PROJ" --watcher none
[ "$RC" -eq 0 ] && ok 'preserve 初始 none exit 0' || bad 'preserve 初始 none exit 0' "rc=$RC $OUT"
PRESERVE_CONF="$ORCA_TICKET_WATCH_DIR/preserve-proj.conf"
grep -qx 'autostart=0' "$PRESERVE_CONF" 2>/dev/null && ok '初始 none 写 autostart=0' || bad '初始 none 缺 autostart=0' "$(cat "$PRESERVE_CONF" 2>/dev/null)"
: > "$STUB_CALLS"
run preserve-proj "$PRESERVE_PROJ" --sync
[ "$RC" -eq 0 ] && ok '--sync 保留 autostart exit 0' || bad '--sync 保留 autostart exit 0' "rc=$RC $OUT"
grep -qx 'autostart=0' "$PRESERVE_CONF" 2>/dev/null && ok '--sync 后 conf 仍保留 autostart=0' || bad '--sync 丢了 autostart=0' "$(cat "$PRESERVE_CONF" 2>/dev/null)"
grep -q '^watch ' "$STUB_CALLS" && bad '--sync 不应拉起 autostart=0 的 watcher' "$(cat "$STUB_CALLS")" || ok '--sync 未拉起 autostart=0 watcher'
grep -q '^launchctl bootstrap' "$STUB_CALLS" && bad '--sync 不应 bootstrap autostart=0 watcher' "$(cat "$STUB_CALLS")" || ok '--sync 未 bootstrap autostart=0 watcher'

new_case '--sync 不把注释/带空格行误判为 autostart=0'
SYNC_COMMENT_PROJ="$WORK/repo/sync-comment-proj"
mkproj "$SYNC_COMMENT_PROJ"
run sync-comment-proj "$SYNC_COMMENT_PROJ" --watcher none
[ "$RC" -eq 0 ] && ok '注释用例初始 none exit 0' || bad '注释用例初始 none exit 0' "rc=$RC $OUT"
SYNC_COMMENT_CONF="$ORCA_TICKET_WATCH_DIR/sync-comment-proj.conf"
sed -i.bak 's/^autostart=0$/# autostart=0/' "$SYNC_COMMENT_CONF"
: > "$STUB_CALLS"
run sync-comment-proj "$SYNC_COMMENT_PROJ" --sync
[ "$RC" -eq 0 ] && ok '注释行场景 --sync exit 0' || bad '注释行场景 --sync exit 0' "rc=$RC $OUT"
grep -q '^launchctl bootstrap' "$STUB_CALLS" && ok '注释行不当 autostart=0：launchd 正常 bootstrap' || bad '注释行被误判为 autostart=0（未 bootstrap）' "$(cat "$SYNC_COMMENT_CONF" 2>/dev/null) $(calls)"
grep -qF '<key>RunAtLoad</key><true/>' "$ORCA_LAUNCH_AGENTS_DIR/local.orca.ticket-watch.sync-comment-proj.plist" 2>/dev/null && ok '注释行场景 plist 为正常自启' || bad '注释行场景 plist 仍禁用自启'

new_case '.scratch 被忽略'
IGN_PROJ="$WORK/repo/ignored-proj"
mkproj "$IGN_PROJ"
printf '.scratch\n' > "$IGN_PROJ/.gitignore"
run ignored-proj "$IGN_PROJ" --no-start
[ "$RC" -ne 0 ] && ok 'exit 非 0' || bad '应失败'
grep -q '被 .gitignore 忽略' <<<"$OUT" && ok '提示被忽略' || bad '应提示 .scratch 被忽略' "$OUT"

# --- 非 main 默认分支：显式 branch 与 origin/HEAD 不一致时 WARN + 修复指引 ----------------
section '非 main 默认分支：显式 branch 与 origin/HEAD 不一致'
new_case 'branch-mismatch-warn'
BRANCH_PROJ="$WORK/repo/branch-proj"
mkproj "$BRANCH_PROJ"
git -C "$BRANCH_PROJ" update-ref refs/remotes/origin/main HEAD
git -C "$BRANCH_PROJ" update-ref refs/remotes/origin/sync/v0.4.2 HEAD
git -C "$BRANCH_PROJ" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
: > "$STUB_CALLS"
run branch-proj "$BRANCH_PROJ" sync/v0.4.2 --watcher zshrc --no-start
[ "$RC" -eq 0 ] && ok '显式非 main 分支初始化 exit 0' || bad '显式非 main 分支初始化应 exit 0' "rc=$RC $OUT"
grep -q 'WARN: 默认分支不一致.*sync/v0\.4\.2.*origin/HEAD 指向 main' <<<"$OUT" && ok '显式 branch 与 origin/HEAD 不一致打印 WARN' || bad '应打印默认分支不一致 WARN' "$OUT"
grep -q 'remote set-head origin sync/v0\.4\.2' <<<"$OUT" && ok 'WARN 给出 set-head origin <branch> 修复命令' || bad 'WARN 缺修复命令' "$OUT"
grep -q '不要用 -a' <<<"$OUT" && ok 'WARN 提醒不要用 set-head -a' || bad 'WARN 缺不要用 -a 提醒' "$OUT"
grep -q '已自动对齐本地 origin/HEAD' <<<"$OUT" && ok 'init 非 dry-run 自动对齐本地 origin/HEAD' || bad '未自动对齐本地 origin/HEAD' "$OUT"
[ "$(git -C "$BRANCH_PROJ" symbolic-ref --quiet refs/remotes/origin/HEAD 2>/dev/null)" = 'refs/remotes/origin/sync/v0.4.2' ] && ok '本地 origin/HEAD 已对齐 sync/v0.4.2（不改远端默认）' || bad '本地 origin/HEAD 未对齐' "$(git -C "$BRANCH_PROJ" symbolic-ref refs/remotes/origin/HEAD 2>/dev/null)"
CONF2="$ORCA_TICKET_WATCH_DIR/branch-proj.conf"
grep -qx 'default_branch=sync/v0.4.2' "$CONF2" 2>/dev/null && ok 'watcher conf 写 default_branch=sync/v0.4.2' || bad 'watcher conf default_branch 不对' "$(cat "$CONF2" 2>/dev/null)"
grep -q "^register .*add branch-proj $BRANCH_PROJ sync/v0\.4\.2" "$STUB_CALLS" && ok '显式分支传给 register-project' || bad '显式分支未传给 register-project' "$(cat "$STUB_CALLS")"

# --- --sync：刷新已登记项目 ------------------------------------------------
section '--sync 刷新已有项目'
SYNC_PROJ="$WORK/repo/sync-proj"
mkproj "$SYNC_PROJ"
mkdir -p "$SYNC_PROJ/scripts"
printf '#!/usr/bin/env bash\necho old\n' > "$SYNC_PROJ/scripts/ticket.sh"
printf '#!/usr/bin/env bash\necho old\n' > "$SYNC_PROJ/scripts/predicates.sh"
chmod +x "$SYNC_PROJ/scripts/ticket.sh" "$SYNC_PROJ/scripts/predicates.sh"

new_case '先建初始 automation'
: > "$STUB_CALLS"
run sync-proj "$SYNC_PROJ" --watcher zshrc --no-start
[ "$RC" -eq 0 ] && ok '首次 exit 0' || bad '首次应 exit 0' "rc=$RC $OUT"
[ "$(grep -c '^create' "$STUB_CALLS")" -eq 5 ] && ok '首次建 5 条 automation' || bad '首次应建 5 条 automation'

# 把 automation 改成旧 prompt / 旧模型，模拟漂移
python3 - "$STUB_STATE" <<'PY'
import json, sys
p = sys.argv[1]
s = json.load(open(p, encoding='utf-8'))
for a in s['result']['automations']:
    a['prompt'] = 'OLD PROMPT'
    a.setdefault('bot', {}).setdefault('agentSetup', {}).setdefault('launch', {})['model'] = 'old-model'
json.dump(s, open(p, 'w', encoding='utf-8'), ensure_ascii=False)
PY

new_case '--sync 更新已有 automation 与项目脚本'
: > "$STUB_CALLS"
run sync-proj "$SYNC_PROJ" --sync --watcher zshrc --no-start
[ "$RC" -eq 0 ] && ok '--sync exit 0' || bad '--sync 应 exit 0' "rc=$RC $OUT"
[ "$(grep -c '^create' "$STUB_CALLS")" -eq 0 ] && ok '--sync 不重复创建 automation' || bad '--sync 不应重复创建'
[ "$(grep -c '^edit' "$STUB_CALLS")" -eq 5 ] && ok '--sync 更新 5 条 automation' || bad '--sync 应更新 5 条 automation' "$(grep -c '^edit' "$STUB_CALLS")"
grep -q '^edit	待评审扫描 · sync-proj	'"$REVIEW_SCAN_MODEL"'	' "$STUB_CALLS" && ok 'review 模型按单一源更新' || bad 'review 模型未按单一源更新' "$(grep '^edit	待评审' "$STUB_CALLS" | head -1)"
cmp -s "$ROOT/scripts/ticket.sh" "$SYNC_PROJ/scripts/ticket.sh" && ok '项目 ticket.sh 覆盖同步' || bad '项目 ticket.sh 未同步'
cmp -s "$ROOT/scripts/predicates.sh" "$SYNC_PROJ/scripts/predicates.sh" && ok '项目 predicates.sh 覆盖同步' || bad '项目 predicates.sh 未同步'
[ -x "$SYNC_PROJ/scripts/ticket.sh" ] && [ -x "$SYNC_PROJ/scripts/predicates.sh" ] && ok '项目脚本可执行位保留' || bad '项目脚本缺少可执行位'
python3 - "$STUB_STATE" "$FRONTIER_SCAN_MODEL" "$REVIEW_SCAN_MODEL" "$QA_SCAN_MODEL" "$MERGE_SCAN_MODEL" "$SPEC_SCAN_MODEL" <<'PY' && ok 'prompt 模板为当前版本（含 --adopt / qa-tier / Owner 裁定）' || bad 'prompt 模板未更新'
import json, sys
s = json.load(open(sys.argv[1], encoding='utf-8'))
by = {a['name']: a for a in s['result']['automations']}
checks = [
    ('Frontier 扫描 · sync-proj', ['project: sync-proj', 'dev.lock', '不驻留等 worker', 'dev_wip=', 'src=', 'workers=', 'global='], sys.argv[2]),
    ('待评审扫描 · sync-proj', ['--adopt', '本 session 最多 2 张'], sys.argv[3]),
    ('待验收扫描 · sync-proj', ['qa-tier.sh suggest', 'qa-tier.sh budget', '本 session 最多 2 张'], sys.argv[4]),
    ('待合并扫描 · sync-proj', ['--adopt', '本 session 最多 2 张'], sys.argv[5]),
    ('退回票分诊 · sync-proj', ['## Owner 裁定', '--adopt'], sys.argv[6]),
]
forbidden = {
    'Frontier 扫描 · sync-proj': ['合计不超过 2'],
}
for name, needles, model in checks:
    a = by.get(name)
    assert a, name
    assert a.get('prompt', '').startswith('project: sync-proj')
    assert a.get('prompt', '') != 'OLD PROMPT'
    for n in needles:
        assert n in a['prompt'], (name, n)
    for f in forbidden.get(name, []):
        assert f not in a['prompt'], (name, f)
    assert a['bot']['agentSetup']['launch']['model'] == model, (name, a['bot']['agentSetup']['launch']['model'], model)
PY

new_case '--sync --dry-run 不写盘'
: > "$STUB_CALLS"
run sync-proj "$SYNC_PROJ" --sync --watcher zshrc --no-start --dry-run
[ "$RC" -eq 0 ] && ok 'dry-run exit 0' || bad 'dry-run 应 exit 0' "rc=$RC $OUT"
grep -q '^edit' "$STUB_CALLS" && bad 'dry-run 不应 edit automation' || ok 'dry-run 未 edit automation'
grep -q '（dry-run）会更新' <<<"$OUT" && ok 'dry-run 提示将更新 automation' || bad 'dry-run 应提示更新' "$OUT"

section 'sync-project.sh 按 slug 查注册表'
SYNC_WRAP="$ROOT/scripts/sync-project.sh"
if [ -x "$SYNC_WRAP" ]; then
  REG="$WORK/registry-sync.md"
  printf '# x\n\n## 项目\n\n| slug | path | remote | default_branch |\n|---|---|---|---|\n| sync-proj | %s | r | main |\n' "$SYNC_PROJ" > "$REG"
  new_case '未知 slug'
  OUT="$(PATH="$WORK/bin:$PATH" ORCA_BOT_PROJECTS="$REG" "$SYNC_WRAP" no-such 2>&1)"; RC=$?
  [ "$RC" -ne 0 ] && ok '未知 slug exit 非 0' || bad '未知 slug 应失败'
  grep -q '未在注册表登记' <<<"$OUT" && ok '未知 slug 明确报错' || bad '未知 slug 报错不清' "$OUT"
  new_case '按 slug 调用 init-project --sync'
  : > "$STUB_CALLS"
  OUT="$(PATH="$WORK/bin:$PATH" ORCA_BOT_PROJECTS="$REG" "$SYNC_WRAP" sync-proj --dry-run --no-start 2>&1)"; RC=$?
  [ "$RC" -eq 0 ] && ok 'sync-project exit 0' || bad 'sync-project 应 exit 0' "rc=$RC $OUT"
  grep -q '（dry-run）会更新' <<<"$OUT" && ok 'wrapper 走到 --sync 路径' || bad 'wrapper 未走 --sync' "$OUT"
  grep -q 'WARN' <<<"$OUT" && bad '分支一致时不应 WARN' "$OUT" || ok '分支一致时无 WARN'

  new_case 'sync-project：注册表 default_branch 与 origin/HEAD 不一致 WARN'
  git -C "$SYNC_PROJ" update-ref refs/remotes/origin/main HEAD 2>/dev/null || true
  git -C "$SYNC_PROJ" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
  REG2="$WORK/registry-sync-branch.md"
  printf '# x\n\n## 项目\n\n| slug | path | remote | default_branch |\n|---|---|---|---|\n| sync-proj | %s | r | sync/v0.4.2 |\n' "$SYNC_PROJ" > "$REG2"
  : > "$STUB_CALLS"
  OUT="$(PATH="$WORK/bin:$PATH" ORCA_BOT_PROJECTS="$REG2" "$SYNC_WRAP" sync-proj --dry-run --no-start 2>&1)"; RC=$?
  [ "$RC" -eq 0 ] && ok 'sync-project 分支不一致 dry-run exit 0' || bad 'sync-project 应 exit 0' "rc=$RC $OUT"
  grep -q 'WARN: sync-project: 注册表 default_branch=sync/v0\.4\.2 与本地 origin/HEAD=main 不一致' <<<"$OUT" && ok 'sync-project 打印注册表 vs origin/HEAD WARN' || bad 'sync-project 缺 WARN' "$OUT"
  grep -q 'remote set-head origin sync/v0\.4\.2' <<<"$OUT" && ok 'sync-project WARN 给出修复命令' || bad 'sync-project WARN 缺修复命令' "$OUT"
  grep -q "^register .*add sync-proj $SYNC_PROJ sync/v0\.4\.2" "$STUB_CALLS" && ok 'sync-project 把注册表分支传给 init --sync' || bad 'sync-project 未传注册表分支' "$(cat "$STUB_CALLS")"
  [ "$(git -C "$SYNC_PROJ" symbolic-ref --quiet refs/remotes/origin/HEAD 2>/dev/null)" = 'refs/remotes/origin/main' ] && ok '--dry-run 不改本地 origin/HEAD' || bad '--dry-run 不应改 origin/HEAD'

  new_case 'init-project --sync 无显式分支时保留注册表分支并 WARN'
  OUT="$(PATH="$WORK/bin:$PATH" ORCA_BOT_PROJECTS="$REG2" "$INIT" sync-proj "$SYNC_PROJ" --sync --dry-run --no-start 2>&1)"; RC=$?
  [ "$RC" -eq 0 ] && ok 'init --sync dry-run exit 0' || bad 'init --sync 应 exit 0' "rc=$RC $OUT"
  grep -q '本次采用 sync/v0\.4\.2.*origin/HEAD 指向 main' <<<"$OUT" && ok 'init --sync 从注册表保留 sync/v0.4.2 并 WARN' || bad 'init --sync 未保留注册表分支/WARN' "$OUT"
  grep -q 'remote set-head origin sync/v0\.4\.2' <<<"$OUT" && ok 'init --sync WARN 给出修复命令' || bad 'init --sync WARN 缺修复命令' "$OUT"
else
  bad 'scripts/sync-project.sh 不存在或不可执行'
fi

# --- 汇总 ------------------------------------------------------------------
printf '\n\033[1m结果：%d 通过，%d 失败\033[0m\n' "$PASS" "$FAIL"
if [ "$FAIL" -gt 0 ]; then
  printf '%s\n' "$FAILED_NAMES"
  exit 1
fi
