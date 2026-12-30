#!/usr/bin/env bash
# test_isolation_lib.sh 三层 verdict 的临时夹具自检：
#   prod_state_live_path 只认 watcher live 写面；prod_state_changed_paths 输出 改动/新增/消失 且 LC_ALL=C 排序；
#   prod_state_marker_hits 在 bot-projects.md / scan-locks / ticket-watch 中 grep -rIlF；
#   prod_state_verdict 三态：一致 -> 0；只改 live 且无 marker -> 3；非 live 改动或 marker -> 1；不修改生产 state。
# 全程只用临时 HOME，不读不写生产 ~/.orca。
#
# 用法：./scripts/tests/test-isolation-verdict.sh
# 退出码：0 全过；1 有失败。
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck disable=SC1091
. "$ROOT/scripts/tests/test_isolation_lib.sh"

WORK="$(mktemp -d "${TMPDIR:-/tmp}/iso-verdict-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
export HOME="$WORK/home"
mkdir -p "$HOME/.orca/scan-locks" "$HOME/.orca/ticket-watch"
case "$HOME" in "$WORK"/*) ;; *) echo "测试隔离失败：HOME 不在临时目录：$HOME" >&2; exit 2 ;; esac

PASS=0
FAIL=0
FAILED_NAMES=""
ok() { PASS=$((PASS + 1)); printf '  \033[32m✓\033[0m %s\n' "$1"; }
bad() {
  FAIL=$((FAIL + 1))
  FAILED_NAMES="$FAILED_NAMES
  - $1${2:+（$2）}"
  printf '  \033[31m✗\033[0m %s\n' "$1"
  [ -n "${2:-}" ] && printf '      %s\n' "$2"
}
contains() { # <haystack> <needle>
  printf '%s' "$1" | grep -Fq -- "$2"
}

BASE="$HOME/.orca"
printf 'acme-api /tmp/acme-api\n' > "$BASE/bot-projects.md"
printf '{"round":1}\n' > "$BASE/scan-locks/round.json"
printf 'dev\tin-progress\n' > "$BASE/ticket-watch/pending.tsv"
printf 'dev\tgate\n' > "$BASE/ticket-watch/pending-gate.tsv"
printf 'dev\tstall\n' > "$BASE/ticket-watch/stall-alerts.tsv"
printf 'dev\tcooldown\n' > "$BASE/ticket-watch/stall-cooldown.tsv"
printf '123\n' > "$BASE/ticket-watch/stall-notify.last"
printf 'stall log\n' > "$BASE/ticket-watch/stall.log"
printf 'min_interval=60\n' > "$BASE/ticket-watch/stall.conf"
printf 'in-progress\t1\n' > "$BASE/ticket-watch/status.tsv"

printf '\n\033[1m1. live 写面判定\033[0m\n'
for p in \
  scan-locks/round.json \
  scan-locks/nested/heartbeat.log \
  ticket-watch/pending.tsv \
  ticket-watch/pending-gate.tsv \
  ticket-watch/stall-alerts.tsv \
  ticket-watch/stall-cooldown.tsv \
  ticket-watch/stall-notify.last; do
  if prod_state_live_path "$p"; then ok "live: $p"; else bad "live: $p" '应判为 live 写面'; fi
done
for p in bot-projects.md ticket-watch/stall.log ticket-watch/stall.conf ticket-watch/status.tsv scan-locks ticket-watch ''; do
  if prod_state_live_path "$p"; then bad "非 live: ${p:-（空）}" '不应判为 live 写面'; else ok "非 live: ${p:-（空）}"; fi
done

printf '\n\033[1m2. changed_paths 格式与排序\033[0m\n'
BEFORE_PATHS="$(printf 'bot-projects.md aaa\nscan-locks/round.json bbb\nticket-watch/pending.tsv ccc\nticket-watch/stall-alerts.tsv ddd')"
AFTER_PATHS="$(printf 'bot-projects.md aaa\nscan-locks/round.json xxx\nscan-locks/new.txt yyy\nticket-watch/pending.tsv ccc')"
CHANGED="$(prod_state_changed_paths "$BEFORE_PATHS" "$AFTER_PATHS")"
EXPECTED="$(printf '%s\n' '改动 scan-locks/round.json' '新增 scan-locks/new.txt' '消失 ticket-watch/stall-alerts.tsv' | LC_ALL=C sort)"
[ "$CHANGED" = "$EXPECTED" ] && ok '输出 改动/新增/消失 <relpath>' || bad '输出 改动/新增/消失 <relpath>' "$CHANGED"
[ "$(printf '%s\n' "$CHANGED" | LC_ALL=C sort)" = "$CHANGED" ] && ok '输出按 LC_ALL=C sort 排序' || bad '输出按 LC_ALL=C sort 排序' "$CHANGED"
[ -z "$(prod_state_changed_paths "$BEFORE_PATHS" "$BEFORE_PATHS")" ] && ok '相同快照无变化行' || bad '相同快照无变化行' '仍有输出'

printf '\n\033[1m3. 快照覆盖（含 stall-cooldown.tsv）\033[0m\n'
SNAP="$(prod_state_snapshot "$HOME")"
for key in bot-projects.md scan-locks/round.json ticket-watch/pending.tsv ticket-watch/pending-gate.tsv ticket-watch/stall-alerts.tsv ticket-watch/stall-cooldown.tsv ticket-watch/stall-notify.last; do
  if printf '%s\n' "$SNAP" | grep -q "^$key "; then ok "快照包含 $key"; else bad "快照包含 $key" "$SNAP"; fi
done
if printf '%s\n' "$SNAP" | grep -q 'ticket-watch/stall.log '; then bad '快照不含非关键 state' 'stall.log 不应在快照内'; else ok '快照不含非关键 state'; fi

printf '\n\033[1m4. verdict 三态（临时 HOME 夹具）\033[0m\n'
MARKER="$WORK/iso-verdict-marker-$$"
BEFORE="$(prod_state_snapshot "$HOME")"
OUT="$(prod_state_verdict "$HOME" "$BEFORE" "$MARKER")"
RC=$?
[ "$RC" -eq 0 ] && ok '一致 -> rc=0' || bad '一致 -> rc=0' "rc=${RC} out=${OUT}"
contains "$OUT" '一致' && ok '一致结论可读' || bad '一致结论可读' "$OUT"
[ "$(prod_state_snapshot "$HOME")" = "$BEFORE" ] && ok '一致判定不修改 state' || bad '一致判定不修改 state' 'state 变了'

printf '{"round":2}\n' > "$BASE/scan-locks/round.json"
printf 'dev\tready\n' > "$BASE/ticket-watch/pending.tsv"
LIVE_SNAP="$(prod_state_snapshot "$HOME")"
OUT="$(prod_state_verdict "$HOME" "$BEFORE" "$MARKER")"
RC=$?
[ "$RC" -eq 3 ] && ok '只改 live 且无 marker -> rc=3' || bad '只改 live 且无 marker -> rc=3' "rc=${RC} out=${OUT}"
contains "$OUT" '常驻 watcher 并发热点：2' && ok 'rc=3 结论含热点数 2' || bad 'rc=3 结论含热点数 2' "$OUT"
[ "$(prod_state_snapshot "$HOME")" = "$LIVE_SNAP" ] && ok 'rc=3 判定不修改 state' || bad 'rc=3 判定不修改 state' 'state 变了'

BEFORE="$(prod_state_snapshot "$HOME")"
printf 'acme-api /tmp/changed\n' >> "$BASE/bot-projects.md"
OUT="$(prod_state_verdict "$HOME" "$BEFORE" "$MARKER")"
RC=$?
[ "$RC" -eq 1 ] && ok '改非 live（bot-projects.md）-> rc=1' || bad '改非 live（bot-projects.md）-> rc=1' "rc=${RC} out=${OUT}"
contains "$OUT" '真泄漏' && contains "$OUT" 'bot-projects.md' && ok 'rc=1 结论指明非 live 路径' || bad 'rc=1 结论指明非 live 路径' "$OUT"

printf '\n\033[1m5. marker 命中\033[0m\n'
BEFORE="$(prod_state_snapshot "$HOME")"
MARK1="iso-verdict-marker-live-$$"
printf 'dev\tstall %s\n' "$MARK1" >> "$BASE/ticket-watch/stall-alerts.tsv"
HITS="$(prod_state_marker_hits "$HOME" "$MARK1")"
contains "$HITS" 'ticket-watch/stall-alerts.tsv' && ok 'marker_hits 命中 ticket-watch' || bad 'marker_hits 命中 ticket-watch' "$HITS"
OUT="$(prod_state_verdict "$HOME" "$BEFORE" "$MARK1")"
RC=$?
[ "$RC" -eq 1 ] && ok 'live 文件出现 marker -> rc=1' || bad 'live 文件出现 marker -> rc=1' "rc=${RC} out=${OUT}"
contains "$OUT" '真泄漏' && ok 'marker 结论标明真泄漏' || bad 'marker 结论标明真泄漏' "$OUT"

MARK2="iso-verdict-marker-registry-$$"
printf '%s\n' "$MARK2" >> "$BASE/bot-projects.md"
HITS="$(prod_state_marker_hits "$HOME" "$MARK2")"
contains "$HITS" 'bot-projects.md' && ok 'marker_hits 命中 bot-projects.md' || bad 'marker_hits 命中 bot-projects.md' "$HITS"
OUT="$(prod_state_verdict "$HOME" "$BEFORE" "$MARK2")"
RC=$?
[ "$RC" -eq 1 ] && ok 'bot-projects.md 出现 marker -> rc=1' || bad 'bot-projects.md 出现 marker -> rc=1' "rc=${RC} out=${OUT}"

printf '\n\033[1m6. 非 live 路径消失\033[0m\n'
BEFORE="$(prod_state_snapshot "$HOME")"
rm -f "$BASE/bot-projects.md"
OUT="$(prod_state_verdict "$HOME" "$BEFORE" "$MARKER")"
RC=$?
[ "$RC" -eq 1 ] && ok '非 live 路径消失 -> rc=1' || bad '非 live 路径消失 -> rc=1' "rc=${RC} out=${OUT}"
contains "$OUT" '消失 bot-projects.md' && ok 'rc=1 结论指明消失路径' || bad 'rc=1 结论指明消失路径' "$OUT"

printf '\n\033[1m结果：%d 通过，%d 失败\033[0m\n' "$PASS" "$FAIL"
if [ "$FAIL" -gt 0 ]; then
  printf '%s\n' "$FAILED_NAMES"
  exit 1
fi
