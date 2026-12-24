#!/usr/bin/env bash
# 防回归 lint：`$var` 后紧贴非 ASCII 字符（如全角标点）必须写成 `${var}`。
# 在 C locale 下 bash 会把多字节标点的首字节吞进变量名（slug<E3>），set -u 直接
# unbound variable。只扫代码行（跳过 # 注释行与 .bak 文件）。
#
# 用法：./scripts/tests/test-var-braces.sh
# 退出码：0 全过；1 有命中。
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
cd "$ROOT" || exit 2

HITS="$(python3 - <<'PY'
import glob, re
pat = re.compile(r'\$([A-Za-z_][A-Za-z0-9_]*)(?=[^\x00-\x7f])')
files = [f for f in glob.glob('**/*.sh', recursive=True) if '/vendor/' not in f and '/node_modules/' not in f]
files += glob.glob('**/phases/*.md', recursive=True) + glob.glob('**/refs/*.md', recursive=True) + glob.glob('*.md')
for f in sorted(set(files)):
    if '.bak-' in f:
        continue
    try:
        lines = open(f, encoding='utf-8').read().splitlines()
    except Exception:
        continue
    for i, line in enumerate(lines, 1):
        if line.lstrip().startswith('#'):
            continue
        for m in pat.finditer(line):
            print(f'{f}:{i}: ${m.group(1)}')
PY
)"

if [ -z "$HITS" ]; then
  printf '  \033[32m✓\033[0m $var 后紧贴非 ASCII 的展开全部带花括号\n'
  printf '\n\033[1m结果：1 通过，0 失败\033[0m\n'
  exit 0
fi
printf '  \033[31m✗\033[0m 以下行把 $var 后紧贴的多字节字符吞进变量名，改成 ${var}：\n'
printf '%s\n' "$HITS" | sed 's/^/      /'
printf '\n\033[1m结果：0 通过，1 失败\033[0m\n'
exit 1
