#!/usr/bin/env bash
# 同步已登记项目：按 slug 从注册表取项目路径，调用 init-project.sh --sync。
#
# 用法：
#   ./scripts/sync-project.sh <slug> [init-project.sh 选项...]
#
# 做的事（幂等）：
#   - sync-runtime.sh --project：Bot 运行时 + 项目 docs/agents/handoff.md
#   - 覆盖同步项目 scripts/ticket.sh 与 scripts/predicates.sh（chmod +x）
#   - 更新已有每项目 automation 的 prompt / model / precheck（缺的补建）
#   - 刷新 ~/.orca/ticket-watch/<slug>.conf，并重启运行中的 watcher
#
# 不做的事：不提交项目仓库改动；不新建未登记项目（用 init-project.sh）。
#
# 环境变量同 init-project.sh / register-project.sh：
#   ORCA_BOT_PROJECTS      默认 ~/.orca/bot-projects.md
#   INIT_PROJECT           init-project.sh 路径，默认 <本仓库>/scripts/init-project.sh
set -euo pipefail

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
REGISTRY="${ORCA_BOT_PROJECTS:-$HOME/.orca/bot-projects.md}"
INIT_PROJECT="${INIT_PROJECT:-$REPO_ROOT/scripts/init-project.sh}"

usage() {
  awk 'NR > 1 && /^set -euo pipefail/ { exit } NR > 1 { sub(/^# ?/, ""); print }' "$0"
}

case "${1:-}" in
  -h|--help) usage; exit 0 ;;
esac

SLUG="${1:-}"
[ -n "$SLUG" ] || { usage >&2; exit 2; }
shift
[[ "$SLUG" =~ ^[a-z0-9]+(-[a-z0-9]+)*$ ]] || { echo "sync-project.sh: slug 不合规：$SLUG" >&2; exit 2; }

if [ ! -f "$REGISTRY" ]; then
  echo "sync-project.sh: 注册表不存在：${REGISTRY}（新项目先跑 init-project.sh）" >&2
  exit 1
fi

ROW="$(awk -F'|' -v s="$SLUG" '
  /^## / { inproj = ($0 ~ /^## 项目/) ; next }
  inproj && /^\|/ {
    slug=$2; path=$3; br=$5;
    gsub(/^ +| +$/, "", slug); gsub(/^ +| +$/, "", path); gsub(/^ +| +$/, "", br);
    if (slug == s) { print path "\t" br; exit }
  }' "$REGISTRY")"
PROJECT="${ROW%%$'\t'*}"
BRANCH=""
case "$ROW" in
  *$'\t'*) BRANCH="${ROW#*$'\t'}" ;;
esac

if [ -z "$PROJECT" ]; then
  echo "sync-project.sh: slug 未在注册表登记：${SLUG}（新项目先跑 init-project.sh）" >&2
  exit 1
fi

# 非 main 默认分支防呆：注册表 default_branch 与本地 origin/HEAD 不一致时明确告警 + 修复指引。
ORIGIN_HEAD_BRANCH="$(git -C "$PROJECT" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null | sed 's#^origin/##' || true)"
if [ -n "$BRANCH" ] && [ -n "$ORIGIN_HEAD_BRANCH" ] && [ "$BRANCH" != "$ORIGIN_HEAD_BRANCH" ]; then
  echo "WARN: sync-project: 注册表 default_branch=${BRANCH} 与本地 origin/HEAD=${ORIGIN_HEAD_BRANCH} 不一致；watcher conf 会写 default_branch=${BRANCH}（ticket-watch 优先读 conf），ticket.sh/effective.sh 优先读注册表 default_branch，本地 origin/HEAD 仅作兜底/对齐提示。"
  echo "WARN: 修复（保留远端默认 ${ORIGIN_HEAD_BRANCH}）：git -C $PROJECT remote set-head origin ${BRANCH}（不要用 -a，会按远端默认重置回来）；或把远端默认分支设为 ${BRANCH} 后 git -C $PROJECT remote set-head origin -a"
  echo "WARN: 非 --dry-run 时 init-project --sync 会自动把本地 origin/HEAD 对齐到 origin/${BRANCH}（仅本地、不改远端默认）。"
fi

[ -x "$INIT_PROJECT" ] || { echo "sync-project.sh: 找不到 init-project.sh：$INIT_PROJECT" >&2; exit 1; }
if [ -n "$BRANCH" ]; then
  exec "$INIT_PROJECT" "$SLUG" "$PROJECT" "$BRANCH" --sync "$@"
else
  exec "$INIT_PROJECT" "$SLUG" "$PROJECT" --sync "$@"
fi
