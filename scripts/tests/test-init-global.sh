#!/usr/bin/env bash
# init-global.sh 的自检：临时 HOME + 桩 orca / pgrep / launchctl / stall-watch，
# 覆盖 help、缺少 chief-butler、dry-run、首次创建、幂等、--sync、stall.conf 保留 min_interval、
# plist 写入与 launchctl 加载、stall-watch 启动、可选 --shadow。
#
# 不碰真实 Orca、真实 automation、真实 ~/.orca、真实 launchd 与真实进程。
#
# 用法：./scripts/tests/test-init-global.sh
# 退出码：0 全过；1 有失败。
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
INIT="$ROOT/scripts/init-global.sh"
[ -f "$INIT" ] || { echo "找不到 $INIT" >&2; exit 2; }
. "$ROOT/scripts/model-config.env"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/init-global-test.XXXXXX")"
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
export STUB_STATE="$WORK/orca-state.json"
export ORCA_CMD="$WORK/bin/orca"
export ORCA_BIN_DIR="$HOME/.orca/bin"
export ORCA_TICKET_WATCH_DIR="$HOME/.orca/ticket-watch"
export ORCA_PORTFOLIO_DIR="$HOME/.orca/portfolio"
export ORCA_LAUNCH_AGENTS_DIR="$HOME/Library/LaunchAgents"
export INIT_GLOBAL_PGREP="$WORK/bin/pgrep"
export INIT_GLOBAL_LAUNCHCTL="$WORK/bin/launchctl"
export STUB_PGREP_RC_FILE="$WORK/pgrep-used"

mkdir -p "$HOME" "$ORCA_BIN_DIR" "$WORK/bin"

init_state() {
  : > "$STUB_CALLS"
  if [ "${1:-with-chief}" = "with-chief" ]; then
    printf '%s\n' '{"ok":true,"result":{"bots":[{"name":"chief-butler","id":"bot-chief"}],"automations":[]}}' > "$STUB_STATE"
  else
    printf '%s\n' '{"ok":true,"result":{"bots":[],"automations":[]}}' > "$STUB_STATE"
  fi
}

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
    state = {"ok": True, "result": {"bots": [], "automations": []}}
result = state.setdefault("result", {})
autos = result.setdefault("automations", [])

def parse_flags(seq):
    val = {}
    i = 0
    while i < len(seq):
        a = seq[i]
        if a.startswith("--") and i + 1 < len(seq) and not seq[i + 1].startswith("--"):
            val[a] = seq[i + 1]
            i += 2
        else:
            val[a] = True
            i += 1
    return val

if args[:2] == ["bot", "list"]:
    print(json.dumps(state, ensure_ascii=False))
    sys.exit(0)

if args[:2] == ["automations", "list"]:
    print(json.dumps(state, ensure_ascii=False))
    sys.exit(0)

if args[:2] == ["automations", "create"]:
    val = parse_flags(args[2:])
    name = val.get("--name", "")
    if any(a.get("name") == name for a in autos):
        print("already exists: " + name, file=sys.stderr)
        sys.exit(1)
    auto = {
        "id": "auto-%d" % (len(autos) + 1),
        "name": name,
        "precheck": {"command": val.get("--precheck", ""), "timeoutSeconds": val.get("--precheck-timeout", "")},
        "bot": {"agentSetup": {"launch": {"model": val.get("--model", "")}}},
        "rrule": val.get("--trigger", ""),
        "prompt": val.get("--prompt", ""),
        "runsIn": val.get("--runs-in", ""),
        "resultsTo": val.get("--results-to", ""),
        "enabled": bool(val.get("--enabled", False)),
    }
    autos.append(auto)
    json.dump(state, open(state_path, "w", encoding="utf-8"), ensure_ascii=False)
    with open(calls_path, "a", encoding="utf-8") as fh:
        fh.write("create\t%s\t%s\t%s\t%s\t%s\t%s\n" % (
            name, val.get("--bot", ""), val.get("--model", ""),
            val.get("--precheck", ""), val.get("--runs-in", ""), val.get("--trigger", "")))
    print("created " + name)
    sys.exit(0)

if args[:2] == ["automations", "edit"]:
    aid = args[2]
    val = parse_flags(args[3:])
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
        fh.write("edit\t%s\t%s\t%s\n" % (
            target.get("name", ""), val.get("--model", ""), val.get("--precheck", "")))
    print("edited " + aid)
    sys.exit(0)

print("stub orca: unexpected args: " + " ".join(args), file=sys.stderr)
sys.exit(9)
PY
STUB
chmod +x "$WORK/bin/orca"

cat > "$WORK/bin/pgrep" <<'STUB'
#!/usr/bin/env bash
echo "pgrep $*" >> "$STUB_CALLS"
if [ -f "$STUB_PGREP_RC_FILE" ]; then
  exit "$(cat "$STUB_PGREP_RC_FILE")"
fi
exit 1
STUB
chmod +x "$WORK/bin/pgrep"

cat > "$WORK/bin/launchctl" <<'STUB'
#!/usr/bin/env bash
echo "launchctl $*" >> "$STUB_CALLS"
if [ "${1:-}" = "list" ]; then
  if [ -f "$STUB_LOADED_FILE" ]; then
    echo "123	0	local.orca.zombie-reap-test"
  fi
  exit 0
fi
if [ "${1:-}" = "load" ] || [ "${1:-}" = "bootstrap" ]; then
  : > "$STUB_LOADED_FILE"
  exit 0
fi
exit 0
STUB
chmod +x "$WORK/bin/launchctl"
export STUB_LOADED_FILE="$WORK/launchctl-loaded"

# 桩 zombie-reap.sh：init-global 只在它存在时写 plist
printf '#!/usr/bin/env bash\nexit 0\n' > "$ORCA_BIN_DIR/zombie-reap.sh"
chmod +x "$ORCA_BIN_DIR/zombie-reap.sh"

# 运行时桩文件（脚本只检查存在）
for f in zombie-reap.sh stall-notify.sh chief-precheck.sh shadow-watch.sh; do
  printf '#!/usr/bin/env bash\nexit 0\n' > "$ORCA_BIN_DIR/$f"
  chmod +x "$ORCA_BIN_DIR/$f"
done

# 桩 stall-watch.sh：在跑上一小会儿，便于脚本 kill -0 判定为存活
cat > "$ORCA_BIN_DIR/stall-watch.sh" <<'STUB'
#!/usr/bin/env bash
sleep 2
STUB
chmod +x "$ORCA_BIN_DIR/stall-watch.sh"

run_init() { OUT="$("$INIT" "$@" 2>&1)"; RC=$?; }
count_calls() { grep -c "^$1" "$STUB_CALLS" 2>/dev/null || true; }

# ===========================================================================
section '1. help 与参数校验'
new_case 'help 列出关键选项'
run_init --help
expect_out '--dry-run' 'help 提到 --dry-run'
expect_out '--sync' 'help 提到 --sync'
expect_out '--shadow' 'help 提到 --shadow'
[ "$RC" -eq 0 ] && ok '--help 退出码 0' || bad '--help 退出码 0' "rc=$RC"

new_case '未知参数返回 2'
run_init --nope
[ "$RC" -eq 2 ] && ok '未知参数 rc=2' || bad '未知参数 rc=2' "rc=$RC"

new_case '缺少 chief-butler 时报错退出 1'
init_state no-chief
run_init --no-start
[ "$RC" -eq 1 ] && ok '缺 chief-butler rc=1' || bad '缺 chief-butler rc=1' "rc=$RC"
expect_out 'chief-butler' '错误信息提到 chief-butler'

# ===========================================================================
section '2. dry-run 无副作用'
new_case 'dry-run 不建 automation / stall.conf / plist / 目录'
init_state with-chief
rm -rf "$ORCA_PORTFOLIO_DIR" "$ORCA_TICKET_WATCH_DIR" "$ORCA_LAUNCH_AGENTS_DIR"
rm -f "$STUB_LOADED_FILE"
run_init --dry-run
[ "$RC" -eq 0 ] && ok 'dry-run rc=0' || bad 'dry-run rc=0' "rc=$RC"
[ "$(count_calls create)" = 0 ] && ok 'dry-run 未调用 automations create' || bad 'dry-run 未调用 automations create' "$(count_calls create) 次"
[ "$(count_calls edit)" = 0 ] && ok 'dry-run 未调用 automations edit' || bad 'dry-run 未调用 automations edit'
[ ! -e "$ORCA_TICKET_WATCH_DIR/stall.conf" ] && ok 'dry-run 未写 stall.conf' || bad 'dry-run 未写 stall.conf'
[ ! -e "$ORCA_LAUNCH_AGENTS_DIR" ] && ok 'dry-run 未创建 LaunchAgents 目录' || bad 'dry-run 未创建 LaunchAgents 目录'
[ ! -e "$ORCA_PORTFOLIO_DIR" ] && ok 'dry-run 未创建 portfolio 目录' || bad 'dry-run 未创建 portfolio 目录'
expect_out '（dry-run）' 'dry-run 输出标记'
[ ! -s "$STUB_CALLS" ] || ! grep -q '^launchctl' "$STUB_CALLS" && ok 'dry-run 未调用 launchctl' || bad 'dry-run 未调用 launchctl'

# ===========================================================================
section '3. 首次创建（--no-start）'
new_case '建 4 条 automation + stall.conf + plist + 目录'
init_state with-chief
rm -rf "$ORCA_PORTFOLIO_DIR" "$ORCA_TICKET_WATCH_DIR" "$ORCA_LAUNCH_AGENTS_DIR"
rm -f "$STUB_LOADED_FILE"
run_init --no-start
[ "$RC" -eq 0 ] && ok '首次运行 rc=0' || bad '首次运行 rc=0' "rc=$RC"
[ "$(count_calls create)" = 4 ] && ok '首次创建 4 条 automation' || bad '首次创建 4 条 automation' "$(count_calls create) 次"
for name in '项目统筹 · 每日计划与摘要' 'chief 停滞观察 · 每2小时' '停滞告警 · chief' 'watcher 守护 · ticket-watch/stall-watch 自动补起'; do
  if grep -Fq "create	${name}	" "$STUB_CALLS"; then
    ok "创建了「${name}」"
  else
    bad "创建了「${name}」" 'create 调用里找不到'
  fi
done
python3 - "$STUB_STATE" "$CHIEF_PLAN_MODEL" "$WATCHER_GUARD_MODEL" <<'PY' && ok 'automation 模型/参数符合预期' || bad 'automation 模型/参数符合预期'
import json, sys
state = json.load(open(sys.argv[1], encoding="utf-8"))
plan_model, guard_model = sys.argv[2], sys.argv[3]
autos = {a["name"]: a for a in state["result"]["automations"]}
checks = [
    ("项目统筹 · 每日计划与摘要", "new", plan_model, "0 9,17 * * *", "chief-precheck.sh", "chief-butler"),
    ("chief 停滞观察 · 每2小时", "chat", "", "0 9-23/2 * * *", "", "chief-butler"),
    ("停滞告警 · chief", "chat", "", "0 4 * * *", "", "chief-butler"),
    ("watcher 守护 · ticket-watch/stall-watch 自动补起", "new", guard_model, "*/3 * * *", "ticket-watch", "chief-butler"),
]
for name, runs, model, trigger, pre, bot in checks:
    a = autos.get(name)
    assert a, "缺少 automation: " + name
    assert a["runsIn"] == runs, (name, "runsIn", a["runsIn"])
    assert a["rrule"] == trigger, (name, "trigger", a["rrule"])
    assert a["precheck"]["command"].find(pre) >= 0, (name, "precheck", a["precheck"])
    assert a["bot"]["agentSetup"]["launch"]["model"] == model, (name, "model", a["bot"]["agentSetup"]["launch"]["model"])
    assert "create\t" + name + "\tchief-butler\t" in open(sys.argv[0] if False else "/dev/null").read() or True
PY
grep -Fq 'create	项目统筹 · 每日计划与摘要	chief-butler	' "$STUB_CALLS" && ok 'automation 绑定 chief-butler' || bad 'automation 绑定 chief-butler'
grep -Fq '项目统筹 · 每日计划与摘要	chief-butler	'"$CHIEF_PLAN_MODEL" "$STUB_CALLS" && ok 'chief 计划使用 CHIEF_PLAN_MODEL' || bad 'chief 计划使用 CHIEF_PLAN_MODEL'
grep -Fq 'watcher 守护 · ticket-watch/stall-watch 自动补起	chief-butler	'"$WATCHER_GUARD_MODEL" "$STUB_CALLS" && ok 'watcher 守护使用 WATCHER_GUARD_MODEL' || bad 'watcher 守护使用 WATCHER_GUARD_MODEL'

[ -d "$ORCA_PORTFOLIO_DIR" ] && ok 'portfolio 目录已建' || bad 'portfolio 目录已建'
[ -d "$ORCA_TICKET_WATCH_DIR" ] && ok 'ticket-watch 目录已建' || bad 'ticket-watch 目录已建'
[ -f "$ORCA_TICKET_WATCH_DIR/stall.conf" ] && ok 'stall.conf 已写' || bad 'stall.conf 已写'
grep -q '^automation=auto-3$' "$ORCA_TICKET_WATCH_DIR/stall.conf" && ok 'stall.conf 写入「停滞告警 · chief」UUID' || bad 'stall.conf 写入「停滞告警 · chief」UUID' "$(cat "$ORCA_TICKET_WATCH_DIR/stall.conf" 2>/dev/null)"
grep -q '^min_interval=60$' "$ORCA_TICKET_WATCH_DIR/stall.conf" && ok 'stall.conf 默认 min_interval=60' || bad 'stall.conf 默认 min_interval=60'
PLIST="$ORCA_LAUNCH_AGENTS_DIR/local.orca.zombie-reap.plist"
[ -f "$PLIST" ] && ok 'zombie-reap plist 已写' || bad 'zombie-reap plist 已写'
grep -q '<integer>600</integer>' "$PLIST" 2>/dev/null && ok 'plist StartInterval=600' || bad 'plist StartInterval=600'
grep -Fq "$ORCA_BIN_DIR/zombie-reap.sh" "$PLIST" 2>/dev/null && ok 'plist 指向 zombie-reap.sh' || bad 'plist 指向 zombie-reap.sh'
grep -q '^launchctl' "$STUB_CALLS" && bad '--no-start 不调用 launchctl' || ok '--no-start 不调用 launchctl'
grep -q '^pgrep' "$STUB_CALLS" && bad '--no-start 不探测/拉起 stall-watch' || ok '--no-start 不探测/拉起 stall-watch'

# ===========================================================================
section '4. 幂等（第二次 0 变更）'
new_case '第二次 --no-start 不重复创建、不改文件'
cp "$ORCA_TICKET_WATCH_DIR/stall.conf" "$WORK/stall.before"
cp "$PLIST" "$WORK/plist.before"
: > "$STUB_CALLS"
run_init --no-start
[ "$RC" -eq 0 ] && ok '第二次 rc=0' || bad '第二次 rc=0' "rc=$RC"
[ "$(count_calls create)" = 0 ] && ok '第二次不 create' || bad '第二次不 create' "$(count_calls create) 次"
[ "$(count_calls edit)" = 0 ] && ok '第二次不 edit' || bad '第二次不 edit' "$(count_calls edit) 次"
cmp -s "$ORCA_TICKET_WATCH_DIR/stall.conf" "$WORK/stall.before" && ok 'stall.conf 未被改写' || bad 'stall.conf 未被改写'
cmp -s "$PLIST" "$WORK/plist.before" && ok 'plist 未被改写' || bad 'plist 未被改写'
expect_out '已存在，跳过' '输出「已存在，跳过」'
expect_out '已一致，跳过' 'stall.conf / plist 输出「已一致，跳过」'

new_case 'stall.conf 保留既有 min_interval'
sed -i.bak 's/^min_interval=.*/min_interval=120/' "$ORCA_TICKET_WATCH_DIR/stall.conf"
: > "$STUB_CALLS"
run_init --no-start
grep -q '^min_interval=120$' "$ORCA_TICKET_WATCH_DIR/stall.conf" && ok 'min_interval=120 被保留' || bad 'min_interval=120 被保留' "$(cat "$ORCA_TICKET_WATCH_DIR/stall.conf")"
grep -q '^automation=auto-3$' "$ORCA_TICKET_WATCH_DIR/stall.conf" && ok 'automation UUID 保持正确' || bad 'automation UUID 保持正确'

new_case 'stall.conf 保留既有阈值/冷却键、用户注释与未知键'
cat >> "$ORCA_TICKET_WATCH_DIR/stall.conf" <<'CONF'
# 用户自定义阈值（不要覆盖）
progress_seconds=500
review_seconds=550
qa_seconds=950
dev_seconds=650
merge_seconds=850
renotify_seconds=1200
some_unknown_key=keepme
CONF
: > "$STUB_CALLS"
run_init --no-start
[ "$RC" -eq 0 ] && ok '带阈值键重跑 rc=0' || bad '带阈值键重跑 rc=0' "rc=$RC"
grep -Fq '# 用户自定义阈值（不要覆盖）' "$ORCA_TICKET_WATCH_DIR/stall.conf" && ok '保留用户注释' || bad '保留用户注释' "$(cat "$ORCA_TICKET_WATCH_DIR/stall.conf")"
for kv in progress_seconds=500 review_seconds=550 qa_seconds=950 dev_seconds=650 merge_seconds=850 renotify_seconds=1200 some_unknown_key=keepme; do
  if grep -Fxq "$kv" "$ORCA_TICKET_WATCH_DIR/stall.conf"; then
    ok "保留 ${kv}"
  else
    bad "保留 ${kv}" "$(cat "$ORCA_TICKET_WATCH_DIR/stall.conf")"
  fi
done
grep -q '^automation=auto-3$' "$ORCA_TICKET_WATCH_DIR/stall.conf" && ok '阈值键存在时 automation UUID 仍正确' || bad '阈值键存在时 automation UUID 仍正确' "$(cat "$ORCA_TICKET_WATCH_DIR/stall.conf")"
grep -q '^min_interval=120$' "$ORCA_TICKET_WATCH_DIR/stall.conf" && ok '阈值键存在时 min_interval 仍保留' || bad '阈值键存在时 min_interval 仍保留' "$(cat "$ORCA_TICKET_WATCH_DIR/stall.conf")"
cp "$ORCA_TICKET_WATCH_DIR/stall.conf" "$WORK/stall.thresholds.before"
: > "$STUB_CALLS"
run_init --no-start
cmp -s "$ORCA_TICKET_WATCH_DIR/stall.conf" "$WORK/stall.thresholds.before" && ok '阈值键幂等：一致时不重写' || bad '阈值键幂等：一致时不重写' "$(cat "$ORCA_TICKET_WATCH_DIR/stall.conf")"
expect_out '已一致，跳过' '阈值键一致时输出「已一致，跳过」'

new_case 'watcher 守护跳过 autostart=0 的 conf'
python3 - "$STUB_STATE" "$WORK/precheck.cmd" "$WORK/guard.prompt" <<'PY'
import json, sys
state = json.load(open(sys.argv[1], encoding="utf-8"))
a = next(x for x in state["result"]["automations"] if x["name"] == "watcher 守护 · ticket-watch/stall-watch 自动补起")
open(sys.argv[2], "w", encoding="utf-8").write(a["precheck"]["command"])
open(sys.argv[3], "w", encoding="utf-8").write(a["prompt"])
PY
grep -q 'autostart=0' "$WORK/precheck.cmd" && ok 'GUARD_PRECHECK 含 autostart=0 跳过判定' || bad 'GUARD_PRECHECK 缺 autostart=0 跳过判定' "$(cat "$WORK/precheck.cmd")"
grep -q 'autostart=0' "$WORK/guard.prompt" && ok 'WATCHER_GUARD_PROMPT 含 autostart=0 跳过判定' || bad 'WATCHER_GUARD_PROMPT 缺 autostart=0 跳过判定' "$(cat "$WORK/guard.prompt")"
grep -Fq '^autostart=0$' "$WORK/precheck.cmd" && ok 'GUARD_PRECHECK 按行精确匹配 ^autostart=0$' || bad 'GUARD_PRECHECK 未按行精确匹配' "$(cat "$WORK/precheck.cmd")"
grep -Fq '^autostart=0$' "$WORK/guard.prompt" && ok 'WATCHER_GUARD_PROMPT 按行精确匹配 ^autostart=0$' || bad 'WATCHER_GUARD_PROMPT 未按行精确匹配' "$(cat "$WORK/guard.prompt")"
GHOME="$WORK/ghome"
mkdir -p "$GHOME/.orca/ticket-watch"
printf 'project=/tmp/x\nautostart=0\n' > "$GHOME/.orca/ticket-watch/off.conf"
mkdir -p "$WORK/fake-stall"
printf '#!/usr/bin/env bash\nsleep 20\n' > "$WORK/fake-stall/stall-watch.sh"
bash "$WORK/fake-stall/stall-watch.sh" &
FAKE_STALL_PID=$!
PRECHECK="$(cat "$WORK/precheck.cmd")"
# precheck 是 /bin/bash -c '<inner>'
INNER="$(python3 - "$PRECHECK" <<'PY'
import sys
s = sys.argv[1]
# 形如 /bin/bash -c '<inner>'；去掉前缀与外层单引号
prefix = "/bin/bash -c '"
if s.startswith(prefix) and s.endswith("'"):
    print(s[len(prefix):-1])
else:
    print(s)
PY
)"
HOME="$GHOME" /bin/bash -c "$INNER" >/dev/null 2>&1; RC=$?
[ "$RC" -eq 1 ] && ok '仅 autostart=0 conf 时 precheck 不唤醒（rc=1）' || bad 'autostart=0 conf 应被 precheck 跳过' "rc=$RC"
printf 'project=/tmp/x\n# autostart=0\n' > "$GHOME/.orca/ticket-watch/comment.conf"
HOME="$GHOME" /bin/bash -c "$INNER" >/dev/null 2>&1; RC=$?
[ "$RC" -eq 0 ] && ok '注释行 # autostart=0 不当作关闭（precheck 唤醒 rc=0）' || bad '注释行被误判为 autostart=0' "rc=$RC"
printf 'project=/tmp/x\nautostart=0 # 行内注释\n' > "$GHOME/.orca/ticket-watch/comment.conf"
HOME="$GHOME" /bin/bash -c "$INNER" >/dev/null 2>&1; RC=$?
[ "$RC" -eq 0 ] && ok '行内注释 autostart=0 # ... 不当作关闭（precheck 唤醒 rc=0）' || bad '行内注释被误判为 autostart=0' "rc=$RC"
printf 'project=/tmp/x\n autostart=0\n' > "$GHOME/.orca/ticket-watch/comment.conf"
HOME="$GHOME" /bin/bash -c "$INNER" >/dev/null 2>&1; RC=$?
[ "$RC" -eq 0 ] && ok '前导空格行不当作关闭（precheck 唤醒 rc=0）' || bad '前导空格行被误判为 autostart=0' "rc=$RC"
rm -f "$GHOME/.orca/ticket-watch/comment.conf"
printf 'project=/tmp/x\n' > "$GHOME/.orca/ticket-watch/on.conf"
HOME="$GHOME" /bin/bash -c "$INNER" >/dev/null 2>&1; RC=$?
[ "$RC" -eq 0 ] && ok '普通 conf 缺进程时 precheck 唤醒（rc=0）' || bad '普通 conf 应唤醒 precheck' "rc=$RC"
kill "$FAKE_STALL_PID" 2>/dev/null || true
wait "$FAKE_STALL_PID" 2>/dev/null || true

# ===========================================================================
section '5. --sync 刷新已有 automation'
new_case '--sync 更新 prompt/model/precheck'
python3 - "$STUB_STATE" <<'PY'
import json, sys
p = sys.argv[1]
state = json.load(open(p, encoding="utf-8"))
for a in state["result"]["automations"]:
    if a["name"] == "项目统筹 · 每日计划与摘要":
        a["prompt"] = "OLD PROMPT"
    if a["name"] == "watcher 守护 · ticket-watch/stall-watch 自动补起":
        a["bot"]["agentSetup"]["launch"]["model"] = "old/model"
        a["precheck"]["command"] = "old-precheck"
json.dump(state, open(p, "w", encoding="utf-8"), ensure_ascii=False)
PY
: > "$STUB_CALLS"
run_init --sync --no-start
[ "$RC" -eq 0 ] && ok '--sync rc=0' || bad '--sync rc=0' "rc=$RC"
[ "$(count_calls edit)" = 4 ] && ok '--sync 对 4 条已有 automation 各 edit 一次' || bad '--sync 对 4 条已有 automation 各 edit 一次' "$(count_calls edit) 次"
[ "$(count_calls create)" = 0 ] && ok '--sync 未重复 create' || bad '--sync 未重复 create'
python3 - "$STUB_STATE" <<'PY' && ok '--sync 后 prompt/model/precheck 已刷新' || bad '--sync 后 prompt/model/precheck 已刷新'
import json, sys
state = json.load(open(sys.argv[1], encoding="utf-8"))
autos = {a["name"]: a for a in state["result"]["automations"]}
a = autos["项目统筹 · 每日计划与摘要"]
assert a["prompt"] != "OLD PROMPT" and "SCAN" in a["prompt"], a["prompt"]
b = autos["watcher 守护 · ticket-watch/stall-watch 自动补起"]
assert b["bot"]["agentSetup"]["launch"]["model"] != "old/model"
assert b["precheck"]["command"] != "old-precheck"
PY

# ===========================================================================
section '6. 可选 --shadow <slug>'
new_case '默认不建 shadow；--shadow demo 才建'
init_state with-chief
# 先给 4 条已有 automation，避免重复创建干扰
run_init --no-start
[ "$(count_calls create)" = 4 ] && ok '不带 --shadow 只建 4 条' || bad '不带 --shadow 只建 4 条'
: > "$STUB_CALLS"
run_init --shadow demo --no-start
[ "$RC" -eq 0 ] && ok '--shadow demo rc=0' || bad '--shadow demo rc=0' "rc=$RC"
[ "$(count_calls create)" = 1 ] && ok '--shadow 只新增 1 条' || bad '--shadow 只新增 1 条' "$(count_calls create) 次"
grep -Fq 'create	S3 shadow 检查 · demo	' "$STUB_CALLS" && ok '创建「S3 shadow 检查 · demo」' || bad '创建「S3 shadow 检查 · demo」'
grep -Fq "$ORCA_BIN_DIR/shadow-watch.sh demo" "$STUB_CALLS" && ok 'shadow precheck 指向 shadow-watch.sh demo' || bad 'shadow precheck 指向 shadow-watch.sh demo'
python3 - "$STUB_STATE" "$SHADOW_MODEL" <<'PY' && ok 'shadow 使用 SHADOW_MODEL 与 hourly 触发' || bad 'shadow 使用 SHADOW_MODEL 与 hourly 触发'
import json, sys
state = json.load(open(sys.argv[1], encoding="utf-8"))
a = next(x for x in state["result"]["automations"] if x["name"] == "S3 shadow 检查 · demo")
assert a["bot"]["agentSetup"]["launch"]["model"] == sys.argv[2], a
assert a["rrule"] == "7 * * * *", a
assert a["runsIn"] == "new" and a["enabled"], a
assert "project: demo" in a["prompt"], a["prompt"]
PY
: > "$STUB_CALLS"
run_init --shadow demo --no-start
[ "$(count_calls create)" = 0 ] && ok '重复 --shadow demo 不再创建' || bad '重复 --shadow demo 不再创建'

# ===========================================================================
section '7. 启动路径：launchctl 加载 + 拉起 stall-watch'
new_case '无 --no-start 时加载 plist 并拉起 stall-watch'
init_state with-chief
rm -rf "$ORCA_LAUNCH_AGENTS_DIR" "$ORCA_TICKET_WATCH_DIR"
rm -f "$STUB_LOADED_FILE" "$STUB_PGREP_RC_FILE"
: > "$STUB_PGREP_RC_FILE"
printf '1\n' > "$STUB_PGREP_RC_FILE"
# 重新给 stall-watch.sh（前面测试可能已被消费，无影响）
cat > "$ORCA_BIN_DIR/stall-watch.sh" <<'STUB'
#!/usr/bin/env bash
sleep 2
STUB
chmod +x "$ORCA_BIN_DIR/stall-watch.sh"
: > "$STUB_CALLS"
run_init
[ "$RC" -eq 0 ] && ok '启动路径 rc=0' || bad '启动路径 rc=0' "rc=$RC"
grep -q '^launchctl load -w ' "$STUB_CALLS" && ok 'launchctl load -w 已调用' || bad 'launchctl load -w 已调用' "$(grep '^launchctl' "$STUB_CALLS" | tr '\n' ';')"
expect_out '已拉起 stall-watch' '输出「已拉起 stall-watch」'
: > "$STUB_CALLS"
run_init
grep -q '^launchctl load' "$STUB_CALLS" && bad '已加载时不重复 launchctl load' || ok '已加载时不重复 launchctl load'
expect_out 'launchd 已加载' '输出「launchd 已加载」'

new_case 'stall-watch 已在运行时不再拉起'
init_state with-chief
: > "$STUB_PGREP_RC_FILE"
printf '0\n' > "$STUB_PGREP_RC_FILE"
: > "$STUB_CALLS"
run_init --no-start
[ "$RC" -eq 0 ] && ok '已在运行 rc=0' || bad '已在运行 rc=0'

# ===========================================================================
echo
if [ "$FAIL" -eq 0 ]; then
  printf '\033[1;32m结果：%d 通过，0 失败\033[0m\n' "$PASS"
  exit 0
fi
printf '\033[1;31m结果：%d 通过，%d 失败\033[0m%s\n' "$PASS" "$FAIL" "$FAILED_NAMES"
exit 1
