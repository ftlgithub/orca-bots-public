#!/usr/bin/env bash
# scan-claim-lock.sh — 锁与身份（由 scan-claim.sh source；item 85 / 重构 Step2，零行为变化）
# 依赖入口全局：TTL / SHORT / HARD_MAX / ADOPT / LOCK / SNAPSHOT / JSON_TOOL / ORCA_CLI /
# ORCA_AGENT_SESSION_ID / BOT / PROJECT / TICKETS / ACTIVE_SESSION / now / lock_age / file_age。
# 只定义函数，不单独执行；缺 files 由入口在 source 前 exit 2。

# 读 round.json 的一个标量字段；缺失 / 无法解析 → 非零退出。
snapshot_value() {
  python3 "$JSON_TOOL" snapshot_value "$SNAPSHOT" "$1"
}

# 归属校验：锁内 session ≠ 调用者 → 拒（round/release/renew）；旧锁兼容。
check_lock_owner() {
  local held="${1:-}"
  [ -f "$LOCK/session" ] || return 0
  [ -n "${ORCA_AGENT_SESSION_ID:-}" ] || return 0
  held="$(tr -d '[:space:]' < "$LOCK/session" 2>/dev/null || true)"
  [ -z "$held" ] && return 0
  if [ "$held" != "$ORCA_AGENT_SESSION_ID" ]; then
    echo "拒绝：round 属于另一个 session（锁内 ${held}，调用者 ${ORCA_AGENT_SESSION_ID}）；无 session 文件的旧锁不受此限。" >&2
    return 1
  fi
  return 0
}

# 只刷 heartbeat（保留 claimed_at/round）：renew 与无主锁认领共用。
bump_heartbeat() { # <epoch>
  python3 "$JSON_TOOL" bump_heartbeat "$SNAPSHOT" "$1" "$LOCK/.round.json.tmp" &&
  mv "$LOCK/.round.json.tmp" "$SNAPSHOT"
}

# 过期但持有人是本人 → 打印 note 返回 0（round/renew 共用）。
lease_self() { # <age> <动作>
  local held
  [ -f "$LOCK/session" ] || return 1
  held="$(tr -d '[:space:]' < "$LOCK/session" 2>/dev/null || true)"
  [ -n "${ORCA_AGENT_SESSION_ID:-}" ] && [ "$held" = "$ORCA_AGENT_SESSION_ID" ] || return 1
  echo "note：租约已过期 $1s，持有人 session ${held} 本人$2" >&2
}

# 查活三态（0 活 / 1 死 / 2 不可判定→按 TTL）：只认 working/idle/waiting，done/isn't open 算死。
ACTIVE_SESSION=""
lock_liveness() {
  local sid out first state
  ACTIVE_SESSION=""
  [ -f "$LOCK/session" ] || return 2
  sid="$(tr -d '[:space:]' < "$LOCK/session" 2>/dev/null || true)"
  [ -n "$sid" ] || return 2
  out="$("$ORCA_CLI" agent show "$sid" 2>/dev/null)" || return 2
  first="${out%%$'\n'*}"
  case "$first" in
    "No agent "* | *"isn't open"*) return 1 ;;
    *'· '*) state="${first##*· }" ;;
    *) return 2 ;;
  esac
  case "$state" in
    working | idle | waiting) ACTIVE_SESSION="$sid"; return 0 ;;
    done) return 1 ;;
    *) return 2 ;;
  esac
}

# 身份自动建立（item 91 / A2）：非 PREFIRE 的 session 在首个动作命中当前轮且锁内 session 空时，
# 原子写入调用者 session（noclobber，一个赢家）。只在未过期当前轮生效：过期无主旧锁维持 TTL 回收。
# status 只读不写；PREFIRE（watcher/precheck）永远不写。
auto_identity() { # [ticket-file]
  local held="" claimed="" age want line found=0
  [ "${SCAN_CLAIM_PREFIRE:-0}" != 1 ] || return 1
  [ -n "${ORCA_AGENT_SESSION_ID:-}" ] || return 1
  [ -d "$LOCK" ] || return 1
  [ -f "$SNAPSHOT" ] || return 1
  if [ -e "$LOCK/session" ]; then
    held="$(tr -d '[:space:]' < "$LOCK/session" 2>/dev/null || true)"
    [ -n "$held" ] && [ "$held" = "$ORCA_AGENT_SESSION_ID" ]
    return $?
  fi
  if [ -n "${1:-}" ] && [ -f "$LOCK/tickets" ]; then
    want="$(basename "$1")"
    while IFS= read -r line; do
      [ "$(basename "$line")" = "$want" ] && { found=1; break; }
    done < "$LOCK/tickets"
    [ "$found" -eq 1 ] || return 1
  fi
  claimed="$(snapshot_value claimed_at 2>/dev/null || true)"
  case "$claimed" in
    '' | *[!0-9]*) return 1 ;;
  esac
  age="$(lock_age)"
  [ "$age" -lt "$TTL" ] || return 1
  if ( set -o noclobber; printf '%s\n' "$ORCA_AGENT_SESSION_ID" > "$LOCK/session" ) 2>/dev/null; then
    return 0
  fi
  held="$(tr -d '[:space:]' < "$LOCK/session" 2>/dev/null || true)"
  [ "$held" = "$ORCA_AGENT_SESSION_ID" ]
}

# 身份自动建立（A2）：round/renew 命中本轮即记调用者 id；renew 只在身份空/同/已不活时接管。
record_identity() { # <round|renew>
  local held=""
  [ -n "${ORCA_AGENT_SESSION_ID:-}" ] || return 0
  [ -d "$LOCK" ] || return 0
  [ -f "$LOCK/session" ] && held="$(tr -d '[:space:]' < "$LOCK/session" 2>/dev/null || true)"
  if [ -n "$held" ] && [ "$held" != "$ORCA_AGENT_SESSION_ID" ]; then
    [ "$1" = renew ] || return 0
    lock_liveness
    [ $? -eq 0 ] && return 0
  fi
  printf '%s\n' "$ORCA_AGENT_SESSION_ID" > "$LOCK/session" 2>/dev/null || true
}

skip_busy() { # <age>：快速拒绝文案
  [ "${LOCK_QUIET:-0}" = 1 ] && return 0
  local held round
  held="$(wc -l < "$LOCK/tickets" 2>/dev/null | tr -d ' ')"
  round="$(snapshot_value claimed_at 2>/dev/null || true)"
  echo "跳过：上一轮仍在处理（锁 age=$1s / ttl=${TTL}s，手头票 ${held:-?} 张，round=${round:-未知}），不重复开工"
  echo "若你是本轮 precheck / ticket-watch 派出的 session，这把锁就是你的：先 round ${BOT} ${PROJECT}（现为 ${round:-未知}；ticket-brief / round / renew / claim --adopt 等首个动作会自动记下你的 session id），直接干活；收工 release ${BOT} ${PROJECT} --round <round>；不是你的轮次才收工不释放。renew --round <round> 仅可选自检续期。"
}
skip_active() { # <age>
  [ "${LOCK_QUIET:-0}" = 1 ] && return 0
  local round
  round="$(snapshot_value claimed_at 2>/dev/null || true)"
  echo "跳过：上一轮仍在处理（活跃 session ${ACTIVE_SESSION}，round=${round:-未知}，锁 age=$1s，持有者未退出），不回收"
}

# 抢锁：成功返回 0；失败打印跳过原因并返回 1。
# PREFIRE（watcher/precheck）建出的新锁/回收锁不写 session：留给被派出的 session 首个动作
# 自动建立身份（ticket-brief / round / renew / claim --adopt，item 79/91）。
# 非 PREFIRE 的 session 自己 claim 建新锁/回收时写自己的 session（item 91）。
acquire_lock() {
  mkdir -p "$(dirname "$LOCK")"

  local claimed=1
  if mkdir "$LOCK" 2>/dev/null; then
    claimed=0
    now > "$LOCK/started"
    printf '%s\n' "${TICKETS[@]}" > "$LOCK/tickets"
    if [ "${SCAN_CLAIM_PREFIRE:-0}" != 1 ] && [ -n "${ORCA_AGENT_SESSION_ID:-}" ]; then
      printf '%s\n' "$ORCA_AGENT_SESSION_ID" > "$LOCK/session"
    fi
  fi

  if [ "$claimed" -ne 0 ]; then
    local age lv reclaim=0 held round
    age="$(lock_age)"
    held=""
    [ -f "$LOCK/session" ] && held="$(tr -d '[:space:]' < "$LOCK/session" 2>/dev/null || true)"
    if [ "$ADOPT" -eq 1 ] && [ -n "${ORCA_AGENT_SESSION_ID:-}" ]; then
      # 已是本人身份（可能由 ticket-brief/round 首个动作自动写入）→ 幂等放行并刷新 heartbeat。
      if [ -n "$held" ] && [ "$held" = "$ORCA_AGENT_SESSION_ID" ]; then
        bump_heartbeat "$(now)" >/dev/null 2>&1 || true
        echo "锁已是本人持有（session ${held}）"; return 0
      fi
      # 无主预抢锁由被派出的 session 原子认领：noclobber 一个赢家，round 不变只刷 heartbeat。
      if [ ! -s "$LOCK/session" ] && [ "$age" -lt "$TTL" ]; then
        if ( set -o noclobber; printf '%s\n' "$ORCA_AGENT_SESSION_ID" > "$LOCK/session" ) 2>/dev/null; then
          round="$(snapshot_value claimed_at 2>/dev/null || true)"
          bump_heartbeat "$(now)" >/dev/null 2>&1 || true
          echo "认领无主预抢锁：session ${ORCA_AGENT_SESSION_ID}（round=${round:-未知}）"; return 0
        fi
        held="$(tr -d '[:space:]' < "$LOCK/session" 2>/dev/null || true)"
        [ "$held" = "$ORCA_AGENT_SESSION_ID" ] && { bump_heartbeat "$(now)" >/dev/null 2>&1 || true; echo "锁已是本人持有（session ${held}）"; return 0; }
      fi
      # 锁内有他人 session（或已过期）：查活。已死（done/closed/不可达）→ 立即回收；活跃 → 拒绝。
      held="$(tr -d '[:space:]' < "$LOCK/session" 2>/dev/null || true)"
      lock_liveness
      lv=$?
      case "$lv" in
        0) skip_active "$age"; return 1 ;;
        1) echo "回收死 session 的锁：session ${held:-未知}（不再等 TTL）"; reclaim=1 ;;
        *) reclaim=0 ;;
      esac
      if [ "$reclaim" -ne 1 ]; then
        if [ "$age" -ge "$HARD_MAX" ]; then reclaim=1 # 护栏②：活 session 不回收；死/不可判定回收
        elif [ "$age" -lt "$SHORT" ]; then skip_busy "$age"; return 1
        elif [ "$age" -ge "$TTL" ]; then reclaim=1
        else skip_busy "$age"; return 1
        fi
      fi
    else
      if [ "$age" -ge "$HARD_MAX" ]; then
        # 护栏②（item 91）：硬上限只回收死/不可判定锁；活跃 session 再长跑也不回收。
        lock_liveness && lv=0 || lv=$?
        if [ "$lv" -eq 0 ]; then skip_active "$age"; return 1; fi
        reclaim=1
      elif [ "$age" -lt "$SHORT" ]; then
        [ "$age" -ge "$TTL" ] && reclaim=1 || { skip_busy "$age"; return 1; } # 护栏③：不查活
      else
        lock_liveness && lv=0 || lv=$?
        case "$lv" in
          0) skip_active "$age"; return 1 ;;
          1) reclaim=1 ;;
          *) [ "$age" -ge "$TTL" ] && reclaim=1 || { skip_busy "$age"; return 1; } ;;
        esac
      fi
    fi
    # 回收：mv 只有一个赢家，再抢一次。
    mv "$LOCK" "$LOCK.stale.$$" 2>/dev/null && rm -rf "$LOCK.stale.$$"
    if ! mkdir "$LOCK" 2>/dev/null; then
      echo "跳过：回收超龄锁时竞争失败，下一轮再试"; return 1
    fi
    now > "$LOCK/started"
    printf '%s\n' "${TICKETS[@]}" > "$LOCK/tickets"
    if [ "${SCAN_CLAIM_PREFIRE:-0}" != 1 ] && [ -n "${ORCA_AGENT_SESSION_ID:-}" ]; then
      printf '%s\n' "$ORCA_AGENT_SESSION_ID" > "$LOCK/session"
    fi
  fi
  return 0
}

# claim --wait：锁被活跃 session 或其他会话占用时短退避重试，直到拿到/可回收，
# 或 WAIT 秒预算耗尽再走原拒绝路径（输出原拒绝文案并返回 1）。
# WAIT=0（默认，其他调用方）直接调 acquire_lock，行为与旧版完全一致。
# 中间失败尝试静默（LOCK_QUIET=1），只在最终失败时打印原因。
acquire_lock_wait() {
  local budget="${WAIT:-0}" start deadline remaining delay=2 waited
  case "$budget" in '' | *[!0-9]*) budget=0 ;; esac
  if [ "$budget" -le 0 ]; then
    acquire_lock
    return $?
  fi
  start="$(now)"
  deadline=$(( start + budget ))
  while :; do
    if LOCK_QUIET=1 acquire_lock; then
      waited=$(( $(now) - start ))
      [ "$waited" -gt 0 ] && echo "note：等待锁释放 ${waited}s 后 claim 成功" >&2
      return 0
    fi
    remaining=$(( deadline - $(now) ))
    if [ "$remaining" -le 0 ]; then
      acquire_lock
      return $?
    fi
    [ "$delay" -gt "$remaining" ] && delay="$remaining"
    sleep "$delay"
    delay=$(( delay * 2 ))
    [ "$delay" -gt 5 ] && delay=5
  done
}
