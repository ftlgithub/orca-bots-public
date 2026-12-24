#!/usr/bin/env bash
# shadow-watch.sh <project-slug> —— S3 灰度的 shadow 采样器（给 hourly precheck 用）。
#
# 每次运行：跑一次门禁 A（gate-a-shadow.sh --slug <slug> --json），把结果追加到
# ~/.orca/runtime/<slug>/shadow.jsonl。
#
# 退出码是给 precheck 用的：
#   0 → 有差异/失败，叫醒 Bot 去通知 owner
#   1 → 一致，跳过（不产生 session，零 token）
#
# 用法：shadow-watch.sh <slug>
set -uo pipefail

SLUG="${1:-}"
[ -n "$SLUG" ] || { echo "用法：shadow-watch.sh <project-slug>" >&2; exit 2; }

# gate-a-shadow 需要 orca-bots 仓库上下文（handoff.md、注册表），按注册表定位。
GATE="${GATE_A_SHADOW:-}"
if [ -z "$GATE" ]; then
  BOTS_REPO="$(awk -F'|' '$2 ~ /^ *orca-bots *$/ { gsub(/^ +| +$/, "", $3); print $3 }' "$HOME/.orca/bot-projects.md" 2>/dev/null | head -1)"
  [ -n "$BOTS_REPO" ] && GATE="$BOTS_REPO/scripts/gate-a-shadow.sh"
fi
[ -x "$GATE" ] || { echo "找不到 gate-a-shadow.sh：${GATE:-未定位到 orca-bots}" >&2; exit 0; }

DIR="$HOME/.orca/runtime/$SLUG"
mkdir -p "$DIR"
OUT="$DIR/shadow.jsonl"

JSON="$("$GATE" --slug "$SLUG" --json 2>/dev/null)" || true

set +e
python3 - "$OUT" "$JSON" <<'PY'
import json, sys, time
out, raw = sys.argv[1], sys.argv[2]
try:
    doc = json.loads(raw)
except Exception:
    doc = {'ok': False, 'error': 'gate-a-shadow 输出不是 JSON', 'checks': []}
bad = [c for c in (doc.get('checks') or []) if not c.get('ok')]
line = {
    'ts': time.strftime('%Y-%m-%dT%H:%M:%SZ', time.gmtime()),
    'ok': bool(doc.get('ok')),
    'checks': len(doc.get('checks') or []),
    'failed': [{'title': c.get('title'), 'detail': c.get('detail')} for c in bad],
}
if doc.get('error'):
    line['error'] = doc['error']
with open(out, 'a', encoding='utf-8') as fh:
    fh.write(json.dumps(line, ensure_ascii=False) + '\n')
print(('OK' if line['ok'] else 'FAIL') + f" checks={line['checks']} failed={len(line['failed'])}")
sys.exit(0 if line['ok'] else 1)
PY
rc=$?
# precheck 语义：失败才叫醒（0），一致就跳过（1）
if [ "$rc" -eq 0 ]; then exit 1; else exit 0; fi
