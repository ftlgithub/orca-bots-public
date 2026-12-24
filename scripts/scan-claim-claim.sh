#!/usr/bin/env bash
# scan-claim-claim.sh — claim 编排与子命令（由 scan-claim.sh source；item 85 / 重构 Step4）
# 依赖入口全局：TTL/SHORT/HARD_MAX/ADOPT/LOCK/SNAPSHOT/JSON_TOOL/ORCA_CLI/BOT/PROJECT/SELECTED/
# ROUND/MIN_AGE/STATUS/TICKET_HINT/TICKETS 与 scan-claim-lock/effective 模块函数。
# 只定义函数，不单独执行；缺文件由入口 source 前 exit 2。
# 把已读到的 resolve 结果整理成 round.json，原子写到 $LOCK/round.json。
# 任何字段不合格都返回非零，由调用方释放锁；不回落到旧表。
write_round_snapshot() {
  local resolve_json="$1" claimed
  # 已有快照（认领预抢锁）时保留原 claimed_at：round 是身份，重写不得换号。
  claimed="$(snapshot_value claimed_at 2>/dev/null || true)"
  [ -n "$claimed" ] || claimed="$(now)"
  if ! python3 "$JSON_TOOL" write_round_snapshot "$resolve_json" "$BOT" "$claimed" >"$LOCK/.round.json.tmp"
  then
    rm -f "$LOCK/.round.json.tmp"
    return 1
  fi
  if ! mv "$LOCK/.round.json.tmp" "$SNAPSHOT"; then
    rm -f "$LOCK/.round.json.tmp"
    return 1
  fi
  return 0
}

# 先读图（读失败或禁用都不 claim），再抢锁，最后把这一次读到的图写进快照。
# 快照失败时释放刚拿到的锁，票不会被 TTL 卡住。manual 只写通知标记，不碰锁。
claim_and_announce() {
  local reason rc=0
  if ! resolve_effective; then
    reason="读取生效图失败（${RESOLVE_FAIL_REASON:-effective.sh resolve 未通过}）"
    echo "本轮不 claim：${reason}（不写票、不补偿）" >&2
    rc=0
    alert_read_failure "$reason" || rc=$?
    if [ "$rc" -eq 0 ] && [ "$ADOPT" -eq 1 ]; then
      echo "跳过：有 pending failure 通知标记，不得直接进 SCAN / claim --adopt；先按通知闸门发通知并 clear" >&2
      return 1
    fi
    return "$rc"
  fi
  # 这一轮读成功：上一轮读失败留下的标记已经过期，清掉，免得 run 一直发旧告警。
  drop_marker failure
  local state=""
  if ! state="$(node_state)"; then
    reason="节点 $BOT 的生效图无法判定（读取器输出不合法）"
    echo "本轮不 claim：${reason}（不写票、不补偿）" >&2
    rc=0
    alert_read_failure "$reason" || rc=$?
    if [ "$rc" -eq 0 ] && [ "$ADOPT" -eq 1 ]; then
      echo "跳过：有 pending failure 通知标记，不得直接进 SCAN / claim --adopt；先按通知闸门发通知并 clear" >&2
      return 1
    fi
    return "$rc"
  fi
  if [ "$state" = "disabled" ]; then
    log_disabled_once || true
    echo "跳过：节点 $BOT 在 effective 中已禁用，不 claim、不写票"
    return 1
  fi
  if [ "$state" = "manual" ]; then
    rc=0
    notify_manual_due || rc=$?
    if [ "$rc" -eq 0 ] && [ "$ADOPT" -eq 1 ]; then
      echo "跳过：有 pending manual 通知标记，不得直接进 SCAN / claim --adopt；先按通知闸门发通知并 clear" >&2
      return 1
    fi
    return "$rc"
  fi
  acquire_lock_wait || return 1
  if ! write_round_snapshot "$RESOLVE_JSON"; then
    rm -rf "$LOCK"
    echo "快照写入失败：已释放刚 claim 的锁，本轮不开工" >&2
    return 1
  fi
  # 这一轮读到 enabled 且 claim 成功：manual 翻回 enabled 后留下的旧标记已过期，清掉，
  # 免得下一轮通知 run 先发一条 stale DM 再把它消费掉。
  drop_marker manual
  local round
  round="$(snapshot_value claimed_at 2>/dev/null || echo '?')"
  # 决策点日志：claim 也记一行。round.json 随锁释放一起消失，只有这行能在事后回答
  # 「这一轮用的是哪版图」。
  log_event claim ok "$round" || true
  echo "claimed $BOT @ $PROJECT (ttl ${TTL}s, round ${round})"
  printf '%s\n' "${TICKETS[@]}"
  return 0
}

cmd_identify() {
    if auto_identity "${TICKET_HINT:-}"; then
      printf 'identity %s (round %s)\n' "$ORCA_AGENT_SESSION_ID" "$(snapshot_value claimed_at 2>/dev/null || true)"
    fi
    exit 0
}

cmd_status() {
    if [ -d "$LOCK" ]; then
      lv=""
      age="$(lock_age)"
      round=""
      [ -f "$SNAPSHOT" ] && round="$(snapshot_value claimed_at 2>/dev/null || true)"
      echo "locked  age=${age}s  ttl=${TTL}s${round:+  round=$round}"
      [ -f "$LOCK/tickets" ] && sed 's/^/  /' "$LOCK/tickets"
      if [ "$age" -ge "$SHORT" ]; then
        lock_liveness && lv=0 || lv=$?
        case "$lv" in
          0) echo "  （超龄但活跃 session ${ACTIVE_SESSION} 未退出：不回收）" ;;
          1) echo "  （超龄且 session 已退出：下轮 claim 回收）" ;;
          *) [ "$age" -ge "$TTL" ] && echo "  （超龄、session 不可判定：按 TTL 下轮 claim 回收）" ;;
        esac
      elif [ "$age" -ge "$TTL" ]; then echo "  （已超龄，下次 claim 会回收）"; fi
    else
      echo "free"
    fi
    exit 0
}

cmd_release() {
    if [ -n "$ROUND" ]; then
      if [ -d "$LOCK" ]; then
        check_lock_owner || exit 1
        [ -f "$SNAPSHOT" ] ||
          reclaim_die "快照缺失：$SNAPSHOT"
        claimed="$(snapshot_value claimed_at 2>/dev/null || true)"
        [ -n "$claimed" ] ||
          reclaim_die "快照缺少 claimed_at：$SNAPSHOT"
        [ "$claimed" = "$ROUND" ] ||
          reclaim_die "轮次不符：--round ${ROUND} ≠ 快照 claimed_at ${claimed}；不释放下一轮的锁"
      fi
    elif [ -d "$LOCK" ]; then
      # 裸 release 安全性（item 92）：非 owner 不误释放；无 session 的调用者不放有主锁；
      # 带 session 的调用者不放无主锁（可能是上一轮 session 要删下一轮的预抢锁）。
      held=""
      [ -f "$LOCK/session" ] && held="$(tr -d '[:space:]' < "$LOCK/session" 2>/dev/null || true)"
      if [ -n "$held" ]; then
        if [ -z "${ORCA_AGENT_SESSION_ID:-}" ] || [ "$held" != "$ORCA_AGENT_SESSION_ID" ]; then
          echo "拒绝：锁属于 session ${held}，不能用裸 release 释放（请持有人释放或带 --round）；无 session 文件的旧锁/预抢无主锁不受此限。" >&2
          exit 1
        fi
      elif [ -n "${ORCA_AGENT_SESSION_ID:-}" ]; then
        echo "拒绝：无主锁不能用裸 release 释放（调用者 session ${ORCA_AGENT_SESSION_ID}，可能是上一轮误删下一轮）；请先 round 建立身份或带 --round 释放。" >&2
        exit 1
      fi
    fi
    rm -rf "$LOCK"
    echo "released $BOT @ $PROJECT"
    exit 0
}

cmd_round() {
    [ -d "$LOCK" ] || reclaim_die "锁不存在：$LOCK"
    check_lock_owner || exit 1
    [ -f "$SNAPSHOT" ] || reclaim_die "快照缺失：$SNAPSHOT"
    claimed="$(snapshot_value claimed_at 2>/dev/null || true)"
    [ -n "$claimed" ] || reclaim_die "快照缺少 claimed_at：$SNAPSHOT"
    case "$claimed" in
      '' | *[!0-9]*) reclaim_die "快照 claimed_at 非法：$claimed" ;;
    esac
    beat="$(snapshot_value heartbeat 2>/dev/null || true)"
    case "$beat" in
      '' | *[!0-9]*) reclaim_die "快照 heartbeat 非法：${beat:-（空）}" ;;
    esac
    age=$(( $(now) - beat ))
    [ "$age" -lt "$TTL" ] || lease_self "$age" 取 round ||
      reclaim_die "快照过期：heartbeat 距今 ${age}s ≥ TTL ${TTL}s"
    record_identity round
    printf '%s\n' "$claimed"
    exit 0
}

cmd_renew() {
    [ -d "$LOCK" ] || reclaim_die "锁不存在：$LOCK"
    check_lock_owner || exit 1
    [ -f "$SNAPSHOT" ] || reclaim_die "快照缺失：$SNAPSHOT"
    claimed="$(snapshot_value claimed_at 2>/dev/null || true)"
    [ -n "$claimed" ] || reclaim_die "快照缺少 claimed_at：$SNAPSHOT"
    [ "$claimed" = "$ROUND" ] ||
      reclaim_die "轮次不符：--round ${ROUND} ≠ 快照 claimed_at ${claimed}"
    beat="$(snapshot_value heartbeat 2>/dev/null || true)"
    case "$beat" in
      '' | *[!0-9]*) reclaim_die "快照 heartbeat 非法：${beat:-（空）}" ;;
    esac
    age=$(( $(now) - beat ))
    [ "$age" -lt "$TTL" ] || lease_self "$age" 续期 ||
      reclaim_die "快照过期：heartbeat 距今 ${age}s ≥ TTL ${TTL}s"
    beat="$(now)"
    bump_heartbeat "$beat" || { rm -f "$LOCK/.round.json.tmp"; echo "续期失败：无法写 $SNAPSHOT" >&2; exit 1; }
    record_identity renew
    echo "renewed $BOT @ $PROJECT (round ${claimed}, heartbeat ${beat})"
    exit 0
}

cmd_claim() {
    # 1. 这个状态下真的有票吗？没有就不抢锁，直接跳过。
    STATUSES="${STATUS//|/ }"
    PATTERN=""
    for s in $STATUSES; do
      PATTERN="${PATTERN:+$PATTERN|}$s"
    done
    if [ -z "$PATTERN" ]; then
      echo "状态参数为空" >&2
      exit 2
    fi

    shopt -s nullglob
    TICKETS=()
    TOTAL=0
    for f in "$PROJECT"/.scratch/*/issues/*.md; do
      TOTAL=$((TOTAL + 1))
      if grep -qE "^\*\*Status:\*\*[[:space:]]*($PATTERN)[[:space:]]*$" "$f" 2>/dev/null; then
        TICKETS+=("$f")
      fi
    done
    shopt -u nullglob

    if [ ${#TICKETS[@]} -eq 0 ]; then
      # 没有该状态的票 = 之前的 manual 提醒已经过期（票被处理或退回了），清掉标记。
      drop_marker manual
      # 跳过原因写进 precheck stdout，Orca 的 run 记录里能看到。
      echo "跳过：没有 Status: $STATUS 的票（扫描 $TOTAL 个票文件）"
      exit 1
    fi

    claim_and_announce || exit 1
    exit 0
}

cmd_claim_stale() {
    case "$MIN_AGE" in
      '' | *[!0-9]*) echo "min_age_sec 必须是整数秒：$MIN_AGE" >&2; exit 2 ;;
    esac

    shopt -s nullglob
    TICKETS=()
    TOTAL=0
    STALE=0
    for f in "$PROJECT"/.scratch/*/issues/*.md; do
      TOTAL=$((TOTAL + 1))
      grep -qE "^\*\*Status:\*\*[[:space:]]*in-progress[[:space:]]*$" "$f" 2>/dev/null || continue
      STALE=$((STALE + 1))
      age="$(file_age "$f")"
      if [ "$age" -ge "$MIN_AGE" ]; then
        TICKETS+=("$f")
      fi
    done
    shopt -u nullglob

    if [ ${#TICKETS[@]} -eq 0 ]; then
      echo "跳过：没有停留超过 ${MIN_AGE}s 的 in-progress 票（扫描 $TOTAL 个票文件，其中 in-progress $STALE 张）"
      exit 1
    fi

    claim_and_announce || exit 1
    exit 0
}
