#!/usr/bin/env bash
# gate-a-shadow.sh [--slug <项目 slug>] [--pipeline-repo <dir>] [--ref <git ref>] [--json]
#
# S3 门禁 A 的 shadow 对比：证明 pipeline.yaml 编译出的 effective 与**当前真实行为**一致。
#
# 基线是 ref（默认 origin 的默认分支），不是工作树。读图之前先断言检出没有漂移：
#   - HEAD == ref（本地未推 commit 会让 HEAD 领先 ref）
#   - tracked 文件干净（switch-log 自身除外；未跟踪文件不算脏）
#   - 工作树 pipeline.yaml 与 ref 内容逐字一致
# 任一不满足即退出 2 并说明原因，绝不拿工作树冒充 ref。实际比对的 ref commit、
# 时间、source_hash、结果追加到项目 .scratch/runtime-effective/switch-log.md；
# --json 在追加之后打印，带 logged 字段，写失败时消费方看得到 logged=false。
#
# 比对三块，再自检校验器能不能拦住已知非法图：
#
#   1. scan：effective 的每节点扫描状态 vs 线上 automation 的 precheck（dev 读 dev-precheck.sh）
#   2. write：effective 的写状态 vs handoff.md §3 状态机表里的「谁把它设成这个状态」
#   3. working / off_graph：in-progress 的写者、hold / needs-decision 的归属
#
# 退出码：0 全部一致且校验器自检通过 / 1 有差异或自检失败 / 2 用法、环境或检出漂移
# （--slug / --pipeline-repo / --ref 缺值或空值按用法错误退出 2，不回退默认值）
set -uo pipefail

usage() { sed -n '2,21p' "$0" | sed 's/^# \{0,1\}//'; }

SLUG=""
PIPELINE_SLUG="${PIPELINE_SLUG:-}"
PIPELINE_REPO="${PIPELINE_REPO:-}"
REF=""
JSON_OUT=0
while [ $# -gt 0 ]; do
  case "$1" in
    --slug)
      [ $# -ge 2 ] && [ -n "${2:-}" ] || { echo "--slug 需要一个非空值" >&2; exit 2; }
      SLUG="$2"; shift ;;
    --pipeline-repo)
      [ $# -ge 2 ] && [ -n "${2:-}" ] || { echo "--pipeline-repo 需要一个非空值" >&2; exit 2; }
      PIPELINE_REPO="$2"; shift ;;
    --ref)
      [ $# -ge 2 ] && [ -n "${2:-}" ] || { echo "--ref 需要一个非空值" >&2; exit 2; }
      REF="$2"; shift ;;
    --json) JSON_OUT=1 ;;
    -h | --help) usage; exit 0 ;;
    *) echo "未知参数：$1" >&2; exit 2 ;;
  esac
  shift
done

[ -n "$SLUG" ] || { echo "用法错误：必须用 --slug <项目 slug> 指定项目" >&2; exit 2; }

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
REGISTRY="$HOME/.orca/bot-projects.md"
[ -f "$REGISTRY" ] || { echo "缺少项目注册表：$REGISTRY" >&2; exit 2; }

PROJECT="$(awk -F'|' -v slug="$SLUG" '$2 ~ "^ *" slug " *$" { gsub(/^ +| +$/, "", $3); print $3 }' "$REGISTRY" | head -1)"
[ -n "$PROJECT" ] || { echo "注册表里没有 ${SLUG}" >&2; exit 2; }

TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT

# 以 ref 为基线：漂移失败时按 --json 与否给出机器/人两类输出，绝不回退到工作树。
fail() { # <短原因> [细节]
  local reason="${1:-}" detail="${2:-}"
  if [ "$JSON_OUT" = 1 ]; then
    python3 - "$SLUG" "$REF" "${REF_COMMIT:-}" "$reason" "$detail" <<'PY'
import json, sys
slug, ref, commit, reason, detail = sys.argv[1:6]
print(json.dumps({'slug': slug,
                  'ref': {'name': ref, 'commit': commit},
                  'checks': [], 'ok': False,
                  'error': f'{reason}：{detail}' if detail else reason},
                 ensure_ascii=False, indent=2))
PY
  else
    printf '门禁 A 无法以 ref 为基线：%s\n' "$reason" >&2
    [ -n "$detail" ] && printf '%s\n' "$detail" >&2
  fi
  exit 2
}

# ---- 解析 ref：origin/HEAD 覆盖常态；兜底读注册表 default_branch，不按 main/master 位置猜 ----
if [ -z "$REF" ]; then
  REF="$(git -C "$PROJECT" symbolic-ref --quiet refs/remotes/origin/HEAD 2>/dev/null || true)"
fi
if [ -z "$REF" ]; then
  DEFAULT_BRANCH="$(awk -F'|' -v slug="$SLUG" '$2 ~ "^ *" slug " *$" { gsub(/^ +| +$/, "", $5); print $5 }' "$REGISTRY" | head -1)"
  if [ -n "$DEFAULT_BRANCH" ]; then
    candidate="refs/remotes/origin/${DEFAULT_BRANCH}"
    if git -C "$PROJECT" rev-parse --verify --quiet "${candidate}^{commit}" >/dev/null 2>&1; then
      REF="$candidate"
    fi
  fi
fi
[ -n "$REF" ] || fail "找不到 ref" "项目没有 origin 默认分支、注册表也没有 default_branch；用 --ref <ref> 指定"

REF_COMMIT="$(git -C "$PROJECT" rev-parse --verify --quiet "${REF}^{commit}" 2>/dev/null || true)"
[ -n "$REF_COMMIT" ] || fail "ref 不存在" "${REF}（${PROJECT}）"

# ---- 断言检出没有漂移：本地未推 commit / 脏工作树 / 工作树与 ref 不一致 ----
HEAD_COMMIT="$(git -C "$PROJECT" rev-parse --verify --quiet 'HEAD^{commit}' 2>/dev/null || true)"
[ -n "$HEAD_COMMIT" ] || fail "工作树没有 HEAD" "$PROJECT"
if [ "$HEAD_COMMIT" != "$REF_COMMIT" ]; then
  if git -C "$PROJECT" merge-base --is-ancestor "$REF_COMMIT" "$HEAD_COMMIT" 2>/dev/null; then
    fail "本地有未推 commit" "HEAD ${HEAD_COMMIT:0:12} 领先 ref ${REF}（${REF_COMMIT:0:12}）"
  fi
  fail "工作树检出与 ref 不一致" "HEAD ${HEAD_COMMIT:0:12} 不是 ref ${REF}（${REF_COMMIT:0:12}）的后代"
fi
DIRTY="$(git -C "$PROJECT" status --porcelain --untracked-files=no 2>/dev/null | grep -vF '.scratch/runtime-effective/switch-log.md' || true)"
[ -z "$DIRTY" ] || fail "脏工作树" "tracked 文件有改动：
$DIRTY"
REF_PIPE="$TMP/ref-pipeline.yaml"
git -C "$PROJECT" show "${REF_COMMIT}:./pipeline.yaml" >"$REF_PIPE" 2>/dev/null ||
  fail "ref 中没有 pipeline.yaml" "${REF}（${REF_COMMIT}）"
cmp -s "$REF_PIPE" "$PROJECT/pipeline.yaml" ||
  fail "工作树 pipeline.yaml 与 ref 内容不一致" "${REF}（${REF_COMMIT}）"

# ---- pipeline CLI ----
if [ -z "$PIPELINE_REPO" ]; then
  [ -n "$PIPELINE_SLUG" ] && PIPELINE_REPO="$(awk -F'|' -v slug="$PIPELINE_SLUG" '$2 ~ "^ *" slug " *$" { gsub(/^ +| +$/, "", $3); print $3 }' "$REGISTRY" | head -1)"
fi
[ -n "$PIPELINE_REPO" ] && [ -f "$PIPELINE_REPO/cli/pipeline.ts" ] || {
  echo "找不到 pipeline CLI；用 --pipeline-repo 指向插件 CLI 检出，或设置 PIPELINE_SLUG 并在注册表登记" >&2
  exit 2
}

EFF="$TMP/effective.json"; AUS="$TMP/automations.json"
node "$PIPELINE_REPO/cli/pipeline.ts" show --project "$PROJECT" --ref "$REF_COMMIT" --json >"$EFF" 2>/dev/null || {
  echo "pipeline show 失败（$PROJECT@${REF_COMMIT:0:12}）" >&2
  exit 2
}
orca automations list --json >"$AUS" 2>/dev/null || {
  echo "orca automations list 失败" >&2
  exit 2
}

python3 - "$ROOT" "$SLUG" "$EFF" "$AUS" "$JSON_OUT" "$PIPELINE_REPO" "$PROJECT" "$REF_COMMIT" "$REF" "$REF_PIPE" <<'PY'
import datetime, hashlib, json, os, re, subprocess, sys, tempfile

(root, slug, eff_path, aus_path, json_out, pipe_repo, project,
 ref_commit, ref_name, ref_pipe) = sys.argv[1:11]
json_out = json_out == '1'
eff = json.load(open(eff_path))
aus = json.load(open(aus_path))['result']['automations']
ref_text = open(ref_pipe, encoding='utf-8').read()

NODE_OF_BOT = {'spec-butler': 'spec', 'dev-butler': 'dev', 'review-butler': 'review',
               'qa-butler': 'qa', 'merge-butler': 'merge'}
results = []          # (kind, ok, title, detail)
def check(kind, ok, title, detail=''):
    results.append({'kind': kind, 'ok': ok, 'title': title, 'detail': detail})

# ---------- 1. scan vs 线上 precheck ----------
live_scan = {}
for a in aus:
    name = a.get('name', '')
    if not name.endswith('· ' + slug):
        continue
    pc = (a.get('precheck') or {}).get('command', '')
    m = re.search(r'scan-claim\.sh claim (\S+) ([^"\']+)', pc)
    if m:
        bot, states = m.group(1), m.group(2)
        live_scan[NODE_OF_BOT.get(bot + '-butler', bot)] = sorted(s.strip() for s in states.split('|') if s.strip())
        continue
    if 'dev-precheck.sh' in pc:
        script = os.path.expanduser('~/.orca/bin/dev-precheck.sh')
        if os.path.exists(script):
            mm = re.search(r"claim dev '([^']+)'", open(script, encoding='utf-8').read())
            if mm:
                live_scan['dev'] = sorted(s.strip() for s in mm.group(1).split('|') if s.strip())

for node, spec in eff['nodes'].items():
    want = sorted(spec.get('scan') or [])
    got = live_scan.get(node)
    if got is None:
        check('scan', False, f'scan {node}', f'effective={",".join(want)}  线上=找不到该节点的 automation')
    else:
        check('scan', want == got, f'scan {node}', f'effective={",".join(want)}  线上={",".join(got)}')

# ---------- 2. write vs handoff §3 ----------
BOT_WORDS = {'spec': 'spec', 'dev': 'dev', 'review': 'review', 'qa': 'qa', 'merge': 'merge'}
handoff = open(os.path.join(root, 'handoff.md'), encoding='utf-8').read()
table = {}
for line in handoff.splitlines():
    m = re.match(r'^\|\s*`([a-z-]+)`\s*\|.*\|\s*([^|]*?)\s*\|\s*[^|]*\|\s*$', line)
    if not m:
        continue
    status, writers = m.group(1), m.group(2)
    nodes = set()
    for word, node in BOT_WORDS.items():
        if re.search(word, writers, re.I):
            nodes.add(node)
    if nodes:
        table[status] = sorted(nodes)

eff_writers = {}
for node, spec in eff['nodes'].items():
    written = list((spec.get('write') or {}).values())
    if spec.get('working'):
        written.append(spec['working'])   # working 也是该节点写的状态（dev 的 in-progress）
    for status in written:
        eff_writers.setdefault(status, set()).add(node)
eff_writers = {k: sorted(v) for k, v in eff_writers.items()}

for status in sorted(set(table) | set(eff_writers)):
    a, b = eff_writers.get(status, []), table.get(status, [])
    check('write', a == b, f'write {status}', f'effective={",".join(a) or "-"}  handoff={",".join(b) or "-"}')

# ---------- 3. working / off_graph ----------
working = sorted(n for n, s in eff['nodes'].items() if s.get('working'))
check('working', working == ['dev'], 'working 状态', f'effective={",".join(working)}  期望=dev')
off = sorted(eff.get('off_graph') or [])
check('off_graph', off == ['hold', 'needs-decision'], 'off_graph', f'effective={",".join(off)}  期望=hold,needs-decision')

# ---------- 4. 校验器自检 ----------
base = ref_text
fixtures = {
    'unreachable-node': (lambda s: s.replace('  - { id: merge, bot: merge-butler }',
                                             '  - { id: merge, bot: merge-butler }\n  - { id: ghost, bot: ghost-butler }'),
                         {'unreachable-node'}),
    'done-two-producers': (lambda s: s.replace('  - { from: merge.pass, status: done, to: ["@done"] }',
                                               '  - { from: merge.pass, status: done, to: ["@done"] }\n'
                                               '  - { from: qa.fail, status: done, to: ["@done"] }'),
                           {'duplicate-from', 'multi-producer', 'done-producer-count', 'invalid-target-count'}),
    'two-consumers': (lambda s: s.replace('  - { from: dev.pass, status: in-review, to: [review] }',
                                          '  - { from: dev.pass, status: in-review, to: [review, qa] }'),
                      {'invalid-target-count', 'multiple-consumers'}),
    'no-done-path': (lambda s: s.replace('  - { from: merge.pass, status: done, to: ["@done"] }\n', ''),
                     {'no-done-path', 'done-producer-count'}),
    'invalid-on-disable': (lambda s: s.replace('{ id: review, bot: review-butler }',
                                               '{ id: review, bot: review-butler, on_disable: nonsense }'),
                           {'invalid-field', 'invalid-on-disable'}),
}
for name, (mutate, expect) in fixtures.items():
    d = tempfile.mkdtemp()
    open(os.path.join(d, 'pipeline.yaml'), 'w', encoding='utf-8').write(mutate(base))
    p = subprocess.run(['node', os.path.join(pipe_repo, 'cli', 'pipeline.ts'),
                        'validate', '--project', d, '--working-tree', '--json'],
                       capture_output=True, text=True)
    codes = set()
    try:
        doc = json.loads(p.stdout)
        codes = {i.get('code') for i in doc.get('issues', []) if i.get('severity') == 'error'}
    except Exception:
        pass
    ok = p.returncode == 1 and bool(codes & expect)
    check('validator', ok, f'validator {name}', f'exit={p.returncode} codes={",".join(sorted(c for c in codes if c)) or "-"}')

bad = [r for r in results if not r['ok']]
ref = {'name': ref_name, 'commit': ref_commit}

# ---------- 5. ref commit / 时间 / source_hash / 结果 追加 switch-log ----------
def source_hash(text):
    # 与 pipeline CLI 的 sourceHash 契约一致：去 BOM、CRLF→LF、去尾部换行后补一个、sha256。
    if text.startswith('\ufeff'):
        text = text[1:]
    text = text.replace('\r\n', '\n').rstrip('\n') + '\n'
    return 'sha256:' + hashlib.sha256(text.encode('utf-8')).hexdigest()

def append_switch_log():
    path = os.path.join(project, '.scratch', 'runtime-effective', 'switch-log.md')
    ts = datetime.datetime.now().astimezone().strftime('%Y-%m-%dT%H:%M:%S%z')
    outcome = (f'ok {len(results)}/{len(results)}' if not bad
               else f'{len(results) - len(bad)}/{len(results)} pass, {len(bad)} diff')
    row = f'| {ts} | gate-a | {ref_commit} | {source_hash(ref_text)} | {outcome} | slug={slug} |\n'
    header = ('# runtime-effective switch-log\n\n'
              '| 时间 | 动作 | commit | source_hash | 结果 | 详情 |\n'
              '|---|---|---|---|---|---|\n')
    try:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        prefix = ''
        if os.path.exists(path) and os.path.getsize(path) > 0:
            with open(path, 'rb') as f:
                f.seek(-1, os.SEEK_END)
                if f.read(1) != b'\n':
                    prefix = '\n'
            with open(path, 'a', encoding='utf-8') as f:
                f.write(prefix + row)
        else:
            with open(path, 'w', encoding='utf-8') as f:
                f.write(header + row)
    except OSError as error:
        sys.stderr.write(f'switch-log 写入失败：{path}：{error}\n')
        return False
    return True

logged = append_switch_log()
if json_out:
    print(json.dumps({'slug': slug, 'ref': ref, 'checks': results, 'ok': not bad, 'logged': logged},
                     ensure_ascii=False, indent=2))
else:
    print(f'门禁 A · shadow 对比（{slug} @ {ref_commit[:12]}）')
    for kind in ('scan', 'write', 'working', 'off_graph', 'validator'):
        rows = [r for r in results if r['kind'] == kind]
        if not rows:
            continue
        for r in rows:
            print(f"  [{'PASS' if r['ok'] else 'DIFF'}] {r['title']:<28} {r['detail']}")
    print()
    print(f"== {len(results) - len(bad)} PASS / {len(bad)} DIFF ==" if bad else f"== 全部 {len(results)} 项一致 ==")

if bad:
    sys.exit(1)
sys.exit(0 if logged else 2)
PY
