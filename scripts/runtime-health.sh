#!/usr/bin/env bash
# runtime-effective 健康检查：每天由 automation 跑一次，异常时退出 1 并告警。
#
# 覆盖四类检查（每类都输出一行 `code: 详情`，正常时全部为 0）：
#   no-takeover        某张可被扫描的票超过 30 分钟没人接手（对应 bot 没有活锁）
#   ticket-stuck       单票在非终态停留超过 24 小时
#   effective-failures 近 24 小时的 effective 读失败条数（effective.jsonl）
#   stale-lock         锁超龄（≥ TTL，默认 720s）且锁里没有 round.json 快照
#
# 正常 exit 0、异常 exit 1；**正常与异常都追加一行**到项目
# `.scratch/runtime-effective/switch-log.md`。写 switch-log 失败退出 2。
# 异常时若设置了 RUNTIME_HEALTH_NOTIFY_CMD，把摘要经 stdin 交给它（1 小时去重），
# 由 automation 负责把消息发到 Slack；脚本本身不连外部服务。
#
# 用法：
#   runtime-health.sh <project>        # 常规四类健康检查
#   runtime-health.sh --check          # 只读比对 live Orca 模型与 model-config.env 单一源
#                                       # （exit 0 ok / 1 drift / 2 error / 3 unverifiable；不写 switch-log）
#
# 环境变量（主要给测试用）：
#   SCAN_CLAIM_DIR                    锁目录，默认 ~/.orca/scan-locks
#   SCAN_CLAIM_TTL_SECONDS            锁 TTL 秒数，默认 720
#   RUNTIME_HEALTH_NO_TAKEOVER_SECONDS  无人接手阈值，默认 1800
#   RUNTIME_HEALTH_STUCK_SECONDS      单票卡住阈值，默认 86400
#   RUNTIME_HEALTH_FAILURE_WINDOW_SECONDS 读失败统计窗口，默认 86400
#   RUNTIME_EFFECTIVE_LOG             effective.jsonl 路径，
#                                     默认 ~/.orca/runtime/<项目名>/effective.jsonl
#   RUNTIME_STATE_DIR                 去重 stamp 目录，默认 ~/.orca/runtime/<项目名>
#   RUNTIME_HEALTH_NOW                覆盖当前时间（epoch 秒），仅测试用
#   RUNTIME_HEALTH_NOTIFY_CMD         异常时执行的命令（stdin 收到摘要）
#   RUNTIME_HEALTH_NOTIFY_TTL_SECONDS 告警去重秒数，默认 3600
#
# 状态到 Bot 的映射沿用 S3 不变量（spec 不改状态名）：ready-for-agent /
# changes-requested → dev，in-review → review，review-approved → qa，
# ready-to-merge → merge，needs-spec-rework → spec。done / hold /
# needs-decision 是终态或人工桶，不做无人接手检查。
#
# effective.jsonl 的读失败口径：JSON 行里 result 含 fail/error，或 action 是
# read-failure / read-failed / fetch-failed，或带非空 error 字段；ts 取 ts /
# time / read_at（epoch 或 ISO8601）。解析不了的行跳过。
#
# 退出码：0 正常；1 有异常；2 用法错误或 switch-log 写失败。
set -euo pipefail

# ---- 模型配置单一源只读比对（item 90；runtime-health.sh --check）---------------------
model_config_path() {
  local candidate
  if [ -n "${MODEL_CONFIG:-}" ]; then
    [ -f "$MODEL_CONFIG" ] || return 1
    printf '%s' "$MODEL_CONFIG"
    return 0
  fi
  for candidate in "$(dirname "$0")/model-config.env" "$(dirname "$0")/../scripts/model-config.env" "${ORCA_BIN_DIR:-$HOME/.orca/bin}/model-config.env"; do
    if [ -f "$candidate" ]; then
      printf '%s' "$candidate"
      return 0
    fi
  done
  return 1
}

run_models_check() {
  local cfg orca tmp rc=0 autos_ok=1 bots_ok=1
  cfg="$(model_config_path)" || {
    echo "models-check: error=config-missing（找不到 model-config.env，可用 MODEL_CONFIG 指定）"
    echo "models-check: result=error"
    return 2
  }
  # shellcheck disable=SC1090
  . "$cfg"
  orca="${ORCA_CLI:-orca}"
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/runtime-health-models.XXXXXX")" || {
    echo "models-check: error=tmp-failed"
    return 2
  }
  "$orca" automations list --json >"$tmp/autos.json" 2>"$tmp/autos.err" || autos_ok=0
  "$orca" bot list --json >"$tmp/bots.json" 2>"$tmp/bots.err" || bots_ok=0
  export WORKER_MODEL="${WORKER_MODEL:-}" DEV_BOT_MODEL="${DEV_BOT_MODEL:-}" QA_BOT_MODEL="${QA_BOT_MODEL:-}"
  export REVIEW_BOT_MODEL="${REVIEW_BOT_MODEL:-}" MERGE_BOT_MODEL="${MERGE_BOT_MODEL:-}" SPEC_BOT_MODEL="${SPEC_BOT_MODEL:-}"
  export ARCHITECT_BOT_MODEL="${ARCHITECT_BOT_MODEL:-}" ARCHITECT_BOT_EFFORT="${ARCHITECT_BOT_EFFORT:-}" CHIEF_BOT_MODEL="${CHIEF_BOT_MODEL:-}" DESIGN_BOT_MODEL="${DESIGN_BOT_MODEL:-}"
  export FRONTIER_SCAN_MODEL="${FRONTIER_SCAN_MODEL:-}" REVIEW_SCAN_MODEL="${REVIEW_SCAN_MODEL:-}" QA_SCAN_MODEL="${QA_SCAN_MODEL:-}"
  export MERGE_SCAN_MODEL="${MERGE_SCAN_MODEL:-}" SPEC_SCAN_MODEL="${SPEC_SCAN_MODEL:-}" NIGHTLY_SCAN_MODEL="${NIGHTLY_SCAN_MODEL:-}"
  python3 - "$tmp/autos.json" "$autos_ok" "$tmp/autos.err" "$tmp/bots.json" "$bots_ok" "$tmp/bots.err" <<'PY' || rc=$?
import json
import os
import sys

autos_path, autos_ok, autos_err, bots_path, bots_ok, bots_err = sys.argv[1:7]


def detail(path):
    try:
        return " ".join(open(path, encoding="utf-8", errors="replace").read().split())[:160]
    except Exception:
        return ""


def env(name):
    return os.environ.get(name, "")


roles = [
    ("Frontier 扫描", env("FRONTIER_SCAN_MODEL"), ""),
    ("待评审扫描", env("REVIEW_SCAN_MODEL"), ""),
    ("待验收扫描", env("QA_SCAN_MODEL"), ""),
    ("待合并扫描", env("MERGE_SCAN_MODEL"), ""),
    ("退回票分诊", env("SPEC_SCAN_MODEL"), ""),
    ("夜间回归", env("NIGHTLY_SCAN_MODEL"), ""),
]
drift = 0
ok = 0
unver = 0
autos = []
autos_ready = False
if autos_ok != "1":
    print("UNVERIFIABLE automations-list: orca automations list --json 失败：" + detail(autos_err))
else:
    try:
        doc = json.load(open(autos_path, encoding="utf-8"))
    except Exception as exc:
        doc = None
        print("UNVERIFIABLE automations-list: 输出不是合法 JSON：" + str(exc))
    if isinstance(doc, dict):
        listed = (doc.get("result") or {}).get("automations")
        if isinstance(listed, list):
            autos = listed
            autos_ready = True
        else:
            print("UNVERIFIABLE automations-list: 缺 result.automations")
    elif doc is not None:
        print("UNVERIFIABLE automations-list: 输出不是对象")

if autos_ready:
    for prefix, expected, expected_effort in roles:
        matched = [a for a in autos
                   if isinstance(a, dict) and isinstance(a.get("name"), str)
                   and (a["name"] == prefix or a["name"].startswith(prefix + " · "))]
        if not matched:
            print(f"UNVERIFIABLE automation-role={prefix} expected={expected}（live 无对应 automation）")
            unver += 1
            continue
        for a in matched:
            name = a.get("name") or prefix
            bot = a.get("bot") if isinstance(a.get("bot"), dict) else {}
            setup = bot.get("agentSetup") if isinstance(bot.get("agentSetup"), dict) else {}
            launch = setup.get("launch") if isinstance(setup.get("launch"), dict) else {}
            actual = launch.get("model")
            options = launch.get("options") if isinstance(launch.get("options"), dict) else {}
            actual_effort = options.get("effort")
            if not actual:
                print(f"DRIFT automation={name} expected={expected} actual=<missing>（bot.agentSetup.launch.model 缺失）")
                drift += 1
            elif actual != expected:
                print(f"DRIFT automation={name} expected={expected} actual={actual}")
                drift += 1
            elif expected_effort and actual_effort and actual_effort != expected_effort:
                print(f"DRIFT automation={name} effort expected={expected_effort} actual={actual_effort}")
                drift += 1
            else:
                print(f"OK automation={name} model={actual}")
                ok += 1

bot_expected = [
    ("dev-butler", env("DEV_BOT_MODEL"), ""),
    ("qa-butler", env("QA_BOT_MODEL"), ""),
    ("review-butler", env("REVIEW_BOT_MODEL"), ""),
    ("merge-butler", env("MERGE_BOT_MODEL"), ""),
    ("spec-butler", env("SPEC_BOT_MODEL"), ""),
    ("architect-butler", env("ARCHITECT_BOT_MODEL"), env("ARCHITECT_BOT_EFFORT")),
    ("chief-butler", env("CHIEF_BOT_MODEL"), ""),
    ("design-butler", env("DESIGN_BOT_MODEL"), ""),
]
bots = []
if bots_ok != "1":
    print("UNVERIFIABLE bots-list: orca bot list --json 失败：" + detail(bots_err))
else:
    try:
        bdoc = json.load(open(bots_path, encoding="utf-8"))
    except Exception as exc:
        bdoc = None
        print("UNVERIFIABLE bots-list: 输出不是合法 JSON：" + str(exc))
    if isinstance(bdoc, dict):
        listed = (bdoc.get("result") or {}).get("bots")
        if isinstance(listed, list):
            bots = listed

for name, expected, expected_effort in bot_expected:
    if not expected:
        continue
    match = next((b for b in bots if isinstance(b, dict) and b.get("name") == name), None)
    if match is None:
        print(f"UNVERIFIABLE bot={name} expected={expected}（live 未找到该 bot）")
        unver += 1
        continue
    actual = None
    for path in (("model",), ("launch", "model"), ("agentSetup", "launch", "model"),
                 ("settings", "configured", "model"), ("settings", "model")):
        cur = match
        for key in path:
            cur = cur.get(key) if isinstance(cur, dict) else None
        if isinstance(cur, str) and cur:
            actual = cur
            break
    effort_actual = None
    for path in (("effort",), ("launch", "effort"), ("agentSetup", "launch", "effort"),
                 ("settings", "configured", "effort"), ("settings", "effort")):
        cur = match
        for key in path:
            cur = cur.get(key) if isinstance(cur, dict) else None
        if isinstance(cur, str) and cur:
            effort_actual = cur
            break
    if actual is None:
        extra = f" effort={expected_effort}" if expected_effort else ""
        print(f"UNVERIFIABLE bot={name} expected={expected}{extra}（orca bot list --json 不回显 model/effort；不可核）")
        unver += 1
    elif actual != expected:
        print(f"DRIFT bot={name} expected={expected} actual={actual}")
        drift += 1
    elif expected_effort and effort_actual and effort_actual != expected_effort:
        print(f"DRIFT bot={name} effort expected={expected_effort} actual={effort_actual}")
        drift += 1
    else:
        print(f"OK bot={name} model={actual}")
        ok += 1

if drift > 0:
    print(f"models-check: result=drift drift={drift} ok={ok} unverifiable={unver}")
    sys.exit(1)
if not autos_ready or ok == 0:
    print(f"models-check: result=unverifiable drift=0 ok={ok} unverifiable={unver}")
    sys.exit(3)
print(f"models-check: result=ok drift=0 ok={ok} unverifiable={unver}")
sys.exit(0)
PY
  rm -rf "$tmp"
  return "$rc"
}

if [ "${1:-}" = "--check" ] || [ "${1:-}" = "--check-models" ]; then
  shift || true
  if [ $# -ne 0 ]; then
    echo "用法：runtime-health.sh --check（只读模型一致性比对，无需项目参数）" >&2
    exit 2
  fi
  run_models_check
  exit $?
fi

PROJECT_ARG="${1:-}"
[ $# -eq 1 ] || {
  echo "用法：runtime-health.sh <project>" >&2
  exit 2
}
case "$PROJECT_ARG" in
  -*) echo "用法：runtime-health.sh <project>" >&2; exit 2 ;;
esac
[ -d "$PROJECT_ARG" ] || { echo "项目目录不存在：$PROJECT_ARG" >&2; exit 2; }
PROJECT="$(cd "$PROJECT_ARG" && pwd -P)"

TTL="${SCAN_CLAIM_TTL_SECONDS:-720}"
NO_TAKEOVER="${RUNTIME_HEALTH_NO_TAKEOVER_SECONDS:-1800}"
STUCK="${RUNTIME_HEALTH_STUCK_SECONDS:-86400}"
FAIL_WINDOW="${RUNTIME_HEALTH_FAILURE_WINDOW_SECONDS:-86400}"
NOW="${RUNTIME_HEALTH_NOW:-$(date +%s)}"
ROOT="${SCAN_CLAIM_DIR:-$HOME/.orca/scan-locks}"
STATE_DIR="${RUNTIME_STATE_DIR:-$HOME/.orca/runtime/$(basename "$PROJECT")}"
EFFECTIVE_LOG="${RUNTIME_EFFECTIVE_LOG:-$STATE_DIR/effective.jsonl}"
KEY="$(basename "$PROJECT")-$(printf '%s' "$PROJECT" | cksum | awk '{print $1}')"
LOCK_ROOT="$ROOT/$KEY"

VIOLATIONS=()

add_violation() { VIOLATIONS+=("$1"); }

file_mtime() {
  stat -f %m "$1" 2>/dev/null || stat -c %Y "$1" 2>/dev/null || printf ''
}

file_age() {
  local m age
  m="$(file_mtime "$1")"
  case "$m" in '' | *[!0-9]*) printf '0\n'; return 0 ;; esac
  age=$((NOW - m))
  [ "$age" -ge 0 ] || age=0
  printf '%s\n' "$age"
}

# 锁龄：有快照按 heartbeat；否则按 started；都没有视为超龄（TTL）。
lock_age() {
  local lock="$1" beat started
  if [ -f "$lock/round.json" ]; then
    beat="$(sed -n 's/.*"heartbeat":[[:space:]]*\([0-9][0-9]*\).*/\1/p' "$lock/round.json" | head -n 1)"
    case "$beat" in
      '' | *[!0-9]*) ;;
      *) printf '%s\n' $((NOW - beat)); return 0 ;;
    esac
  fi
  started="$(cat "$lock/started" 2>/dev/null || printf '')"
  case "$started" in
    '' | *[!0-9]*) printf '%s\n' "$TTL" ;;
    *) printf '%s\n' $((NOW - started)) ;;
  esac
}


# 锁内 session 是否还活着（与 scan-claim 同口径）：只认 working/idle/waiting。
ORCA="${ORCA_CLI:-orca}"
session_alive() { # <lock dir>
  local lock="$1" sid out first state
  [ -f "$lock/session" ] || return 1
  sid="$(tr -d '[:space:]' < "$lock/session" 2>/dev/null || true)"
  [ -n "$sid" ] || return 1
  out="$("$ORCA" agent show "$sid" 2>/dev/null)" || return 1
  first="${out%%$'\n'*}"
  case "$first" in *'· '*) state="${first##*· }" ;; *) return 1 ;; esac
  case "$state" in working | idle | waiting) return 0 ;; *) return 1 ;; esac
}

live_lock() { # <bot>：锁存在且（未超龄或持有者 session 仍活着）
  local lock="$LOCK_ROOT/$1.lock"
  [ -d "$lock" ] || return 1
  [ "$(lock_age "$lock")" -lt "$TTL" ] || session_alive "$lock"
}

status_bot() {
  case "$1" in
    ready-for-agent | changes-requested) printf 'dev\n' ;;
    in-review) printf 'review\n' ;;
    review-approved) printf 'qa\n' ;;
    ready-to-merge) printf 'merge\n' ;;
    needs-spec-rework) printf 'spec\n' ;;
    *) printf '\n' ;;
  esac
}

# ---- 1/2. 票：无人接手 + 单票卡住 -------------------------------------------
TOTAL=0
shopt -s nullglob
for file in "$PROJECT"/.scratch/*/issues/*.md; do
  TOTAL=$((TOTAL + 1))
  status="$(sed -n 's/^\*\*Status:\*\*[[:space:]]*\([^[:space:]]*\).*/\1/p' "$file" | head -n 1 |
    tr '[:upper:]' '[:lower:]')"
  [ -n "$status" ] || continue
  case "$status" in
    done | hold | needs-decision) continue ;;
  esac
  age="$(file_age "$file")"
  bot="$(status_bot "$status")"
  if [ -n "$bot" ] && [ "$age" -ge "$NO_TAKEOVER" ] && ! live_lock "$bot"; then
    add_violation "no-takeover: $(basename "$file") status=$status age=${age}s 无活跃 ${bot} 锁"
  fi
  if [ "$age" -ge "$STUCK" ]; then
    add_violation "ticket-stuck: $(basename "$file") status=$status age=${age}s 超过 $((STUCK / 3600))h"
  fi
done
shopt -u nullglob

# ---- 3. effective 读失败计数 ------------------------------------------------
FAILURES=0
if command -v python3 >/dev/null 2>&1; then
  if [ -f "$EFFECTIVE_LOG" ]; then
    FAILURES="$(python3 - "$EFFECTIVE_LOG" "$NOW" "$FAIL_WINDOW" <<'PY'
import datetime
import json
import sys

path, now, window = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
cutoff = now - window


def ts_of(doc):
    value = doc.get("ts")
    if value is None:
        value = doc.get("time")
    if value is None:
        value = doc.get("read_at")
    if value is None:
        return None
    if isinstance(value, (int, float)):
        return int(value)
    text = str(value).strip().replace("Z", "+00:00")
    try:
        return int(datetime.datetime.fromisoformat(text).timestamp())
    except ValueError:
        return None


count = 0
try:
    handle = open(path, encoding="utf-8")
except OSError:
    print(0)
    sys.exit(0)

for line in handle:
    line = line.strip()
    if not line:
        continue
    try:
        doc = json.loads(line)
    except ValueError:
        continue
    if not isinstance(doc, dict):
        continue
    when = ts_of(doc)
    if when is None or when < cutoff:
        continue
    result = str(doc.get("result", "")).lower()
    action = str(doc.get("action", "")).lower()
    if ("fail" in result or "error" in result
            or action in {"failure", "read-failure", "read-failed", "fetch-failed"}
            or doc.get("error")):
        count += 1

print(count)
PY
)"
  fi
else
  echo "runtime-health: 缺 python3，跳过 effective 读失败统计" >&2
fi
case "$FAILURES" in '' | *[!0-9]*) FAILURES=0 ;; esac
if [ "$FAILURES" -gt 0 ]; then
  add_violation "effective-failures: ${FAILURES} 次读失败（近 $((FAIL_WINDOW / 3600))h）"
fi

# ---- 4. 锁超龄且无 round 快照 -----------------------------------------------
shopt -s nullglob
for lock in "$LOCK_ROOT"/*.lock; do
  [ -d "$lock" ] || continue
  [ -f "$lock/round.json" ] && continue
  session_alive "$lock" && continue
  age="$(lock_age "$lock")"
  if [ "$age" -ge "$TTL" ]; then
    add_violation "stale-lock: $(basename "$lock" .lock) age=${age}s 缺 round.json"
  fi
done
shopt -u nullglob

# ---- 版本信息（switch-log 用，best effort） ---------------------------------
BRANCH="$(git -C "$PROJECT" symbolic-ref --quiet refs/remotes/origin/HEAD 2>/dev/null || true)"
BRANCH="${BRANCH#refs/remotes/origin/}"
if [ -z "$BRANCH" ]; then
  BRANCH="$(git -C "$PROJECT" ls-remote --symref origin HEAD 2>/dev/null |
    sed -n 's#^ref:[[:space:]]*refs/heads/\([^[:space:]]*\).*#\1#p' | head -n 1 || true)"
fi
if [ -z "$BRANCH" ]; then
  BRANCH="$(git -C "$PROJECT" symbolic-ref --quiet --short HEAD 2>/dev/null || true)"
fi
REF="HEAD"
if [ -n "$BRANCH" ] &&
  git -C "$PROJECT" rev-parse --verify --quiet "refs/remotes/origin/$BRANCH" >/dev/null 2>&1; then
  REF="refs/remotes/origin/$BRANCH"
fi
COMMIT="$(git -C "$PROJECT" rev-parse --verify --quiet "$REF^{commit}" 2>/dev/null || true)"
[ -n "$COMMIT" ] || COMMIT="-"
SOURCE_HASH="-"
if [ "$COMMIT" != "-" ] && git -C "$PROJECT" cat-file -e "$COMMIT:pipeline.yaml" 2>/dev/null &&
  command -v python3 >/dev/null 2>&1; then
  SOURCE_HASH="$(git -C "$PROJECT" show "$COMMIT:pipeline.yaml" | python3 -c '
import hashlib
import sys
text = sys.stdin.buffer.read().decode("utf-8", "replace")
if text.startswith("\ufeff"):
    text = text[1:]
text = text.replace("\r\n", "\n").rstrip("\n") + "\n"
print("sha256:" + hashlib.sha256(text.encode("utf-8")).hexdigest())
')"
fi

sanitize() { printf '%s' "$1" | tr '|' '/'; }

append_switch_log() { # action commit hash result detail
  local path="$PROJECT/.scratch/runtime-effective/switch-log.md"
  local ts row header prefix=""
  ts="$(date '+%Y-%m-%dT%H:%M:%S%z')"
  header='# runtime-effective switch-log

| 时间 | 动作 | commit | source_hash | 结果 | 详情 |
|---|---|---|---|---|---|'
  row="| $ts | $1 | $2 | $3 | $4 | $(sanitize "$5") |"
  mkdir -p "$(dirname "$path")" || return 1
  if [ -s "$path" ]; then
    [ "$(tail -c 1 "$path" | od -An -t x1 | tr -d ' \n')" = "0a" ] || prefix=$'\n'
    printf '%s%s\n' "$prefix" "$row" >>"$path" || return 1
  else
    printf '%s\n%s\n' "$header" "$row" >"$path" || return 1
  fi
  return 0
}

notify() { # <summary>
  local cmd="${RUNTIME_HEALTH_NOTIFY_CMD:-}"
  [ -n "$cmd" ] || return 0
  local stamp="$STATE_DIR/health-notify.stamp" last=""
  [ -f "$stamp" ] && last="$(cat "$stamp" 2>/dev/null || true)"
  case "$last" in '' | *[!0-9]*) last=0 ;; esac
  [ $((NOW - last)) -lt "${RUNTIME_HEALTH_NOTIFY_TTL_SECONDS:-3600}" ] && return 0
  mkdir -p "$STATE_DIR" 2>/dev/null || true
  printf '%s\n' "$NOW" >"$stamp" 2>/dev/null || true
  if ! printf '%s\n' "$1" | bash -c "$cmd"; then
    echo "runtime-health: 告警命令失败（${cmd}）" >&2
  fi
}

COUNT=${#VIOLATIONS[@]}
if [ "$COUNT" -eq 0 ]; then
  printf 'runtime-health: %s · %d 张票 · ok\n' "$PROJECT" "$TOTAL"
  RESULT="ok"
  DETAIL="tickets=$TOTAL checks=4"
else
  printf 'runtime-health: %s · %d 张票 · %d 项异常\n' "$PROJECT" "$TOTAL" "$COUNT"
  CODES=""
  for item in "${VIOLATIONS[@]}"; do
    printf '  - %s\n' "$item"
    code="${item%%:*}"
    case ",$CODES," in
      *",$code,"*) ;;
      *) CODES="${CODES:+$CODES,}$code" ;;
    esac
  done
  RESULT="${COUNT} 项异常"
  DETAIL="codes=$CODES tickets=$TOTAL"
fi

if ! append_switch_log health "$COMMIT" "$SOURCE_HASH" "$RESULT" "$DETAIL"; then
  echo "runtime-health: switch-log 写入失败：$PROJECT/.scratch/runtime-effective/switch-log.md" >&2
  exit 2
fi

if [ "$COUNT" -gt 0 ]; then
  SUMMARY="$(printf 'runtime-health: %s · %d 项异常\n' "$PROJECT" "$COUNT"
    for item in "${VIOLATIONS[@]}"; do printf '%s\n' "$item"; done)"
  notify "$SUMMARY"
  exit 1
fi

exit 0
