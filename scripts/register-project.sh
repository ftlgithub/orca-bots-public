#!/usr/bin/env bash
# 登记 / 校验 Bot 项目注册表（~/.orca/bot-projects.md）。
#
# 用法：
#   ./scripts/register-project.sh add <slug> <绝对路径> [默认分支]
#   ./scripts/register-project.sh check            # 校验注册表里所有项目
#   ./scripts/register-project.sh check <slug|路径> # 只校验一个
#   ./scripts/register-project.sh list             # 列出注册表内容
#   ./scripts/register-project.sh remove <slug>    # 删除一行
#
# 选项：
#   --dry-run            只打印结果，不写注册表、不复制文件（打印会执行的 orca repo add --path）
#   --allow-incomplete   允许缺 .scratch/、handoff.md 或 ticket.sh（只警告）
#   --strict             把警告也当失败（配合 add 使用）
#
# 环境变量：
#   ORCA_BOT_PROJECTS    默认 ~/.orca/bot-projects.md
#   ORCA_BOT_PROJECTS_TEMPLATE
#                        默认 <仓库>/templates/bot-projects.md
#   ORCA_TICKET_SH       默认 <本仓库>/scripts/ticket.sh（内置于本仓库）
#                        找不到时退回 <本仓库>/../pstack-opencode/scripts/ticket.sh
#                        add 时若项目缺 scripts/ticket.sh，会从这里复制并 chmod +x
#   ORCA_PREDICATES_SH   默认 <本仓库>/scripts/predicates.sh（共享 predicate 单一源）
#                        add 时把 predicates.sh 随 ticket.sh 复制到 <project>/scripts/
#   ORCA_CMD             默认 orca；add 写注册表成功后用它登记 Orca repo registry
#                        （orca repo list --json 按 path 跳过已存在；失败只 WARN + 手动命令）
set -euo pipefail

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
REGISTRY="${ORCA_BOT_PROJECTS:-$HOME/.orca/bot-projects.md}"
TEMPLATE="${ORCA_BOT_PROJECTS_TEMPLATE:-$REPO_ROOT/templates/bot-projects.md}"
if [ -n "${ORCA_TICKET_SH:-}" ]; then
  TICKET_SH_SRC="$ORCA_TICKET_SH"
elif [ -f "$REPO_ROOT/scripts/ticket.sh" ]; then
  TICKET_SH_SRC="$REPO_ROOT/scripts/ticket.sh"
else
  TICKET_SH_SRC="$(cd "$REPO_ROOT/.." && pwd)/pstack-opencode/scripts/ticket.sh"
fi
PREDICATES_SH_SRC="${ORCA_PREDICATES_SH:-$REPO_ROOT/scripts/predicates.sh}"
ORCA_CMD="${ORCA_CMD:-orca}"

usage() {
  awk 'NR > 1 && /^set -euo/{exit} NR > 1 {sub(/^# ?/, ""); print}' "$0"
}

cmd="${1:-}"
[ -n "$cmd" ] || { usage >&2; exit 2; }
shift

DRY_RUN=0
ALLOW_INCOMPLETE=0
STRICT=0
args=()
while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --allow-incomplete) ALLOW_INCOMPLETE=1 ;;
    --strict) STRICT=1 ;;
    -h|--help) usage; exit 0 ;;
    -*) echo "未知参数：$1" >&2; usage >&2; exit 2 ;;
    *) args+=("$1") ;;
  esac
  shift
done

errors=0
warns=0
ok()   { echo "  ✓ $*"; }
warn() { echo "  ⚠ $*"; warns=$((warns + 1)); }
err()  { echo "  ✗ $*" >&2; errors=$((errors + 1)); }

ensure_registry() {
  if [ -f "$REGISTRY" ]; then
    return
  fi
  if [ "$DRY_RUN" -eq 1 ]; then
    echo "（dry-run）注册表不存在，将按模板创建：$REGISTRY"
    return
  fi
  if [ ! -f "$TEMPLATE" ]; then
    echo "✗ 注册表不存在，模板也找不到：$TEMPLATE" >&2
    exit 1
  fi
  mkdir -p "$(dirname "$REGISTRY")"
  cp "$TEMPLATE" "$REGISTRY"
  echo "✓ 已按模板创建注册表：$REGISTRY"
}

registry_rows() {
  [ -f "$REGISTRY" ] || return 0
  python3 - "$REGISTRY" <<'PY'
import re
import sys

path = sys.argv[1]
lines = open(path, encoding="utf-8").read().splitlines()
try:
    start = next(i for i, l in enumerate(lines) if l.strip() == "## 项目")
except StopIteration:
    sys.exit(0)
header = next((i for i in range(start, len(lines)) if lines[i].startswith("| slug")), None)
if header is None:
    sys.exit(0)
i = header + 2
while i < len(lines) and lines[i].startswith("|"):
    cells = [c.strip() for c in lines[i].strip().strip("|").split("|")]
    if len(cells) >= 4 and cells[0] and not cells[0].startswith("_("):
        print("\t".join(cells[:4]))
    i += 1
PY
}

registry_edit() {
  local action="$1" slug="$2" row="${3:-}"
  python3 - "$REGISTRY" "$action" "$slug" "$row" <<'PY'
import sys

path, action, slug, row = sys.argv[1:5]
lines = open(path, encoding="utf-8").read().splitlines()

try:
    start = next(i for i, l in enumerate(lines) if l.strip() == "## 项目")
except StopIteration:
    lines += ["", "## 项目", "", "| slug | path | remote | default_branch |", "|---|---|---|---|"]
    start = len(lines) - 5

header = next((i for i in range(start, len(lines)) if lines[i].startswith("| slug")), None)
if header is None:
    lines[start + 1:start + 1] = ["", "| slug | path | remote | default_branch |", "|---|---|---|---|"]
    header = start + 2

end = header + 2
while end < len(lines) and lines[end].startswith("|"):
    end += 1

rows = []
for line in lines[header + 2:end]:
    cells = [c.strip() for c in line.strip().strip("|").split("|")]
    if len(cells) >= 4 and cells[0] and not cells[0].startswith("_("):
        rows.append(cells)

if action == "remove":
    before = len(rows)
    rows = [r for r in rows if r[0] != slug]
    if len(rows) == before:
        sys.exit(3)
else:
    rows = [r for r in rows if r[0] != slug]
    rows.append([c.strip() for c in row.strip().strip("|").split("|")])

table = ["| slug | path | remote | default_branch |", "|---|---|---|---|"]
for r in rows:
    table.append("| " + " | ".join(r[:4]) + " |")

lines[header:end] = table
open(path, "w", encoding="utf-8").write("\n".join(lines) + "\n")
PY
}

install_predicates_sh() {
  local path="$1"
  local dest="$path/scripts/predicates.sh"
  local top

  if [ "${path#/}" = "$path" ]; then
    return
  fi
  top=$(git -C "$path" rev-parse --show-toplevel 2>/dev/null || true)
  if [ -z "$top" ] || [ "$(cd "$path" && pwd -P)" != "$(cd "$top" && pwd -P)" ]; then
    return
  fi
  if [ ! -f "$PREDICATES_SH_SRC" ]; then
    if [ "$ALLOW_INCOMPLETE" -eq 1 ]; then
      warn "找不到 predicates.sh 源：${PREDICATES_SH_SRC}（跳过安装）"
    else
      warn "找不到 predicates.sh 源：${PREDICATES_SH_SRC}（跳过安装）"
    fi
    return
  fi
  if [ -f "$dest" ] && cmp -s "$PREDICATES_SH_SRC" "$dest"; then
    ok "scripts/predicates.sh 已一致"
    return
  fi
  if [ "$DRY_RUN" -eq 1 ]; then
    if [ -f "$dest" ]; then
      echo "  → （dry-run）会更新 ${dest}（来源：${PREDICATES_SH_SRC}）"
    else
      echo "  → （dry-run）会复制 ${PREDICATES_SH_SRC} → $dest"
    fi
    return
  fi
  mkdir -p "$path/scripts"
  cp "${PREDICATES_SH_SRC}" "$dest"
  chmod +x "$dest"
  ok "已安装/更新 scripts/predicates.sh（来源：${PREDICATES_SH_SRC}）"
}

install_ticket_sh() {
  local path="$1"
  local dest="$path/scripts/ticket.sh"
  local top

  # 只在「绝对路径 + git 仓库根目录」上安装，避免写进子目录或相对路径。
  if [ "${path#/}" = "$path" ]; then
    return
  fi
  top=$(git -C "$path" rev-parse --show-toplevel 2>/dev/null || true)
  if [ -z "$top" ] || [ "$(cd "$path" && pwd -P)" != "$(cd "$top" && pwd -P)" ]; then
    return
  fi

  if [ -x "$dest" ]; then
    ok "scripts/ticket.sh 已存在"
    return
  fi
  if [ -f "$dest" ]; then
    if [ "$DRY_RUN" -eq 1 ]; then
      echo "  → （dry-run）会给 scripts/ticket.sh 加可执行位"
    else
      chmod +x "$dest"
      ok "已给 scripts/ticket.sh 加可执行位"
    fi
    return
  fi
  if [ ! -f "${TICKET_SH_SRC}" ]; then
    if [ "$ALLOW_INCOMPLETE" -eq 1 ]; then
      warn "找不到 ticket.sh 源：${TICKET_SH_SRC}（跳过安装）"
    else
      warn "找不到 ticket.sh 源：${TICKET_SH_SRC}（用 ORCA_TICKET_SH 指定，或加 --allow-incomplete）"
    fi
    return
  fi

  if [ "$DRY_RUN" -eq 1 ]; then
    echo "  → （dry-run）会复制 ${TICKET_SH_SRC} → $dest 并 chmod +x"
    return
  fi
  mkdir -p "$path/scripts"
  cp "${TICKET_SH_SRC}" "$dest"
  chmod +x "$dest"
  ok "已安装 scripts/ticket.sh（来源：${TICKET_SH_SRC}）"
}

ensure_orca_repo() { # <绝对路径> <dry_run:0|1>；返回 0 不阻断主流程
  local path="$1" dry="${2:-0}" abs list_out rc
  case "$path" in
    /*) abs="$path" ;;
    *) abs="$(cd "$path" 2>/dev/null && pwd -P || printf '%s' "$path")" ;;
  esac
  if [ "$dry" -eq 1 ]; then
    echo "  → （dry-run）会执行 orca repo add --path $abs"
    return 0
  fi
  if ! command -v "$ORCA_CMD" >/dev/null 2>&1; then
    echo "  WARN: 找不到 orca 命令，未登记 Orca repo registry；手工执行：orca repo add --path $abs"
    return 0
  fi
  if ! list_out="$("$ORCA_CMD" repo list --json 2>/dev/null)"; then
    echo "  WARN: orca repo list --json 失败，未登记 Orca repo registry；手工执行：orca repo add --path $abs"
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
    echo "  ✓ Orca repo 已登记，跳过：$abs"
    return 0
  else
    rc=$?
    if [ "$rc" -ne 1 ]; then
      echo "  WARN: 无法解析 orca repo list --json 输出；手工执行：orca repo add --path $abs"
      return 0
    fi
  fi
  if "$ORCA_CMD" repo add --path "$abs" >/dev/null 2>&1; then
    echo "  ✓ 已登记 Orca repo：$abs"
  else
    echo "  WARN: orca repo add 失败；手工执行：orca repo add --path $abs"
  fi
  return 0
}

validate_project() {
  local slug="$1" path="$2" remote="$3" branch="$4"
  local top actual_remote

  if [[ ! "$slug" =~ ^[a-z0-9]+(-[a-z0-9]+)*$ ]]; then
    err "slug 不合规（只允许小写字母、数字、连字符）：$slug"
  fi

  if [ ! -d "$path" ]; then
    err "目录不存在：$path"
    return
  fi
  if [ "${path#/}" = "$path" ]; then
    err "不是绝对路径：$path"
  fi

  top=$(git -C "$path" rev-parse --show-toplevel 2>/dev/null || true)
  if [ -z "$top" ]; then
    err "不是 git 仓库：$path"
    return
  fi
  if [ "$(cd "$path" && pwd -P)" != "$(cd "$top" && pwd -P)" ]; then
    err "不是仓库根目录（根目录是 ${top}）"
  else
    ok "git 仓库根目录"
  fi

  actual_remote=$(git -C "$path" remote get-url origin 2>/dev/null || true)
  if [ -z "$actual_remote" ]; then
    err "没有 origin remote"
  elif [ -n "$remote" ] && [ "$actual_remote" != "$remote" ]; then
    err "remote 不一致：注册表写 ${remote}，实际是 ${actual_remote}"
  else
    ok "origin: $actual_remote"
  fi

  if [ -n "$branch" ]; then
    if git -C "$path" rev-parse --verify --quiet "origin/$branch" >/dev/null; then
      ok "默认分支 origin/$branch 存在"
    elif git -C "$path" rev-parse --verify --quiet "$branch" >/dev/null; then
      warn "origin/${branch} 不存在，本地有 ${branch}（还没 push？）"
    else
      err "默认分支不存在：$branch"
    fi
  else
    err "缺 default_branch"
  fi

  if [ ! -d "$path/.scratch" ]; then
    if [ "$ALLOW_INCOMPLETE" -eq 1 ]; then
      warn "缺 .scratch/（Bot 扫不到票）"
    else
      err "缺 .scratch/（先建目录，或在 add 时加 --allow-incomplete）"
    fi
  elif git -C "$path" check-ignore -q .scratch 2>/dev/null; then
    err ".scratch/ 被 .gitignore 忽略，票不会进仓库"
  else
    ok ".scratch/ 存在且会被 Git 跟踪"
  fi

  if [ ! -f "$path/docs/agents/handoff.md" ]; then
    if [ "$ALLOW_INCOMPLETE" -eq 1 ]; then
      warn "缺 docs/agents/handoff.md（可跑 ./scripts/sync-runtime.sh --project ${path}）"
    else
      err "缺 docs/agents/handoff.md（先跑 ./scripts/sync-runtime.sh --project ${path}）"
    fi
  else
    ok "docs/agents/handoff.md 存在"
  fi

  if [ -x "$path/scripts/ticket.sh" ]; then
    ok "scripts/ticket.sh 可执行"
  elif [ -f "$path/scripts/ticket.sh" ]; then
    err "scripts/ticket.sh 没有可执行位（chmod +x ${path}/scripts/ticket.sh）"
  elif [ "$DRY_RUN" -eq 1 ] || [ "$ALLOW_INCOMPLETE" -eq 1 ]; then
    warn "缺 scripts/ticket.sh（Dev/Merge 会找不到）"
  else
    err "缺 scripts/ticket.sh（add 会尝试安装；或见 agent-runbook.md 3.1）"
  fi

  if [ -f "$path/scripts/predicates.sh" ]; then
    if [ -f "$PREDICATES_SH_SRC" ] && ! cmp -s "$PREDICATES_SH_SRC" "$path/scripts/predicates.sh"; then
      if [ "$ALLOW_INCOMPLETE" -eq 1 ]; then
        warn "scripts/predicates.sh 与源不一致（重跑 add 或手工同步 ${PREDICATES_SH_SRC}）"
      else
        err "scripts/predicates.sh 与源不一致（重跑 add 或手工同步 ${PREDICATES_SH_SRC}）"
      fi
    else
      ok "scripts/predicates.sh 与源一致"
    fi
  elif [ "$DRY_RUN" -eq 1 ] || [ "$ALLOW_INCOMPLETE" -eq 1 ]; then
    warn "缺 scripts/predicates.sh（ticket.sh 需要同目录 predicates.sh）"
  else
    err "缺 scripts/predicates.sh（add 会随 ticket.sh 安装）"
  fi
}

case "$cmd" in
  add)
    [ ${#args[@]} -ge 2 ] || { echo "用法：add <slug> <绝对路径> [默认分支]" >&2; exit 2; }
    slug="${args[0]}"
    path="${args[1]}"
    branch="${args[2]:-}"

    echo "登记项目：$slug"
    if [ ! -d "$path" ]; then
      err "目录不存在：$path"
      exit 1
    fi
    remote=$(git -C "$path" remote get-url origin 2>/dev/null || true)
    if [ -z "$branch" ]; then
      branch=$(git -C "$path" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null | sed 's#^origin/##')
      branch="${branch:-main}"
    fi

    install_predicates_sh "$path"
    install_ticket_sh "$path"
    validate_project "$slug" "$path" "$remote" "$branch"

    if [ "$errors" -gt 0 ] || { [ "$STRICT" -eq 1 ] && [ "$warns" -gt 0 ]; }; then
      echo
      echo "未写入注册表：$errors 个错误，$warns 个警告。" >&2
      exit 1
    fi

    row="| $slug | $path | $remote | $branch |"
    ensure_registry
    if [ "$DRY_RUN" -eq 1 ]; then
      echo
      echo "（dry-run）将写入："
      echo "$row"
      ensure_orca_repo "$path" 1
      exit 0
    fi

    status=0
    registry_edit add "$slug" "$row" || status=$?
    if [ "$status" -eq 0 ]; then
      echo
      echo "✓ 已写入 $REGISTRY"
      echo "$row"
      ensure_orca_repo "$path" 0
    else
      echo "✗ 写注册表失败（退出码 ${status}）" >&2
      exit 1
    fi
    ;;

  check)
    if [ ! -f "$REGISTRY" ]; then
      echo "✗ 注册表不存在：$REGISTRY" >&2
      exit 1
    fi
    target="${args[0]:-}"
    found=0
    while IFS=$'\t' read -r slug path remote branch; do
      [ -n "$slug" ] || continue
      if [ -n "$target" ] && [ "$target" != "$slug" ] && [ "$target" != "$path" ]; then
        continue
      fi
      found=$((found + 1))
      echo
      echo "== ${slug}（${path}）"
      validate_project "$slug" "$path" "$remote" "$branch"
    done < <(registry_rows)

    if [ "$found" -eq 0 ]; then
      if [ -n "$target" ]; then
        echo "✗ 注册表里没有：$target" >&2
      else
        echo "注册表里还没有项目（用 add 登记）。"
      fi
      exit 1
    fi
    echo
    if [ "$errors" -gt 0 ]; then
      echo "结果：$errors 个错误，$warns 个警告。" >&2
      exit 1
    fi
    echo "结果：$found 个项目通过，$warns 个警告。"
    ;;

  list)
    registry_rows | while IFS=$'\t' read -r slug path remote branch; do
      printf '%-16s %s\n' "$slug" "$path"
    done
    ;;

  remove)
    [ ${#args[@]} -ge 1 ] || { echo "用法：remove <slug>" >&2; exit 2; }
    ensure_registry
    if [ "$DRY_RUN" -eq 1 ]; then
      echo "（dry-run）将从注册表删除：${args[0]}"
      exit 0
    fi
    status=0
    registry_edit remove "${args[0]}" || status=$?
    if [ "$status" -eq 0 ]; then
      echo "✓ 已删除：${args[0]}"
    elif [ "$status" -eq 3 ]; then
      echo "注册表里没有：${args[0]}" >&2
      exit 1
    else
      echo "✗ 删除失败（退出码 ${status}）" >&2
      exit 1
    fi
    ;;

  -h|--help) usage ;;
  *) echo "未知子命令：$cmd" >&2; usage >&2; exit 2 ;;
esac
