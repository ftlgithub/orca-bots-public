#!/usr/bin/env bash
# 把本仓库的 SOUL（含 phases/、refs/、scripts/ 子目录）、shared/ 和运行小工具同步到本机 Orca 的运行时目录。
#
# 五个常驻 Bot 必须存在；architect-butler 是按需 Bot，本机未创建时只提示、不算失败。
#
# 用法：
#   ./scripts/sync-runtime.sh                 # 同步五个常驻 Bot + 按需 Bot（若已创建）
#   ./scripts/sync-runtime.sh --dry-run       # 只看会改什么
#   ./scripts/sync-runtime.sh --check         # 只检查是否一致（不一致退出 1）
#   ./scripts/sync-runtime.sh --bot dev-butler
#   ./scripts/sync-runtime.sh --project /abs/path/to/project
#                                             # 额外把 handoff.md 复制到项目的 docs/agents/
#
# 环境变量：
#   ORCA_BOTS_DIR   默认 ~/.orca/bots
#   ORCA_BIN_DIR    默认 ~/.orca/bin（运行时工具清单装到这里，含读取器 / 启动器 /
#                   health / rollback；清单见 RUNTIME_TOOLS，新增运行时脚本只改那里）
set -euo pipefail

REPO_ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
BOTS_DIR="${ORCA_BOTS_DIR:-$HOME/.orca/bots}"
ALL_BOTS="spec-butler dev-butler review-butler qa-butler merge-butler"
OPTIONAL_BOTS="architect-butler chief-butler design-butler"

# 运行时工具清单（唯一一份）：读取器、启动器、health、rollback 与既有小工具。
# sync-runtime 只按这张表安装；新增运行时脚本改这里，--check 缺文件即失败。
RUNTIME_TOOLS="scan-claim.sh scan-claim-lock.sh scan-claim-effective.sh scan-claim-claim.sh scan-claim-json.py predicates.sh model-config.env report-classify.sh review-gate.sh qa-tier.sh review-tier.sh dev-precheck.sh chief-precheck.sh ticket-brief.sh effective.sh runtime-health.sh runtime-rollback.sh notify.sh zombie-reap.sh shadow-watch.sh ticket-watch.sh stall-watch.sh stall-notify.sh post-merge-followup.sh pipeline share-bots.py"

is_optional() {
  case " $OPTIONAL_BOTS " in
    *" $1 "*) return 0 ;;
    *) return 1 ;;
  esac
}

DRY_RUN=0
CHECK=0
PROJECT=""
SELECTED=""

usage() {
  awk 'NR > 1 && /^set -euo pipefail/ { exit } NR > 1 { sub(/^# ?/, ""); print }' "$0"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --check) CHECK=1 ;;
    --bot)
      [ $# -ge 2 ] || { echo "--bot 需要参数" >&2; exit 2; }
      SELECTED="$SELECTED $2"
      shift
      ;;
    --project)
      [ $# -ge 2 ] || { echo "--project 需要路径" >&2; exit 2; }
      PROJECT="$2"
      shift
      ;;
    -h|--help) usage; exit 0 ;;
    *) echo "未知参数：$1" >&2; usage >&2; exit 2 ;;
  esac
  shift
done

if [ -n "$SELECTED" ]; then
  BOTS="$SELECTED"
else
  BOTS="$ALL_BOTS $OPTIONAL_BOTS"
fi

if [ "$DRY_RUN" -eq 1 ] && [ "$CHECK" -eq 1 ]; then
  echo "--dry-run 和 --check 不能同时用" >&2
  exit 2
fi

updated=0
unchanged=0
missing=0
differ=0

# 运行版比仓库新 = 有人在运行时直接改了文件；--check / --dry-run 顺带报出差在谁那边，
# 免得下一条命令把还没回流的改动盖掉。
newer_hint() {
  local src="$1" dest="$2"
  [ -f "$dest" ] || return 0
  [ "$dest" -nt "$src" ] || return 0
  printf '（运行版较新 %s：改动应先进仓库再同步）' "$(date -r "$dest" '+%m-%d %H:%M')"
}

sync_file() {
  local src="$1" dest="$2" label="$3"
  if [ -f "$dest" ] && cmp -s "$src" "$dest"; then
    echo "· $label: 已一致"
    unchanged=$((unchanged + 1))
    return 0
  fi
  if [ "$CHECK" -eq 1 ]; then
    echo "≠ $label: 运行版与草稿不一致$(newer_hint "$src" "$dest")"
    differ=$((differ + 1))
    return 0
  fi
  if [ "$DRY_RUN" -eq 1 ]; then
    echo "→ $label: 会更新 $dest$(newer_hint "$src" "$dest")"
    updated=$((updated + 1))
    return 0
  fi
  mkdir -p "$(dirname "$dest")"
  cp "$src" "$dest"
  echo "✓ $label: 已更新 $dest"
  updated=$((updated + 1))
  return 0
}

# 同步一个目录树（phases/、refs/），逐文件比较；目录不存在就跳过。
sync_tree() {
  local srcdir="$1" destdir="$2" label="$3"
  [ -d "$srcdir" ] || return 0
  while IFS= read -r f; do
    local rel="${f#$srcdir/}"
    sync_file "$f" "$destdir/$rel" "$label/$rel"
  done < <(find "$srcdir" -type f | sort)
  return 0
}

for bot in $BOTS; do
  src="$REPO_ROOT/$bot/SOUL.md"
  dest="$BOTS_DIR/$bot/SOUL.md"

  if [ ! -f "$src" ]; then
    echo "✗ $bot: 仓库里没有 $bot/SOUL.md" >&2
    missing=$((missing + 1))
    continue
  fi

  if [ ! -d "$BOTS_DIR/$bot" ]; then
    if is_optional "$bot"; then
      echo "· $bot: 本机未创建（按需 Bot，可选）"
      continue
    fi
    echo "✗ $bot: 本机没有 ~/.orca/bots/${bot}（这个 Bot 还没创建？）" >&2
    missing=$((missing + 1))
    continue
  fi

  sync_file "$src" "$dest" "$bot/SOUL.md"
  sync_tree "$REPO_ROOT/$bot/phases" "$BOTS_DIR/$bot/phases" "$bot/phases"
  sync_tree "$REPO_ROOT/$bot/refs" "$BOTS_DIR/$bot/refs" "$bot/refs"

  # Bot 自带的可执行脚本（目前只有 merge-butler 的 merge-once/gate/verify）。
  # SOUL 按绝对路径调用它们，丢了等于 Bot 残废；cp 不会把已存在文件的权限改回来，所以补一次 +x。
  if [ -d "$REPO_ROOT/$bot/scripts" ]; then
    sync_tree "$REPO_ROOT/$bot/scripts" "$BOTS_DIR/$bot/scripts" "$bot/scripts"
    if [ "$CHECK" -eq 0 ] && [ "$DRY_RUN" -eq 0 ]; then
      find "$BOTS_DIR/$bot/scripts" -type f -name '*.sh' -exec chmod +x {} +
    fi
  fi
done

# 共享规范：把 shared/ 镜像到每个 Bot 的根目录（shared/refs/x.md → <bot>/refs/x.md），
# 这样通用规则只有一份源，五个 Bot 都读得到。
SHARED_DIR="$REPO_ROOT/shared"
if [ -d "$SHARED_DIR" ]; then
  for bot in $BOTS; do
    [ -d "$BOTS_DIR/$bot" ] || continue
    sync_tree "$SHARED_DIR" "$BOTS_DIR/$bot" "shared"
  done
fi

# 运行时小工具：装到固定位置，SOUL 和 automation 都引这一个路径。
#   predicates.sh        共享 predicate 单一源（ticket/scan-claim/dev-precheck/plan-gate）
#   model-config.env     模型配置单一源（worker/bot/automation 期望模型，item 90）
#   report-classify.sh   worker 回报分类（body status: 为准，收口前校验）
#   review-gate.sh       review 置 review-approved 前的未 resolve thread 预闸
#   qa-tier.sh           QA 分档建议 + 预算计时器（item 93；只读，不改票面 Status）
#   review-tier.sh       review 风险定级 R0/R1/R2（只读，不改票面 Status）
#   scan-claim.sh        扫描认领锁 / 卡票对账（sibling：scan-claim-lock/effective/claim.sh、scan-claim-json.py、predicates.sh）
#   dev-precheck.sh      dev 的扫描 precheck 包装（worker 闸门 + claim + claim-stale）
#   ticket-brief.sh      review/qa 的取证（票面 + PR + 可选复测）
#   effective.sh         运行时读取器（有配置读 effective，无配置走硬编码）
#   runtime-health.sh    每日健康检查
#   runtime-rollback.sh  人工触发的配置回滚
#   ticket-watch.sh      事件驱动监听器（常驻；更新后需重启进程）
#   stall-watch.sh       停滞巡检 watchdog（常驻；更新后需重启进程）
#   pipeline             启动器（定位插件仓库检出并 exec）
# 清单是 RUNTIME_TOOLS；源文件缺失算失败，--check 不会静默漏装。
BIN_DIR="${ORCA_BIN_DIR:-$HOME/.orca/bin}"
WATCHERS_STALE=""
for tool in $RUNTIME_TOOLS; do
  tool_src="$REPO_ROOT/scripts/$tool"
  tool_dest="$BIN_DIR/$tool"
  if [ ! -f "$tool_src" ]; then
    echo "✗ $tool: 仓库里没有 scripts/${tool}（安装清单要求的文件缺失）" >&2
    missing=$((missing + 1))
    continue
  fi
  if [ -f "$tool_dest" ] && cmp -s "$tool_src" "$tool_dest"; then
    if [ -x "$tool_dest" ]; then
      echo "· $tool: 已一致"
      unchanged=$((unchanged + 1))
    elif [ "$CHECK" -eq 1 ]; then
      echo "≠ $tool: 内容一致但缺少可执行位（${tool_dest}）"
      differ=$((differ + 1))
    elif [ "$DRY_RUN" -eq 1 ]; then
      echo "→ $tool: 会补可执行位 $tool_dest"
      updated=$((updated + 1))
    else
      chmod +x "$tool_dest"
      echo "✓ $tool: 已补可执行位 $tool_dest"
      updated=$((updated + 1))
    fi
  elif [ "$CHECK" -eq 1 ]; then
    echo "≠ $tool: 运行版缺失或与草稿不一致（${tool_dest}）"
    differ=$((differ + 1))
    case "$tool" in ticket-watch.sh | stall-watch.sh) WATCHERS_STALE="$WATCHERS_STALE $tool" ;; esac
  elif [ "$DRY_RUN" -eq 1 ]; then
    echo "→ $tool: 会更新 $tool_dest"
    updated=$((updated + 1))
    case "$tool" in ticket-watch.sh | stall-watch.sh) WATCHERS_STALE="$WATCHERS_STALE $tool" ;; esac
  else
    mkdir -p "$BIN_DIR"
    cp "$tool_src" "$tool_dest"
    chmod +x "$tool_dest"
    echo "✓ $tool: 已更新 $tool_dest"
    updated=$((updated + 1))
    case "$tool" in ticket-watch.sh | stall-watch.sh) WATCHERS_STALE="$WATCHERS_STALE $tool" ;; esac
  fi
done

if [ -n "$PROJECT" ]; then
  handoff_src="$REPO_ROOT/handoff.md"  handoff_dest="$PROJECT/docs/agents/handoff.md"

  if [ ! -d "$PROJECT" ]; then
    echo "✗ 项目目录不存在：$PROJECT" >&2
    missing=$((missing + 1))
  elif [ ! -f "$handoff_src" ]; then
    echo "✗ 仓库里没有 handoff.md" >&2
    missing=$((missing + 1))
  elif [ -f "$handoff_dest" ] && cmp -s "$handoff_src" "$handoff_dest"; then
    echo "· handoff.md: 已一致"
    unchanged=$((unchanged + 1))
  elif [ "$CHECK" -eq 1 ]; then
    echo "≠ handoff.md: 项目副本与草稿不一致"
    differ=$((differ + 1))
  elif [ "$DRY_RUN" -eq 1 ]; then
    echo "→ handoff.md: 会更新 $handoff_dest"
    updated=$((updated + 1))
  else
    mkdir -p "$PROJECT/docs/agents"
    cp "$handoff_src" "$handoff_dest"
    echo "✓ handoff.md: 已更新 $handoff_dest"
    updated=$((updated + 1))
  fi
fi

echo
echo "汇总：更新 ${updated}，一致 ${unchanged}，缺失 ${missing}，不一致 ${differ}"

if [ -n "$WATCHERS_STALE" ]; then
  echo "提示：常驻 watcher 进程仍在跑旧版；sync 不会自动杀进程，需确认后手动重启："
  for watcher_tool in $WATCHERS_STALE; do
    echo "  - ${watcher_tool} 有更新/不一致"
  done
  echo "  ticket-watch：逐个确认再重启（按 ~/.orca/ticket-watch/*.conf；勿直接杀未知进程）"
  echo "  stall-watch ：带 STALL_NOTIFY_CMD=\"\$HOME/.orca/bin/stall-notify.sh\" 重启，并看 stall.log 启动行"
fi

if [ "$CHECK" -eq 1 ] && { [ "$differ" -gt 0 ] || [ "$missing" -gt 0 ]; }; then
  exit 1
fi

if [ "$missing" -gt 0 ]; then
  exit 1
fi

if [ "$DRY_RUN" -eq 0 ] && [ "$CHECK" -eq 0 ] && [ "$updated" -gt 0 ]; then
  echo "提示：已在运行的 chat 可能仍缓存旧 SOUL；开新 chat 或重启 Bot 后生效。"
fi
