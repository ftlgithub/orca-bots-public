#!/usr/bin/env bash
# runtime 运维套件的自检：启动器、health、rollback、sync-runtime 清单。
#
# 全部在临时目录里跑：假注册表 / 假 compiler checkout、临时 git 仓 + bare remote、
# 夹具票与 effective.jsonl、假锁目录。不碰真实 ~/.orca，不部署、不回滚真环境。
#
# 用法：./scripts/tests/test-runtime-ops.sh [-v]
# 退出码：0 全过；1 有失败。
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# 模型配置单一源（item 90）
. "$ROOT/scripts/model-config.env"
LAUNCHER="$ROOT/scripts/pipeline"
HEALTH="$ROOT/scripts/runtime-health.sh"
ROLLBACK="$ROOT/scripts/runtime-rollback.sh"
SYNC="$ROOT/scripts/sync-runtime.sh"
VERBOSE=0
[ "${1:-}" = "-v" ] && VERBOSE=1

for f in "$LAUNCHER" "$HEALTH" "$ROLLBACK" "$SYNC"; do
  [ -f "$f" ] || { echo "找不到 $f" >&2; exit 2; }
done

WORK="$(mktemp -d "${TMPDIR:-/tmp}/runtime-ops-test.XXXXXX")"
SB_PID=""
cleanup_work() {
  if [ -n "$SB_PID" ]; then kill "$SB_PID" 2>/dev/null; wait "$SB_PID" 2>/dev/null || true; fi
  rm -rf "$WORK"
}
trap cleanup_work EXIT
NOW="$(date +%s)"

PASS=0
FAIL=0
FAILED_NAMES=""
CASE=""
OUT=""
ERRM=""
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
plist_detail() { # <file>
  if [ -f "$1" ]; then cat "$1"; else printf '（缺 %s；目录：%s）' "$1" "$(ls -1 "$(dirname "$1")" 2>/dev/null | tr '\n' ' ')"; fi
}

expect_rc() {
  if [ "$RC" = "$1" ]; then ok "$2（rc=${RC}）"; else bad "$2" "期望 rc=${1}，实际 rc=${RC}"; fi
}
expect_out() {
  if grep -qE -- "$1" <<<"$OUT"; then ok "$2"; else bad "$2" "stdout 没有 /$1/：$(printf '%s' "$OUT" | tr '\n' '|')"; fi
}
expect_no_out() {
  if grep -qE -- "$1" <<<"$OUT"; then bad "$2" "stdout 不应出现 /$1/：$(printf '%s' "$OUT" | tr '\n' '|')"; else ok "$2"; fi
}
expect_err() {
  if grep -qE -- "$1" <<<"$ERRM"; then ok "$2"; else bad "$2" "stderr 没有 /$1/：$(printf '%s' "$ERRM" | tr '\n' '|')"; fi
}

git_commit() { # repo message
  git -C "$1" add -A
  git -C "$1" commit -q -m "$2"
}

ago_touch() { # path seconds-ago
  python3 - "$1" "$2" <<'PY'
import os
import sys
import time

path, seconds = sys.argv[1], int(sys.argv[2])
stamp = time.time() - seconds
os.utime(path, (stamp, stamp))
PY
}

write_ticket() { # path status
  printf '# Test ticket\n\n**Status:** %s\n' "$2" > "$1"
}

# ===========================================================================
section '1. 启动器：假注册表 + 假 compiler checkout'
setup_launcher() {
  BASE="$WORK/launcher/$1"
  CLI="$BASE/cli"
  REG="$BASE/registry.md"
  mkdir -p "$CLI/bin" "$BASE"
  git init -q -b main "$CLI"
  git -C "$CLI" config user.email test@example.com
  git -C "$CLI" config user.name "runtime-ops test"
  printf '#!/usr/bin/env bash\necho "STUB_CLI $*"\n' > "$CLI/bin/pipeline"
  chmod +x "$CLI/bin/pipeline"
  printf '# compiler checkout\n' > "$CLI/README.md"
  git_commit "$CLI" init
  cat > "$REG" <<EOF
# test registry

| slug | path | remote | default_branch |
|---|---|---|---|
| acme-plugin | $CLI | none | main |
EOF
}

run_launcher() { # registry args...
  local reg="$1"; shift
  OUT="$(PIPELINE_SLUG=acme-plugin ORCA_BOT_PROJECTS="$reg" bash "$LAUNCHER" "$@" 2>"$WORK/.lerr")"
  RC=$?
  ERRM="$(cat "$WORK/.lerr")"
  [ "$VERBOSE" = 1 ] && printf 'rc=%s\nSTDOUT:\n%s\nSTDERR:\n%s\n' "$RC" "$OUT" "$ERRM"
}

CASE='launcher-ok'
setup_launcher ok
run_launcher "$REG" show --json
expect_rc 0 '定位并 exec CLI'
expect_out 'STUB_CLI show --json' '参数原样传给 CLI'

CASE='launcher-missing-registry'
run_launcher "$BASE/no-such-registry.md" show --json
expect_rc 1 '注册表缺失退出 1'
expect_err '注册表缺失' '给出注册表缺失原因'

CASE='launcher-duplicate'
cat >> "$REG" <<EOF
| acme-plugin | $CLI | none | main |
EOF
run_launcher "$REG" show --json
expect_rc 1 '同一 slug 多行退出 1'
expect_err '多行匹配' '给出一致性歧义原因'

CASE='launcher-missing-checkout'
cat > "$BASE/registry-missing.md" <<EOF
| slug | path | remote | default_branch |
|---|---|---|---|
| acme-plugin | $BASE/absent | none | main |
EOF
run_launcher "$BASE/registry-missing.md" show --json
expect_rc 1 'checkout 缺失退出 1'
expect_err 'checkout 不存在' '给出 checkout 缺失原因'

CASE='launcher-wrong-branch'
git -C "$CLI" checkout -q -b wip
# 用干净的 registry（去掉重复行）
head -n 5 "$REG" > "$BASE/registry-clean.md"
git -C "$CLI" add -A
git -C "$CLI" commit -q -m wip
run_launcher "$BASE/registry-clean.md" show --json
expect_rc 1 '非默认分支退出 1'
expect_err '不在默认分支' '给出分支原因'
git -C "$CLI" checkout -q main

CASE='launcher-dirty'
printf 'wip\n' >> "$CLI/README.md"
run_launcher "$BASE/registry-clean.md" show --json
expect_rc 1 '脏工作树退出 1'
expect_err '未提交改动' '给出脏工作树原因'
git -C "$CLI" checkout -q -- README.md

CASE='launcher-untracked'
printf 'scratch\n' > "$CLI/untracked.tmp"
run_launcher "$BASE/registry-clean.md" show --json
expect_rc 0 '未跟踪文件不算脏（与 gate-a 同口径）'
rm -f "$CLI/untracked.tmp"

CASE='launcher-detached'
git -C "$CLI" checkout -q --detach HEAD
run_launcher "$BASE/registry-clean.md" show --json
expect_rc 1 'detached HEAD 退出 1'
expect_err 'detached HEAD' '给出 detached HEAD 原因'
git -C "$CLI" checkout -q main

CASE='launcher-no-cli'
NO_CLI="$BASE/no-cli"
mkdir -p "$NO_CLI"
git init -q -b main "$NO_CLI"
git -C "$NO_CLI" config user.email test@example.com
git -C "$NO_CLI" config user.name "runtime-ops test"
printf 'x\n' > "$NO_CLI/README.md"
git_commit "$NO_CLI" init
cat > "$BASE/registry-no-cli.md" <<EOF
| slug | path | remote | default_branch |
|---|---|---|---|
| acme-plugin | $NO_CLI | none | main |
EOF
run_launcher "$BASE/registry-no-cli.md" show --json
expect_rc 1 'checkout 里没有 CLI 退出 1'
expect_err '找不到 CLI' '给出缺 CLI 原因'

# ===========================================================================
section '2. health：四类检查、退出码、switch-log'
setup_health() { # name
  BASE="$WORK/health/$1"
  REPO="$BASE/repo"
  LOG="$BASE/effective.jsonl"
  STATE="$BASE/state"
  LOCKS="$BASE/locks"
  mkdir -p "$REPO/.scratch/demo/issues" "$REPO/.scratch/runtime-effective" "$STATE" "$LOCKS"
  git init -q -b main "$REPO"
  git -C "$REPO" config user.email test@example.com
  git -C "$REPO" config user.name "runtime-ops test"
  printf 'version: 2\nreview: enabled\n' > "$REPO/pipeline.yaml"
  git_commit "$REPO" init
  REPO_REAL="$(cd "$REPO" && pwd -P)"
  KEY="$(basename "$REPO_REAL")-$(printf '%s' "$REPO_REAL" | cksum | awk '{print $1}')"
  SWITCH_LOG="$REPO/.scratch/runtime-effective/switch-log.md"
}

run_health() {
  OUT="$(SCAN_CLAIM_DIR="$LOCKS" RUNTIME_EFFECTIVE_LOG="$LOG" RUNTIME_STATE_DIR="$STATE" \
    RUNTIME_HEALTH_NOW="$NOW" bash "$HEALTH" "$REPO" 2>"$WORK/.herr")"
  RC=$?
  ERRM="$(cat "$WORK/.herr")"
  [ "$VERBOSE" = 1 ] && printf 'rc=%s\nSTDOUT:\n%s\nSTDERR:\n%s\n' "$RC" "$OUT" "$ERRM"
}

CASE='health-ok'
setup_health ok
write_ticket "$REPO/.scratch/demo/issues/01-fresh.md" ready-for-agent
ago_touch "$REPO/.scratch/demo/issues/01-fresh.md" 60
git_commit "$REPO" tickets
run_health
expect_rc 0 '正常路径退出 0'
expect_out 'runtime-health: .*ok' '正常摘要含 ok'
if [ -f "$SWITCH_LOG" ] && grep -qE '\| health \|' "$SWITCH_LOG" && grep -qE '\| ok \|' "$SWITCH_LOG"; then
  ok '正常也追加 switch-log'
else
  bad '正常也追加 switch-log' "$(cat "$SWITCH_LOG" 2>/dev/null)"
fi

CASE='health-violations'
setup_health bad
write_ticket "$REPO/.scratch/demo/issues/01-waiting.md" ready-for-agent
write_ticket "$REPO/.scratch/demo/issues/02-stuck.md" in-progress
write_ticket "$REPO/.scratch/demo/issues/03-held.md" review-approved
write_ticket "$REPO/.scratch/demo/issues/04-done.md" done
ago_touch "$REPO/.scratch/demo/issues/01-waiting.md" 2700
ago_touch "$REPO/.scratch/demo/issues/02-stuck.md" 90000
ago_touch "$REPO/.scratch/demo/issues/03-held.md" 2700
ago_touch "$REPO/.scratch/demo/issues/04-done.md" 90000
git_commit "$REPO" tickets

# qa 有活锁 → 03-held 不算无人接手；review 锁超龄且无 round.json → stale-lock。
# merge 锁超龄但 session 活着 → 不报 stale（查活是主判据）。
mkdir -p "$LOCKS/$KEY/qa.lock"
printf '%s\n' "$NOW" > "$LOCKS/$KEY/qa.lock/started"
mkdir -p "$LOCKS/$KEY/review.lock"
printf '%s\n' "$((NOW - 1000))" > "$LOCKS/$KEY/review.lock/started"
mkdir -p "$LOCKS/$KEY/merge.lock"
printf '%s\n' "$((NOW - 1000))" > "$LOCKS/$KEY/merge.lock/started"
printf 'ses-health-alive\n' > "$LOCKS/$KEY/merge.lock/session"
cat > "$BASE/orca" <<'STUB'
#!/usr/bin/env bash
if [ "${1:-}" = agent ] && [ "${2:-}" = show ]; then
  case "${3:-}" in
    ses-health-alive) echo "stub · opencode2 chat · working" ;;
    *) echo "No agent ${3:-} on this Orca." ;;
  esac
  exit 0
fi
exit 9
STUB
chmod +x "$BASE/orca"

python3 - "$LOG" "$NOW" <<'PY'
import datetime
import json
import sys

path, now = sys.argv[1], int(sys.argv[2])
iso = datetime.datetime.fromtimestamp(now - 200, datetime.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
rows = [
    {"ts": now - 100, "result": "failure", "action": "read-failed"},
    {"ts": iso, "result": "error"},
    {"ts": now - 90000, "result": "failure"},
    {"ts": now - 50, "result": "ok"},
]
with open(path, "w", encoding="utf-8") as handle:
    for row in rows:
        handle.write(json.dumps(row) + "\n")
PY

OUT="$(SCAN_CLAIM_DIR="$LOCKS" RUNTIME_EFFECTIVE_LOG="$LOG" RUNTIME_STATE_DIR="$STATE" \
  RUNTIME_HEALTH_NOW="$NOW" RUNTIME_HEALTH_NOTIFY_CMD="cat >> $BASE/notify.txt" \
  bash "$HEALTH" "$REPO" 2>"$WORK/.herr")"
RC=$?
ERRM="$(cat "$WORK/.herr")"
[ "$VERBOSE" = 1 ] && printf 'rc=%s\nSTDOUT:\n%s\nSTDERR:\n%s\n' "$RC" "$OUT" "$ERRM"

expect_rc 1 '有异常退出 1'
expect_out 'no-takeover: 01-waiting.md' '覆盖 30 分钟无人接手'
expect_out 'ticket-stuck: 02-stuck.md' '覆盖单票超过 24 小时'
expect_out 'effective-failures: 2 次' '覆盖 effective 读失败计数（窗口内 2 次）'
expect_out 'stale-lock: review' '覆盖锁超龄且无 round 快照'
expect_no_out '03-held.md' '活锁上的票不算无人接手'
expect_no_out '04-done.md' '终态票不报'
if [ -f "$SWITCH_LOG" ] && grep -qE '\| health \|' "$SWITCH_LOG"; then
  ok '异常也追加 switch-log'
else
  bad '异常也追加 switch-log' "$(cat "$SWITCH_LOG" 2>/dev/null)"
fi
if [ -s "$BASE/notify.txt" ] && grep -q '项异常' "$BASE/notify.txt"; then
  ok '异常时调用告警命令并传摘要'
else
  bad '异常时调用告警命令并传摘要' "$(cat "$BASE/notify.txt" 2>/dev/null)"
fi

BEFORE="$(wc -l < "$BASE/notify.txt" 2>/dev/null | tr -d ' ')"
OUT="$(SCAN_CLAIM_DIR="$LOCKS" RUNTIME_EFFECTIVE_LOG="$LOG" RUNTIME_STATE_DIR="$STATE" \
  RUNTIME_HEALTH_NOW="$NOW" RUNTIME_HEALTH_NOTIFY_CMD="cat >> $BASE/notify.txt" ORCA_CLI="$BASE/orca" \
  bash "$HEALTH" "$REPO" 2>/dev/null)"
AFTER="$(wc -l < "$BASE/notify.txt" 2>/dev/null | tr -d ' ')"
if [ "${BEFORE:-0}" = "${AFTER:-0}" ]; then ok '告警 1 小时去重'; else bad '告警 1 小时去重' "before=$BEFORE after=$AFTER"; fi

# ===========================================================================
section '2b. runtime-health --check：模型单一源比对（一致 / 漂移 / 不可核）'
setup_models_check() {
  BASE="$WORK/models/$1"
  mkdir -p "$BASE"
  cat > "$BASE/orca" <<'STUB'
#!/usr/bin/env bash
if [ "${1:-}" = automations ] && [ "${2:-}" = list ]; then
  [ "${STUB_AUTOS_FAIL:-0}" = 1 ] && { echo "boom" >&2; exit 1; }
  cat "${STUB_AUTOS_FILE:?}"
  exit 0
fi
if [ "${1:-}" = bot ] && [ "${2:-}" = list ]; then
  [ "${STUB_BOTS_FAIL:-0}" = 1 ] && { echo "boom" >&2; exit 1; }
  cat "${STUB_BOTS_FILE:?}"
  exit 0
fi
exit 9
STUB
  chmod +x "$BASE/orca"
  cat > "$BASE/bots.json" <<'JSON'
{"ok":true,"result":{"bots":[{"name":"dev-butler","agent":"opencode2"},{"name":"qa-butler","agent":"opencode2"},{"name":"review-butler","agent":"opencode2"},{"name":"merge-butler","agent":"opencode2"},{"name":"spec-butler","agent":"opencode2"},{"name":"architect-butler","agent":"opencode2"},{"name":"chief-butler","agent":"opencode2"}]}}
JSON
  unset STUB_AUTOS_FAIL STUB_BOTS_FAIL
}
write_models_autos() { # <review-model>
  cat > "$BASE/autos.json" <<JSON
{"ok":true,"result":{"automations":[
  {"name":"Frontier 扫描 · proj1","bot":{"agentSetup":{"launch":{"model":"$FRONTIER_SCAN_MODEL"}}}},
  {"name":"待评审扫描 · proj1","bot":{"agentSetup":{"launch":{"model":"$1"}}}},
  {"name":"待验收扫描 · proj1","bot":{"agentSetup":{"launch":{"model":"$QA_SCAN_MODEL"}}}},
  {"name":"待合并扫描 · proj1","bot":{"agentSetup":{"launch":{"model":"$MERGE_SCAN_MODEL"}}}},
  {"name":"退回票分诊 · proj1","bot":{"agentSetup":{"launch":{"model":"$SPEC_SCAN_MODEL"}}}},
  {"name":"夜间回归 · proj1","bot":{"agentSetup":{"launch":{"model":"$NIGHTLY_SCAN_MODEL"}}}}
]}}
JSON
}
run_models_check() {
  OUT="$(MODEL_CONFIG="$ROOT/scripts/model-config.env" ORCA_CLI="$BASE/orca" \
    STUB_AUTOS_FILE="$BASE/autos.json" STUB_BOTS_FILE="$BASE/bots.json" \
    bash "$HEALTH" --check 2>"$WORK/.merr")"
  RC=$?
  ERRM="$(cat "$WORK/.merr")"
  [ "$VERBOSE" = 1 ] && printf 'rc=%s\nSTDOUT:\n%s\nSTDERR:\n%s\n' "$RC" "$OUT" "$ERRM"
}

CASE='models-ok'
setup_models_check ok
write_models_autos "$REVIEW_SCAN_MODEL"
run_models_check
expect_rc 0 '模型一致：exit 0'
expect_out "OK automation=Frontier 扫描 · proj1 model=$FRONTIER_SCAN_MODEL" 'Frontier 模型匹配单一源'
expect_out "OK automation=待评审扫描 · proj1 model=$REVIEW_SCAN_MODEL" 'review 模型匹配单一源'
expect_out 'UNVERIFIABLE bot=dev-butler expected=' 'bot list 不回显 model：明列不可核'
expect_out 'UNVERIFIABLE bot=architect-butler expected=.* effort=high' 'architect 期望 effort high 不可核明列'
expect_out 'UNVERIFIABLE bot=design-butler expected=.*flash' 'design 期望模型纳入单一源（不可核明列）'
expect_out 'models-check: result=ok drift=0 ok=6 unverifiable=7' '一致摘要（ok=6 不可核=7）'
expect_no_out 'DRIFT' '一致时无 DRIFT'

CASE='models-drift'
setup_models_check drift
write_models_autos 'opencode-go/deepseek-v4.1-flash'
run_models_check
expect_rc 1 '模型漂移：exit 1'
expect_out "DRIFT automation=待评审扫描 · proj1 expected=$REVIEW_SCAN_MODEL actual=opencode-go/deepseek-v4.1-flash" '输出漂移 diff（expected/actual）'
expect_out 'models-check: result=drift drift=1' '漂移摘要 drift=1'

CASE='models-unverifiable'
setup_models_check unverifiable
write_models_autos "$REVIEW_SCAN_MODEL"
export STUB_AUTOS_FAIL=1
run_models_check
unset STUB_AUTOS_FAIL
expect_rc 3 'Orca 配置不可读：exit 3（不可核，不假通过）'
expect_out 'UNVERIFIABLE automations-list' '输出 UNVERIFIABLE automations-list'
expect_out 'models-check: result=unverifiable' '摘要 result=unverifiable'

CASE='models-config-missing'
setup_models_check cfgmissing
OUT="$(MODEL_CONFIG="$BASE/no-such.env" ORCA_CLI="$BASE/orca" bash "$HEALTH" --check 2>"$WORK/.merr")"
RC=$?
expect_rc 2 'model-config.env 缺失：exit 2'
expect_out 'error=config-missing' '输出 error=config-missing'

# ===========================================================================
section '3. rollback：临时仓 + bare remote，选提交、revert、push、switch-log'
setup_rollback() {
  BASE="$WORK/rollback/$1"
  REMOTE="$BASE/remote.git"
  REPO="$BASE/repo"
  mkdir -p "$BASE"
  git init -q --bare "$REMOTE"
  git init -q -b main "$REPO"
  git -C "$REPO" config user.email test@example.com
  git -C "$REPO" config user.name "runtime-ops test"
  mkdir -p "$REPO/.scratch/demo/issues" "$REPO/.scratch/runtime-effective"
  printf 'version: 2\nreview: enabled\n' > "$REPO/pipeline.yaml"
  write_ticket "$REPO/.scratch/demo/issues/01-waiting.md" ready-for-agent
  git_commit "$REPO" init
  git -C "$REPO" remote add origin "$REMOTE"
  git -C "$REPO" push -q -u origin main
  git -C "$REPO" remote set-head origin main

  printf 'version: 2\nreview: disabled\n' > "$REPO/pipeline.yaml"
  git_commit "$REPO" 'chore(pipeline): disable review'
  CONFIG_SHA="$(git -C "$REPO" rev-parse HEAD)"
  git -C "$REPO" push -q origin main

  write_ticket "$REPO/.scratch/demo/issues/01-waiting.md" review-approved
  printf '\n## 交接\n\nReview: skipped (review disabled)\n' >> "$REPO/.scratch/demo/issues/01-waiting.md"
  git_commit "$REPO" 'ticket(01): review-approved'
  TICKET_SHA="$(git -C "$REPO" rev-parse HEAD)"
  git -C "$REPO" push -q origin main
  git -C "$REPO" fetch -q origin
  SWITCH_LOG="$REPO/.scratch/runtime-effective/switch-log.md"
}

run_rollback() {
  OUT="$(bash "$ROLLBACK" "$REPO" "$@" 2>"$WORK/.rerr")"
  RC=$?
  ERRM="$(cat "$WORK/.rerr")"
  [ "$VERBOSE" = 1 ] && printf 'rc=%s\nSTDOUT:\n%s\nSTDERR:\n%s\n' "$RC" "$OUT" "$ERRM"
}

CASE='rollback-live-session'
setup_rollback live-session
LOCKS="$BASE/locks"
PROJ_REAL="$(cd "$REPO" && pwd -P)"
KEY="$(basename "$PROJ_REAL")-$(printf '%s' "$PROJ_REAL" | cksum | awk '{print $1}')"
mkdir -p "$LOCKS/$KEY/dev.lock"
printf '%s\n' "$(( $(date +%s) - 1000 ))" > "$LOCKS/$KEY/dev.lock/started"
printf 'ses-rb-alive\n' > "$LOCKS/$KEY/dev.lock/session"
cat > "$BASE/orca" <<'STUB'
#!/usr/bin/env bash
if [ "${1:-}" = agent ] && [ "${2:-}" = show ]; then
  case "${3:-}" in
    ses-rb-alive) echo "stub · opencode2 chat · working" ;;
    *) echo "No agent ${3:-} on this Orca." ;;
  esac
  exit 0
fi
exit 9
STUB
chmod +x "$BASE/orca"
OUT="$(SCAN_CLAIM_DIR="$LOCKS" ORCA_CLI="$BASE/orca" bash "$ROLLBACK" "$REPO" --commit "$CONFIG_SHA" --reason 'held' --dry-run 2>"$WORK/.rerr")"
RC=$?
ERRM="$(cat "$WORK/.rerr")"
expect_rc 1 '超龄锁 + 活 session：回滚拒绝'
expect_err '正持活跃锁' '拒绝原因写明活跃锁'
printf 'ses-rb-dead\n' > "$LOCKS/$KEY/dev.lock/session"
OUT="$(SCAN_CLAIM_DIR="$LOCKS" ORCA_CLI="$BASE/orca" bash "$ROLLBACK" "$REPO" --commit "$CONFIG_SHA" --reason 'dead' --dry-run 2>"$WORK/.rerr")"
RC=$?
ERRM="$(cat "$WORK/.rerr")"
expect_rc 0 '超龄锁 + 死 session：允许回滚'

CASE='rollback-dry-run'
setup_rollback dry
HEAD_BEFORE="$(git -C "$REPO" rev-parse HEAD)"
run_rollback --commit "$CONFIG_SHA" --reason 'dry' --dry-run
expect_rc 0 'dry-run 退出 0'
expect_out "selected:  $CONFIG_SHA" 'dry-run 打印选定提交'
expect_out 'advanced:  *01' 'dry-run 列出窗口内已推进票'
expect_out 'skipped:   *01' 'dry-run 列出 Review: skipped'
if [ "$(git -C "$REPO" rev-parse HEAD)" = "$HEAD_BEFORE" ] && [ ! -f "$SWITCH_LOG" ]; then
  ok 'dry-run 不改仓库、不写 switch-log'
else
  bad 'dry-run 不改仓库、不写 switch-log' "head=$(git -C "$REPO" rev-parse HEAD)"
fi

CASE='rollback-non-config-commit'
run_rollback --commit "$TICKET_SHA" --reason 'wrong commit'
expect_rc 1 '非配置提交被拒'
expect_err '没有改 pipeline.yaml' '给出「不是配置提交」原因'

CASE='rollback-ok'
run_rollback --commit "$CONFIG_SHA" --reason 'gate trigger'
expect_rc 0 '回滚成功退出 0'
if grep -q 'review: enabled' <<<"$(git -C "$REPO" show HEAD:pipeline.yaml)"; then
  ok '配置回到回滚前（review: enabled）'
else
  bad '配置回到回滚前（review: enabled）' "$(git -C "$REPO" show HEAD:pipeline.yaml)"
fi
if [ "$(git -C "$REMOTE" rev-parse main)" = "$(git -C "$REPO" rev-parse HEAD)" ]; then
  ok 'revert 已 push 到 bare remote'
else
  bad 'revert 已 push 到 bare remote' "remote=$(git -C "$REMOTE" rev-parse main) local=$(git -C "$REPO" rev-parse HEAD)"
fi
if [ -f "$SWITCH_LOG" ] && grep -qE '\| rollback \|' "$SWITCH_LOG" &&
  grep -qF "reverted=$CONFIG_SHA" "$SWITCH_LOG" &&
  grep -qF 'advanced=01' "$SWITCH_LOG" &&
  grep -qF 'review-skipped=01' "$SWITCH_LOG" &&
  grep -qF 'reason=gate trigger' "$SWITCH_LOG" &&
  grep -qF 'pushed=1' "$SWITCH_LOG"; then
  ok 'switch-log 记录回滚、已推进票与 Review: skipped 清单'
else
  bad 'switch-log 记录回滚、已推进票与 Review: skipped 清单' "$(cat "$SWITCH_LOG" 2>/dev/null)"
fi

# 主路径：不带 --commit，默认选 origin/默认分支 上最后一笔改 pipeline.yaml 的提交。
# 夹具里配置提交之后还有一笔非配置提交，所以选中的不是 HEAD。
CASE='rollback-default-select'
setup_rollback default
REMOTE_BEFORE="$(git -C "$REMOTE" rev-parse main)"
HEAD_BEFORE="$(git -C "$REPO" rev-parse HEAD)"
run_rollback --reason 'default select' --dry-run
expect_rc 0 '不带 --commit 的 dry-run 退出 0'
expect_out "selected:  $CONFIG_SHA" '默认选中最后一笔改 pipeline.yaml 的提交'
expect_out 'advanced:  *01' '默认选择也列出窗口内已推进票'
expect_out 'source:.*sha256:' '默认选择也给出 source_hash'
if [ "$CONFIG_SHA" != "$HEAD_BEFORE" ]; then
  ok '默认选中的配置提交不是 HEAD（其后还有非配置提交）'
else
  bad '默认选中的配置提交不是 HEAD（其后还有非配置提交）' "config=$CONFIG_SHA head=$HEAD_BEFORE"
fi
if [ "$(git -C "$REMOTE" rev-parse main)" = "$REMOTE_BEFORE" ]; then
  ok '默认选择 dry-run 不改 origin 分支'
else
  bad '默认选择 dry-run 不改 origin 分支' "before=$REMOTE_BEFORE after=$(git -C "$REMOTE" rev-parse main)"
fi

# --no-push：本地 revert 成功、origin 不动，switch-log detail 明确未推送（pushed=0）。
CASE='rollback-no-push'
setup_rollback nopush
REMOTE_BEFORE="$(git -C "$REMOTE" rev-parse main)"
run_rollback --commit "$CONFIG_SHA" --reason 'local only' --no-push
expect_rc 0 '--no-push 成功退出 0'
if grep -q 'review: enabled' <<<"$(git -C "$REPO" show HEAD:pipeline.yaml)"; then
  ok '--no-push 本地已 revert（review: enabled）'
else
  bad '--no-push 本地已 revert（review: enabled）' "$(git -C "$REPO" show HEAD:pipeline.yaml)"
fi
if [ "$(git -C "$REMOTE" rev-parse main)" = "$REMOTE_BEFORE" ]; then
  ok '--no-push 不改 origin 分支'
else
  bad '--no-push 不改 origin 分支' "before=$REMOTE_BEFORE after=$(git -C "$REMOTE" rev-parse main)"
fi
if [ "$(git -C "$REPO" rev-parse HEAD)" != "$REMOTE_BEFORE" ]; then
  ok '--no-push 本地生成新 revert 提交'
else
  bad '--no-push 本地生成新 revert 提交' "head=$(git -C "$REPO" rev-parse HEAD)"
fi
if [ -f "$SWITCH_LOG" ] && grep -qE '\| ok \|' "$SWITCH_LOG" && grep -qF 'pushed=0' "$SWITCH_LOG"; then
  ok 'switch-log 记录 ok 且 detail 明确未推送（pushed=0）'
else
  bad 'switch-log 记录 ok 且 detail 明确未推送（pushed=0）' "$(cat "$SWITCH_LOG" 2>/dev/null)"
fi

# push 失败：把 bare remote chmod 只读；本地 revert 已生成、rc≠0，switch-log 记 push-failed。
CASE='rollback-push-fail'
setup_rollback pushfail
chmod -R a-w "$REMOTE"
run_rollback --commit "$CONFIG_SHA" --reason 'push fail'
chmod -R u+w "$REMOTE"
expect_rc 1 'push 失败退出 1'
expect_err 'push 失败' '给出 push 失败原因'
if [ "$(git -C "$REPO" rev-parse --verify --quiet HEAD)" != "$TICKET_SHA" ] &&
  grep -q 'review: enabled' <<<"$(git -C "$REPO" show HEAD:pipeline.yaml)"; then
  ok 'push 失败时本地 revert 已生成（HEAD 前进、配置已回滚）'
else
  bad 'push 失败时本地 revert 已生成（HEAD 前进、配置已回滚）' "head=$(git -C "$REPO" rev-parse HEAD)"
fi
if [ -f "$SWITCH_LOG" ] && grep -qE '\| push-failed \|' "$SWITCH_LOG" &&
  grep -qF "reverted=$CONFIG_SHA" "$SWITCH_LOG"; then
  ok 'switch-log 记录 push-failed 与回滚提交'
else
  bad 'switch-log 记录 push-failed 与回滚提交' "$(cat "$SWITCH_LOG" 2>/dev/null)"
fi
if [ "$(git -C "$REMOTE" rev-parse main)" = "$TICKET_SHA" ]; then
  ok 'push 失败时 origin 未更新'
else
  bad 'push 失败时 origin 未更新' "remote=$(git -C "$REMOTE" rev-parse main) ticket=$TICKET_SHA"
fi

# ===========================================================================
section '4. sync-runtime：清单安装 reader / launcher / health / rollback'
setup_sync() { # name
  BASE="$WORK/sync/$1"
  SREPO="$BASE/syncrepo"
  BOTS="$BASE/bots"
  BIN="$BASE/bin"
  mkdir -p "$SREPO" "$BOTS"
  cp -R "$ROOT/scripts" "$SREPO/scripts"
  cp "$ROOT/handoff.md" "$SREPO/handoff.md" 2>/dev/null || printf '# handoff\n' > "$SREPO/handoff.md"
  mkdir -p "$SREPO/shared/refs"
  printf '# shared\n' > "$SREPO/shared/refs/note.md"
  for bot in spec dev review qa merge; do
    mkdir -p "$SREPO/$bot-butler" "$BOTS/$bot-butler"
    printf '# %s\n' "$bot" > "$SREPO/$bot-butler/SOUL.md"
  done
  mkdir -p "$SREPO/architect-butler"
  printf '# architect (optional)\n' > "$SREPO/architect-butler/SOUL.md"
  mkdir -p "$SREPO/chief-butler"
  printf '# chief (optional)\n' > "$SREPO/chief-butler/SOUL.md"
  mkdir -p "$SREPO/design-butler"
  printf '# design (optional)\n' > "$SREPO/design-butler/SOUL.md"
}

run_sync() {
  OUT="$(ORCA_BOTS_DIR="$BOTS" ORCA_BIN_DIR="$BIN" bash "$SREPO/scripts/sync-runtime.sh" "$@" 2>&1)"
  RC=$?
  [ "$VERBOSE" = 1 ] && printf 'rc=%s\nOUT:\n%s\n' "$RC" "$OUT"
}

CASE='sync-check-before-install'
setup_sync before
run_sync --check
expect_rc 1 '未安装时 --check 失败'
expect_out 'effective.sh' '报出缺失的读取器'
expect_out 'pipeline' '报出缺失的启动器'

CASE='sync-install'
run_sync
expect_rc 0 '安装成功退出 0'
for tool in effective.sh runtime-health.sh runtime-rollback.sh notify.sh scan-claim.sh scan-claim-lock.sh scan-claim-effective.sh scan-claim-claim.sh scan-claim-json.py predicates.sh model-config.env report-classify.sh review-gate.sh qa-tier.sh ticket-watch.sh post-merge-followup.sh share-bots.py pipeline; do
  if [ -x "$BIN/$tool" ]; then ok "$tool 已安装且可执行"; else bad "$tool 已安装且可执行" "$BIN/$tool"; fi
done
REPO_SHA="$(shasum -a 256 "$SREPO/scripts/ticket-watch.sh" | awk '{print $1}')"
BIN_SHA="$(shasum -a 256 "$BIN/ticket-watch.sh" | awk '{print $1}')"
if [ "$REPO_SHA" = "$BIN_SHA" ]; then ok 'sync 后 ticket-watch.sh 与仓 sha256 一致'; else bad 'sync 后 ticket-watch.sh 与仓 sha256 一致' "repo=$REPO_SHA bin=$BIN_SHA"; fi
expect_out '提示：常驻 watcher' '首次安装 ticket-watch 时提示常驻 watcher 需重启/确认'
expect_out 'ticket-watch\.sh 有更新/不一致' '提示点名 ticket-watch.sh'

CASE='sync-check-clean'
run_sync --check
expect_rc 0 '安装后 --check 通过'

CASE='sync-watcher-update'
printf '\n# watcher update test\n' >> "$SREPO/scripts/ticket-watch.sh"
run_sync
expect_rc 0 '更新 ticket-watch.sh 后同步成功'
expect_out '提示：常驻 watcher' '更新 watcher 后打印重启提示'
expect_out 'ticket-watch\.sh 有更新/不一致' '提示点名被更新的 ticket-watch.sh'
REPO_SHA="$(shasum -a 256 "$SREPO/scripts/ticket-watch.sh" | awk '{print $1}')"
BIN_SHA="$(shasum -a 256 "$BIN/ticket-watch.sh" | awk '{print $1}')"
if [ "$REPO_SHA" = "$BIN_SHA" ]; then ok '更新后 ticket-watch.sh 与仓 sha256 一致'; else bad '更新后 ticket-watch.sh 与仓 sha256 一致' "repo=$REPO_SHA bin=$BIN_SHA"; fi
run_sync --check
expect_rc 0 '更新后 --check 通过'

CASE='sync-watcher-drift-check'
printf '\n# manual drift\n' >> "$BIN/ticket-watch.sh"
run_sync --check
expect_rc 1 '运行版 ticket-watch.sh 漂移时 --check 失败'
expect_out '≠ ticket-watch\.sh' '报出 ticket-watch.sh 不一致'
expect_out 'ticket-watch\.sh 有更新/不一致' '漂移提示点名 ticket-watch.sh'

CASE='sync-check-missing-installed'
rm -f "$BIN/pipeline"
run_sync --check
expect_rc 1 '运行版缺文件时 --check 失败'
expect_out 'pipeline' '报出缺失的启动器'

CASE='sync-check-missing-source'
rm -f "$SREPO/scripts/runtime-health.sh"
run_sync --check
expect_rc 1 '仓库缺清单文件时 --check 失败'
expect_out 'runtime-health.sh' '报出仓库缺失的 health'

CASE='sync-check-mode'
setup_sync mode
run_sync >/dev/null
chmod -x "$BIN/effective.sh"
run_sync --check
expect_rc 1 '运行版缺可执行位时 --check 失败'
expect_out '可执行位' '报出可执行位问题'

# ===========================================================================
section '4b. share-bots：list / check / refresh（假 runtime socket + 本地 share fixture）'

CASE='share-bots-setup'
SBROOT="$WORK/share-bots"
SBHOME="$SBROOT/home"
SBSOCK="$SBROOT/runtime.sock"
SBREQ="$SBROOT/requests.jsonl"
mkdir -p "$SBHOME/Library/Application Support/orca" "$SBHOME/.orca" "$SBROOT/share/v1/bot-shares"
cat > "$SBROOT/server.py" <<'PY'
import json
import os
import socket
import sys

sock_path, log_path = sys.argv[1], sys.argv[2]
if os.path.exists(sock_path):
    os.unlink(sock_path)
srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
srv.bind(sock_path)
srv.listen(16)

def share(sid, name, url, pinned):
    return {"id": sid, "name": name, "url": url, "pinnedVersionId": pinned, "canonical": True}

def handle(req):
    method = req.get("method")
    params = req.get("params") or {}
    if method == "bots.list":
        return {"ok": True, "result": {"bots": [
            {"id": "chief-butler", "name": "chief-butler"},
            {"id": "dev-butler", "name": "dev-butler"},
            {"id": "qa-butler", "name": "qa-butler"},
            {"id": "merge-butler", "name": "merge-butler"},
        ]}}
    if method == "bots.share.status":
        return {"ok": True, "result": {"status": "ok", "value": [
            share("share-chief", "bot-chiefbutler", "https://share.orca.dev/v1/bot-shares/share-chief", "v1"),
            share("share-qa", "bot-qabutler", "https://share.orca.dev/v1/bot-shares/share-qa", "v1"),
            share("share-merge", "bot-mergebutler", "https://share.orca.dev/v1/bot-shares/share-merge", "v1"),
        ]}}
    if method == "bots.share.prepare":
        return {"ok": True, "result": {"candidate": {
            "candidateId": "cand-" + params.get("botId", "x"),
            "botDigest": "digest-new",
            "files": [{"path": "SOUL.md", "size": 10}],
            "flags": [],
            "bot": {
                "skills": [{"name": "bot-runtime-ops"}],
                "schedules": [{"name": "s1", "rrule": "FREQ=DAILY"}],
                "memory": [],
            },
        }}}
    if method == "bots.share.publish":
        bot_id = params.get("botId")
        if bot_id == "qa-butler":
            return {"ok": True, "result": {"value": {
                "share": {"url": "https://share.orca.dev/v1/bot-shares/wrong", "pinnedVersionId": "v2"},
                "version": {"versionId": "v2", "createdAt": "2027-01-01T00:00:00Z"},
            }}}
        if bot_id == "merge-butler":
            return {"ok": True, "result": {"value": {
                "share": {"url": "https://share.orca.dev/v1/bot-shares/share-merge", "pinnedVersionId": "v2"},
                "version": {"versionId": "v3", "createdAt": "2027-01-01T00:00:00Z"},
            }}}
        return {"ok": True, "result": {"value": {
            "share": {"url": "https://share.orca.dev/v1/bot-shares/share-chief", "pinnedVersionId": "v2"},
            "version": {"versionId": "v2", "createdAt": "2027-01-01T00:00:00Z"},
        }}}
    return {"ok": False, "error": {"message": "unknown method " + str(method)}}

while True:
    conn, _ = srv.accept()
    data = b""
    while b"\n" not in data:
        chunk = conn.recv(65536)
        if not chunk:
            break
        data += chunk
    if data:
        req = json.loads(data.decode().split("\n")[0])
        with open(log_path, "a", encoding="utf-8") as f:
            f.write(json.dumps(req) + "\n")
        conn.sendall((json.dumps(handle(req)) + "\n").encode())
    conn.close()
PY
python3 "$SBROOT/server.py" "$SBSOCK" "$SBREQ" &
SB_PID=$!
i=0
while [ ! -S "$SBSOCK" ] && [ "$i" -lt 50 ]; do i=$((i + 1)); sleep 0.1; done
if [ -S "$SBSOCK" ]; then ok '假 runtime unix socket 就绪'; else bad '假 runtime unix socket 就绪' "$SBSOCK"; fi
printf '{"transports":[{"kind":"unix","endpoint":"%s"}],"authToken":"test-token"}\n' "$SBSOCK" > "$SBHOME/Library/Application Support/orca/orca-runtime.json"
cat > "$SBHOME/.orca/bot-share.local.json" <<'JSON'
{"bots":{"chief-butler":{"selection":{"skills":["bot-runtime-ops"],"schedules":["auto-1"]}}}}
JSON
printf '{"share":{"version":{"packageDigest":"digest-old"}}}\n' > "$SBROOT/share/v1/bot-shares/share-chief"

run_share() {
  OUT="$(HOME="${SB_HOME:-$SBHOME}" ORCA_SHARE_BASE_URL="file://$SBROOT/share" \
    python3 "$ROOT/scripts/share-bots.py" "$@" 2>"$WORK/.sberr")"
  RC=$?
  ERRM="$(cat "$WORK/.sberr")"
  [ "$VERBOSE" = 1 ] && printf 'rc=%s\nSTDOUT:\n%s\nSTDERR:\n%s\n' "$RC" "$OUT" "$ERRM"
}

CASE='share-bots-list'
run_share list
expect_rc 0 'list 成功'
expect_out 'chief-butler.*share-chief.*https://share\.orca\.dev/v1/bot-shares/share-chief' 'list 列出已有分享与 URL'
expect_out 'dev-butler.*not shared' 'list 标出未分享 Bot'

CASE='share-bots-check-config'
run_share check
expect_rc 0 'check 成功'
expect_out 'chief-butler: CHANGED' 'check 对比公网 digest 报 CHANGED'
expect_out 'share=share-chief' 'check 输出 share id'
if python3 - "$SBREQ" <<'PY'
import json
import sys
reqs = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
prep = [r for r in reqs if r.get("method") == "bots.share.prepare"]
p = prep[-1].get("params", {})
assert p.get("botId") == "chief-butler", p
assert p.get("skills") == ["bot-runtime-ops"], p
assert p.get("schedules") == ["auto-1"], p
assert "localOnly" not in p, p
PY
then ok 'check 读取 per-bot 配置且 prepare 不带 localOnly'
else bad 'check 读取 per-bot 配置且 prepare 不带 localOnly' "$(tail -1 "$SBREQ" 2>/dev/null)"; fi

CASE='share-bots-refresh-dry-run'
BEFORE_PUBLISH="$(grep -c 'bots.share.publish' "$SBREQ" 2>/dev/null || true)"
run_share refresh chief-butler --dry-run
expect_rc 0 'refresh --dry-run 成功'
expect_out 'dry-run: not published' 'dry-run 明确不发布'
AFTER_PUBLISH="$(grep -c 'bots.share.publish' "$SBREQ" 2>/dev/null || true)"
if [ "$BEFORE_PUBLISH" = "$AFTER_PUBLISH" ]; then ok 'dry-run 不调用 publish'; else bad 'dry-run 不调用 publish' "before=$BEFORE_PUBLISH after=$AFTER_PUBLISH"; fi

CASE='share-bots-default-selection'
SBHOME2="$SBROOT/home2"
mkdir -p "$SBHOME2/Library/Application Support/orca"
printf '{"transports":[{"kind":"unix","endpoint":"%s"}],"authToken":"test-token"}\n' "$SBSOCK" > "$SBHOME2/Library/Application Support/orca/orca-runtime.json"
SB_HOME="$SBHOME2" run_share refresh chief-butler --dry-run
expect_rc 0 '无配置时用默认选择成功'
if python3 - "$SBREQ" <<'PY'
import json
import sys
reqs = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
prep = [r for r in reqs if r.get("method") == "bots.share.prepare"]
p = prep[-1].get("params", {})
assert p == {"botId": "chief-butler"}, p
PY
then ok '无配置时 prepare 只传 botId（Orca 默认选择）'
else bad '无配置时 prepare 只传 botId（Orca 默认选择）' "$(tail -1 "$SBREQ" 2>/dev/null)"; fi

CASE='share-bots-refresh-publish'
run_share refresh chief-butler
expect_rc 0 'refresh publish 成功'
expect_out 'updated https://share\.orca\.dev/v1/bot-shares/share-chief' 'publish 后输出原 URL'
if python3 - "$SBREQ" <<'PY'
import json
import sys
reqs = [json.loads(line) for line in open(sys.argv[1], encoding="utf-8") if line.strip()]
pub = [r for r in reqs if r.get("method") == "bots.share.publish"]
p = pub[-1].get("params", {})
assert p.get("link") == {"shareId": "share-chief", "expectedVersionId": "v1"}, p
assert "localOnly" not in p, p
PY
then ok 'publish 带原 shareId/expectedVersionId 且不带 localOnly'
else bad 'publish 带原 shareId/expectedVersionId 且不带 localOnly' "$(tail -1 "$SBREQ" 2>/dev/null)"; fi

CASE='share-bots-refresh-url-guard'
run_share refresh qa-butler
expect_rc 1 'publish 返回不同 URL 时失败'
expect_err 'URL changed unexpectedly' '报出 URL 变化'

CASE='share-bots-refresh-pinned-guard'
run_share refresh merge-butler
expect_rc 1 'publish 返回 pinnedVersionId 不一致时失败'
expect_err 'pinned version mismatch' '报出 pinned 版本不一致'

# ===========================================================================
section '5. init-project 的 plist / zshrc gateway 指向当前 ticket-watch.sh 且幂等'

CASE='watcher-wiring'
WIRE="$WORK/wire"
WHOME="$WIRE/home"
WBIN="$WHOME/.orca/bin"
WWORKBIN="$WIRE/bin"
WSTUB="$WIRE/stub"
WREPO="$WIRE/repo"
# slug 带本次 run 的 PID：label 与 plist 文件名不跨 run 共享。
WIRE_SLUG="wire-proj-$$"
WSTATE="$WIRE/orca-state.json"
mkdir -p "$WHOME/.orca/ticket-watch" "$WHOME/Library/LaunchAgents" "$WBIN" "$WWORKBIN" "$WSTUB" "$WREPO"
: > "$WHOME/.zshrc"
printf '{"ok":true,"result":{"automations":[]}}\n' > "$WSTATE"
for t in scan-claim.sh scan-claim-lock.sh scan-claim-effective.sh scan-claim-claim.sh scan-claim-json.py predicates.sh model-config.env report-classify.sh review-gate.sh qa-tier.sh dev-precheck.sh chief-precheck.sh ticket-brief.sh effective.sh \
         runtime-health.sh runtime-rollback.sh notify.sh zombie-reap.sh shadow-watch.sh ticket-watch.sh stall-watch.sh stall-notify.sh post-merge-followup.sh share-bots.py pipeline; do
  printf '#!/usr/bin/env bash\nexit 0\n' > "$WBIN/$t"; chmod +x "$WBIN/$t"
done
printf '#!/usr/bin/env bash\ncase " $* " in *" --once "*) exit 0 ;; esac\nexit 0\n' > "$WBIN/ticket-watch.sh"
chmod +x "$WBIN/ticket-watch.sh"
cat > "$WWORKBIN/orca" <<'STUB'
#!/usr/bin/env python3
import json, os, sys
state = os.environ["WIRE_ORCA_STATE"]
try:
    data = json.load(open(state, encoding="utf-8"))
except Exception:
    data = {"ok": True, "result": {"automations": []}}
args = sys.argv[1:]
if args[:2] == ["automations", "list"]:
    print(json.dumps(data))
elif args[:2] == ["automations", "create"]:
    name = args[args.index("--name") + 1]
    autos = data["result"]["automations"]
    if not any(a.get("name") == name for a in autos):
        autos.append({"id": "a%d" % (len(autos) + 1), "name": name})
        json.dump(data, open(state, "w", encoding="utf-8"))
else:
    sys.exit(9)
STUB
chmod +x "$WWORKBIN/orca"
printf '#!/usr/bin/env bash\nexit 0\n' > "$WSTUB/sync.sh"
printf '#!/usr/bin/env bash\nexit 0\n' > "$WSTUB/register.sh"
chmod +x "$WSTUB/sync.sh" "$WSTUB/register.sh"
git init -q -b main "$WREPO"
git -C "$WREPO" config user.email t@example.com
git -C "$WREPO" config user.name t
printf 'x\n' > "$WREPO/README.md"
mkdir -p "$WREPO/.scratch"
git -C "$WREPO" add README.md .scratch 2>/dev/null || git -C "$WREPO" add README.md
git -C "$WREPO" commit -qm init
run_wire() {
  OUT="$(cd "$WIRE" && HOME="$WHOME" PATH="$WWORKBIN:$PATH" ORCA_BIN_DIR="$WBIN" \
    ORCA_TICKET_WATCH_DIR="$WHOME/.orca/ticket-watch" ORCA_LAUNCH_AGENTS_DIR="$WHOME/Library/LaunchAgents" \
    ORCA_ZSH_GATEWAY_FILE="$WHOME/.zshrc" ORCA_BOT_PROJECTS="$WHOME/.orca/bot-projects.md" \
    INIT_SYNC_RUNTIME="$WSTUB/sync.sh" INIT_REGISTER_PROJECT="$WSTUB/register.sh" ORCA_CMD="$WWORKBIN/orca" \
    WIRE_ORCA_STATE="$WSTATE" bash "$ROOT/scripts/init-project.sh" "$WIRE_SLUG" "$WREPO" "$@" 2>&1)"
  RC=$?
}
run_wire --watcher zshrc --no-start
expect_rc 0 'init-project zshrc 模式成功'
grep -Fq "\"$WBIN/ticket-watch.sh\" --config" "$WHOME/.zshrc" && ok 'zshrc gateway 指向当前 ~/.orca/bin/ticket-watch.sh' || bad 'zshrc gateway 指向当前脚本' "$(cat "$WHOME/.zshrc")"
run_wire --watcher launchd --no-start
expect_rc 0 'init-project launchd 模式成功'
PLIST="$WHOME/Library/LaunchAgents/local.orca.ticket-watch.$WIRE_SLUG.plist"
grep -Fq "<string>$WBIN/ticket-watch.sh</string>" "$PLIST" 2>/dev/null && ok 'plist 指向当前 ~/.orca/bin/ticket-watch.sh' || bad 'plist 指向当前脚本' "$(plist_detail "$PLIST")"
PLIST_SHA1="$(shasum -a 256 "$PLIST" | awk '{print $1}')"
run_wire --watcher launchd --no-start
expect_rc 0 'launchd 重复跑成功'
PLIST_SHA2="$(shasum -a 256 "$PLIST" | awk '{print $1}')"
[ "$PLIST_SHA1" = "$PLIST_SHA2" ] && ok 'plist 重复生成内容幂等' || bad 'plist 重复生成内容幂等' "sha1=$PLIST_SHA1 sha2=$PLIST_SHA2 $(plist_detail "$PLIST")"

# ===========================================================================
printf '\n'
if [ "$FAIL" -eq 0 ]; then
  printf '\033[32m全部 %d 项通过\033[0m\n' "$PASS"
  exit 0
fi
printf '\033[31m%d 项失败 / %d 项通过\033[0m%s\n' "$FAIL" "$PASS" "$FAILED_NAMES"
exit 1
