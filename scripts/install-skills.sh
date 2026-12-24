#!/usr/bin/env bash
# 把仓库自带的方法技能（shared/skills/<id>/）安装到全局技能目录，供 Bot 按 ID 加载。
#
# 安装的技能：grilling / to-spec / to-tickets
# 目标目录：${AGENTS_SKILLS:-$HOME/.agents/skills}/<id>/
#
# 规则（与 init-project 的「已存在不覆盖」一致）：
#   - 目标不存在：复制；
#   - 目标已存在且内容一致：跳过；
#   - 目标已存在但内容不同：跳过并提示（加 --force 才覆盖）。
#
# 用法：
#   ./scripts/install-skills.sh              # 安装
#   ./scripts/install-skills.sh --dry-run    # 只看会做什么
#   ./scripts/install-skills.sh --check      # 只检查缺失/不一致（不一致退出 1）
#   ./scripts/install-skills.sh --force      # 覆盖已存在但内容不同的技能
#
# 环境变量：
#   AGENTS_SKILLS   目标目录，默认 ~/.agents/skills
#
# 退出码：0 成功；1 有缺失/不一致（--check）或复制失败；2 用法错误。
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC_ROOT="$REPO_ROOT/shared/skills"
DEST_ROOT="${AGENTS_SKILLS:-$HOME/.agents/skills}"
SKILLS="grilling to-spec to-tickets"

DRY_RUN=0
CHECK=0
FORCE=0

usage() {
  sed -n '2,24p' "$0" | sed 's/^# \{0,1\}//'
}

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --check) CHECK=1 ;;
    --force) FORCE=1 ;;
    -h|--help) usage; exit 0 ;;
    *) echo "未知参数：$1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

if [ "$DRY_RUN" -eq 1 ] && [ "$CHECK" -eq 1 ]; then
  echo "--dry-run 和 --check 不能同时用" >&2
  exit 2
fi

missing=0
differ=0
installed=0
unchanged=0
skipped=0

for id in $SKILLS; do
  src="$SRC_ROOT/$id"
  dest="$DEST_ROOT/$id"
  if [ ! -f "$src/SKILL.md" ]; then
    echo "✗ $id: 仓库里没有 shared/skills/$id/SKILL.md" >&2
    missing=$((missing + 1))
    continue
  fi
  if [ -f "$dest/SKILL.md" ] && diff -rq "$src" "$dest" >/dev/null 2>&1; then
    echo "· $id: 已一致（${dest}）"
    unchanged=$((unchanged + 1))
    continue
  fi
  if [ -e "$dest" ]; then
    if [ "$CHECK" -eq 1 ]; then
      echo "≠ $id: 目标已存在但内容与仓库不同（${dest}）"
      differ=$((differ + 1))
    elif [ "$FORCE" -eq 1 ]; then
      if [ "$DRY_RUN" -eq 1 ]; then
        echo "→ $id: 会覆盖 $dest"
      else
        rm -rf "$dest"
        mkdir -p "$DEST_ROOT"
        cp -R "$src" "$dest"
        echo "✓ $id: 已覆盖 $dest"
      fi
      installed=$((installed + 1))
    else
      echo "! $id: 目标已存在且内容不同，保留现有版本（加 --force 覆盖）：$dest"
      skipped=$((skipped + 1))
    fi
    continue
  fi
  if [ "$CHECK" -eq 1 ]; then
    echo "✗ $id: 未安装（${dest}）"
    missing=$((missing + 1))
  elif [ "$DRY_RUN" -eq 1 ]; then
    echo "→ $id: 会安装到 $dest"
    installed=$((installed + 1))
  else
    mkdir -p "$DEST_ROOT"
    cp -R "$src" "$dest"
    echo "✓ $id: 已安装 $dest"
    installed=$((installed + 1))
  fi
done

if [ "$CHECK" -eq 1 ]; then
  if [ "$missing" -gt 0 ] || [ "$differ" -gt 0 ]; then
    echo "技能检查未通过：缺失 ${missing}，不一致 ${differ}" >&2
    exit 1
  fi
  echo "技能检查通过：${unchanged} 个已就位"
  exit 0
fi

echo "完成：安装/更新 ${installed}，已一致 ${unchanged}，跳过 ${skipped}"
exit 0
