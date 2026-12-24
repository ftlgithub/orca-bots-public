#!/usr/bin/env bash
# 安装前体检：检查本机是否具备跑这套 Bot 家族的条件，逐项输出 PASS / WARN / FAIL 与修复命令。
#
# 用法：
#   ./scripts/preflight.sh
#
# 检查项：
#   1. 平台与 Orca：macOS、orca CLI、`orca status` runtimeState=ready、`orca bot list`
#   2. 基础工具：git / python3 / jq（必需）；gh / glab / node（按后端可选）
#   3. 代码托管登录：gh auth status（GitHub 后端）、glab auth status（GitLab 后端）
#   4. 模型配置：scripts/model-config.env 是否就位、是否仍是作者示例 provider
#   5. 方法技能：shared/skills 的 grilling / to-spec / to-tickets 是否已安装到 ~/.agents/skills
#   6. 运行时与 Bot：~/.orca/bin 工具、五个常驻 Bot 目录、项目注册表、watcher/portfolio 目录
#
# 环境变量：
#   ORCA_CMD             orca CLI 路径，默认 orca
#   ORCA_BIN_DIR         默认 ~/.orca/bin
#   ORCA_BOTS_DIR        默认 ~/.orca/bots
#   ORCA_BOT_PROJECTS    项目注册表，默认 ~/.orca/bot-projects.md
#   ORCA_TICKET_WATCH_DIR 默认 ~/.orca/ticket-watch
#   ORCA_PORTFOLIO_DIR   默认 ~/.orca/portfolio
#   AGENTS_SKILLS        技能安装目录，默认 ~/.agents/skills
#   MODEL_CONFIG         模型单一源，默认 <repo>/scripts/model-config.env
#
# 退出码：0 无 FAIL（可有 WARN）；1 有 FAIL；2 用法错误。
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ORCA_CMD="${ORCA_CMD:-orca}"
BIN_DIR="${ORCA_BIN_DIR:-$HOME/.orca/bin}"
BOTS_DIR="${ORCA_BOTS_DIR:-$HOME/.orca/bots}"
REGISTRY="${ORCA_BOT_PROJECTS:-$HOME/.orca/bot-projects.md}"
WT_DIR="${ORCA_TICKET_WATCH_DIR:-$HOME/.orca/ticket-watch}"
PORTFOLIO_DIR="${ORCA_PORTFOLIO_DIR:-$HOME/.orca/portfolio}"
SKILLS_DIR="${AGENTS_SKILLS:-$HOME/.agents/skills}"
MODEL_CONFIG="${MODEL_CONFIG:-$REPO_ROOT/scripts/model-config.env}"

case "${1:-}" in
  -h|--help) sed -n '2,25p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
  "") ;;
  *) echo "未知参数：$1" >&2; exit 2 ;;
esac

pass=0 warn=0 fail=0
P() { pass=$((pass + 1)); printf '  \033[32mPASS\033[0m %s\n' "$*"; }
W() { warn=$((warn + 1)); printf '  \033[33mWARN\033[0m %s\n' "$*"; }
F() { fail=$((fail + 1)); printf '  \033[31mFAIL\033[0m %s\n' "$*"; }
sec() { printf '\n\033[1m%s\033[0m\n' "$*"; }
hint() { printf '       修复：%s\n' "$*"; }

# ---- 1. 平台与 Orca ---------------------------------------------------------
sec '1/6 平台与 Orca'
os="$(uname -s 2>/dev/null || echo unknown)"
if [ "$os" = Darwin ]; then
  P "macOS（Orca 是 macOS 桌面端）"
else
  W "当前平台是 ${os}：Orca 桌面端仅 macOS；非 macOS 只能跑脚本自测，不能建 Bot / automation"
fi

if command -v "$ORCA_CMD" >/dev/null 2>&1; then
  P "orca CLI：$(command -v "$ORCA_CMD")"
  status_out="$("$ORCA_CMD" status 2>&1 || true)"
  if printf '%s\n' "$status_out" | grep -q 'runtimeState:[[:space:]]*ready'; then
    P 'orca status: runtimeState=ready'
  else
    F 'orca status 未就绪（runtimeState 不是 ready）'
    hint '启动 Orca 桌面端，等状态变成 ready 后重跑'
  fi
  if "$ORCA_CMD" bot list --json >/dev/null 2>&1; then
    P 'orca bot list --json 可读'
  else
    W 'orca bot list --json 失败（Bot 还没创建？bootstrap.sh 会引导创建）'
  fi
else
  F "找不到 orca CLI（${ORCA_CMD}）"
  hint '安装 Orca 桌面端并把它的 CLI 加入 PATH（见 README）'
fi

# ---- 2. 基础工具 ------------------------------------------------------------
sec '2/6 基础工具'
for c in git python3 jq; do
  if command -v "$c" >/dev/null 2>&1; then
    P "${c}：$(command -v "$c")"
  else
    case "$c" in
      jq) F "缺 jq（chief-precheck.sh / ticket-brief.sh 需要）"; hint 'brew install jq（macOS）或系统包管理器安装' ;;
      *)  F "缺 $c"; hint "安装 $c 后重跑" ;;
    esac
  fi
done
for c in gh glab node; do
  if command -v "$c" >/dev/null 2>&1; then
    P "${c}（可选）：$(command -v "$c")"
  else
    W "未安装 ${c}（可选：GitHub 后端需要 gh，GitLab 后端需要 glab；node 仅可选插件 CLI 需要）"
  fi
done

# ---- 3. 托管平台登录 --------------------------------------------------------
sec '3/6 代码托管登录（按用到的后端）'
if command -v gh >/dev/null 2>&1; then
  if gh auth status >/dev/null 2>&1; then
    P 'gh auth status 已登录'
  else
    W 'gh 未登录（用 GitHub 后端时需要）'
    hint 'gh auth login'
  fi
else
  W 'skipped gh（未安装）'
fi
if command -v glab >/dev/null 2>&1; then
  if glab auth status >/dev/null 2>&1; then
    P 'glab auth status 已登录'
  else
    W 'glab 未登录（用 GitLab 后端时需要）'
    hint 'glab auth login --hostname <你的 GitLab 主机>'
  fi
else
  W 'skipped glab（未安装）'
fi

# ---- 4. 模型配置 ------------------------------------------------------------
sec '4/6 模型配置'
if [ -f "$MODEL_CONFIG" ]; then
  P "模型单一源：$MODEL_CONFIG"
  model_load=1
  # shellcheck disable=SC1090
  . "$MODEL_CONFIG" 2>/dev/null || model_load=0
  if [ "$model_load" -eq 1 ] && [ -n "${WORKER_MODEL:-}" ] && [ -n "${REVIEW_BOT_MODEL:-}" ] && [ -n "${SPEC_SCAN_MODEL:-}" ]; then
    P "模型变量可加载（WORKER_MODEL=${WORKER_MODEL}）"
  else
    F 'model-config.env 无法 source 或缺少 WORKER_MODEL / REVIEW_BOT_MODEL / SPEC_SCAN_MODEL'
    hint '检查语法：bash -n scripts/model-config.env，并对照注释补齐变量'
  fi
  if grep -qE '^(MODEL_DEEPSEEK_FLASH|MODEL_HY4_FLASH|MODEL_SPEC_FLASH|MODEL_ARCHITECT|MODEL_DESIGN)=.*(open-design/|opencode-go/)' "$MODEL_CONFIG"; then
    W 'model-config.env 里仍是作者示例 provider（open-design/* / opencode-go/*）'
    hint '改成你自己账号下真实可用的 provider/model id（见 README「模型与 provider」），再跑 runtime-health.sh --check'
  else
    P 'provider 前缀已不是作者示例'
  fi
else
  F "找不到模型配置：$MODEL_CONFIG"
  hint '确认从仓库根运行本脚本；不要删 scripts/model-config.env'
fi

# ---- 5. 方法技能 ------------------------------------------------------------
sec '5/6 方法技能（grilling / to-spec / to-tickets）'
if AGENTS_SKILLS="$SKILLS_DIR" bash "$REPO_ROOT/scripts/install-skills.sh" --check >/dev/null 2>&1; then
  P "shared/skills 的 3 个方法技能已安装到 $SKILLS_DIR"
else
  W "方法技能未安装或不一致（${SKILLS_DIR}）"
  hint './scripts/install-skills.sh（bootstrap.sh 也会自动调用）'
fi

# ---- 6. 运行时与 Bot --------------------------------------------------------
sec '6/6 运行时与 Bot'
missing_tools=""
for t in scan-claim.sh runtime-health.sh ticket-watch.sh stall-watch.sh dev-precheck.sh chief-precheck.sh predicates.sh effective.sh; do
  [ -f "$BIN_DIR/$t" ] || missing_tools="$missing_tools $t"
done
if [ -z "$missing_tools" ]; then
  P "运行时工具已安装：$BIN_DIR"
else
  W "运行时工具缺失：${missing_tools}（${BIN_DIR}）"
  hint './scripts/sync-runtime.sh'
fi

missing_bots=""
for b in spec-butler dev-butler review-butler qa-butler merge-butler; do
  [ -f "$BOTS_DIR/$b/SOUL.md" ] || missing_bots="$missing_bots $b"
done
if [ -z "$missing_bots" ]; then
  P "五个常驻 Bot 目录就位：$BOTS_DIR"
else
  W "五个常驻 Bot 缺：$missing_bots"
  hint 'orca bot create（bootstrap.sh 会给出引导；Bot 提议需在 Orca chat 里确认）'
fi
for b in architect-butler chief-butler design-butler; do
  [ -f "$BOTS_DIR/$b/SOUL.md" ] || W "按需 Bot $b 未创建（可选；chief-butler 用于 chief automation / 值守）"
done

if [ -f "$REGISTRY" ]; then
  P "项目注册表存在：$REGISTRY"
else
  W "项目注册表不存在：$REGISTRY"
  hint './scripts/init-project.sh <slug> <项目绝对路径>（或先跑 bootstrap.sh）'
fi
[ -d "$WT_DIR" ] || W "watcher 配置目录不存在：${WT_DIR}（首次 init-project 时会创建）"
[ -d "$PORTFOLIO_DIR" ] || W "portfolio 目录不存在：${PORTFOLIO_DIR}（init-global.sh 会创建）"

# ---- 汇总 --------------------------------------------------------------------
printf '\n\033[1m结果：PASS %d，WARN %d，FAIL %d\033[0m\n' "$pass" "$warn" "$fail"
if [ "$fail" -gt 0 ]; then
  echo '有 FAIL 项：先按上面的修复命令处理，再重跑 ./scripts/preflight.sh。'
  exit 1
fi
if [ "$warn" -gt 0 ]; then
  echo '没有阻塞项；WARN 项按需处理（首次安装可继续 ./scripts/bootstrap.sh）。'
else
  echo '全部通过。'
fi
exit 0
