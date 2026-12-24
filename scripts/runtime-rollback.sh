#!/usr/bin/env bash
# runtime-effective 行为回滚：把选定的那次 pipeline.yaml 提交 revert 并 push。
#
# 回滚是破坏性操作，只由人触发。脚本只做选定提交的 revert，不自动选择「该不该
# 回滚」；默认选 origin/<默认分支> 上最后一次改 pipeline.yaml 的提交，也可以用
# --commit <sha> 明确指定。选定后先检查，再 revert、push、写 switch-log：
#   - switch-log 记录回滚原因、时间、当时的 source_hash
#   - 列出该配置提交之后推进过的票（窗口内的 git 提交）
#   - 列出当前带 `Review: skipped` 的票（review-off 窗口跳过评审的清单）
# 已推进的票保持结果，不回补 review；是否补审由 owner 另行决定。
#
# 用法：
#   runtime-rollback.sh <project> [--commit <sha>] [--reason <text>]
#                      [--branch <name>] [--no-push] [--dry-run]
#
# 检查（任一不满足即退出 1，不 revert）：
#   - 项目是 git 仓库，默认分支可派生（origin/HEAD → ls-remote → 当前分支）
#   - checkout 在默认分支，HEAD == origin/<默认分支>
#   - tracked 工作树干净（switch-log 自身除外）
#   - 没有 Bot 持活跃工作锁
#   - 选定的提交改过 pipeline.yaml 且是目标 ref 的祖先
#
# 环境变量：
#   SCAN_CLAIM_DIR           锁目录，默认 ~/.orca/scan-locks
#   SCAN_CLAIM_TTL_SECONDS   锁 TTL 秒数，默认 720
#
# 退出码：0 成功（或 --dry-run 预览）；1 检查 / revert / push 失败；2 用法错误。
set -euo pipefail

usage() {
  sed -n '2,29p' "$0" | sed 's/^# \{0,1\}//'
  exit 2
}

PROJECT_ARG=""
COMMIT=""
REASON=""
BRANCH=""
DO_PUSH=1
DRY_RUN=0
while [ $# -gt 0 ]; do
  case "$1" in
    --commit)
      [ $# -ge 2 ] && [ -n "${2:-}" ] || { echo "--commit 需要一个非空值" >&2; exit 2; }
      COMMIT="$2"; shift ;;
    --reason)
      [ $# -ge 2 ] && [ -n "${2:-}" ] || { echo "--reason 需要一个非空值" >&2; exit 2; }
      REASON="$2"; shift ;;
    --branch)
      [ $# -ge 2 ] && [ -n "${2:-}" ] || { echo "--branch 需要一个非空值" >&2; exit 2; }
      BRANCH="$2"; shift ;;
    --no-push) DO_PUSH=0 ;;
    --dry-run) DRY_RUN=1 ;;
    -h | --help) usage ;;
    -*) echo "未知参数：$1" >&2; exit 2 ;;
    *)
      [ -z "$PROJECT_ARG" ] || { echo "只能给一个项目路径" >&2; exit 2; }
      PROJECT_ARG="$1" ;;
  esac
  shift
done

[ -n "$PROJECT_ARG" ] || { echo "用法：runtime-rollback.sh <project> [--commit <sha>] ..." >&2; exit 2; }
[ -d "$PROJECT_ARG" ] || { echo "项目目录不存在：$PROJECT_ARG" >&2; exit 2; }
PROJECT="$(cd "$PROJECT_ARG" && pwd -P)"

die() {
  printf 'runtime-rollback: %s\n' "$1" >&2
  exit 1
}

git -C "$PROJECT" rev-parse --git-dir >/dev/null 2>&1 || die "不是 git 仓库：$PROJECT"

TTL="${SCAN_CLAIM_TTL_SECONDS:-720}"
ROOT="${SCAN_CLAIM_DIR:-$HOME/.orca/scan-locks}"
KEY="$(basename "$PROJECT")-$(printf '%s' "$PROJECT" | cksum | awk '{print $1}')"
NOW="$(date +%s)"

# ---- 默认分支 --------------------------------------------------------------
if [ -z "$BRANCH" ]; then
  BRANCH="$(git -C "$PROJECT" symbolic-ref --quiet refs/remotes/origin/HEAD 2>/dev/null || true)"
  BRANCH="${BRANCH#refs/remotes/origin/}"
fi
if [ -z "$BRANCH" ]; then
  BRANCH="$(git -C "$PROJECT" ls-remote --symref origin HEAD 2>/dev/null |
    sed -n 's#^ref:[[:space:]]*refs/heads/\([^[:space:]]*\).*#\1#p' | head -n 1 || true)"
fi
if [ -z "$BRANCH" ]; then
  BRANCH="$(git -C "$PROJECT" symbolic-ref --quiet --short HEAD 2>/dev/null || true)"
fi
[ -n "$BRANCH" ] || die "无法派生默认分支；用 --branch <name> 指定"

ORIGIN_REF="refs/remotes/origin/$BRANCH"
TARGET_REF="$ORIGIN_REF"
if ! git -C "$PROJECT" rev-parse --verify --quiet "$TARGET_REF" >/dev/null 2>&1; then
  TARGET_REF="HEAD"
fi

CURRENT_BRANCH="$(git -C "$PROJECT" symbolic-ref --quiet --short HEAD 2>/dev/null || true)"
[ "$CURRENT_BRANCH" = "$BRANCH" ] ||
  die "checkout 不在默认分支：当前 ${CURRENT_BRANCH:-detached}，默认 $BRANCH"

HEAD_SHA="$(git -C "$PROJECT" rev-parse --verify --quiet 'HEAD^{commit}')"
if git -C "$PROJECT" rev-parse --verify --quiet "$ORIGIN_REF" >/dev/null 2>&1; then
  REF_SHA="$(git -C "$PROJECT" rev-parse --verify --quiet "$ORIGIN_REF^{commit}")"
  [ "$HEAD_SHA" = "$REF_SHA" ] ||
    die "本地 HEAD（${HEAD_SHA:0:12}）与 origin/${BRANCH}（${REF_SHA:0:12}）不一致，先同步再回滚"
fi

DIRTY="$(git -C "$PROJECT" status --porcelain --untracked-files=no 2>/dev/null |
  grep -vF '.scratch/runtime-effective/switch-log.md' || true)"
[ -z "$DIRTY" ] || die "工作树有未提交改动，先处理再回滚：
$DIRTY"

# ---- 没有 Bot 持活跃锁 ------------------------------------------------------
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

HELD=""
shopt -s nullglob
for lock in "$ROOT/$KEY"/*.lock; do
  [ -d "$lock" ] || continue
  # 超龄不代表没人：session 长跑不续租时，查它是否还活着。
  if [ "$(lock_age "$lock")" -lt "$TTL" ] || session_alive "$lock"; then
    HELD="${HELD}${HELD:+,}$(basename "$lock" .lock)"
  fi
done
shopt -u nullglob
[ -z "$HELD" ] || die "有 Bot 正持活跃锁（${HELD}），等它收工再回滚"

# ---- 选定配置提交 ----------------------------------------------------------
if [ -z "$COMMIT" ]; then
  COMMIT="$(git -C "$PROJECT" log -1 --format=%H "$TARGET_REF" -- pipeline.yaml 2>/dev/null || true)"
fi
[ -n "$COMMIT" ] || die "找不到改过 pipeline.yaml 的配置提交；用 --commit <sha> 指定"
git -C "$PROJECT" cat-file -e "$COMMIT^{commit}" 2>/dev/null ||
  die "提交不存在：$COMMIT"
git -C "$PROJECT" merge-base --is-ancestor "$COMMIT" "$TARGET_REF" 2>/dev/null ||
  die "提交 $COMMIT 不在 $TARGET_REF 上，拒绝 revert"
if ! git -C "$PROJECT" diff-tree --root --no-commit-id --name-only -r "$COMMIT" |
  grep -qx 'pipeline.yaml'; then
  die "提交 $COMMIT 没有改 pipeline.yaml，不是配置提交（只做选定配置提交的 revert）"
fi
COMMIT_SUBJECT="$(git -C "$PROJECT" log -1 --format=%s "$COMMIT")"

# ---- 窗口内推进的票 + Review: skipped 清单 ---------------------------------
ticket_id() {
  local id num
  id="$(basename "$1" .md)"
  num="$(printf '%s' "$id" | sed -n 's/^\([0-9][0-9]*\).*/\1/p')"
  printf '%s\n' "${num:-$id}"
}

ADVANCED="$(git -C "$PROJECT" diff --name-only "$COMMIT"..HEAD -- '.scratch' 2>/dev/null |
  sed -n 's#.*/issues/\([0-9][0-9]*\).*\.md$#\1#p' | sort -u | tr '\n' ',' | sed 's/,$//')"

SKIPPED=""
shopt -s nullglob
for ticket in "$PROJECT"/.scratch/*/issues/*.md; do
  if grep -q 'Review: skipped' "$ticket" 2>/dev/null; then
    SKIPPED="${SKIPPED}${SKIPPED:+,}$(ticket_id "$ticket")"
  fi
done
shopt -u nullglob

# 当时的 source_hash：revert 之前 origin/默认分支 上的 pipeline.yaml。
SOURCE_HASH="-"
if git -C "$PROJECT" cat-file -e "$TARGET_REF:pipeline.yaml" 2>/dev/null &&
  command -v python3 >/dev/null 2>&1; then
  SOURCE_HASH="$(git -C "$PROJECT" show "$TARGET_REF:pipeline.yaml" | python3 -c '
import hashlib
import sys
text = sys.stdin.buffer.read().decode("utf-8", "replace")
if text.startswith("\ufeff"):
    text = text[1:]
text = text.replace("\r\n", "\n").rstrip("\n") + "\n"
print("sha256:" + hashlib.sha256(text.encode("utf-8")).hexdigest())
')"
fi

if [ "$DRY_RUN" -eq 1 ]; then
  printf 'runtime-rollback (dry-run): %s\n' "$PROJECT"
  printf '  branch:    %s\n' "$BRANCH"
  printf '  selected:  %s %s\n' "$COMMIT" "$COMMIT_SUBJECT"
  printf '  advanced:  %s\n' "${ADVANCED:-（无）}"
  printf '  skipped:   %s\n' "${SKIPPED:-（无）}"
  printf '  source:    %s\n' "$SOURCE_HASH"
  exit 0
fi

sanitize() { printf '%s' "$1" | tr '|' '/'; }

append_switch_log() { # commit hash result detail
  local path="$PROJECT/.scratch/runtime-effective/switch-log.md"
  local ts row header prefix=""
  ts="$(date '+%Y-%m-%dT%H:%M:%S%z')"
  header='# runtime-effective switch-log

| 时间 | 动作 | commit | source_hash | 结果 | 详情 |
|---|---|---|---|---|---|'
  row="| $ts | rollback | $1 | $2 | $3 | $(sanitize "$4") |"
  mkdir -p "$(dirname "$path")" || return 1
  if [ -s "$path" ]; then
    [ "$(tail -c 1 "$path" | od -An -t x1 | tr -d ' \n')" = "0a" ] || prefix=$'\n'
    printf '%s%s\n' "$prefix" "$row" >>"$path" || return 1
  else
    printf '%s\n%s\n' "$header" "$row" >"$path" || return 1
  fi
  return 0
}

# ---- revert -----------------------------------------------------------------
if ! git -C "$PROJECT" revert --no-edit "$COMMIT"; then
  git -C "$PROJECT" revert --abort 2>/dev/null || true
  die "revert 失败（可能冲突）：${COMMIT}；已尝试 abort，手工确认后重跑"
fi
REVERT_COMMIT="$(git -C "$PROJECT" rev-parse --verify --quiet HEAD)"

DETAIL="reverted=$COMMIT branch=$BRANCH advanced=${ADVANCED:-none} review-skipped=${SKIPPED:-none} reason=${REASON:-（未填）} pushed=${DO_PUSH}"

# ---- push -------------------------------------------------------------------
if [ "$DO_PUSH" -eq 1 ]; then
  if ! git -C "$PROJECT" push origin "HEAD:$BRANCH" >/dev/null; then
    append_switch_log "$REVERT_COMMIT" "$SOURCE_HASH" "push-failed" "$DETAIL" || true
    die "push 失败：revert 已提交（${REVERT_COMMIT:0:12}），未推送；处理后重推"
  fi
fi

append_switch_log "$REVERT_COMMIT" "$SOURCE_HASH" "ok" "$DETAIL" ||
  die "switch-log 写入失败：$PROJECT/.scratch/runtime-effective/switch-log.md"

printf 'runtime-rollback: %s\n' "$PROJECT"
printf '  reverted:  %s %s\n' "$COMMIT" "$COMMIT_SUBJECT"
printf '  revert by: %s\n' "$REVERT_COMMIT"
if [ "$DO_PUSH" -eq 1 ]; then
  printf '  pushed:    origin/%s\n' "$BRANCH"
else
  printf '  pushed:    （--no-push，未推送）\n'
fi
printf '  advanced:  %s\n' "${ADVANCED:-（无）}"
printf '  skipped:   %s\n' "${SKIPPED:-（无）}"
