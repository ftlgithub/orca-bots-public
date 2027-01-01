#!/usr/bin/env bash
# 新项目一键初始化：handoff/.scratch → 登记 → 5 条 per-project automation → ticket-watch 配置 + 常驻。
#
# 用法：
#   ./scripts/init-project.sh <slug> <项目绝对路径> [默认分支]
#
# 选项：
#   --model <id>          覆盖 dev / review / qa / merge 扫描模型
#                         默认取模型单一源 scripts/model-config.env 的对应角色
#                         （FRONTIER/REVIEW/QA/MERGE_SCAN_MODEL；$INIT_MODEL 可覆盖）
#   --spec-model <id>     spec 扫描模型
#                         默认取模型单一源 scripts/model-config.env 的 SPEC_SCAN_MODEL
#                         （$INIT_SPEC_MODEL 可覆盖）
#   --watcher <mode>      auto（默认）| zshrc | launchd | none
#                         auto：项目在 ~/Documents、~/Desktop、~/Downloads 下走 zshrc
#                         （TCC 不允许 launchd 读这些目录），否则走 launchd
#   --no-watcher          同 --watcher none（只写 conf，不拉起常驻）
#   --no-start            写配置与 plist/zshrc 网关，但不立刻拉起 watcher
#                         none / no-watcher / no-start 会在 conf 写 autostart=0，
#                         让 zshrc 网关与全局 watcher 守护跳过该 conf（sync 保留该键）
#   --nightly             额外建「夜间回归 · <slug>」（qa，每天 02:00）
#   --allow-incomplete    传给 register-project.sh：缺 .scratch / handoff 只警告
#   --sync                刷新已登记项目：覆盖项目 scripts/ticket.sh+predicates.sh，
#                         更新已有 automation 的 prompt/model/precheck（缺的补建），
#                         并重启运行中的 watcher
#   --dry-run             只打印将执行的步骤与命令，不写文件、不建 automation
#   -h | --help
#
# 步骤：
#   1. sync-runtime.sh --project：同步运行工具与 Bot 定义，复制 docs/agents/handoff.md
#   2. 确保项目有 .scratch/（被 .gitignore 忽略则报错）
#   3. register-project.sh add：校验并写入 ~/.orca/bot-projects.md，补 scripts/ticket.sh；
#      成功后登记 Orca repo registry（orca repo add --path <绝对路径>，已存在跳过、失败 WARN）
#   4. 建 5 条 automation：Frontier 扫描 / 待评审扫描 / 待验收扫描 / 待合并扫描 / 退回票分诊
#      （已存在的同名 automation 跳过，不覆盖；用 orca automations edit 改）
#   5. 写 ~/.orca/ticket-watch/<slug>.conf（automation UUID、interval=2、log）
#   6. 拉起 watcher：zshrc 网关（缺网关块则补）或 launchd plist，并验证常驻
#
# 环境变量（主要给测试/非常规目录用）：
#   ORCA_BOT_PROJECTS        注册表，默认 ~/.orca/bot-projects.md
#   ORCA_BIN_DIR             运行时工具目录，默认 ~/.orca/bin
#   ORCA_TICKET_WATCH_DIR    watcher 配置目录，默认 ~/.orca/ticket-watch
#   ORCA_LAUNCH_AGENTS_DIR   默认 ~/Library/LaunchAgents
#   ORCA_ZSH_GATEWAY_FILE    默认 ~/.zshrc
#   ORCA_CMD                 默认 orca
#   MODEL_CONFIG             模型单一源，默认 <repo>/scripts/model-config.env
#   INIT_SYNC_RUNTIME        默认 <repo>/scripts/sync-runtime.sh
#   INIT_REGISTER_PROJECT    默认 <repo>/scripts/register-project.sh
#   INIT_TICKET_WATCH        默认 $ORCA_BIN_DIR/ticket-watch.sh
#
# 退出码：0 成功；1 失败；2 用法错误。
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ORCA_BIN_DIR="${ORCA_BIN_DIR:-$HOME/.orca/bin}"
WT_DIR="${ORCA_TICKET_WATCH_DIR:-$HOME/.orca/ticket-watch}"
LAUNCH_DIR="${ORCA_LAUNCH_AGENTS_DIR:-$HOME/Library/LaunchAgents}"
ZSH_GATEWAY="${ORCA_ZSH_GATEWAY_FILE:-$HOME/.zshrc}"
ORCA_CMD="${ORCA_CMD:-orca}"
SYNC_RUNTIME="${INIT_SYNC_RUNTIME:-$REPO_ROOT/scripts/sync-runtime.sh}"
REGISTER_PROJECT="${INIT_REGISTER_PROJECT:-$REPO_ROOT/scripts/register-project.sh}"
WATCH_BIN="${INIT_TICKET_WATCH:-$ORCA_BIN_DIR/ticket-watch.sh}"
REGISTRY="${ORCA_BOT_PROJECTS:-$HOME/.orca/bot-projects.md}"

MODEL_CONFIG="${MODEL_CONFIG:-$REPO_ROOT/scripts/model-config.env}"
[ -f "$MODEL_CONFIG" ] || { printf 'init-project.sh: 找不到模型单一源：%s\n' "$MODEL_CONFIG" >&2; exit 2; }
# shellcheck disable=SC1090
. "$MODEL_CONFIG"
MODEL_OVERRIDE="${INIT_MODEL:-}"
SPEC_MODEL_OVERRIDE="${INIT_SPEC_MODEL:-}"

SLUG=""
PROJECT=""
BRANCH=""
WATCHER="auto"
WATCHER_EXPLICIT=0
START=1
NIGHTLY=0
ALLOW_INCOMPLETE=0
SYNC_EXISTING=0
DRY_RUN=0

usage() {
  awk 'NR > 1 && /^set -uo pipefail/ { exit } NR > 1 { sub(/^# ?/, ""); print }' "$0"
}

die_usage() { printf 'init-project.sh: %s\n' "$1" >&2; exit 2; }
die() { printf '✗ %s\n' "$1" >&2; exit 1; }

while [ $# -gt 0 ]; do
  case "$1" in
    --model) [ $# -ge 2 ] || die_usage "--model 缺少参数"; MODEL_OVERRIDE="$2"; shift 2 ;;
    --spec-model) [ $# -ge 2 ] || die_usage "--spec-model 缺少参数"; SPEC_MODEL_OVERRIDE="$2"; shift 2 ;;
    --watcher)
      [ $# -ge 2 ] || die_usage "--watcher 缺少参数"
      case "$2" in auto|zshrc|launchd|none) WATCHER="$2" ;; *) die_usage "--watcher 只能是 auto|zshrc|launchd|none" ;; esac
      WATCHER_EXPLICIT=1
      shift 2 ;;
    --no-watcher) WATCHER="none"; WATCHER_EXPLICIT=1; shift ;;
    --no-start) START=0; shift ;;
    --nightly) NIGHTLY=1; shift ;;
    --allow-incomplete) ALLOW_INCOMPLETE=1; shift ;;
    --sync) SYNC_EXISTING=1; shift ;;
    --dry-run) DRY_RUN=1; shift ;;
    -h|--help) usage; exit 0 ;;
    --*) die_usage "未知参数：$1" ;;
    *)
      if [ -z "$SLUG" ]; then SLUG="$1"
      elif [ -z "$PROJECT" ]; then PROJECT="$1"
      elif [ -z "$BRANCH" ]; then BRANCH="$1"
      else die_usage "多余的参数：$1"
      fi
      shift ;;
  esac
done

[ -n "$SLUG" ] && [ -n "$PROJECT" ] || die_usage "用法：init-project.sh <slug> <项目绝对路径> [默认分支]"
if [[ ! "$SLUG" =~ ^[a-z0-9]+(-[a-z0-9]+)*$ ]]; then
  die_usage "slug 不合规（只允许小写字母、数字、连字符）：$SLUG"
fi
case "$PROJECT" in
  /*) ;;
  *) die_usage "项目路径必须是绝对路径：$PROJECT" ;;
esac
[ -d "$PROJECT" ] || die "项目目录不存在：$PROJECT"
[ -d "$PROJECT/.git" ] || git -C "$PROJECT" rev-parse --git-dir >/dev/null 2>&1 || die "不是 git 仓库：$PROJECT"

say() { printf '== %s\n' "$1"; }
ok() { printf '  ✓ %s\n' "$1"; }
note() { printf '  · %s\n' "$1"; }
warn() { printf '  WARN: %s\n' "$1"; }

ensure_orca_repo() { # <项目绝对路径> <dry_run:0|1>；WARN 不阻断已有注册表流程
  local path="$1" dry="${2:-0}" abs list_out rc
  case "$path" in
    /*) abs="$path" ;;
    *) abs="$(cd "$path" 2>/dev/null && pwd -P || printf '%s' "$path")" ;;
  esac
  if [ "$dry" -eq 1 ]; then
    note "（dry-run）会执行 orca repo add --path $abs"
    return 0
  fi
  if ! command -v "$ORCA_CMD" >/dev/null 2>&1; then
    warn "找不到 orca 命令，未登记 Orca repo registry；手工执行：orca repo add --path $abs"
    return 0
  fi
  if ! list_out="$("$ORCA_CMD" repo list --json 2>/dev/null)"; then
    warn "orca repo list --json 失败，未登记 Orca repo registry；手工执行：orca repo add --path $abs"
    return 0
  fi
  if printf '%s' "$list_out" | python3 -c '
import json, os, sys

target = os.path.realpath(os.path.normpath(sys.argv[1]))
try:
    doc = json.load(sys.stdin)
except Exception:
    sys.exit(2)
repos = (doc.get("result") or {}).get("repos") if isinstance(doc, dict) else None
if not isinstance(repos, list):
    sys.exit(2)
for r in repos:
    if not isinstance(r, dict):
        continue
    p = r.get("path")
    if not isinstance(p, str) or not p:
        continue
    if os.path.realpath(os.path.normpath(p)) == target:
        sys.exit(0)
sys.exit(1)
' "$abs"; then
    note "Orca repo 已登记，跳过：$abs"
    return 0
  else
    rc=$?
    if [ "$rc" -ne 1 ]; then
      warn "无法解析 orca repo list --json 输出；手工执行：orca repo add --path $abs"
      return 0
    fi
  fi
  if "$ORCA_CMD" repo add --path "$abs" >/dev/null 2>&1; then
    ok "已登记 Orca repo：$abs"
  else
    warn "orca repo add 失败；手工执行：orca repo add --path $abs"
  fi
  return 0
}

registry_branch_of() { # <slug>：读注册表已有 default_branch（--sync 保留用）
  [ -f "$REGISTRY" ] || return 0
  awk -F'|' -v s="$1" '
    /^## / { inproj = ($0 ~ /^## 项目/) ; next }
    inproj && /^\|/ {
      slug=$2; br=$5; gsub(/^ +| +$/, "", slug); gsub(/^ +| +$/, "", br);
      if (slug == s) { print br; exit }
    }' "$REGISTRY"
}

# 默认分支：显式第 3 参 >（--sync 时保留）注册表 default_branch > 本地 origin/HEAD > main。
ORIGIN_HEAD_BRANCH="$(git -C "$PROJECT" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null | sed 's#^origin/##')"
if [ -z "$BRANCH" ] && [ "$SYNC_EXISTING" -eq 1 ]; then
  BRANCH="$(registry_branch_of "$SLUG")"
fi
if [ -z "$BRANCH" ]; then
  BRANCH="${ORIGIN_HEAD_BRANCH:-main}"
fi
if [ -n "$ORIGIN_HEAD_BRANCH" ] && [ "$ORIGIN_HEAD_BRANCH" != "$BRANCH" ]; then
  warn "默认分支不一致：本次采用 ${BRANCH}，但本地 origin/HEAD 指向 ${ORIGIN_HEAD_BRANCH}；watcher conf 会写 default_branch=${BRANCH}（ticket-watch 优先读 conf），ticket.sh/effective.sh 优先读注册表 default_branch，本地 origin/HEAD 仅作兜底/对齐提示。"
  if [ "$DRY_RUN" -eq 0 ] && git -C "$PROJECT" show-ref --verify --quiet "refs/remotes/origin/$BRANCH" &&
    git -C "$PROJECT" remote set-head origin "$BRANCH" >/dev/null 2>&1; then
    note "已自动对齐本地 origin/HEAD → origin/${BRANCH}（仅本地，不改远端默认）；手动等价：git -C $PROJECT remote set-head origin ${BRANCH}（不要用 -a，会按远端默认重置回来）；或把远端默认分支设为 ${BRANCH} 后 git -C $PROJECT remote set-head origin -a"
  else
    note "修复（保留远端默认 ${ORIGIN_HEAD_BRANCH}，本地指向 ${BRANCH}）：git -C $PROJECT remote set-head origin ${BRANCH}（不要用 -a，会按远端默认重置回来）；或把远端默认分支设为 ${BRANCH} 后 git -C $PROJECT remote set-head origin -a"
  fi
fi

# ---------------------------------------------------------------------------
say "1/6 同步运行时与 handoff → $PROJECT"

[ -x "$SYNC_RUNTIME" ] || die "找不到 sync-runtime.sh：$SYNC_RUNTIME"

if [ "$DRY_RUN" -eq 1 ]; then
  "$SYNC_RUNTIME" --dry-run --project "$PROJECT" || exit 1
else
  "$SYNC_RUNTIME" --project "$PROJECT" || exit 1
fi

for tool in scan-claim.sh predicates.sh dev-precheck.sh ticket-watch.sh; do
  if [ "$DRY_RUN" -eq 0 ] && [ ! -x "$ORCA_BIN_DIR/$tool" ]; then
    die "运行时缺 $ORCA_BIN_DIR/${tool}（先跑 ./scripts/sync-runtime.sh）"
  fi
done

# ---------------------------------------------------------------------------
say "2/6 准备项目 .scratch/"

if [ ! -d "$PROJECT/.scratch" ]; then
  if [ "$DRY_RUN" -eq 1 ]; then
    note "（dry-run）会创建 $PROJECT/.scratch/"
  else
    mkdir -p "$PROJECT/.scratch"
    ok "已创建 $PROJECT/.scratch/"
  fi
fi
if git -C "$PROJECT" check-ignore -q .scratch 2>/dev/null; then
  die "$PROJECT/.scratch 被 .gitignore 忽略（票不会进仓库）；先从 .gitignore 移除 .scratch"
fi
ok ".scratch/ 存在且会被 Git 跟踪"

if [ "$SYNC_EXISTING" -eq 1 ]; then
  for f in ticket.sh predicates.sh; do
    src="$REPO_ROOT/scripts/$f"
    dst="$PROJECT/scripts/$f"
    [ -f "$src" ] || die "仓库里缺 scripts/${f}：$src"
    if [ -f "$dst" ] && cmp -s "$src" "$dst"; then
      ok "scripts/${f}: 已一致"
    elif [ "$DRY_RUN" -eq 1 ]; then
      note "（dry-run）会更新 $dst"
    else
      mkdir -p "$PROJECT/scripts"
      cp "$src" "$dst"
      chmod +x "$dst"
      ok "已更新 $dst"
    fi
  done
fi
if [ ! -x "$PROJECT/scripts/ticket.sh" ] && [ ! -f "$PROJECT/scripts/ticket.sh" ]; then
  note "项目缺 scripts/ticket.sh，下一步 register-project.sh 会安装"
fi

# ---------------------------------------------------------------------------
say "3/6 登记项目进 ~/.orca/bot-projects.md"

[ -x "$REGISTER_PROJECT" ] || die "找不到 register-project.sh：$REGISTER_PROJECT"
reg_flags=()
[ "$DRY_RUN" -eq 1 ] && reg_flags+=(--dry-run)
[ "$ALLOW_INCOMPLETE" -eq 1 ] && reg_flags+=(--allow-incomplete)
"$REGISTER_PROJECT" add "$SLUG" "$PROJECT" "$BRANCH" ${reg_flags[@]+"${reg_flags[@]}"} || exit 1
ensure_orca_repo "$PROJECT" "$DRY_RUN"

# ---------------------------------------------------------------------------
say "4/6 建每项目 automation"

command -v "$ORCA_CMD" >/dev/null 2>&1 || die "找不到 orca 命令：$ORCA_CMD"

list_names() {
  "$ORCA_CMD" automations list --json 2>/dev/null | python3 -c '
import json,sys
try:
    d=json.load(sys.stdin)
except Exception:
    sys.exit(0)
for a in d.get("result",{}).get("automations",[]):
    print(a.get("name",""))
'
}

EXISTING_NAMES="$(list_names)"
has_automation() {
  grep -Fxq -- "$1" <<<"$EXISTING_NAMES"
}

automation_id() {
  "$ORCA_CMD" automations list --json 2>/dev/null | python3 -c '
import json,sys
name=sys.argv[1]
try:
    d=json.load(sys.stdin)
except Exception:
    sys.exit(0)
for a in d.get("result",{}).get("automations",[]):
    if a.get("name")==name:
        print(a.get("id",""))
        break
' "$1"
}

create_one() {
  local name="$1" bot="$2" model="$3" trigger="$4" precheck="$5" prompt="$6"
  if has_automation "$name"; then
    if [ "$SYNC_EXISTING" -eq 1 ]; then
      if [ "$DRY_RUN" -eq 1 ]; then
        note "（dry-run）会更新：${name}（${bot} · ${model}）"
        return 0
      fi
      local aid
      aid="$(automation_id "$name")"
      [ -n "$aid" ] || die "找不到已有 automation 的 UUID：$name"
      if ! "$ORCA_CMD" automations edit "$aid" --prompt "$prompt" --model "$model" --precheck "$precheck" >/dev/null; then
        die "更新 automation 失败：$name"
      fi
      ok "已更新：${name}（${bot} · ${model}）"
      return 0
    fi
    note "已存在，跳过：${name}（不覆盖；要改模型用 orca automations edit <id> --model）"
    return 0
  fi
  if [ "$DRY_RUN" -eq 1 ]; then
    note "（dry-run）会创建：${name}（$bot · $model · ${trigger}）"
    note "  precheck: $precheck"
    return 0
  fi
  if ! "$ORCA_CMD" automations create --bot "$bot" --agent opencode2 --model "$model" --enabled \
      --name "$name" --trigger "$trigger" --precheck "$precheck" --prompt "$prompt" >/dev/null; then
    die "创建 automation 失败：$name"
  fi
  ok "已创建：${name}（$bot · ${model}）"
}

DEV_PROMPT='project: __SLUG__
本会话由 Frontier 扫描 automation 唤醒时，precheck 已经抢到 dev.lock（precheck exit 0 才会唤醒你）。不要再跑 dev-precheck.sh，也不要再 scan-claim.sh claim——锁由你继承。直接按 SOUL 的 SCAN 派工：并行度按本项目有效上限（override `dev_wip` > plan 表 `dev_wip` > `DEV_MAX_WORKERS` 默认 2；全局上限只认 override 的 `global_dev_wip`，没写不封顶），以 precheck / plan-gate 诊断（`dev_wip=` / `src=` / `workers=` / `global=`）为准；满员就 release 收工。每张处理完立即 release；要派下一张时再 claim 一次，拿到后继续。空跑或全部 blocked 也要先 release 再停。若你是被 worker 完成 / owner 消息唤醒、而不是本 automation，则按 SOUL 自己 claim。只有 in-progress 超时的对账唤醒 → 不派工，读票末尾「交接」+ 看 worker 状态，收口或升级。要 owner 拍板的事一律建 item，不在 chat 里问。派完即结束，不驻留等 worker。仓库路径见 ~/.orca/bot-projects.md。'
REVIEW_PROMPT='project: __SLUG__
评审 in-review 的票，本 session 最多 2 张：读 MR、留证据、把票置 review-approved 或 changes-requested；开工先跑 `claim review in-review <项目绝对路径> --adopt`（看到 locked 也先 claim 接管，无主预抢锁会被认领）；exit 0 继续；被拒（已有主人/活跃 session）才停手、不动票面。 每张处理完立即 release，再 claim 下一张；无票就停。'
QA_PROMPT='project: __SLUG__
验收 review-approved 的票，本 session 最多 2 张：拆矩阵 → 执行 → 留证 → 勾验收框并置 ready-to-merge 或 changes-requested；开工先跑 `claim qa review-approved <项目绝对路径> --adopt`（看到 locked 也先 claim 接管，无主预抢锁会被认领）；exit 0 继续；被拒（已有主人/活跃 session）才停手、不动票面。定档用 `qa-tier.sh suggest --ticket <票> --repo <项目绝对路径> --base <base> --head <head> --ci green`（只升不降；非 T0 按建议 T1/full）；执行前与长跑用 `qa-tier.sh budget --started-at <epoch> --tier <T0|T1|full> --label <票号>` 计时，超预算（exit 1，upgrade_to=T1|full）立即升档并把计时结果/原因写进 `## QA Evidence`（只写证据/日志，不写 Status），不硬撑。 每张处理完立即 release，再 claim 下一张；无票就停。'
MERGE_PROMPT='project: __SLUG__
按 SOUL 的 GATE → TEST → MERGE → CLOSE 流程：只处理 ready-to-merge 的票，本 session 最多 2 张；开工先跑 `claim merge ready-to-merge <项目绝对路径> --adopt`（看到 locked 也先 claim 接管，无主预抢锁会被认领）；exit 0 继续；被拒（已有主人/活跃 session）才停手、不动票面。 每张处理完立即 release，再 claim 下一张；门禁或复测不过就退回，无票就停。'
SPEC_PROMPT='project: __SLUG__
按 SOUL 的 SCAN 流程分诊 needs-spec-rework 的票：最多 2 张；只自动修「验收不可观测 / Blocked by 缺失 / 范围过大」三类；例外：票面已有 `## Owner 裁定` 段（行首锚定）且缺口属 spec 产物（Design 待补等）的，保持 `needs-spec-rework` 不转人，在交接写明已裁定待 Spec 补产物；其余置 needs-decision 并写清要谁定什么；开工先跑 `claim spec needs-spec-rework <项目绝对路径> --adopt`（看到 locked 也先 claim 接管，无主预抢锁会被认领）；exit 0 继续；被拒（已有主人/活跃 session）才停手、不动票面。 每张处理完立即 release，再 claim 下一张；无票就停。仓库路径见 ~/.orca/bot-projects.md。'
NIGHTLY_PROMPT='project: __SLUG__
跑约定好的回归集，只报新增失败。'

prompt_for() {
  local tpl="$1"
  printf '%s' "${tpl//__SLUG__/$SLUG}"
}

# 各角色默认模型来自 model-config.env 单一源；--model / INIT_MODEL 仅显式覆盖。
FRONTIER_MODEL="${MODEL_OVERRIDE:-$FRONTIER_SCAN_MODEL}"
REVIEW_MODEL="${MODEL_OVERRIDE:-$REVIEW_SCAN_MODEL}"
QA_MODEL="${MODEL_OVERRIDE:-$QA_SCAN_MODEL}"
MERGE_MODEL="${MODEL_OVERRIDE:-$MERGE_SCAN_MODEL}"
SPEC_MODEL="${SPEC_MODEL_OVERRIDE:-$SPEC_SCAN_MODEL}"
NIGHTLY_MODEL="${MODEL_OVERRIDE:-$NIGHTLY_SCAN_MODEL}"

create_one "Frontier 扫描 · $SLUG" dev-butler "$FRONTIER_MODEL" "*/3 * * * *" \
  "$ORCA_BIN_DIR/dev-precheck.sh \"$PROJECT\"" "$(prompt_for "$DEV_PROMPT")"
create_one "待评审扫描 · $SLUG" review-butler "$REVIEW_MODEL" \
  "1,4,7,10,13,16,19,22,25,28,31,34,37,40,43,46,49,52,55,58 * * * *" \
  "$ORCA_BIN_DIR/scan-claim.sh claim review in-review \"$PROJECT\"" "$(prompt_for "$REVIEW_PROMPT")"
create_one "待验收扫描 · $SLUG" qa-butler "$QA_MODEL" \
  "2,5,8,11,14,17,20,23,26,29,32,35,38,41,44,47,50,53,56,59 * * * *" \
  "$ORCA_BIN_DIR/scan-claim.sh claim qa review-approved \"$PROJECT\"" "$(prompt_for "$QA_PROMPT")"
create_one "待合并扫描 · $SLUG" merge-butler "$MERGE_MODEL" \
  "0,3,6,9,12,15,18,21,24,27,30,33,36,39,42,45,48,51,54,57 * * * *" \
  "$ORCA_BIN_DIR/scan-claim.sh claim merge ready-to-merge \"$PROJECT\"" "$(prompt_for "$MERGE_PROMPT")"
create_one "退回票分诊 · $SLUG" spec-butler "$SPEC_MODEL" \
  "4,9,14,19,24,29,34,39,44,49,54,59 * * * *" \
  "$ORCA_BIN_DIR/scan-claim.sh claim spec needs-spec-rework \"$PROJECT\"" "$(prompt_for "$SPEC_PROMPT")"

if [ "$NIGHTLY" -eq 1 ]; then
  create_one "夜间回归 · $SLUG" qa-butler "$NIGHTLY_MODEL" "0 2 * * *" "" "$(prompt_for "$NIGHTLY_PROMPT")"
fi

# ---------------------------------------------------------------------------
say "5/6 写 ticket-watch 配置"

# 建完后再列一次，拿 automation UUID；dry-run 不写 UUID。
auto_ids() {
  "$ORCA_CMD" automations list --json 2>/dev/null | python3 -c '
import json,sys
slug=sys.argv[1]
try:
    d=json.load(sys.stdin)
except Exception:
    sys.exit(0)
want={
 "dev":"Frontier 扫描 · "+slug,
 "review":"待评审扫描 · "+slug,
 "qa":"待验收扫描 · "+slug,
 "merge":"待合并扫描 · "+slug,
 "spec":"退回票分诊 · "+slug,
}
by_name={a.get("name"): a.get("id") for a in d.get("result",{}).get("automations",[])}
for k in ("dev","review","qa","merge","spec"):
    v=by_name.get(want[k])
    if v:
        print(k+"="+str(v))
' "$SLUG"
}

CONF="$WT_DIR/$SLUG.conf"
LOG="$WT_DIR/$SLUG.log"

PREV_NO_AUTOSTART=0
if [ -f "$CONF" ] && grep -qE '^autostart=0[[:space:]]*$' "$CONF" 2>/dev/null; then
  PREV_NO_AUTOSTART=1
fi
NO_AUTOSTART=0
if [ "$WATCHER" = "none" ] || [ "$START" -eq 0 ]; then
  NO_AUTOSTART=1
elif [ "$SYNC_EXISTING" -eq 1 ] && [ "$WATCHER_EXPLICIT" -eq 0 ] && [ "$PREV_NO_AUTOSTART" -eq 1 ]; then
  NO_AUTOSTART=1
fi

if [ "$DRY_RUN" -eq 1 ]; then
  note "（dry-run）会写 ${CONF}（project=${PROJECT}，default_branch=${BRANCH}，dev/review/qa/merge/spec=<automation uuid>，interval=2，log=${LOG}）"
  [ "$NO_AUTOSTART" -eq 1 ] && note "（dry-run）conf 会写 autostart=0（跳过 zshrc 网关与 watcher 守护自动补起）"
else
  mkdir -p "$WT_DIR"
  ids="$(auto_ids)"
  for k in dev review qa merge spec; do
    if ! grep -q "^$k=" <<<"$ids"; then
      die "拿不到 $k 的 automation UUID（automation 是否创建成功？看 orca automations list）"
    fi
  done
  tmp="$CONF.tmp.$$"
  {
    printf 'project=%s\n' "$PROJECT"
    printf 'default_branch=%s\n' "$BRANCH"
    for k in dev review qa merge spec; do
      printf '%s\n' "$ids" | grep "^$k="
    done
    printf 'interval=2\n'
    if [ "$NO_AUTOSTART" -eq 1 ]; then
      printf 'autostart=0\n'
    fi
    printf 'log=%s\n' "$LOG"
  } > "$tmp"
  mv "$tmp" "$CONF"
  ok "已写 $CONF"
fi

# ---------------------------------------------------------------------------
say "6/6 拉起 ticket-watch 常驻"

if [ "$WATCHER" = "auto" ]; then
  case "$PROJECT" in
    "$HOME"/Documents/*|"$HOME"/Desktop/*|"$HOME"/Downloads/*) WATCHER="zshrc" ;;
    *) WATCHER="launchd" ;;
  esac
fi
note "watcher 模式：$WATCHER"
EFFECTIVE_START="$START"
if [ "$NO_AUTOSTART" -eq 1 ]; then
  EFFECTIVE_START=0
fi

if [ "$WATCHER" = "none" ]; then
  note "跳过常驻（只写配置；conf 已标 autostart=0）；手工启动：$WATCH_BIN --config $CONF"
else
  [ -f "$WATCH_BIN" ] || die "找不到 ticket-watch.sh：$WATCH_BIN"
  [ "$DRY_RUN" -eq 1 ] || [ -f "$CONF" ] || die "配置不存在：$CONF"

  if [ "$DRY_RUN" -eq 0 ]; then
    if ! "$WATCH_BIN" --config "$CONF" --once --dry-run >/dev/null 2>&1; then
      note "ticket-watch --once --dry-run 返回非 0（可能当前有未提交/非默认分支，属常见；继续）"
    fi
  fi

  if [ "$WATCHER" = "zshrc" ]; then
    if [ "$DRY_RUN" -eq 1 ]; then
      if grep -q '^# >>> orca ticket-watch gateway (init-project.sh) >>>' "$ZSH_GATEWAY" 2>/dev/null; then
        note "（dry-run）会更新 $ZSH_GATEWAY 的 ticket-watch 网关块（指向 ${WATCH_BIN}）"
      else
        note "（dry-run）会在 $ZSH_GATEWAY 追加 Orca ticket-watch 网关块（指向 ${WATCH_BIN}）"
      fi
    else
      mkdir -p "$WT_DIR"
      GATEWAY_TMP="$WT_DIR/.gateway-block.$$"
      cat > "$GATEWAY_TMP" <<'ZSH'
# >>> orca ticket-watch gateway (init-project.sh) >>>
# Orca 内自动拉起 ticket-watch 监听器（幂等；非 Orca 终端不触发）
if [[ "$TERM_PROGRAM" == "Orca" ]]; then
  for _tw_conf in "$HOME"/.orca/ticket-watch/*.conf(N); do
    # stall.conf 归 stall-watch.sh（阈值/冷却配置，没有 project= / automations=），别喂给 ticket-watch
    [[ ${_tw_conf:t} == stall.conf ]] && continue
    # autostart=0：显式 --watcher none / --no-start 写的不自动拉起标记
    grep -qx 'autostart=0' "$_tw_conf" 2>/dev/null && continue
    if ! pgrep -f "ticket-watch\.sh --config ${_tw_conf}" >/dev/null 2>&1; then
      nohup "__WATCH_BIN__" --config "$_tw_conf" \
        >> "$HOME/.orca/ticket-watch/gate.log" 2>&1 &
    fi
  done
  unset _tw_conf
fi
# <<< orca ticket-watch gateway <<<
ZSH
      python3 - "$GATEWAY_TMP" "$WATCH_BIN" <<'PYBLOCK'
import sys
path, watch = sys.argv[1], sys.argv[2]
text = open(path, encoding='utf-8').read()
open(path, 'w', encoding='utf-8').write(text.replace('__WATCH_BIN__', watch))
PYBLOCK
      GW_RESULT="$(python3 - "$ZSH_GATEWAY" "$GATEWAY_TMP" <<'PYBLOCK'
import sys
target, block_path = sys.argv[1], sys.argv[2]
block = open(block_path, encoding='utf-8').read()
try:
    text = open(target, encoding='utf-8').read()
except OSError:
    text = ''
start_marker = '# >>> orca ticket-watch gateway (init-project.sh) >>>'
end_marker = '# <<< orca ticket-watch gateway <<<'
i = text.find(start_marker)
if i >= 0:
    j = text.find(end_marker, i)
    if j >= 0:
        j += len(end_marker)
        if j < len(text) and text[j] == '\n':
            j += 1
    else:
        j = len(text)
    new = text[:i] + block + text[j:]
    changed = new != text
else:
    sep = '' if (not text or text.endswith('\n')) else '\n'
    if text and not text.endswith('\n\n'):
        sep += '\n'
    new = text + sep + block
    changed = True
if changed:
    open(target, 'w', encoding='utf-8').write(new)
print('updated' if changed else 'same')
PYBLOCK
)"
      rm -f "$GATEWAY_TMP"
      case "$GW_RESULT" in
        updated) ok "已更新 $ZSH_GATEWAY 的 ticket-watch 网关块（指向 ${WATCH_BIN}）" ;;
        same) note "$ZSH_GATEWAY 的 ticket-watch 网关块已是最新（指向 ${WATCH_BIN}）" ;;
        *) note "更新 $ZSH_GATEWAY 的 ticket-watch 网关块失败（检查标记行）" ;;
      esac
    fi

    if [ "$EFFECTIVE_START" -eq 1 ]; then
      if pgrep -f "ticket-watch\.sh --config $CONF" >/dev/null 2>&1; then
        if [ "$SYNC_EXISTING" -eq 1 ]; then
          if [ "$DRY_RUN" -eq 1 ]; then
            note "（dry-run）会重启 watcher：$CONF"
          else
            for _pid in $(pgrep -f "ticket-watch\.sh --config $CONF" 2>/dev/null || true); do
              kill "$_pid" 2>/dev/null || true
            done
            sleep 0.3
            nohup "$WATCH_BIN" --config "$CONF" >> "$WT_DIR/gate.log" 2>&1 &
            sleep 0.3
            if pgrep -f "ticket-watch\.sh --config $CONF" >/dev/null 2>&1; then
              ok "watcher 已重启：$CONF"
            else
              note "watcher 重启后立刻退出；看 $WT_DIR/gate.log"
            fi
          fi
        else
          note "watcher 已在运行：$CONF"
        fi
      elif [ "$DRY_RUN" -eq 1 ]; then
        note "（dry-run）会启动：$WATCH_BIN --config $CONF"
      else
        nohup "$WATCH_BIN" --config "$CONF" >> "$WT_DIR/gate.log" 2>&1 &
        sleep 0.3
        if pgrep -f "ticket-watch\.sh --config $CONF" >/dev/null 2>&1; then
          ok "watcher 已启动：$CONF"
        else
          note "watcher 启动后立刻退出；看 $WT_DIR/gate.log"
        fi
      fi
    fi
  else
    # launchd
    LABEL="local.orca.ticket-watch.$SLUG"
    PLIST="$LAUNCH_DIR/$LABEL.plist"
    PATH_ENV="/Applications/Orca.app/Contents/Resources/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
    if [ "$DRY_RUN" -eq 1 ]; then
      note "（dry-run）会写 $PLIST 并 launchctl bootstrap gui/$(id -u) $PLIST"
    else
      mkdir -p "$LAUNCH_DIR" "$WT_DIR"
      PLIST_TMP="$PLIST.tmp.$$"
      cat > "$PLIST_TMP" <<PLIST_EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>$LABEL</string>
  <key>ProgramArguments</key><array>
    <string>$WATCH_BIN</string>
    <string>--config</string><string>$CONF</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>EnvironmentVariables</key><dict>
    <key>PATH</key><string>$PATH_ENV</string>
  </dict>
  <key>StandardOutPath</key><string>$WT_DIR/launchd.$SLUG.log</string>
  <key>StandardErrorPath</key><string>$WT_DIR/launchd.$SLUG.log</string>
</dict></plist>
PLIST_EOF
      PLIST_CHANGED=1
      if [ -f "$PLIST" ] && cmp -s "$PLIST_TMP" "$PLIST"; then
        rm -f "$PLIST_TMP"
        PLIST_CHANGED=0
        note "plist 已是最新（指向 ${WATCH_BIN}）：$PLIST"
      else
        mv "$PLIST_TMP" "$PLIST"
        ok "已写 plist（指向 ${WATCH_BIN}）：$PLIST"
      fi
      if [ "$EFFECTIVE_START" -eq 1 ]; then
        if [ "$PLIST_CHANGED" -eq 0 ] && [ "$SYNC_EXISTING" -eq 1 ]; then
          launchctl bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true
          if launchctl bootstrap "gui/$(id -u)" "$PLIST" 2>/dev/null; then
            ok "已重启 launchd watcher：$LABEL"
          else
            note "launchctl 重启失败；手工：launchctl bootout gui/$(id -u)/$LABEL && launchctl bootstrap gui/$(id -u) $PLIST"
          fi
        elif [ "$PLIST_CHANGED" -eq 0 ]; then
          note "plist 未变，保持现有 launchd 任务：$LABEL"
        else
          launchctl bootout "gui/$(id -u)/$LABEL" >/dev/null 2>&1 || true
          if launchctl bootstrap "gui/$(id -u)" "$PLIST" 2>/dev/null; then
            ok "已 launchctl bootstrap：$LABEL"
          else
            note "launchctl bootstrap 失败（可能权限/已有任务）；手工：launchctl bootstrap gui/$(id -u) $PLIST"
          fi
        fi
      else
        note "plist 处理完成 ${PLIST}（--no-start：未 bootstrap）"
      fi
    fi
  fi
fi

say "完成"
[ "$DRY_RUN" -eq 1 ] && note "以上为 dry-run，未做任何改动"
exit 0
