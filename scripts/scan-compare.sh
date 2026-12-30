#!/usr/bin/env bash
# scan-compare.sh <项目目录|slug> [--board-cli <path>] [--plugin-slug <slug>] [--registry <path>] [--json]
#
# 双源比对「哪些票、什么状态」：Bot 现在用的 grep（.scratch 工作树）vs S1 的 board CLI
# （--json --no-fetch --local）。零差异才建议把扫描切到 board。
#
# 比对三件事：只在 grep 的票、只在 board 的票、状态不一致的票。
# 不比对 node/等待时长/归因 —— 那些是 board 的增量，不影响派工判定。
#
# 退出码：0 两源一致 / 1 有差异（逐条列出）/ 2 用法或环境问题
set -uo pipefail

usage() { sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//'; }

ARG="${1:-}"
[ -n "$ARG" ] || { usage >&2; exit 2; }
shift || true

BOARD_CLI="${BOARD_CLI:-}"
REGISTRY="${BOARD_REGISTRY:-$HOME/.orca/bot-projects.md}"
PLUGIN_SLUG="${BOARD_PLUGIN_SLUG:-acme-plugin}"
JSON_OUT=0
while [ $# -gt 0 ]; do
  case "$1" in
    --board-cli) BOARD_CLI="${2:-}"; shift ;;
    --plugin-slug) PLUGIN_SLUG="${2:-}"; shift ;;
    --registry) REGISTRY="${2:-}"; shift ;;
    --json) JSON_OUT=1 ;;
    -h | --help) usage; exit 0 ;;
    *) echo "未知参数：$1" >&2; exit 2 ;;
  esac
  shift
done

registry_path() {
  local file="${2:-$REGISTRY}"
  [ -f "$file" ] || return 0
  awk -F'|' -v slug="$1" '$2 ~ "^ *" slug " *$" { gsub(/^ +| +$/, "", $3); print $3 }' "$file" | head -1
}

if [ -d "$ARG" ]; then
  REPO="$(cd "$ARG" && git rev-parse --show-toplevel 2>/dev/null)" || { echo "不是 git 仓库：$ARG" >&2; exit 2; }
  SLUG="$(basename "$REPO")"
else
  SLUG="$ARG"
  REPO="$(registry_path "$SLUG")"
  [ -n "$REPO" ] || { echo "注册表里没有 ${SLUG}（${REGISTRY}）" >&2; exit 2; }
fi
[ -d "$REPO/.scratch" ] || { echo "项目没有 .scratch/：$REPO" >&2; exit 2; }

if [ -z "$BOARD_CLI" ]; then
  PLUGIN_REPO="$(registry_path "$PLUGIN_SLUG" "$REGISTRY")"
  if [ -z "$PLUGIN_REPO" ]; then
    echo "找不到 board CLI：注册表（${REGISTRY}）里没有插件 ${PLUGIN_SLUG}（或其路径为空）" >&2
    echo "用 --board-cli <path/to/board.ts> 或 --plugin-slug <slug> 指定" >&2
    exit 2
  fi
  BOARD_CLI="${PLUGIN_REPO}/cli/board.ts"
  if [ ! -f "$BOARD_CLI" ]; then
    echo "找不到 board CLI：插件 ${PLUGIN_SLUG} 缺少 ${BOARD_CLI}" >&2
    echo "用 --board-cli <path/to/board.ts> 或 --plugin-slug <slug> 指定" >&2
    exit 2
  fi
fi
[ -f "$BOARD_CLI" ] || {
  echo "找不到 board CLI：文件不存在 ${BOARD_CLI}" >&2
  echo "用 --board-cli <path/to/board.ts> 或 --plugin-slug <slug> 指定" >&2
  exit 2
}

DIRTY="$(git -C "$REPO" status --porcelain -- .scratch 2>/dev/null)"
if [ -n "$DIRTY" ]; then
  echo "警告：工作树有未提交的票改动，grep 源看到的是工作树、board 源看到的是本分支 HEAD" >&2
fi

python3 - "$REPO" "$SLUG" "$BOARD_CLI" "$JSON_OUT" "$REGISTRY" <<'PY'
import glob, json, os, re, subprocess, sys

repo, slug, cli, json_out, registry = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4] == '1', sys.argv[5]

grep_side = {}
for f in sorted(glob.glob(os.path.join(repo, '.scratch', '*', 'issues', '*.md'))):
    name = os.path.basename(f)
    num = name.split('-')[0]
    m = re.search(r'^\*\*Status:\*\*\s*(.*)$', open(f, encoding='utf-8').read(), re.M)
    key = f'{os.path.basename(os.path.dirname(os.path.dirname(f)))}/{num}'
    # 按语义比：board 会去反引号并归一大小写，grep 源也照同一口径，避免把写法差报成行为差。
    raw = m.group(1).strip().lower() if m else '<no-status>'
    grep_side[key] = re.sub(r'^`+|`+$', '', raw)

proc = subprocess.run(['node', cli, '--project', slug, '--json', '--no-fetch', '--local', '--registry', registry],
                      capture_output=True, text=True)
if proc.returncode != 0 or not proc.stdout.strip():
    print(f'board CLI 失败（exit {proc.returncode}）：{(proc.stderr or proc.stdout).strip()[:400]}', file=sys.stderr)
    sys.exit(2)
try:
    board = json.loads(proc.stdout)
except json.JSONDecodeError as e:
    print(f'board CLI 输出不是 JSON：{e}', file=sys.stderr)
    sys.exit(2)

board_side = {t['key']: (t.get('status') or '').strip().lower() for t in board.get('tickets', [])}
only_grep = sorted(set(grep_side) - set(board_side))
only_board = sorted(set(board_side) - set(grep_side))
diff = sorted(k for k in set(grep_side) & set(board_side) if grep_side[k] != board_side[k])
board_errors = board.get('errors') or []

if json_out:
    print(json.dumps({
        'slug': slug, 'repo': repo,
        'grepCount': len(grep_side), 'boardCount': len(board_side),
        'onlyGrep': only_grep, 'onlyBoard': only_board,
        'statusDiff': [{'key': k, 'grep': grep_side[k], 'board': board_side[k]} for k in diff],
        'boardErrors': board_errors,
        'ok': not (only_grep or only_board or diff or board_errors),
    }, ensure_ascii=False, indent=2))
    sys.exit(0 if not (only_grep or only_board or diff or board_errors) else 1)

print(f'项目 {slug}（{repo}）')
print(f'  grep .scratch : {len(grep_side):3d} 票')
print(f'  board --json  : {len(board_side):3d} 票')
if only_grep:
    print(f'\n只在 grep（{len(only_grep)}）：')
    for k in only_grep:
        print(f'  {k}  status={grep_side[k]}')
if only_board:
    print(f'\n只在 board（{len(only_board)}）：')
    for k in only_board:
        print(f'  {k}  status={board_side[k]}')
if diff:
    print(f'\n状态不一致（{len(diff)}）：')
    for k in diff:
        print(f'  {k}  grep={grep_side[k]}  board={board_side[k]}')
if board_errors:
    print(f'\nboard 报错（{len(board_errors)}）：')
    for e in board_errors[:10]:
        print(f'  {e}')
ok = not (only_grep or only_board or diff or board_errors)
print('\n== 两源一致 ==' if ok else '\n== 有差异，先别切扫描 ==')
sys.exit(0 if ok else 1)
PY
