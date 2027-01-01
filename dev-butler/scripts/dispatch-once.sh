#!/usr/bin/env bash
# dispatch-once.sh <ticket-id> --repo <项目绝对路径> [--dry-run] [--run <run-id>] [--agent <id>] [--model <id>]
#
# 把 dev 的 DISPATCH 机械步骤收成一条命令：
#   幂等检查 → plan 闸门（只读）→ 建 worktree → 写 worker prompt → 起 worker
#   → 记 Worktree 字段 → claim 票（→ in-progress）→ 提交推送票面
#   → 释放 dev 锁（带本轮 round，失败即报错）→ 写映射
#
# 判断仍留给 dev：票面接收检查（handoff §6）、是否需要 owner 确认、worker 回报后的收口。
#
# 退出码：0 成功或幂等跳过 / 1 失败或前置不满足 / 2 用法
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd -P)"
# worker agent/model 统一优先级（各自独立）：--agent/--model 一次性覆盖 > dev-butler Bot 设置
# （只读 profile-state.db botsNewerAgents，失败静默回退）> model-config.env 的 WORKER_AGENT/WORKER_MODEL。
MODEL_CONFIG="${MODEL_CONFIG:-}"
if [ -z "$MODEL_CONFIG" ]; then
  for candidate in "$SCRIPT_DIR/model-config.env" "$SCRIPT_DIR/../../scripts/model-config.env" "${ORCA_BIN_DIR:-$HOME/.orca/bin}/model-config.env"; do
    if [ -f "$candidate" ]; then MODEL_CONFIG="$candidate"; break; fi
  done
fi
[ -n "$MODEL_CONFIG" ] && [ -f "$MODEL_CONFIG" ] || { echo "error: 找不到模型单一源 model-config.env（MODEL_CONFIG）" >&2; exit 2; }
# shellcheck disable=SC1090
. "$MODEL_CONFIG"

usage() { sed -n '2,11p' "$0" | sed 's/^# \{0,1\}//'; }

case "${1:-}" in
  -h | --help) usage; exit 0 ;;
esac
TICKET="${1:-}"
[ -n "$TICKET" ] || { usage >&2; exit 2; }
shift || true

REPO=""
DRY=0
RUN_ID=""
CLI_AGENT=""
CLI_MODEL=""
while [ $# -gt 0 ]; do
  case "$1" in
    --repo) REPO="${2:-}"; shift ;;
    --run) RUN_ID="${2:-}"; shift ;;
    --agent)
      if [ $# -lt 2 ] || [ -z "${2:-}" ] || [ "${2#--}" != "$2" ]; then
        echo "error: --agent 需要非空值" >&2; exit 2
      fi
      CLI_AGENT="$2"; shift ;;
    --model)
      if [ $# -lt 2 ] || [ -z "${2:-}" ] || [ "${2#--}" != "$2" ]; then
        echo "error: --model 需要非空值" >&2; exit 2
      fi
      CLI_MODEL="$2"; shift ;;
    --dry-run) DRY=1 ;;
    -h | --help) usage; exit 0 ;;
    *) echo "未知参数：$1" >&2; exit 2 ;;
  esac
  shift
done
[ -n "$REPO" ] || { echo "需要 --repo <项目绝对路径>" >&2; exit 2; }
REPO="$(cd "$REPO" 2>/dev/null && git rev-parse --show-toplevel 2>/dev/null)" || { echo "不是 git 仓库：${REPO:-<空>}" >&2; exit 2; }
SLUG="$(basename "$REPO")"
ORCA="${ORCA_CLI:-orca}"
TICKET_SH="$REPO/scripts/ticket.sh"
SC="${SCAN_CLAIM:-$HOME/.orca/bin/scan-claim.sh}"
REGISTRY="${BOT_PROJECTS:-$HOME/.orca/bot-projects.md}"

say() { printf '%s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }

# ---- worker agent/model 解析（CLI > dev-butler Bot 设置 > model-config.env）----
# 只读定位 Orca profile 的 profile-state.db；ORCA_BOT_DB 显式指定后只读它，否则按数据根 + profile 定位。
resolve_bot_db() {
  local profile="${ORCA_PROFILE:-local-default}" root db
  if [ "${ORCA_BOT_DB+x}" = x ]; then
    printf '%s' "$ORCA_BOT_DB"
    return 0
  fi
  if [ -n "${ORCA_DATA_DIR:-}" ]; then
    db="$ORCA_DATA_DIR/profiles/$profile/profile-state.db"
    [ -f "$db" ] && printf '%s' "$db"
    return 0
  fi
  for root in \
    "$HOME/Library/Application Support/orca" \
    "${XDG_CONFIG_HOME:-$HOME/.config}/orca" \
    "${APPDATA:+$APPDATA/orca}"; do
    [ -n "$root" ] || continue
    db="$root/profiles/$profile/profile-state.db"
    if [ -f "$db" ]; then printf '%s' "$db"; return 0; fi
  done
  return 0
}

# 输出两行（agent / model 候选），任何失败（缺文件/缺表/坏 JSON/不可读/python3 失败）静默输出空。
read_bot_settings() {
  local db="$1"
  [ -n "$db" ] && [ -f "$db" ] || return 0
  command -v python3 >/dev/null 2>&1 || return 0
  python3 - "$db" 2>/dev/null <<'PY'
import json, os, sqlite3, sys
from pathlib import Path
agent = ""
model = ""
try:
    uri = Path(os.path.abspath(sys.argv[1])).as_uri() + "?mode=ro"
    con = sqlite3.connect(uri, uri=True)
    try:
        rows = con.execute("SELECT payload FROM profile_state_documents WHERE domain='botsNewerAgents'").fetchall()
    finally:
        con.close()
    for (payload,) in rows:
        try:
            data = json.loads(payload)
        except Exception:
            continue
        if not isinstance(data, list):
            continue
        for item in data:
            if not isinstance(item, dict) or item.get("name") != "dev-butler":
                continue
            if not agent:
                a = item.get("agent")
                if isinstance(a, str) and a.strip():
                    agent = a.strip()
            if not model:
                launch = item.get("launch")
                if isinstance(launch, dict):
                    m = launch.get("model")
                    if isinstance(m, str) and m.strip():
                        model = m.strip()
except Exception:
    agent = ""
    model = ""
sys.stdout.write(agent + "\n" + model + "\n")
PY
}

BOT_AGENT=""
BOT_MODEL=""
BOT_DB="$(resolve_bot_db)"
if [ -n "$BOT_DB" ]; then
  BOT_OUT="$(read_bot_settings "$BOT_DB" 2>/dev/null || true)"
  BOT_AGENT="$(printf '%s\n' "$BOT_OUT" | sed -n '1p')"
  BOT_MODEL="$(printf '%s\n' "$BOT_OUT" | sed -n '2p')"
fi
if [ -n "$CLI_AGENT" ]; then AGENT="$CLI_AGENT"; AGENT_SOURCE="cli"
elif [ -n "$BOT_AGENT" ]; then AGENT="$BOT_AGENT"; AGENT_SOURCE="bot"
else AGENT="${WORKER_AGENT:-opencode2}"; AGENT_SOURCE="model-config"; fi
if [ -n "$CLI_MODEL" ]; then MODEL="$CLI_MODEL"; MODEL_SOURCE="cli"
elif [ -n "$BOT_MODEL" ]; then MODEL="$BOT_MODEL"; MODEL_SOURCE="bot"
else MODEL="$WORKER_MODEL"; MODEL_SOURCE="model-config"; fi


# 票面改动提交推送（item 132）：ticket.sh 的 `--local` 写入口只改工作树、不 commit/push，
# 所以 Worktree / in-progress 这些票面改动得自己带上去，否则远端票面停在 ready-for-agent。
# 只提交本票这一个文件（不扫共享 checkout 里别人的脏文件）；推被拒时 rebase 后重试一次。
commit_ticket() {
  local file="$1" msg="$2" branch
  git -C "$REPO" add "$file" >/dev/null 2>&1 || return 1
  git -C "$REPO" diff --cached --quiet -- "$file" >/dev/null 2>&1 && return 0
  git -C "$REPO" commit -q -m "$msg" >/dev/null 2>&1 || return 1
  branch="$(git -C "$REPO" rev-parse --abbrev-ref HEAD 2>/dev/null)"
  case "$branch" in '' | HEAD) return 1 ;; esac
  git -C "$REPO" push origin "$branch" >/dev/null 2>&1 && return 0
  git -C "$REPO" pull --rebase --autostash -q origin "$branch" >/dev/null 2>&1 || true
  git -C "$REPO" push origin "$branch" >/dev/null 2>&1 && return 0
  # 共享 checkout 常撞代理配置拦 https；只对这一次 push 清掉，不动别人的 config。
  git -C "$REPO" -c http.proxy= -c https.proxy= push origin "$branch" >/dev/null 2>&1
}
run() {
  if [ "$DRY" -eq 1 ]; then printf '+ %s\n' "$*"; else "$@"; fi
}

# ---- 票面 ----
NUM="${TICKET##*/}"
FEAT="${TICKET%%/*}"
[ "$FEAT" = "$NUM" ] && FEAT=""
FILE=""
for f in "$REPO"/.scratch/*/issues/"$NUM"*.md; do
  [ -f "$f" ] || continue
  if [ -n "$FEAT" ]; then case "$f" in *"/$FEAT/issues/"*) FILE="$f"; break ;; esac; else FILE="$f"; break; fi
done
[ -n "$FILE" ] || die "找不到票：${TICKET}（$REPO/.scratch/*/issues/）"
FEAT="$(basename "$(dirname "$(dirname "$FILE")")")"
ID="$(basename "$FILE" | cut -d- -f1)"
TITLE="$(sed -n '1s/^# [0-9]*[:：] *//p' "$FILE")"
TICKET_NAME="$(basename "$FILE" .md)"
WT_NAME="${TICKET_NAME}"
BRANCH="feat/${WT_NAME}"
STATUS="$(grep -m1 '^\*\*Status:\*\*' "$FILE" | sed 's/^\*\*Status:\*\* *//')"
MR="$(grep -m1 '^\*\*MR:\*\*' "$FILE" | sed 's/^\*\*MR:\*\* *//')"
MODULE="$(grep -m1 '^\*\*模块:\*\*' "$FILE" | sed 's/^\*\*模块:\*\* *//')"
DESIGN="$(grep -m1 '^\*\*Design:\*\*' "$FILE" | sed 's/^\*\*Design:\*\* *//')"
TEST_SEAM="$(grep -m1 '^\*\*测试 seam:\*\*' "$FILE" | sed 's/^\*\*测试 seam:\*\* *//')"
PART_OF="$(grep -m1 '^\*\*Part of:\*\*' "$FILE" | sed 's/^\*\*Part of:\*\* *//')"
BLOCKED="$(grep -m1 '^\*\*Blocked by:\*\*' "$FILE" | sed 's/^\*\*Blocked by:\*\* *//')"

case "$STATUS" in
  ready-for-agent) ;;
  *) say "跳过 ${TICKET}：Status=${STATUS}（只派 ready-for-agent）"; exit 0 ;;
esac
[ -n "$MR" ] && { say "跳过 ${TICKET}：已有 MR $MR"; exit 0; }

BASE="$(git -C "$REPO" symbolic-ref -q --short refs/remotes/origin/HEAD 2>/dev/null | sed 's#^origin/##')"
[ -n "$BASE" ] || BASE="main"

TEST_CMD="$(awk -F'|' -v slug="$SLUG" '$2 ~ "^ *" slug " *$" { gsub(/^ +| +$/, "", $6); print $6 }' "$REGISTRY" 2>/dev/null | head -1)"
[ -n "$TEST_CMD" ] && [ "$TEST_CMD" != "-" ] || TEST_CMD="（项目未登记 test_cmd，按票面或既有约定）"

# ---- 幂等 ----
# 并发上限（有效 dev_wip / 项目桶 / 全局）只由 plan-gate.sh 判定，本脚本不再自己比较。
if "$ORCA" orchestration worker-list --json 2>/dev/null | grep -q "\"$WT_NAME\""; then
  say "跳过 ${TICKET}：已有同名 worker/worktree（${WT_NAME}）"
  exit 0
fi

# ---- 通知闸门（item 89）----
# 有 pending manual/failure 标记时不得直接进 SCAN / 派工；先由通知 run 消费标记并 clear。
NOTIFY_SH="${NOTIFY_BIN:-}"
if [ -z "$NOTIFY_SH" ]; then
  for candidate in "$HOME/.orca/bin/notify.sh" "$(cd "$(dirname "$0")/../.." && pwd)/scripts/notify.sh"; do
    if [ -f "$candidate" ]; then NOTIFY_SH="$candidate"; break; fi
  done
fi
if [ -n "$NOTIFY_SH" ] && [ -f "$NOTIFY_SH" ]; then
  if ! bash "$NOTIFY_SH" gate --project "$REPO" --node dev --mode scan >/dev/null 2>&1; then
    say "跳过 ${TICKET}：有 pending 通知标记（通知闸门先于 SCAN；先 notify.sh list 发通知并 clear）"
    exit 0
  fi
fi

# ---- plan 闸门（只读，item 42）----
# 任何唤醒路径在派第一张新票前都过 plan：block 时什么都不建（worktree / worker / 票面都不动）。
# 只读，不跑 dev-precheck.sh、不 claim；有效上限 / 项目桶 / 全局上限都由 plan-gate.sh 取共享
# predicate 的结论，本脚本不再自己拿全局活跃 worker 数与 DEV_MAX_WORKERS 比较。
PLAN_GATE="${PLAN_GATE_BIN:-$(cd "$(dirname "$0")" && pwd)/plan-gate.sh}"
if [ -x "$PLAN_GATE" ]; then
  # 只收 stdout 的结论行；软满员 / 降级等诊断由闸门直接走 stderr，不污染取值。
  PLAN_GATE_OUT="$("$PLAN_GATE" "$REPO")" && PLAN_GATE_RC=0 || PLAN_GATE_RC=$?
  case "$PLAN_GATE_RC" in
    1) say "跳过 ${TICKET}：plan-gate 拦截（${PLAN_GATE_OUT}）"; exit 0 ;;
    0) say "$PLAN_GATE_OUT" ;;
    *) say "注意：plan-gate 异常（rc=${PLAN_GATE_RC}，脚本缺失或用法错误），按 fail-open 继续" ;;
  esac
else
  say "注意：找不到 plan-gate.sh（${PLAN_GATE}），跳过 plan 闸门（fail-open）"
fi

# ---- prompt ----
PROMPT_FILE="$(mktemp "${TMPDIR:-/tmp}/dispatch-${ID}.XXXXXX")"
{
  echo "你是 worker，负责下面这一张票。只在给定的 worktree 里干活。"
  echo
  echo "## 票面全文"
  cat "$FILE"
  echo
  echo "## 仓库与分支"
  echo "repo: $REPO"
  echo "base: $BASE"
  echo "branch: $BRANCH"
  echo "worktree: 稍后由派工脚本创建（cd 进去干活）"
  echo
  echo "## 模块落点"
  echo "${MODULE:-n/a}"
  echo "职责改动必须落在该模块内；装配入口只允许几行改动，不许新增职责。"
  echo
  echo "## 测试 seam"
  case "$(printf '%s' "$TEST_SEAM" | tr '[:upper:]' '[:lower:]')" in
    "")
      echo "票面未声明 seam：按 **模块:**（${MODULE:-n/a}）与项目测试命令先定 1–2 个公共 seam，并在回报 tdd: 列出。"
      ;;
    n/a | na | none)
      echo "n/a（纯文档/配置/无代码行为改动票：回报 tdd: n/a；如有可执行验证可写命令+结果）"
      ;;
    *)
      echo "$TEST_SEAM"
      echo "测试只打上述公共行为边界，不测私有函数、不 mock 内部协作者、不同义反复断言。"
      ;;
  esac
  echo
  echo "## 背景"
  echo "spec: ${PART_OF:-n/a}"
  echo "design: ${DESIGN:-n/a}（ui 票必须先读，不得自创视觉）"
  echo "blocked by: ${BLOCKED:-None}"
  echo
  echo "## 实现纪律（照做）"
  echo "1. 只实现票面既定内容：先读票面 + **测试 seam:**，用一两句复述目标与范围；不重新讨论方案、不改验收标准、不越 **模块:**、不新增职责。"
  echo "2. 测试只打公共 seam：优先复用/扩展票面 seam 指向的现有测试入口或公共接口（CLI/HTTP/脚本行为）；不 mock 内部协作者、不测私有函数、不同义反复断言。"
  echo "3. 先红后绿、一次一片：每个新行为先写最小失败测试并确认失败原因正确，再做最小实现使其通过；不先批量写「想象中」的水平测试；重构不在红绿循环里做。"
  echo "4. 测试不可行时：写明原因（如真机/外部服务/厂商镜像不可用），用票面允许的最近似可执行验证（脚本/命令/探针/日志断言）代替；不造假测试、不删/弱化既有断言迁就错误实现。"
  echo "5. 测试节奏沿用既有约定：迭代只跑受影响测试；收尾跑一次全量（tail -25）；同一命令连跑 3 次仍失败 → 停手报 blocked。"
  echo "6. 自查不等于评审：结束前自查 diff 只含本票、无越界/新依赖/密钥；不调 code-review/不派子 agent（review 由 review-butler + review-gate 独立完成，QA 由 QA bot 独立做）。"
  echo
  echo "## 测试命令"
  echo "$TEST_CMD"
  echo
  echo "## 测试节奏（照做）"
  echo "1. 迭代期只跑受影响的文件，不跑全量。"
  echo "2. 收口跑一次全量，输出只取 tail -25。"
  echo "3. 全量失败才看细节（grep -A 30 \"not ok\"）。"
  echo "4. 同一命令连跑 3 次「再确认」→ 停，回报 blocked，写清卡在哪。"
  echo "5. 测试命令来自票或项目既有约定，不要自创。"
  echo
  echo "## 边界（禁止）"
  echo "- 不改、不提交票面文件：.scratch/<slug>/issues/*.md、.scratch/<slug>/spec.md（票面归 dev-butler）"
  echo "- 不在模块之外新增职责；不改验收标准或 spec"
  echo "- 不 merge、不碰生产凭据；不执行 ticket.sh next/claim/close"
  echo "- 不改票的 Status: / MR: 字段"
  echo "- 共享 checkout 上操作前先 git pull --ff-only；不要 rebase 别人正在用的分支"
  echo
  echo "## 收口"
  echo "- 代码提交并 push 到分支 ${BRANCH}，开 MR 指向默认分支（gh 或 glab，按远端）"
  echo "- 跑全量测试并把结果写进 MR 描述"
  echo
  echo "## 完成回报（必须，别只在最后一条消息里写）"
  echo 'orca orchestration send --to bot:dev-butler --chat new --type question \'
  echo '  --subject "worker done: <票号>" --body-file /tmp/worker-report.txt \'
  echo '  --files-modified "..." --report-path "<MR 链接>"'
  echo "body 九行：status / branch / mr / tests / acceptance / risks / questions / tdd / design-delta"
  echo "dev 落票只保留核心字段（tests 摘要可选 + tdd + design-delta）；其余字段留在回报消息、交接与 MR 描述里，不要指望它们落票。"
  echo "警告：tdd 与 design-delta 是必填硬校验项，缺失/为空将退回补报，不要省略："
  echo "tdd: <按票面 **测试 seam:** 的红→绿证据：测试入口 + 先失败点 + 修复后通过；跳过写原因与最接近验证；纯 n/a 票写 n/a>"
  echo "design-delta: <逐项 通过/偏差/未覆盖，引用票面 Design 清单条目；Design 为 n/a 时写 n/a>"
  echo "不要带 --outcome（只配 worker_done，配 question 会直接报错）。"
} >"$PROMPT_FILE"

say "== dispatch $SLUG/$ID · $TITLE"
say "branch=$BRANCH base=$BASE"
say "prompt=$PROMPT_FILE ($(wc -l <"$PROMPT_FILE" | tr -d ' ') 行)"
say "worker: agent=$AGENT (source=$AGENT_SOURCE) model=$MODEL (source=$MODEL_SOURCE)"
if [ "$DRY" -eq 1 ]; then
  say "---- prompt ----"
  cat "$PROMPT_FILE"
  say "---- 将执行 ----"
  say "+ $ORCA orchestration run-create --objective \"$SLUG/$ID $TITLE\""
  say "+ $ORCA orchestration task-create --spec-file $PROMPT_FILE --task-title \"$ID $TITLE\""
  say "+ $ORCA worktree create --name $WT_NAME --repo path:$REPO --branch $BRANCH --base-branch $BASE"
  say "+ $ORCA orchestration worker-start --task <id> --worktree path:<wt> --agent $AGENT --model $MODEL"
  say "+ 写 **Worktree:** 到票面"
  say "+ $TICKET_SH claim $ID --local $REPO/.scratch/$FEAT/issues"
  say "+ git -C $REPO commit/push 票面（claim → in-progress）"
  say "+ $SC round dev $REPO → release dev $REPO --round <round>（失败即报错退出 1）"
  rm -f "$PROMPT_FILE"
  exit 0
fi

# ---- 执行 ----
if [ -z "$RUN_ID" ]; then
  RUN_ID="$("$ORCA" orchestration run-create --objective "$SLUG/$ID $TITLE" --json 2>/dev/null |
    python3 -c 'import json,sys; d=json.load(sys.stdin); r=d.get("result") or {}; print(r.get("runId") or (r.get("run") or {}).get("id") or "")' 2>/dev/null)"
fi
[ -n "$RUN_ID" ] || { rm -f "$PROMPT_FILE"; die "run-create 失败"; }

TASK_ID="$("$ORCA" orchestration task-create --spec-file "$PROMPT_FILE" --task-title "$ID $TITLE" --run "$RUN_ID" --json 2>/dev/null |
  python3 -c 'import json,sys; d=json.load(sys.stdin); print(((d.get("result") or {}).get("task") or {}).get("id") or (d.get("result") or {}).get("taskId") or "")' 2>/dev/null)"
[ -n "$TASK_ID" ] || { rm -f "$PROMPT_FILE"; die "task-create 失败"; }

WT_JSON="$("$ORCA" worktree create --name "$WT_NAME" --repo "path:$REPO" --branch "$BRANCH" --base-branch "$BASE" --json 2>&1)" || {
  rm -f "$PROMPT_FILE"
  die "worktree create 失败：$(printf '%s' "$WT_JSON" | head -2)"
}
WT_PATH="$(printf '%s' "$WT_JSON" | python3 -c 'import json,sys
try:
    d=json.load(sys.stdin); r=d.get("result") or {}
    w=r.get("worktree") or r
    print(w.get("path") or w.get("worktreePath") or "")
except Exception: print("")' 2>/dev/null)"
[ -n "$WT_PATH" ] || { rm -f "$PROMPT_FILE"; die "worktree 创建成功但解析不到路径：$(printf '%s' "$WT_JSON" | head -c 200)"; }

WORKER_JSON="$("$ORCA" orchestration worker-start --task "$TASK_ID" --worktree "path:$WT_PATH" --agent "$AGENT" --model "$MODEL" --json 2>&1)" || {
  rm -f "$PROMPT_FILE"
  die "worker-start 失败（worktree 留在 ${WT_PATH}）：$(printf '%s' "$WORKER_JSON" | head -2)"
}
DISPATCH_ID="$(printf '%s' "$WORKER_JSON" | python3 -c 'import json,sys
try:
    d=json.load(sys.stdin); r=d.get("result") or {}
    print(r.get("dispatchId") or r.get("dispatch") or "")
except Exception: print("")' 2>/dev/null)"

# Worktree 字段先写进票面，随后 claim 的提交会把它一起带上。
if grep -q '^\*\*Worktree:\*\*' "$FILE"; then
  sed -i '' "s#^\\*\\*Worktree:\\*\\*.*#**Worktree:** $WT_PATH#" "$FILE" 2>/dev/null || sed -i "s#^\\*\\*Worktree:\\*\\*.*#**Worktree:** $WT_PATH#" "$FILE"
else
  python3 - "$FILE" "$WT_PATH" <<'PY'
import sys
p, wt = sys.argv[1], sys.argv[2]
s = open(p, encoding='utf-8').read()
s = s.replace('\n**Status:**', f'\n**Worktree:** {wt}\n\n**Status:**', 1) if '**Status:**' in s else s + f'\n**Worktree:** {wt}\n'
open(p, 'w', encoding='utf-8').write(s)
PY
fi

"$TICKET_SH" claim "$ID" --local "$REPO/.scratch/$FEAT/issues" >/dev/null || {
  rm -f "$PROMPT_FILE"
  die "claim 失败（worktree $WT_PATH / worker $DISPATCH_ID 已创建，需人工对账）"
}

# 票面改动提交推送（item 132）：claim --local 只改工作树。
TICKET_PUSH_OK=0
commit_ticket "$FILE" "ticket($ID): claim → in-progress，worktree $WT_NAME" && TICKET_PUSH_OK=1

# 释放继承来的 dev 锁（item 132）：预抢锁没有 session 身份，裸 release 会被安全护栏拒绝
# （item 92），所以先取本轮 round 再带 --round 释放；失败不再静默——漏了会占满 TTL 堵后续扫描。
LOCK_OK=0
REL_ERR=""
ROUND_ID="$("$SC" round dev "$REPO" 2>/dev/null | tail -1)"
if [ -n "${ROUND_ID:-}" ]; then
  REL_ERR="$("$SC" release dev "$REPO" --round "$ROUND_ID" 2>&1)" && LOCK_OK=1
fi
if [ "$LOCK_OK" -eq 0 ]; then
  REL_ERR="$("$SC" release dev "$REPO" 2>&1)" && LOCK_OK=1
fi

MAP_DIR="$HOME/.orca/runtime/$SLUG"
mkdir -p "$MAP_DIR"
printf '%s\t%s\t%s\t%s\t%s\t%s\n' "$(date '+%Y-%m-%dT%H:%M:%S')" "$SLUG/$ID" "$WT_PATH" "$BRANCH" "$TASK_ID" "$DISPATCH_ID" >>"$MAP_DIR/dispatch.tsv"
rm -f "$PROMPT_FILE"

say "✓ dispatched $SLUG/$ID"
say "  worktree=$WT_PATH"
say "  branch=$BRANCH task=$TASK_ID dispatch=${DISPATCH_ID:-?}"
say "  映射=$MAP_DIR/dispatch.tsv"

# 派工已发生，这两步失败要喊出来而不是咽掉：票面/锁没落好会让下一轮重复派工或空转。
FAILED=0
if [ "$TICKET_PUSH_OK" -eq 0 ]; then
  printf 'error: 票面未提交推送（远端可能仍是 ready-for-agent）：%s\n' "$FILE" >&2
  printf '  手工补：git -C %s add %s && git -C %s commit -m "ticket(%s): claim → in-progress" && git -C %s push origin %s\n' \
    "$REPO" "$FILE" "$REPO" "$ID" "$REPO" "$(git -C "$REPO" rev-parse --abbrev-ref HEAD 2>/dev/null)" >&2
  FAILED=1
fi
if [ "$LOCK_OK" -eq 0 ]; then
  printf 'error: dev 锁释放失败：%s\n' "${REL_ERR:-（无输出）}" >&2
  printf '  手工收尾：%s release dev %s --round %s（round 见 %s status dev %s）\n' \
    "$SC" "$REPO" "${ROUND_ID:-<round>}" "$SC" "$REPO" >&2
  FAILED=1
fi
[ "$FAILED" -eq 0 ] || exit 1
