#!/usr/bin/env bash
# 测试隔离辅助（item 92）：生产 ~/.orca 关键 state 的 sha256 快照，供测试做前后断言。
# 文件名刻意不含 test- 前缀，避免被 test-all.sh 的 scripts/tests/test-*.sh glob 当成独立套件。
#
# 本机有常驻 watcher 时，快照里的 live 文件每轮都在被业务写入，逐字节前后相等永远为假。
# prod_state_verdict 因此把判定拆成三层，不靠时序窗口、不重试：
#   0 = 逐字节一致；3 = 只有 live 写面在变且没有测试标记（watcher 并发写）；
#   1 = 真泄漏（非 live 路径被改，或生产 state 里出现测试临时路径）。

iso_sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

# 只覆盖测试可能误写的生产 key state：注册表、scan-locks、ticket-watch 的 pending/stall 状态（含 stall-anomalies.tsv）。
# 不含日志/status.tsv（常驻 watcher 会按正常业务更新，不是测试写入）。
prod_state_snapshot() {
  local prod_home="${1:-$HOME}" base f
  base="$prod_home/.orca"
  [ -d "$base" ] || return 0
  if [ -f "$base/bot-projects.md" ]; then
    printf 'bot-projects.md %s\n' "$(iso_sha256 "$base/bot-projects.md")"
  fi
  if [ -d "$base/scan-locks" ]; then
    while IFS= read -r f; do
      printf '%s %s\n' "${f#$base/}" "$(iso_sha256 "$f")"
    done < <(find "$base/scan-locks" -type f 2>/dev/null | LC_ALL=C sort)
  fi
  if [ -d "$base/ticket-watch" ]; then
    while IFS= read -r f; do
      printf '%s %s\n' "${f#$base/}" "$(iso_sha256 "$f")"
    done < <(find "$base/ticket-watch" -maxdepth 2 -type f \
      \( -name 'pending.tsv' -o -name 'pending-gate.tsv' -o -name 'stall-alerts.tsv' -o -name 'stall-cooldown.tsv' -o -name 'stall-anomalies.tsv' -o -name 'stall-notify.last' \) \
      2>/dev/null | LC_ALL=C sort)
  fi
}

# 常驻 watcher 的写面：这些路径每轮都被业务写入（scan-locks 的 round/heartbeat/log、
# ticket-watch 的 pending/stall 账本），本机常驻时逐字节相等无法成立。其余路径
#（尤其 bot-projects.md）仍逐字节比对，不一致就是测试泄漏。
prod_state_live_path() { # <相对 <prod_home>/.orca 的路径>
  case "${1:-}" in
    scan-locks/*) return 0 ;;
    ticket-watch/*)
      case "${1##*/}" in
        pending.tsv | pending-gate.tsv | stall-alerts.tsv | stall-cooldown.tsv | stall-anomalies.tsv | stall-notify.last) return 0 ;;
      esac
      ;;
  esac
  return 1
}

prod_state_changed_paths() { # <before_snapshot> <after_snapshot>
  local before_f after_f
  before_f="$(mktemp "${TMPDIR:-/tmp}/prod-state-before.XXXXXX")"
  after_f="$(mktemp "${TMPDIR:-/tmp}/prod-state-after.XXXXXX")"
  printf '%s\n' "${1:-}" >"$before_f"
  printf '%s\n' "${2:-}" >"$after_f"
  awk '
    FNR == NR { if (NF) before[$1] = $2; next }
    NF { now[$1] = $2 }
    END {
      for (p in before) {
        if (!(p in now)) print "消失 " p
        else if (before[p] != now[p]) print "改动 " p
      }
      for (p in now) if (!(p in before)) print "新增 " p
    }
  ' "$before_f" "$after_f" | LC_ALL=C sort
  rm -f "$before_f" "$after_f"
}

prod_state_marker_hits() { # <prod_home> <marker>...
  local prod_home="${1:-$HOME}" base m d hits
  base="$prod_home/.orca"
  shift
  [ "$#" -gt 0 ] || return 0
  for m in "$@"; do
    [ -n "$m" ] || continue
    for d in "$base/bot-projects.md" "$base/scan-locks" "$base/ticket-watch"; do
      [ -e "$d" ] || continue
      hits="$(grep -rIlF -- "$m" "$d" 2>/dev/null | head -3)"
      [ -n "$hits" ] && printf '%s\n' "$hits"
    done
  done
}

# 0 = 前后逐字节一致；3 = 只有 live 写面变化且无测试标记；1 = 真泄漏。
# stdout 是人读的结论（调用方 %s 进失败信息），退出码给判定。只读生产 state，不写入。
prod_state_verdict() { # <prod_home> <before_snapshot> [test_marker...]
  local prod_home="${1:-$HOME}" before="${2:-}" after changed line rel
  local leaks="" churn="" hits
  shift 2
  after="$(prod_state_snapshot "$prod_home")"
  if [ "$after" = "$before" ]; then
    printf '一致：生产 ~/.orca 关键 state 前后 sha256 相同\n'
    return 0
  fi
  hits="$(prod_state_marker_hits "$prod_home" "$@")"
  if [ -n "$hits" ]; then
    printf '真泄漏：生产 state 出现本测试的临时路径\n%s\n' "$(printf '%s' "$hits" | head -3)"
    return 1
  fi
  changed="$(prod_state_changed_paths "$before" "$after")"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    rel="${line#* }"
    if prod_state_live_path "$rel"; then
      churn="$churn
  $line"
    else
      leaks="$leaks
  $line"
    fi
  done <<EOF
$changed
EOF
  if [ -n "$leaks" ]; then
    printf '真泄漏：生产 state 的非 live 路径被改动/增删%s\n' "$leaks"
    return 1
  fi
  printf '常驻 watcher 并发热点：%s\n' "$(printf '%s' "$churn" | wc -l | tr -d ' ')"
  return 3
}
