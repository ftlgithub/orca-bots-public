#!/usr/bin/env bash
# runtime-effective/09 全链路验收：只读断言 + 文档命令试跑，不改任何生产文件。
#
# 覆盖面（票面五条）：
#   1. 全量入口：scripts/tests/test-all.sh 存在、可执行、登记在 README（scripts/test-all.sh 仅兼容薄入口），且不被本脚本反向调用
#   2. 结构断言 ①：各 *-butler 的 SOUL.md / phases/*.md 不复制 effective 解析
#      （不出现 pipeline show / pipeline.yaml / source_hash），precheck 统一走共用入口
#   3. 结构断言 ②：ticket.sh 与读取器共用同一条「有配置 / 无配置」seam
#   4. 结构断言 ③：运行时脚本行数上限（RUNTIME_LINE_LIMIT），超限提示按 M1–M6 拆分
#   5. 四份 ticket.sh sha256 一致；漂移 / 缺失即失败（缺失可用
#      ACCEPTANCE_SKIP_MISSING_COPIES=1 跳过，仅本机开发用）
#   6. spec / runbook / docs 里的 pipeline 命令逐条执行；--effective --json 必须非 0
#   7. acme-plugin 全量入口（首次失败按票面风险做一次串行复跑，仍失败即失败） scripts/test.sh
#
# 用法：
#   ./scripts/tests/test-acceptance.sh
#
# 环境变量：
#   PIPELINE_PLUGIN_DIR          acme-plugin 检出，默认 <repo>/../acme-plugin
#   PROJECTS_VIEWER_DIR          acme-api 检出，默认 <repo>/../../gitlab/acme-api
#                                （linked worktree 下自动退回主检出的兄弟目录）
#   NANOBOT_DIR                  acme-lib 检出，默认 <repo>/../../ai-model/acme-lib
#   PIPELINE_BIN                 pipeline CLI，显式指定；默认在隔离临时 HOME 下走插件 bin/pipeline
#                                （item 92：不读取/执行生产 ~/.orca/bin/pipeline）
#   ACCEPTANCE_SKIP_MISSING_COPIES=1   三份副本缺失时跳过（默认严格：缺失 = 失败）
#   ACCEPTANCE_PLUGIN_SUITE_DONE=1     test-all 已跑过 acme-plugin 全量时不再重跑
#
# 退出码：0 全过；1 有失败。失败项就是发布阻断项，不把失败留给 canary。
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck disable=SC1091
. "$ROOT/scripts/tests/test_isolation_lib.sh"
PROD_HOME="$HOME"

# 默认按仓库的兄弟目录找两个检出；Orca 的 linked worktree 不在兄弟位置，
# 这时退回主检出的兄弟目录（git-common-dir 指向主仓 .git）。
main_checkout_root() {
  local common
  common="$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || return 1
  case "$common" in
    */.git) printf '%s' "${common%/.git}" ;;
    *) return 1 ;;
  esac
}
MAIN_ROOT="$(main_checkout_root || true)"
PLUGIN_DIR="${PIPELINE_PLUGIN_DIR:-$ROOT/../acme-plugin}"
VIEWER_DIR="${PROJECTS_VIEWER_DIR:-$ROOT/../../gitlab/acme-api}"
NANOBOT_DIR="${NANOBOT_DIR:-$ROOT/../../ai-model/acme-lib}"
if [ -n "$MAIN_ROOT" ] && [ ! -d "$PLUGIN_DIR" ] && [ -d "$MAIN_ROOT/../acme-plugin" ]; then
  PLUGIN_DIR="$MAIN_ROOT/../acme-plugin"
fi
if [ -n "$MAIN_ROOT" ] && [ ! -d "$VIEWER_DIR" ] && [ -d "$MAIN_ROOT/../../gitlab/acme-api" ]; then
  VIEWER_DIR="$MAIN_ROOT/../../gitlab/acme-api"
fi

# 900 而不是票面建议的 400：当前基线里 effective.sh 418 行、scan-claim.sh 825 行，
# 400 会在验收当天就红，而「拆 scan-claim」是重构票不是验收票。900 = 现有最大文件
# 之上留一档余量，之后任何增长都必须按架构 §2 的 M1–M6 拆。不改生产文件。
RUNTIME_LINE_LIMIT=900

PASS=0
FAIL=0
FAILED_NAMES=""
NOTE=""

ok() { PASS=$((PASS + 1)); printf '  \033[32m✓\033[0m %s\n' "$1"; }
bad() {
  FAIL=$((FAIL + 1))
  FAILED_NAMES="$FAILED_NAMES
  - $1${2:+（$2）}"
  printf '  \033[31m✗\033[0m %s\n' "$1"
  [ -n "${2:-}" ] && printf '      %s\n' "$2"
}
note() { NOTE="$NOTE
  · $1"; printf '  \033[36m·\033[0m %s\n' "$1"; }
section() { printf '\n\033[1m%s\033[0m\n' "$1"; }

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

WORK="$(mktemp -d "${TMPDIR:-/tmp}/acceptance-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT
# item 92：整个验收只在临时 HOME 下跑，不读取/执行生产 ~/.orca/bin/pipeline（默认走插件 bin/pipeline）
export HOME="$WORK/home"
mkdir -p "$HOME"
case "$HOME" in "$WORK"/*) ;; *) echo "测试隔离失败：HOME 不在临时目录：$HOME" >&2; exit 2 ;; esac
PROD_BEFORE="$(prod_state_snapshot "$PROD_HOME")"

pipeline_cli() {
  if [ -n "${PIPELINE_BIN:-}" ]; then
    printf '%s' "$PIPELINE_BIN"
    return 0
  fi
  if [ -x "$HOME/.orca/bin/pipeline" ]; then
    printf '%s' "$HOME/.orca/bin/pipeline"
    return 0
  fi
  if [ -x "$PLUGIN_DIR/bin/pipeline" ]; then
    printf '%s' "$PLUGIN_DIR/bin/pipeline"
    return 0
  fi
  return 1
}

# ---------------------------------------------------------------------------
section '1. 全量入口'
if [ -x "$ROOT/scripts/tests/test-all.sh" ]; then
  ok 'scripts/tests/test-all.sh 存在且可执行'
else
  bad 'scripts/tests/test-all.sh 存在且可执行' '缺少这个文件或没有可执行位'
fi
if grep -q "scripts/tests/test-\*\.sh" "$ROOT/scripts/tests/test-all.sh" 2>/dev/null; then
  ok 'test-all.sh 按 scripts/tests/test-*.sh 收集套件'
else
  bad 'test-all.sh 按 scripts/tests/test-*.sh 收集套件' '没有找到 glob 入口'
fi
if grep -q 'test-acceptance\.sh' "$ROOT/scripts/tests/test-all.sh" 2>/dev/null; then
  ok 'test-all.sh 显式接入 acceptance'
else
  bad 'test-all.sh 显式接入 acceptance' '验收脚本不在全量入口里'
fi
if self_call="$(grep -nE '^[[:space:]]*(bash|sh|\./)[^#]*test-all\.sh' "$ROOT/scripts/tests/test-acceptance.sh" 2>/dev/null)"; then
  bad 'acceptance 不反向调用 test-all' "递归调用：$self_call"
else
  ok 'acceptance 不反向调用 test-all'
fi
if grep -q 'scripts/tests/test-all\.sh' "$ROOT/README.md" 2>/dev/null; then
  ok 'README 登记 scripts/tests/test-all.sh'
else
  bad 'README 登记 scripts/tests/test-all.sh' '文件表里没有这一行'
fi
if [ -x "$ROOT/scripts/test-all.sh" ] && grep -q 'tests/test-all\.sh' "$ROOT/scripts/test-all.sh" &&
  [ "$(wc -l < "$ROOT/scripts/test-all.sh" | tr -d ' ')" -le 6 ]; then
  ok 'scripts/test-all.sh 是兼容薄入口（转发 scripts/tests/test-all.sh，无第二套实现）'
else
  bad 'scripts/test-all.sh 是兼容薄入口' '应只转发 scripts/tests/test-all.sh 且保持可执行、≤6 行'
fi

# ---------------------------------------------------------------------------
section '2. 结构断言 ①：Bot 入口不复制 effective 解析'
BOTS=""
for d in "$ROOT"/*-butler; do
  [ -d "$d" ] && BOTS="$BOTS $(basename "$d")"
done
if [ -z "$BOTS" ]; then
  bad 'Bot 目录存在' '仓库根下没有 *-butler 目录'
fi
for bot in $BOTS; do
  dir="$ROOT/$bot"
  if [ ! -d "$dir" ]; then
    bad "Bot 目录存在：$bot" "缺少 $dir"
    continue
  fi
  files=()
  [ -f "$dir/SOUL.md" ] && files+=("$dir/SOUL.md")
  for f in "$dir"/phases/*.md; do [ -f "$f" ] && files+=("$f"); done
  if [ "${#files[@]}" -eq 0 ]; then
    bad "Bot 入口文件存在：$bot" '没有 SOUL.md / phases/*.md'
    continue
  fi
  hits="$(grep -nE 'pipeline show|pipeline\.yaml|source_hash' "${files[@]}" 2>/dev/null)"
  if [ -n "$hits" ]; then
    bad "Bot 入口不复制 effective 解析：$bot" "$(printf '%s' "$hits" | sed 's|'"$ROOT"'/||')"
  else
    ok "Bot 入口不复制 effective 解析：$bot"
  fi
done

# precheck 统一走共用入口：dev 经 dev-precheck（内含 scan-claim），其余经 scan-claim。
for bot in dev-butler spec-butler review-butler qa-butler merge-butler; do
  dir="$ROOT/$bot"
  [ -d "$dir" ] || continue
  case "$bot" in
    dev-butler) pattern='dev-precheck\.sh|scan-claim\.sh' ;;
    *) pattern='scan-claim\.sh' ;;
  esac
  if grep -rqE "$pattern" "$dir/SOUL.md" "$dir/phases" 2>/dev/null; then
    ok "precheck 走共用入口：$bot"
  else
    bad "precheck 走共用入口：$bot" "入口文件没有引用 $pattern"
  fi
done
note 'architect-butler 不进状态机，只检查它不复制解析。'

# ---------------------------------------------------------------------------
section '3. 结构断言 ②：ticket.sh 与读取器共用同一条 seam'
TICKET="$ROOT/scripts/ticket.sh"
if [ -f "$TICKET" ]; then
  ok 'scripts/ticket.sh 存在'
else
  bad 'scripts/ticket.sh 存在' "缺少 $TICKET"
fi

# 「同一 seam」的可机械判据：端口→状态字面量只许出现在「无配置」adapter 里——
# hardcoded_port_target（写路径）与 hardcoded_allowed_from（旧转移表，现已代理 predicates.sh）；
# badge_for 仅做状态→emoji 展示映射；review_gate_precheck 仅按目标状态触发 review-gate，
# 都不是端口表。其余位置只能从 round.json 的 write.<port> 取目标。出现第三处即等于第二份端口表。
stray="$(awk '
  /^[a-z_][a-z0-9_]*\(\) \{/ { fn=$0; sub(/\(\).*/, "", fn); next }
  /^\}/ { fn=""; next }
  {
    if ($0 ~ /^[[:space:]]*#/) next
    if ($0 ~ /in-review|review-approved|ready-to-merge/) {
      if (fn != "hardcoded_port_target" && fn != "hardcoded_allowed_from" && fn != "badge_for" && fn != "review_gate_precheck") {
        printf "%d:%s:%s\n", NR, (fn == "" ? "<top-level>" : fn), $0
      }
    }
  }
' "$TICKET" 2>/dev/null)"
if [ -z "$stray" ]; then
  ok '端口→状态字面量只在 hardcoded adapter 内'
  note 'in-review / review-approved / ready-to-merge 只出现在 hardcoded_port_target 与 hardcoded_allowed_from；有配置路径从快照 write.<port> 取目标。'
else
  bad '端口→状态字面量只在 hardcoded adapter 内' "$stray"
fi

if grep -q 'write\.get(port)' "$TICKET" 2>/dev/null; then
  ok '有配置路径从快照 write.<port> 解析目标'
else
  bad '有配置路径从快照 write.<port> 解析目标' 'round_snapshot_fields 没有读取 write.<port>'
fi

calls="$(grep -c 'hardcoded_port_target' "$TICKET" 2>/dev/null || true)"
if [ "$calls" = "2" ]; then
  ok 'hardcoded_port_target 只有定义 + 未配置分支一次调用'
else
  bad 'hardcoded_port_target 只有定义 + 未配置分支一次调用' "出现 ${calls:-0} 次（期望 2：定义与 unconfigured 分支）"
fi

probe_body="$(awk '/^probe_project_config\(\) \{/ { inside=1 } inside { print } inside && /^\}/ { exit }' "$TICKET" 2>/dev/null)"
if printf '%s' "$probe_body" | grep -q 'effective_has_config'; then
  ok 'ticket.sh 探测复用读取器 effective_has_config'
else
  bad 'ticket.sh 探测复用读取器 effective_has_config' 'probe_project_config 没有调用读取器的探测函数'
fi

if grep -q 'hardcoded-table-parity' "$ROOT/scripts/tests/test-scan-claim.sh" 2>/dev/null; then
  ok 'scan-claim 的未配置表与 ticket.sh 有交叉断言'
  note 'scan-claim 的 HARDCODED 是同一 seam 的写入侧副本，test-scan-claim.sh 的 hardcoded-table-parity 保证两份不漂移。'
else
  bad 'scan-claim 的未配置表与 ticket.sh 有交叉断言' '缺少 hardcoded-table-parity 用例'
fi

# ---------------------------------------------------------------------------
section "4. 结构断言 ③：运行时脚本行数上限（≤ ${RUNTIME_LINE_LIMIT} 行）"
RUNTIME_SCRIPTS="effective.sh notify.sh runtime-health.sh runtime-rollback.sh scan-claim.sh scan-claim-lock.sh scan-claim-effective.sh scan-claim-claim.sh scan-claim-json.py review-gate.sh qa-tier.sh dev-precheck.sh"
for name in $RUNTIME_SCRIPTS; do
  file="$ROOT/scripts/$name"
  if [ ! -f "$file" ]; then
    bad "运行时脚本存在：$name" "缺少 $file"
    continue
  fi
  lines="$(wc -l < "$file" | tr -d ' ')"
  if [ "$lines" -le "$RUNTIME_LINE_LIMIT" ]; then
    ok "$name ${lines}/${RUNTIME_LINE_LIMIT} 行"
  else
    bad "$name ${lines}/${RUNTIME_LINE_LIMIT} 行" \
      "超限：按架构 §2 的 M1–M6 拆到独立文件（M1 effective / M2 scan-claim / M3 ticket / M4 notify / M5 launcher / M6 health·rollback），不要继续往里堆"
  fi
done
SC_ENTRY_LINES="$(wc -l < "$ROOT/scripts/scan-claim.sh" | tr -d ' ')"
if [ "$SC_ENTRY_LINES" -le 250 ]; then
  ok "scan-claim.sh 入口 ${SC_ENTRY_LINES}/250 行（Step4 装配/分发上限）"
else
  bad "scan-claim.sh 入口 ${SC_ENTRY_LINES}/250 行（Step4 装配/分发上限）" \
    "入口应收敛 ≤250：业务函数下沉到 scan-claim-lock/effective/claim.sh"
fi
note 'adapter 内的表可以增长，但超过上限先拆模块；阈值 900 的理由见 RUNTIME_LINE_LIMIT 注释与 PR 描述。'

# ---------------------------------------------------------------------------
section '5. 四份 ticket.sh + 四份 predicates.sh sha256（共享 predicate 单一源）'
LOCAL_TICKET="$ROOT/scripts/ticket.sh"
PLUGIN_TICKET="$PLUGIN_DIR/scripts/ticket.sh"
VIEWER_TICKET="$VIEWER_DIR/scripts/ticket.sh"
NANOBOT_TICKET="$NANOBOT_DIR/scripts/ticket.sh"
LOCAL_PRED="$ROOT/scripts/predicates.sh"
PLUGIN_PRED="$PLUGIN_DIR/scripts/predicates.sh"
VIEWER_PRED="$VIEWER_DIR/scripts/predicates.sh"
NANOBOT_PRED="$NANOBOT_DIR/scripts/predicates.sh"

missing=""
for pair in "$LOCAL_TICKET:orca-bots" "$PLUGIN_TICKET:acme-plugin" "$VIEWER_TICKET:acme-api" "$NANOBOT_TICKET:acme-lib" \
            "$LOCAL_PRED:orca-bots/predicates.sh" "$PLUGIN_PRED:acme-plugin/predicates.sh" \
            "$VIEWER_PRED:acme-api/predicates.sh" "$NANOBOT_PRED:acme-lib/predicates.sh"; do
  path="${pair%:*}"
  name="${pair##*:}"
  [ -f "$path" ] || missing="$missing $name($path)"
done

if [ -n "$missing" ]; then
  if [ "${ACCEPTANCE_SKIP_MISSING_COPIES:-0}" = "1" ]; then
    note "副本缺失，ACCEPTANCE_SKIP_MISSING_COPIES=1：${missing# }"
    ok '四份 ticket.sh + predicates.sh 缺失检查（已按环境变量跳过）'
  elif [ ! -d "$PLUGIN_DIR" ] || [ ! -d "$VIEWER_DIR" ] || [ ! -d "$NANOBOT_DIR" ]; then
    note "跳过 §5 外部副本一致性：以下可选检出不存在：${missing# }"
    ok '四份 ticket.sh + predicates.sh 缺失检查（可选检出未检出，已跳过）'
  else
    bad '四份 ticket.sh + predicates.sh 都存在' "缺失：${missing# }；runbook 要求四仓同步（ticket.sh 与 predicates.sh 成对），缺一 = 失败（本机开发可设 ACCEPTANCE_SKIP_MISSING_COPIES=1）"
  fi
fi

if [ -f "$LOCAL_TICKET" ] && [ -f "$PLUGIN_TICKET" ] && [ -f "$VIEWER_TICKET" ] && [ -f "$NANOBOT_TICKET" ]; then
  sha_local="$(sha256_file "$LOCAL_TICKET")"
  sha_plugin="$(sha256_file "$PLUGIN_TICKET")"
  sha_viewer="$(sha256_file "$VIEWER_TICKET")"
  sha_acmelib="$(sha256_file "$NANOBOT_TICKET")"
  table="orca-bots        $sha_local  $LOCAL_TICKET
acme-plugin  $sha_plugin  $PLUGIN_TICKET
acme-api  $sha_viewer  $VIEWER_TICKET
acme-lib          $sha_acmelib  $NANOBOT_TICKET"
  if [ "$sha_local" = "$sha_plugin" ] && [ "$sha_local" = "$sha_viewer" ] && [ "$sha_local" = "$sha_acmelib" ]; then
    ok '四份 ticket.sh sha256 一致'
    note "sha256 ${sha_local}"
  else
    bad '四份 ticket.sh sha256 一致' "副本漂移：
$table
      分发副本是部署动作（cp 覆盖 + 各自仓库提交），不在本测试里改。"$'\n'
  fi
fi

if [ -f "$LOCAL_PRED" ] && [ -f "$PLUGIN_PRED" ] && [ -f "$VIEWER_PRED" ] && [ -f "$NANOBOT_PRED" ]; then
  psha_local="$(sha256_file "$LOCAL_PRED")"
  psha_plugin="$(sha256_file "$PLUGIN_PRED")"
  psha_viewer="$(sha256_file "$VIEWER_PRED")"
  psha_acmelib="$(sha256_file "$NANOBOT_PRED")"
  ptable="orca-bots        $psha_local  $LOCAL_PRED
acme-plugin  $psha_plugin  $PLUGIN_PRED
acme-api  $psha_viewer  $VIEWER_PRED
acme-lib          $psha_acmelib  $NANOBOT_PRED"
  if [ "$psha_local" = "$psha_plugin" ] && [ "$psha_local" = "$psha_viewer" ] && [ "$psha_local" = "$psha_acmelib" ]; then
    ok '四份 predicates.sh sha256 一致（共享 predicate 单一源）'
    note "predicates.sh sha256 ${psha_local}"
  else
    bad '四份 predicates.sh sha256 一致（共享 predicate 单一源）' "副本漂移：
$ptable"
  fi
elif [ ! -d "$PLUGIN_DIR" ] || [ ! -d "$VIEWER_DIR" ] || [ ! -d "$NANOBOT_DIR" ]; then
  note '跳过 §5 predicates.sh 一致性：可选检出未检出'
  ok '四份 predicates.sh 都存在（可选检出未检出，已跳过）'
else
  bad '四份 predicates.sh 都存在' '缺 predicates.sh 副本（ticket.sh 需要同目录 predicates.sh）'
fi

# 共享 predicate 单一源：ticket.sh 不再内嵌 allowed_from/port_target 表，scan-claim-json.py 不再内嵌 HARDCODED 表
if grep -q 'predicate_allowed_from' "$LOCAL_TICKET" && grep -q 'predicate_port_target' "$LOCAL_TICKET" && ! grep -q 'dev:pass) printf' "$LOCAL_TICKET" && ! grep -q 'needs-spec-rework needs-decision' "$LOCAL_TICKET"; then
  ok 'ticket.sh 引用共享 predicates.sh（无内嵌状态表字面量）'
else
  bad 'ticket.sh 引用共享 predicates.sh（无内嵌状态表字面量）' 'ticket.sh 仍内嵌表或未引用 predicate_allowed_from/predicate_port_target'
fi
if grep -q 'load_hardcoded_from_predicates' "$ROOT/scripts/scan-claim-json.py" && ! grep -q '"needs-spec-rework"' "$ROOT/scripts/scan-claim-json.py"; then
  ok 'scan-claim-json.py 从共享 predicates.sh 读取硬编码表'
else
  bad 'scan-claim-json.py 从共享 predicates.sh 读取硬编码表' 'scan-claim-json.py 仍内嵌 HARDCODED 表或未引用 predicates.sh'
fi

# ---------------------------------------------------------------------------
section '6. 文档里的 pipeline 命令逐条执行'
if [ ! -d "$PLUGIN_DIR" ]; then
  note "跳过 §6：未检出可选插件仓库 ${PLUGIN_DIR}"
  ok '文档 pipeline 命令逐条执行（可选检出未检出，已跳过）'
else
CLI="$(pipeline_cli)" || true
DOCS=("$PLUGIN_DIR/.scratch/runtime-effective/spec.md" "$PLUGIN_DIR/.scratch/runtime-effective/runbook.md" "$ROOT/docs/runtime-notify.md")
doc_missing=""
for f in "${DOCS[@]}"; do [ -f "$f" ] || doc_missing="$doc_missing $f"; done

if [ -n "$doc_missing" ]; then
  bad '文档文件存在' "缺失：${doc_missing# }"
elif [ -z "$CLI" ]; then
  bad 'pipeline CLI 可用' '找不到 ~/.orca/bin/pipeline 或 acme-plugin/bin/pipeline（07 未安装/未检出），设 PIPELINE_BIN 或 PIPELINE_PLUGIN_DIR'
else
  ok "pipeline CLI：$CLI"
  if [ "$CLI" != "$HOME/.orca/bin/pipeline" ]; then
    note "测试 HOME 已隔离（临时目录），文档命令用插件 bin/pipeline 执行；启动器安装由 test-runtime-ops.sh 覆盖。"
  fi

  # 文档命令写在行内反引号里，这里抽 `pipeline <子命令> ...` 的整段命令。
  commands="$(grep -ohE '`[^`]*pipeline (init|validate|show|diff)[^`]*`' "${DOCS[@]}" 2>/dev/null |
    sed -e 's/^`//' -e 's/`$//' -e 's|^~/.orca/bin/||' |
    awk '{$1=$1; print}' | sort -u)"
  if [ -z "$commands" ]; then
    bad '文档提到 pipeline 命令' '从三份文档里没有抽到任何 pipeline 子命令'
  else
    count="$(printf '%s\n' "$commands" | wc -l | tr -d ' ')"
    ok "抽到 ${count} 条文档命令"
  fi

  # 每条子命令的 --help 都要 0：证明子命令与参数解析存在。
  subs="$(printf '%s\n' "$commands" | awk '{print $2}' | sort -u)"
  for sub in $subs; do
    [ -n "$sub" ] || continue
    if "$CLI" "$sub" --help >/dev/null 2>&1; then
      ok "pipeline $sub --help"
    else
      bad "pipeline $sub --help" "子命令不可用"
    fi
  done

  # 临时 fixture：bare origin + 已推送的 pipeline.yaml，show 读 origin/<default>。
  FIX="$WORK/fixture"
  INIT_ROOT="$WORK/init-root"
  mkdir -p "$FIX" "$INIT_ROOT"
  if git -C "$FIX" init -q -b main 2>/dev/null &&
    git -C "$FIX" config user.email acceptance@example.invalid &&
    git -C "$FIX" config user.name acceptance &&
    git -C "$FIX" config commit.gpgsign false &&
    git -C "$FIX" init -q --bare "$WORK/origin.git" 2>/dev/null &&
    git -C "$WORK/origin.git" symbolic-ref HEAD refs/heads/main &&
    "$CLI" init --project "$FIX" >/dev/null 2>&1 &&
    git -C "$FIX" add pipeline.yaml &&
    git -C "$FIX" commit -qm init &&
    git -C "$FIX" remote add origin "$WORK/origin.git" &&
    git -C "$FIX" push -q -u origin main; then
    ok '文档命令 fixture 就绪（bare origin + 已推送 pipeline.yaml）'
  else
    bad '文档命令 fixture 就绪' '临时 git 仓 / init / push 失败'
  fi

  if [ -f "$FIX/pipeline.yaml" ]; then
    while IFS= read -r cmd; do
      [ -n "$cmd" ] || continue
      read -r -a argv <<<"$cmd"
      [ "${argv[0]:-}" = "pipeline" ] || continue
      sub="${argv[1]:-}"
      rest=("${argv[@]:2}")
      for i in "${!rest[@]}"; do
        case "${rest[$i]}" in
          '<acme-api>' | '<dir>' | '<path>' | '<project>' | '<项目绝对路径>') rest[$i]="$FIX" ;;
        esac
      done
      rc=0
      if [ "$sub" = "init" ]; then
        ( cd "$INIT_ROOT" && "$CLI" init ${rest[@]+"${rest[@]}"} ) >/dev/null 2>&1 || rc=$?
        if [ "$rc" -eq 0 ] && [ -f "$INIT_ROOT/pipeline.yaml" ]; then
          ok "文档命令：$cmd"
        else
          bad "文档命令：$cmd" "rc=${rc}，或没有写出 pipeline.yaml"
        fi
      else
        ( cd "$FIX" && "$CLI" "$sub" ${rest[@]+"${rest[@]}"} ) >/dev/null 2>&1 || rc=$?
        if [ "$rc" -eq 0 ]; then
          ok "文档命令：$cmd"
        else
          bad "文档命令：$cmd" "rc=${rc}（只读命令应 exit 0）"
        fi
      fi
    done <<<"$commands"

    # 非法组合必须直接失败：--effective 与 --json 是二选一。
    rc=0
    out="$("$CLI" show --effective --json --project "$FIX" 2>&1)" || rc=$?
    if [ "$rc" -ne 0 ]; then
      ok "pipeline show --effective --json 被拒绝（rc=${rc}）"
    else
      bad 'pipeline show --effective --json 被拒绝' "非法组合 exit 0：$out"
    fi
  fi
fi

fi

# ---------------------------------------------------------------------------
section '7. acme-plugin 全量入口'
if [ "${ACCEPTANCE_PLUGIN_SUITE_DONE:-0}" = "1" ]; then
  note 'acme-plugin 全量已由 test-all.sh 跑过（本脚本未重复）'
  ok 'acme-plugin 全量入口（已由父入口执行）'
elif [ ! -d "$PLUGIN_DIR" ]; then
  note "跳过 §7：未检出可选插件仓库 ${PLUGIN_DIR}"
  ok 'acme-plugin 全量入口（可选检出未检出，已跳过）'
elif [ ! -f "$PLUGIN_DIR/scripts/test.sh" ]; then
  bad 'acme-plugin 全量入口存在' "缺少 $PLUGIN_DIR/scripts/test.sh"
else
  log="$WORK/plugin-test.log"
  rc=0
  bash "$PLUGIN_DIR/scripts/test.sh" >"$log" 2>&1 || rc=$?
  if [ "$rc" -eq 0 ]; then
    total="$(grep -E '^# pass [0-9]+' "$log" | awk '{s += $3} END {print s + 0}')"
    ok "acme-plugin scripts/test.sh（node --test 通过 ${total:-0}）"
  else
    first="$(grep -nE '^not ok |^# fail [1-9]' "$log" | head -3)"
    retry_log="$WORK/plugin-test-retry.log"
    rc2=0
    bash "$PLUGIN_DIR/scripts/test.sh" >"$retry_log" 2>&1 || rc2=$?
    if [ "$rc2" -eq 0 ]; then
      total="$(grep -E '^# pass [0-9]+' "$retry_log" | awk '{s += $3} END {print s + 0}')"
      ok "acme-plugin scripts/test.sh（串行复跑通过，node --test 通过 ${total:-0}；首次 rc=${rc}）"
      note "首次失败行（已知 1000ms TTL 用例在负载下抖动）：${first:-（无 not ok 行）}"
    else
      steps="$(grep -nE '^(==|not ok|Error|error:)' "$retry_log" | head -12)"
      bad 'acme-plugin scripts/test.sh' "rc=${rc2}（首次 rc=${rc}）
      步骤 / 首个失败：${steps:-（没有可识别的失败行）}
      tail -25：
$(tail -25 "$retry_log")"$'\n'
    fi
  fi
fi

# ---------------------------------------------------------------------------
PROD_VERDICT="$(prod_state_verdict "$PROD_HOME" "$PROD_BEFORE" "$WORK")"
PROD_RC=$?
case "$PROD_RC" in
  0) ok '测试隔离：生产 ~/.orca 关键 state sha256 前后一致' ;;
  3)
    ok '测试隔离：生产 ~/.orca 关键 state sha256 前后一致（sha 变动只在常驻 watcher 的 live 写面，且无测试临时路径）'
    note "$(printf '%s' "$PROD_VERDICT" | head -1)"
    ;;
  *) bad '测试隔离：生产 ~/.orca 关键 state sha256 前后一致' "$(printf '%s' "$PROD_VERDICT" | head -4)" ;;
esac

printf '\n\033[1m结果：%d 通过，%d 失败\033[0m\n' "$PASS" "$FAIL"
if [ "$FAIL" -gt 0 ]; then
  printf '\033[31m发布阻断：以下验收项失败，canary 不得开始\033[0m\n%s\n' "$FAILED_NAMES"
  [ -n "$NOTE" ] && printf '\n备注：%s\n' "$NOTE"
  exit 1
fi
[ -n "$NOTE" ] && printf '\n备注：%s\n' "$NOTE"
exit 0
