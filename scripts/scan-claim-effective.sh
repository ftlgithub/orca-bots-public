#!/usr/bin/env bash
# scan-claim-effective.sh — effective 读取 / 通知 / 日志（由 scan-claim.sh source；item 85 / 重构 Step3）
# 依赖入口全局：SCRIPT_DIR / JSON_TOOL / ORCA_BIN_DIR / PROJECT / BOT / RESOLVE_JSON / TICKETS /
# EFFECTIVE_STATE_DIR / ORCA_CLI。只定义函数，不单独执行；缺文件由入口 source 前 exit 2。

runtime_reader() {
  local candidate
  for candidate in "$SCRIPT_DIR/effective.sh" "${ORCA_BIN_DIR:-$HOME/.orca/bin}/effective.sh"; do
    if [ -f "$candidate" ]; then
      printf '%s' "$candidate"
      return 0
    fi
  done
  return 1
}

# 通知标记工具与读取器同目录（安装后都在 $ORCA_BIN_DIR）。
notify_tool() {
  local candidate
  for candidate in "$SCRIPT_DIR/notify.sh" "${ORCA_BIN_DIR:-$HOME/.orca/bin}/notify.sh"; do
    if [ -f "$candidate" ]; then
      printf '%s' "$candidate"
      return 0
    fi
  done
  return 1
}

# 读一次本轮生效图到临时文件（RESOLVE_JSON）。读失败返回 1，不碰锁。
# 失败时把读取器自己的话原样记进 RESOLVE_FAIL_REASON：告警 DM、effective.jsonl、
# 票面只会带上这一行，丢掉它事后就只剩「未通过」三个字，查不出是 fetch 失败、
# CLI 报错还是共享 checkout 脏了。
RESOLVE_FAIL_REASON=""
resolve_effective() {
  local reader err_file rc
  RESOLVE_FAIL_REASON=""
  reader="$(runtime_reader)" || {
    RESOLVE_FAIL_REASON="找不到运行时读取器（scripts/effective.sh 或 \$ORCA_BIN_DIR/effective.sh）"
    echo "${RESOLVE_FAIL_REASON}：无法生成本轮快照" >&2
    return 1
  }
  RESOLVE_JSON="$(mktemp "${TMPDIR:-/tmp}/scan-claim-resolve.XXXXXX")" || {
    RESOLVE_FAIL_REASON="无法创建临时文件（${TMPDIR:-/tmp}）"
    echo "${RESOLVE_FAIL_REASON}：读取本轮生效图" >&2
    RESOLVE_JSON=""
    return 1
  }
  err_file="$RESOLVE_JSON.err"
  rc=0
  bash --noprofile --norc "$reader" resolve --project "$PROJECT" --node "$BOT" \
    >"$RESOLVE_JSON" 2>"$err_file" || rc=$?
  if [ "$rc" -ne 0 ]; then
    RESOLVE_FAIL_REASON="effective.sh resolve 退出 ${rc}"
    # 读取器的 stderr 压成一行；原样保留，不截断——脏文件名就是要看的东西。
    local detail
    detail="$(tr '\n' ' ' <"$err_file" 2>/dev/null | sed 's/  */ /g; s/^ *//; s/ *$//')"
    [ -n "$detail" ] && RESOLVE_FAIL_REASON="${RESOLVE_FAIL_REASON}：${detail}"
    echo "读取本次生效图失败（${RESOLVE_FAIL_REASON}）" >&2
    rm -f "$RESOLVE_JSON" "$err_file"
    RESOLVE_JSON=""
    return 1
  fi
  rm -f "$err_file"
  return 0
}

# enabled → 该开就开；disabled → 直接退出；manual → 只通知不认领；
# rc=1 → 判定不了，按读失败处理。
node_state() {
  python3 "$JSON_TOOL" node_state "$RESOLVE_JSON" "$BOT"
}

effective_log_path() {
  local repo
  repo="$(git -C "$PROJECT" rev-parse --show-toplevel 2>/dev/null || true)"
  printf '%s/effective.jsonl' "${EFFECTIVE_STATE_DIR:-$HOME/.orca/runtime/$(basename "${repo:-$PROJECT}")}"
}

# 禁用节点只在 source_hash 变化时记一行；同一版图不按 tick 刷日志。
log_disabled_once() {
  local log
  log="$(effective_log_path)"
  mkdir -p "$(dirname "$log")" 2>/dev/null || return 1
  python3 "$JSON_TOOL" log_disabled_once "$RESOLVE_JSON" "$log" "$BOT" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
}

# 决策点日志：读失败与 manual 通知各记一行，不按 tick 记。读失败时快照还没写，
# 版本字段留 null 也不会假称是这一轮读到的图。
log_event() { # action result [detail]
  local log
  log="$(effective_log_path)"
  mkdir -p "$(dirname "$log")" 2>/dev/null || return 1
  python3 "$JSON_TOOL" log_event "$RESOLVE_JSON" "$log" "$BOT" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$1" "$2" "${3:-}"
}

# 清掉不该再叫醒 run 的标记：drop 不记「已通知」，所以不会压掉下一次提醒。
drop_marker() { # kind
  local notify
  notify="$(notify_tool)" || return 0
  bash --noprofile --norc "$notify" drop --project "$PROJECT" --node "$BOT" --kind "$1" >/dev/null 2>&1 || true
  return 0
}

# 读失败：写 failure 标记（1 小时去重）。到期返回 0（放行通知 run），否则 1。
alert_read_failure() { # reason
  local reason="$1" notify out rc
  notify="$(notify_tool)" || {
    echo "读失败告警需要 notify.sh，但找不到（scripts/notify.sh 或 \$ORCA_BIN_DIR/notify.sh）；本轮不 claim、不写票" >&2
    return 1
  }
  rc=0
  out="$(bash --noprofile --norc "$notify" pending --project "$PROJECT" --node "$BOT" \
    --kind failure --reason "$reason" 2>&1)" || rc=$?
  if [ "$rc" -eq 0 ]; then
    printf '%s\n' "$out"
    log_event read-failure pending "$reason" || true
    echo "已写 failure 通知标记（1 小时去重）：本轮不 claim、不写票，等通知 run 发 DM"
    return 0
  fi
  if [ "$rc" -eq 1 ]; then
    echo "failure 告警 1 小时内已发过（$(printf '%s' "$out" | head -1)），本轮不重复通知"
    return 1
  fi
  printf '%s\n' "$out" >&2
  echo "写 failure 通知标记失败：本轮不 claim、不写票" >&2
  return 1
}

# manual 节点：到期写一条标记并放行通知 run；不 claim、不写票、不写 round 快照。
notify_manual_due() {
  local notify f stem status out rc
  notify="$(notify_tool)" || {
    echo "manual 节点需要 notify.sh 写通知标记，但找不到（scripts/notify.sh 或 \$ORCA_BIN_DIR/notify.sh）；本轮不 claim、不写票" >&2
    return 1
  }
  for f in "${TICKETS[@]}"; do
    stem="$(basename "$f" .md)"
    status="$(sed -n 's/^\*\*Status:\*\*[[:space:]]*//p' "$f" 2>/dev/null | head -1 | tr -d '\r')"
    rc=0
    out="$(bash --noprofile --norc "$notify" pending --project "$PROJECT" --node "$BOT" \
      --kind manual --ticket "$stem" --status "$status" 2>&1)" || rc=$?
    if [ "$rc" -eq 0 ]; then
      printf '%s\n' "$out"
      log_event manual-notify pending "$stem" || true
      echo "manual 节点 ${BOT}：提醒到期，已写通知标记；本轮不 claim、不写票、不写 round 快照"
      return 0
    fi
    if [ "$rc" -ne 1 ]; then
      printf '%s\n' "$out" >&2
      echo "写 manual 通知标记失败：本轮不 claim、不写票" >&2
      return 1
    fi
  done
  echo "跳过：manual 节点 $BOT 的提醒未到期（扫描 ${#TICKETS[@]} 张票），不 claim、不写票"
  return 1
}
