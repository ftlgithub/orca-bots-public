#!/usr/bin/env bash
# scripts/README.md / scripts/tests 布局索引与旧路径防漂移（item 96）。
# 断言：
#   - scripts/README.md 覆盖 scripts/ 根每个文件（除 README.md）与 scripts/tests/ 每个文件；
#   - README 表里每个 `scripts/...` 路径真实存在；
#   - 根 scripts/ 只剩兼容薄入口 test-all.sh（≤6 行、转发 scripts/tests/test-all.sh），不再有平铺测试；
#   - 活跃文件不再引用迁移前的平铺测试路径（仅豁免 .scratch/ 与 2027-01-01 demo 冒烟记录里被检 demo 自己的 greet 测试；scripts/test-all.sh 兼容入口允许）。
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
README="$ROOT/scripts/README.md"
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

printf 'scripts 目录索引 / 防漂移自检（item 96）\n'

if [ -f "$README" ]; then ok 'scripts/README.md 存在'; else bad 'scripts/README.md 存在' "缺少 $README"; fi

for f in "$ROOT"/scripts/*; do
  [ -f "$f" ] || continue
  name="$(basename "$f")"
  [ "$name" = "README.md" ] && continue
  if grep -Fq "\`scripts/$name\`" "$README"; then
    ok "README 覆盖 scripts/$name"
  else
    bad "README 覆盖 scripts/$name" '逐脚本表中缺少该文件'
  fi
done

for f in "$ROOT"/scripts/tests/*; do
  [ -f "$f" ] || continue
  name="$(basename "$f")"
  if grep -Fq "\`scripts/tests/$name\`" "$README"; then
    ok "README 覆盖 scripts/tests/$name"
  else
    bad "README 覆盖 scripts/tests/$name" '逐脚本表中缺少该测试文件'
  fi
done

missing_paths="$(grep -E '^\| `scripts/[^`]+`' "$README" | sed -E 's/^\| `([^`]+)`.*/\1/' | while IFS= read -r path; do
  [ -e "$ROOT/$path" ] || printf '%s\n' "$path"
done)"
if [ -z "$missing_paths" ]; then
  ok 'README 表中引用的 scripts/... 路径都存在'
else
  bad 'README 表中引用的 scripts/... 路径都存在' "$missing_paths"
fi

stray="$(find "$ROOT/scripts" -maxdepth 1 -type f -name 'test-*.sh' ! -name 'test-all.sh' -print 2>/dev/null)"
if [ -z "$stray" ]; then
  ok 'scripts/ 根不再平铺 test-*.sh（仅保留兼容入口 test-all.sh）'
else
  bad 'scripts/ 根不再平铺 test-*.sh' "$stray"
fi
[ ! -f "$ROOT/scripts/test_isolation_lib.sh" ] && ok 'test_isolation_lib.sh 已迁入 scripts/tests/' || bad 'test_isolation_lib.sh 已迁入 scripts/tests/' '根目录仍有旧文件'
if [ -x "$ROOT/scripts/tests/test-all.sh" ]; then ok 'scripts/tests/test-all.sh 可执行'; else bad 'scripts/tests/test-all.sh 可执行' '缺失或无可执行位'; fi
if [ -f "$ROOT/scripts/tests/test_isolation_lib.sh" ]; then ok 'scripts/tests/test_isolation_lib.sh 存在'; else bad 'scripts/tests/test_isolation_lib.sh 存在' '缺失'; fi
if [ -x "$ROOT/scripts/test-all.sh" ] && grep -q 'tests/test-all\.sh' "$ROOT/scripts/test-all.sh" &&
  [ "$(wc -l < "$ROOT/scripts/test-all.sh" | tr -d ' ')" -le 6 ]; then
  ok 'scripts/test-all.sh 是兼容薄入口（转发 scripts/tests/test-all.sh，≤6 行）'
else
  bad 'scripts/test-all.sh 是兼容薄入口' '应只转发 scripts/tests/test-all.sh 且 ≤6 行'
fi

for kw in 'RUNTIME_TOOLS' 'sync-runtime.sh' '逐脚本一览表' '脚本结构 / 关系图' 'scripts/tests/' 'scan-claim.sh' 'qa-tier.sh' 'model-config.env' 'post-merge-followup.sh'; do
  if grep -Fq -- "$kw" "$README"; then ok "README 包含 $kw"; else bad "README 包含 $kw" '缺少关键说明'; fi
done

STALE_OUT="$(mktemp "${TMPDIR:-/tmp}/scripts-index.XXXXXX")"
trap 'rm -f "$STALE_OUT"' EXIT
python3 - "$ROOT" >"$STALE_OUT" <<'PY'
import os, re, subprocess, sys
root = sys.argv[1]
old_prefix = "scripts/" + "test-"
pat = re.compile(re.escape(old_prefix) + r"(?!all\.sh)[A-Za-z0-9_.-]+")
# 只豁免 2027-01-01 冒烟记录里被检 demo 项目自己的 greet 测试；
# 不按整篇文档前缀跳过，其它 docs 或同文档里其它旧路径仍会被扫出。
allow_files = {
    "docs/demo-smoke-findings-20270101.md",
    "docs/bot-team-setup-summary-20270101.md",
}
allow_tokens = {old_prefix + "greet.sh"}
files = subprocess.check_output(["git", "-C", root, "ls-files", "-z"]).decode("utf-8").split("\0")
for rel in files:
    if not rel or rel.startswith(".scratch/") or rel.startswith(".git/"):
        continue
    path = os.path.join(root, rel)
    if not os.path.isfile(path):
        continue
    try:
        lines = open(path, encoding="utf-8", errors="ignore").read().splitlines()
    except Exception:
        continue
    for i, line in enumerate(lines, 1):
        hits = [m.group(0) for m in pat.finditer(line)]
        if rel in allow_files:
            hits = [h for h in hits if h not in allow_tokens]
        if hits:
            print(f"{rel}:{i}:{line.strip()}")
PY
stale="$(cat "$STALE_OUT")"
if [ -z "$stale" ]; then
  ok '活跃文件无迁移前平铺测试路径（scripts/test-all.sh 兼容入口除外）'
else
  bad '活跃文件无迁移前平铺测试路径' "$stale"
fi

printf '\n\033[1m结果：%d 通过，%d 失败\033[0m\n' "$PASS" "$FAIL"
if [ "$FAIL" -gt 0 ]; then
  printf '%s\n' "$FAILED_NAMES"
  exit 1
fi
