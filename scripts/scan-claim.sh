#!/usr/bin/env bash
# 给扫描 automation 的 precheck 加一把认领锁，避免同一张票被并行的 session 重复处理。
# precheck 通过后先原子地抢锁（mkdir），抢不到就跳过本轮；拿到锁的 session 干完释放。
# 一轮一版：claim 成功后在锁目录写 round.json（先 tmp 再 mv），写入口只读它。
#
# 用法：
#   scan-claim.sh claim       <bot> <status> <project> [--adopt] [--wait <秒>]  # 有票且抢到锁 → exit 0
#   scan-claim.sh claim-stale <bot> <project> [min_age_sec]   # in-progress 超时未动 → exit 0
#   scan-claim.sh round       <bot> <project>                 # 打印本轮 claimed_at
#   scan-claim.sh renew       --round <claimed_at> <bot> <project>    # 只续 heartbeat
#   scan-claim.sh release     <bot> <project> [--round <claimed_at>]  # 释放锁
#   scan-claim.sh status      <bot> <project>                 # 打印锁状态，永远 exit 0（只读，不写身份）
#   scan-claim.sh identify    <bot> <project> [--ticket <file>] # 非 PREFIRE session 首个动作：当前轮无主锁自动记 session
#
# <status> 可以是单个状态，也可以用 | 连接多个：ready-for-agent|changes-requested
#
# round.json：claimed_at（轮次 id，不可变）/ heartbeat（可续，TTL 按它）/ scan（允许的当前状态）/
# write（端口→目标状态）/ working（进行中状态）/ source / source_hash / ref / ref_commit / read_at。
#
# 轮次身份与租约分开：续期只改 heartbeat，claimed_at 不变；租约过期本人仍可取 round/
# 续期/放锁（查活是主判据），锁被他人回收或轮次不符才 fail-closed。
# <bot> 用短名；<bot>-butler 自动归一，避免 release 落空。
# claim --wait N：锁被活跃 session 持有时短退避重试（2→4→5s 上限），最多等 N 秒；
# 0（默认）保持原行为立即拒绝；超时仍输出原拒绝文案并 exit 1。
# claim-stale 是收口兜底：in-progress 票超过 min_age_sec（默认 1800）没动就唤醒对账（启发式）。
#
# 先扫票，有票才读图：有配置走 `effective.sh resolve`，未配置走与 ticket.sh 同口径的硬编码表。
#   - 读取器缺失/探测失败/读取失败 → 不 claim，写 failure 通知标记，exit 1（不回落旧表）。
#   - 节点 enabled=false → 不 claim；图变时才追 effective.jsonl（action=disabled）。
#   - 节点 mode=manual → 不 claim 不写快照；提醒到期写 manual 标记，写状态与合并归人。
#   - 其余先抢锁，再把本次读到的图写进 round 快照。五个 Bot 的 precheck 都经这里。
#
# 环境变量：
#   SCAN_CLAIM_DIR          锁目录，默认 ~/.orca/scan-locks
#   SCAN_CLAIM_TTL_SECONDS  视为僵死的秒数，默认 720（12 分钟）
#   SCAN_CLAIM_SHORT_SECONDS 查活成本护栏：低于此龄不查活，默认 120
#   SCAN_CLAIM_HARD_MAX_SECONDS 不可判定/无身份锁强制回收的硬上限，默认 2×TTL
#                           （活跃 session 永不强制回收，item 91）
#   SCAN_CLAIM_PREFIRE      1 = 预抢调用（watcher/precheck）：新建/回收后都不写 $LOCK/session，
#                           锁保持无主，待被派出的 session 首个动作自动建立身份
#                           （ticket-brief / round / renew / claim --adopt；item 79/91）
#   ORCA_BIN_DIR            读取器兜底位置，默认 ~/.orca/bin
#   EFFECTIVE_STATE_DIR     每项目运行时目录，默认 ~/.orca/runtime/<项目目录名>；
#                           禁用节点的 effective.jsonl 记在这里（与 effective.sh 同口径）
# ---
set -euo pipefail

TTL="${SCAN_CLAIM_TTL_SECONDS:-720}"
SHORT="${SCAN_CLAIM_SHORT_SECONDS:-120}"      # 低于此龄不查活
HARD_MAX="${SCAN_CLAIM_HARD_MAX_SECONDS:-$((TTL * 2))}"
ROOT="${SCAN_CLAIM_DIR:-$HOME/.orca/scan-locks}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd -P)"
JSON_TOOL="$SCRIPT_DIR/scan-claim-json.py"
[ -f "$JSON_TOOL" ] || { echo "缺少同目录 scan-claim-json.py（${JSON_TOOL}）；请先 sync-runtime" >&2; exit 2; }
[ -f "$SCRIPT_DIR/predicates.sh" ] || { echo "缺少同目录 predicates.sh（$SCRIPT_DIR/predicates.sh）；请先 sync-runtime" >&2; exit 2; }
[ -f "$SCRIPT_DIR/scan-claim-lock.sh" ] || { echo "缺少同目录 scan-claim-lock.sh（$SCRIPT_DIR/scan-claim-lock.sh）；请先 sync-runtime" >&2; exit 2; }
[ -f "$SCRIPT_DIR/scan-claim-effective.sh" ] || { echo "缺少同目录 scan-claim-effective.sh（$SCRIPT_DIR/scan-claim-effective.sh）；请先 sync-runtime" >&2; exit 2; }
[ -f "$SCRIPT_DIR/scan-claim-claim.sh" ] || { echo "缺少同目录 scan-claim-claim.sh（$SCRIPT_DIR/scan-claim-claim.sh）；请先 sync-runtime" >&2; exit 2; }
# shellcheck source=scan-claim-lock.sh
. "$SCRIPT_DIR/scan-claim-lock.sh"
# shellcheck source=scan-claim-effective.sh
. "$SCRIPT_DIR/scan-claim-effective.sh"
# shellcheck source=scan-claim-claim.sh
. "$SCRIPT_DIR/scan-claim-claim.sh"
RESOLVE_JSON=""
cleanup_resolve() { if [ -n "$RESOLVE_JSON" ]; then rm -f "$RESOLVE_JSON"; fi; return 0; }
trap cleanup_resolve EXIT

usage() {
  sed -n '2,/^# ---$/p' "$0" | sed -e 's/^# \{0,1\}//' -e '/^---$/d'
  exit 2
}

[ $# -ge 1 ] || usage
CMD="$1"
shift

ORCA_CLI="${ORCA_CLI:-orca}"
BOT=""
STATUS=""
PROJECT=""
MIN_AGE=""
ROUND=""
ADOPT=0
WAIT=0
TICKET_HINT=""

case "$CMD" in
  claim)
    [ $# -ge 3 ] || usage
    BOT="$1"; STATUS="$2"; PROJECT="$3"
    shift 3
    while [ $# -gt 0 ]; do
      case "$1" in
        --adopt) ADOPT=1; shift ;;
        --wait)
          [ $# -ge 2 ] || usage
          WAIT="$2"; shift 2 ;;
        --wait=*) WAIT="${1#--wait=}"; shift ;;
        *) usage ;;
      esac
    done
    case "$WAIT" in
      '' | *[!0-9]*) echo "wait 秒数必须是非负整数：$WAIT" >&2; exit 2 ;;
    esac
    ;;
  claim-stale)
    [ $# -ge 2 ] && [ $# -le 3 ] || usage
    BOT="$1"; PROJECT="$2"; MIN_AGE="${3:-1800}"
    ;;
  status | round)
    [ $# -eq 2 ] || usage
    BOT="$1"; PROJECT="$2"
    ;;
  identify)
    [ $# -ge 2 ] || usage
    BOT="$1"; PROJECT="$2"
    shift 2
    if [ $# -gt 0 ]; then
      [ "$1" = "--ticket" ] && [ $# -eq 2 ] || usage
      TICKET_HINT="$2"
    fi
    ;;
  renew)
    [ $# -eq 4 ] && [ "$1" = "--round" ] || usage
    ROUND="$2"; BOT="$3"; PROJECT="$4"
    ;;
  release)
    [ $# -ge 2 ] || usage
    BOT="$1"; PROJECT="$2"
    shift 2
    if [ $# -gt 0 ]; then
      [ "$1" = "--round" ] && [ $# -eq 2 ] || usage
      ROUND="$2"
    fi
    ;;
  *) usage ;;
esac

if [ -n "$ROUND" ]; then
  case "$ROUND" in
    '' | *[!0-9]*) echo "轮次 id 必须是整数 epoch 秒：$ROUND" >&2; exit 2 ;;
  esac
fi

[ -n "$PROJECT" ] || usage
[ -d "$PROJECT" ] || { echo "项目路径不存在：$PROJECT" >&2; exit 2; }
# 锁路径必须和 ticket.sh 的写入口算出同一个 key，否则快照写了也读不到。
PROJECT="$(cd "$PROJECT" 2>/dev/null && pwd -P)" || {
  echo "无法解析项目绝对路径：$PROJECT" >&2
  exit 2
}
[ -d "$PROJECT/.scratch" ] || { echo "项目没有 .scratch/：$PROJECT" >&2; exit 2; }

# 锁名只认短名；<bot>-butler 归一成 <bot>，否则 release 会落空、真锁留到 TTL。
RAW_BOT="$BOT"
BOT="${BOT%-butler}"
[ "$RAW_BOT" != "$BOT" ] && echo "注意：bot 名 $RAW_BOT → 锁名 $BOT" >&2

# 一个项目一把目录，锁名带 bot，互不阻塞。
KEY="$(basename "$PROJECT")-$(printf '%s' "$PROJECT" | cksum | awk '{print $1}')"
LOCK="$ROOT/$KEY/$BOT.lock"
SNAPSHOT="$LOCK/round.json"

now() { date +%s; }

# 锁龄：有快照按 heartbeat 算，没有（或心跳损坏）退回 started；都没有按锁目录 mtime 算
# （item 92：并发 claim 刚 mkdir 还没写 started 时按 0s 处理，不误回收正在初始化的锁）。
lock_age() {
  local beat started
  if [ -f "$SNAPSHOT" ]; then
    beat="$(snapshot_value heartbeat 2>/dev/null || true)"
    case "$beat" in
      '' | *[!0-9]*) ;;
      *) echo $(( $(now) - beat )); return ;;
    esac
  fi
  if [ -f "$LOCK/started" ]; then
    started="$(cat "$LOCK/started" 2>/dev/null || true)"
  else
    # 并发 claim 时刚 mkdir 的锁目录还没有 started/round.json：按目录 mtime 算龄，
    # 避免把「另一进程正在初始化」的锁当成超龄 TTL 抢走（item 92）。
    echo "$(file_age "$LOCK")"
    return
  fi
  case "$started" in
    '' | *[!0-9]*) echo "$(file_age "$LOCK")" ;;
    *) echo $(( $(now) - started )) ;;
  esac
}

# 文件改动时间距今多少秒；取不到就当 0（等价于「刚动过」，不会误触发）。
file_age() {
  local f="$1" m
  m="$(stat -f %m "$f" 2>/dev/null || stat -c %Y "$f" 2>/dev/null || echo "")"
  case "$m" in
    '' | *[!0-9]*) echo 0 ;;
    *) echo $(( $(now) - m )) ;;
  esac
}

reclaim_die() {
  local reason="${1:-}"
  [ -n "$reason" ] && echo "$reason" >&2
  echo "本轮已被回收，停止，让下一轮接手" >&2
  exit 1
}

case "$CMD" in
  identify) cmd_identify ;;
  status) cmd_status ;;
  release) cmd_release ;;
  round) cmd_round ;;
  renew) cmd_renew ;;
  claim) cmd_claim ;;
  claim-stale) cmd_claim_stale ;;
esac
