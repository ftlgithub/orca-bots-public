#!/usr/bin/env bash
# 测试隔离辅助（item 92）：生产 ~/.orca 关键 state 的 sha256 快照，供测试做前后断言。
# 文件名刻意不含 test- 前缀，避免被 test-all.sh 的 scripts/tests/test-*.sh glob 当成独立套件。

iso_sha256() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

# 只覆盖测试可能误写的生产 key state：注册表、scan-locks、ticket-watch 的 pending/stall 状态。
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
      \( -name 'pending.tsv' -o -name 'pending-gate.tsv' -o -name 'stall-alerts.tsv' -o -name 'stall-cooldown.tsv' -o -name 'stall-notify.last' \) \
      2>/dev/null | LC_ALL=C sort)
  fi
}
