#!/usr/bin/env bash
# 一键安装引导（幂等，每步可单独重跑）：preflight → 引导创建 8 个 Bot → sync-runtime + install-skills → init-global → 收尾自检。
#
# 用法：
#   ./scripts/bootstrap.sh                 # 完整引导（缺 Bot 时发 orca bot create --offer 卡片并等待你在 Orca 里确认）
#   ./scripts/bootstrap.sh --dry-run       # 只打印计划与将执行的命令，不做任何变更
#   ./scripts/bootstrap.sh --demo <目录>   # 额外生成并初始化 demo 项目（需要 scripts/create-demo-project.sh）
#   ./scripts/bootstrap.sh --with-tests    # 收尾额外跑 scripts/tests/test-all.sh（约 5–6 分钟）
#
# 选项：
#   --dry-run              只打印计划，不执行
#   --skip-preflight       跳过 preflight.sh
#   --skip-bots            跳过 Bot 创建/等待（已在 Orca UI 建好 8 个 Bot）
#   --skip-runtime         跳过 sync-runtime.sh 与 install-skills.sh
#   --skip-skills          只跳过 install-skills.sh
#   --skip-global          跳过 init-global.sh（不建 chief/watcher 全局 automation）
#   --no-wait              发完 Bot 提议卡片不等待；若仍有缺失以 1 退出（确认后重跑本脚本）
#   --wait <秒>            Bot 确认等待秒数（默认 BOOTSTRAP_WAIT_SECONDS=600；0 等价 --no-wait）
#   --demo <目录>          生成 demo 项目并跑 init-project.sh demo <目录> --watcher none
#   --with-tests           收尾运行全量测试
#   --test                 --with-tests 的别名
#   -h | --help
#
# 环境变量（测试 / 非常规布局）：
#   ORCA_CMD                  默认 orca
#   MODEL_CONFIG              默认 <repo>/scripts/model-config.env
#   BOOTSTRAP_PREFLIGHT_SH    默认 <repo>/scripts/preflight.sh
#   BOOTSTRAP_SYNC_RUNTIME_SH 默认 <repo>/scripts/sync-runtime.sh
#   BOOTSTRAP_INSTALL_SKILLS_SH 默认 <repo>/scripts/install-skills.sh
#   BOOTSTRAP_INIT_GLOBAL_SH  默认 <repo>/scripts/init-global.sh
#   BOOTSTRAP_RUNTIME_HEALTH_SH 默认 <repo>/scripts/runtime-health.sh
#   BOOTSTRAP_CREATE_DEMO_SH  默认 <repo>/scripts/create-demo-project.sh
#   BOOTSTRAP_INIT_PROJECT_SH 默认 <repo>/scripts/init-project.sh
#   BOOTSTRAP_TEST_ALL_SH     默认 <repo>/scripts/tests/test-all.sh
#   BOOTSTRAP_WAIT_SECONDS    默认 600（--wait 覆盖）
#   BOOTSTRAP_POLL_INTERVAL   默认 2（秒）
#
# Bot 创建说明：
#   `orca bot create --offer` 只是在 Orca 里发一张「提议卡片」，需要 owner 在 Orca UI 点 Create bot
#   才会真正创建。脚本为缺失的 Bot 逐个发卡片并轮询 `orca bot list --json`；若当前终端发不出卡片，
#   按提示在 Orca UI 用同样的名字创建，然后重跑本脚本（已建的会跳过）。
#   Bot 的 bot.json / MEMORY.md / memory/ 不在仓库里，也不跨机器复制；SOUL 由 sync-runtime.sh 部署。
#
# 退出码：0 成功；1 某步失败 / 等待超时 / 收尾自检未通过；2 用法错误。
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ORCA_CMD="${ORCA_CMD:-orca}"
MODEL_CONFIG="${MODEL_CONFIG:-$REPO_ROOT/scripts/model-config.env}"
PREFLIGHT="${BOOTSTRAP_PREFLIGHT_SH:-${BOOTSTRAP_PREFLIGHT:-$REPO_ROOT/scripts/preflight.sh}}"
SYNC_RUNTIME="${BOOTSTRAP_SYNC_RUNTIME_SH:-${BOOTSTRAP_SYNC_RUNTIME:-$REPO_ROOT/scripts/sync-runtime.sh}}"
INSTALL_SKILLS="${BOOTSTRAP_INSTALL_SKILLS_SH:-${BOOTSTRAP_INSTALL_SKILLS:-$REPO_ROOT/scripts/install-skills.sh}}"
INIT_GLOBAL="${BOOTSTRAP_INIT_GLOBAL_SH:-${BOOTSTRAP_INIT_GLOBAL:-$REPO_ROOT/scripts/init-global.sh}}"
RUNTIME_HEALTH="${BOOTSTRAP_RUNTIME_HEALTH_SH:-${BOOTSTRAP_RUNTIME_HEALTH:-$REPO_ROOT/scripts/runtime-health.sh}}"
CREATE_DEMO="${BOOTSTRAP_CREATE_DEMO_SH:-${BOOTSTRAP_CREATE_DEMO:-$REPO_ROOT/scripts/create-demo-project.sh}}"
INIT_PROJECT="${BOOTSTRAP_INIT_PROJECT_SH:-${BOOTSTRAP_INIT_PROJECT:-$REPO_ROOT/scripts/init-project.sh}}"
TEST_ALL="${BOOTSTRAP_TEST_ALL_SH:-${BOOTSTRAP_TEST_ALL:-$REPO_ROOT/scripts/tests/test-all.sh}}"
WAIT_SECONDS="${BOOTSTRAP_WAIT_SECONDS:-600}"
POLL_INTERVAL="${BOOTSTRAP_POLL_INTERVAL:-2}"

DRY_RUN=0
SKIP_PREFLIGHT=0
SKIP_BOTS=0
SKIP_RUNTIME=0
SKIP_SKILLS=0
SKIP_GLOBAL=0
RUN_TESTS=0
DEMO_DIR=""

die() { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
die_usage() { printf '用法错误：%s\n' "$*" >&2; exit 2; }
say() { printf '\n\033[1m%s\033[0m\n' "$*"; }
ok() { printf '  \033[32m✓\033[0m %s\n' "$*"; }
note() { printf '  · %s\n' "$*"; }
plan() { printf '  \033[36m→\033[0m %s\n' "$*"; }

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --skip-preflight) SKIP_PREFLIGHT=1 ;;
    --skip-bots) SKIP_BOTS=1 ;;
    --skip-runtime) SKIP_RUNTIME=1 ;;
    --skip-skills) SKIP_SKILLS=1 ;;
    --skip-global) SKIP_GLOBAL=1 ;;
    --no-wait) WAIT_SECONDS=0 ;;
    --with-tests|--test) RUN_TESTS=1 ;;
    --wait)
      [ $# -ge 2 ] && [[ "${2:-}" =~ ^[0-9]+$ ]] || die_usage "--wait 需要非负整数秒"
      WAIT_SECONDS="$2"; shift ;;
    --demo)
      [ $# -ge 2 ] && [ -n "${2:-}" ] || die_usage "--demo 需要 <目录>"
      DEMO_DIR="$2"; shift ;;
    -h|--help) awk 'NR>1 && /^#/ { sub(/^# ?/, ""); print; next } NR>1 { exit }' "$0"; exit 0 ;;
    *) die_usage "未知参数：$1" ;;
  esac
  shift
done

[ -f "$MODEL_CONFIG" ] || die "找不到模型单一源：$MODEL_CONFIG"
# shellcheck disable=SC1090
. "$MODEL_CONFIG" || die "无法 source $MODEL_CONFIG"

# 8 个 Bot 的提议文案与模型（模型来自 model-config.env 单一源）
bot_field() { # <bot> <kind>
  local bot="$1" kind="$2"
  case "$bot" in
    spec-butler)
      case "$kind" in
        purpose) printf '%s' '把模糊需求变成 .scratch 里的 spec 和 tickets。' ;;
        watches) printf '%s' 'Slack @、人直接对话' ;;
        does) printf '%s' 'grill → 写 spec → 拆 tickets（.scratch）→ 提交推送' ;;
        reports) printf '%s' 'spec 路径 / ticket 清单 / 阻塞关系' ;;
        model) printf '%s' "${SPEC_BOT_MODEL:-}" ;;
        effort) printf '' ;;
      esac ;;
    dev-butler)
      case "$kind" in
        purpose) printf '%s' '把 .scratch 里 ready-for-agent 的 tickets 变成可评审的 MR。' ;;
        watches) printf '%s' '定时扫 ready-for-agent / changes-requested、worker 完成' ;;
        does) printf '%s' 'SCAN → PLAN → DISPATCH → MONITOR → REPORT' ;;
        reports) printf '%s' 'run 汇总 + MR 链接 + 卡点 + 下一步' ;;
        model) printf '%s' "${DEV_BOT_MODEL:-}" ;;
        effort) printf '' ;;
      esac ;;
    review-butler)
      case "$kind" in
        purpose) printf '%s' '独立评审每个 MR：找问题、留证据、给结论；不改代码、不合并、不自评。' ;;
        watches) printf '%s' '定时扫 in-review、人 @、Dev 通知' ;;
        does) printf '%s' '读上下文 → 按维度评审 → 留评审意见 → 票置 review-approved / changes-requested' ;;
        reports) printf '%s' 'review 正文 + Blocker 清单 + 风险' ;;
        model) printf '%s' "${REVIEW_BOT_MODEL:-}" ;;
        effort) printf '' ;;
      esac ;;
    qa-butler)
      case "$kind" in
        purpose) printf '%s' '独立验证每一条验收标准：给证据、给结论、给可复现的缺陷；不改产品代码、不合并、不放行。' ;;
        watches) printf '%s' '定时扫 review-approved、发布候选、定时回归' ;;
        does) printf '%s' '拆用例 → 隔离环境执行 → 留证 → 票置 ready-to-merge / changes-requested' ;;
        reports) printf '%s' '验收矩阵 + 缺陷 + 未覆盖风险' ;;
        model) printf '%s' "${QA_BOT_MODEL:-}" ;;
        effort) printf '' ;;
      esac ;;
    merge-butler)
      case "$kind" in
        purpose) printf '%s' '把 ready-to-merge 的 MR 按门禁合进默认分支：复测、merge、置 done、清理；不改代码。' ;;
        watches) printf '%s' '定时扫 ready-to-merge、合并失败、卡在收口的票' ;;
        does) printf '%s' '门禁自检 → 在 MR head SHA 复测 → merge → 票置 done → 清理 worktree/分支' ;;
        reports) printf '%s' '合并了什么、测试结果、失败卡在哪' ;;
        model) printf '%s' "${MERGE_BOT_MODEL:-}" ;;
        effort) printf '' ;;
      esac ;;
    architect-butler)
      case "$kind" in
        purpose) printf '%s' '按需做系统设计：定模型、定结构、记 ADR；不改代码、不改票、不 merge。' ;;
        watches) printf '%s' '人工对话、Slack @、里程碑点名' ;;
        does) printf '%s' 'INTAKE → SURVEY → DESIGN → RECORD → HANDOFF；写 ADR / GLOSSARY / architecture.md' ;;
        reports) printf '%s' '结论 + 产出路径 + 待办 + 未决' ;;
        model) printf '%s' "${ARCHITECT_BOT_MODEL:-}" ;;
        effort) printf '%s' "${ARCHITECT_BOT_EFFORT:-}" ;;
      esac ;;
    chief-butler)
      case "$kind" in
        purpose) printf '%s' '跨项目的项目统筹：给方向、定项目、排优先级；只写 plan，不派工。' ;;
        watches) printf '%s' '每天 9:00/18:00、Slack @' ;;
        does) printf '%s' '汇总各项目状态与待拍板 item → 排序 → 写 ~/.orca/portfolio/plan.md → 增量摘要' ;;
        reports) printf '%s' '一屏摘要：先看三件、标红、项目变化' ;;
        model) printf '%s' "${CHIEF_BOT_MODEL:-}" ;;
        effort) printf '' ;;
      esac ;;
    design-butler)
      case "$kind" in
        purpose) printf '%s' '按需做 UI/UX：定方向、守设计系统、独立评审实际页面；不改代码、不改票、不 merge。' ;;
        watches) printf '%s' '人工对话、Slack @、spec/review 转交' ;;
        does) printf '%s' 'INTAKE → CONTEXT → DIRECTION / REVIEW → RECORD → HANDOFF；写 docs/design/ 与 .scratch/<slug>/design*.md' ;;
        reports) printf '%s' '结论 + 产出路径 + 待办 + 未决' ;;
        model) printf '%s' "${DESIGN_BOT_MODEL:-}" ;;
        effort) printf '' ;;
      esac ;;
  esac
}

BOT_ORDER="spec-butler dev-butler review-butler qa-butler merge-butler architect-butler chief-butler design-butler"

offer_argv() { # <bot> ; 结果放到全局数组 OFFER_ARGS
  local bot="$1" purpose watches does reports model effort
  purpose="$(bot_field "$bot" purpose)"
  watches="$(bot_field "$bot" watches)"
  does="$(bot_field "$bot" does)"
  reports="$(bot_field "$bot" reports)"
  model="$(bot_field "$bot" model)"
  effort="$(bot_field "$bot" effort)"
  OFFER_ARGS=(bot create --offer --name "$bot" --purpose "$purpose" --agent opencode2
    --watches "$watches" --does "$does" --reports "$reports" --json)
  [ -n "$model" ] && OFFER_ARGS+=(--model "$model")
  [ -n "$effort" ] && OFFER_ARGS+=(--effort "$effort")
  return 0
}

format_cmd() { # <args...>；可读且可复制粘贴的命令（避免 bash 3.2 的 printf %q 破坏多字节）
  local out="" a q
  for a in "$@"; do
    case "$a" in
      *[!A-Za-z0-9_./:=+@-]*|'')
        q="'${a//\'/\'\\\'\'}'" ;;
      *)
        q="$a" ;;
    esac
    out="${out:+${out} }${q}"
  done
  printf 'orca %s' "$out"
}

# 读 orca bot list --json → 每行一个 bot 名；失败或不可读时输出空
list_bot_names() {
  "$ORCA_CMD" bot list --json 2>/dev/null | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for b in (d.get("result") or {}).get("bots") or []:
    if isinstance(b, dict) and isinstance(b.get("name"), str):
        print(b["name"])
'
}

# ===========================================================================
say '1/6 preflight 体检'
if [ "$SKIP_PREFLIGHT" -eq 1 ]; then
  note '--skip-preflight：跳过'
elif [ "$DRY_RUN" -eq 1 ]; then
  plan "会运行：bash $(printf '%q' "$PREFLIGHT")"
  plan '（有 FAIL 时会停下并给出修复命令）'
else
  [ -f "$PREFLIGHT" ] || die "找不到 preflight 脚本：$PREFLIGHT"
  bash "$PREFLIGHT" || die 'preflight 有 FAIL：先按提示修复，再重跑 ./scripts/bootstrap.sh（或 --skip-preflight）'
  ok 'preflight 通过（WARN 项按需处理）'
fi

# ===========================================================================
say '2/6 引导创建 8 个 Bot'
if [ "$SKIP_BOTS" -eq 1 ]; then
  note '--skip-bots：跳过'
else
  if command -v "$ORCA_CMD" >/dev/null 2>&1; then
    BOT_NAMES="$(list_bot_names || true)"
  else
    BOT_NAMES=""
    if [ "$DRY_RUN" -eq 1 ]; then
      note "找不到 orca 命令（${ORCA_CMD}）：dry-run 假定 8 个 Bot 都未创建"
    else
      die "找不到 orca 命令：${ORCA_CMD}（先安装/启动 Orca，或 --skip-bots）"
    fi
  fi
  has_bot() { printf '%s\n' "$BOT_NAMES" | grep -Fxq "$1"; }
  MISSING=""
  for bot in $BOT_ORDER; do
    if has_bot "$bot"; then
      note "已存在：${bot}"
    else
      MISSING="${MISSING}${bot} "
    fi
  done
  MISSING="${MISSING% }"
  if [ -z "$MISSING" ]; then
    ok '8 个 Bot 已就绪'
  elif [ "$DRY_RUN" -eq 1 ]; then
    note "缺失：${MISSING}"
    for bot in $MISSING; do
      offer_argv "$bot"
      plan "会发出提议：$(format_cmd "${OFFER_ARGS[@]}")"
    done
    plan "会轮询 orca bot list（每 ${POLL_INTERVAL}s，最多 ${WAIT_SECONDS}s）直到 8 个 Bot 都被确认创建"
  else
    note "缺失：${MISSING}"
    offer_failed=0
    for bot in $MISSING; do
      offer_argv "$bot"
      if out="$("$ORCA_CMD" "${OFFER_ARGS[@]}" 2>&1)"; then
        ok "已发提议卡片：${bot}"
      else
        offer_failed=$((offer_failed + 1))
        note "无法自动发出「${bot}」的提议：$(printf '%s' "$out" | head -1)"
        note "  可手动运行：$(format_cmd "${OFFER_ARGS[@]}")"
      fi
    done
    if [ "$offer_failed" -gt 0 ]; then
      note '发卡片失败不阻塞流程：也可直接在 Orca UI 里新建这些名字的 Bot，再重跑本脚本。'
    fi

    waited=0
    while :; do
      BOT_NAMES="$(list_bot_names || true)"
      still=""
      for bot in $BOT_ORDER; do
        has_bot "$bot" || still="${still}${bot} "
      done
      still="${still% }"
      if [ -z "$still" ]; then
        ok '8 个 Bot 已全部创建'
        break
      fi
      if [ "$waited" -ge "$WAIT_SECONDS" ]; then
        die "还有 Bot 未创建：${still}（等待 ${WAIT_SECONDS}s）。在 Orca 里确认提议卡片（或手动创建）后重跑 ./scripts/bootstrap.sh（已建的会跳过）"
      fi
      if [ $((waited % 20)) -eq 0 ]; then
        note "等待在 Orca 里确认 Bot 卡片……还缺：${still}（${waited}s/${WAIT_SECONDS}s，Ctrl-C 可中断，确认后重跑即可）"
      fi
      sleep "$POLL_INTERVAL"
      if [ "$POLL_INTERVAL" -gt 0 ]; then
        waited=$((waited + POLL_INTERVAL))
      else
        waited=$((waited + 1))
      fi
    done
  fi
fi

# ===========================================================================
say '3/6 同步运行时（sync-runtime.sh）'
if [ "$SKIP_RUNTIME" -eq 1 ]; then
  note '--skip-runtime：跳过 sync-runtime 与 install-skills'
elif [ "$DRY_RUN" -eq 1 ]; then
  plan "会运行：bash $(printf '%q' "$SYNC_RUNTIME")"
  plan "会运行：bash $(printf '%q' "$SYNC_RUNTIME") --check"
else
  [ -f "$SYNC_RUNTIME" ] || die "找不到 sync-runtime 脚本：$SYNC_RUNTIME"
  bash "$SYNC_RUNTIME" || die 'sync-runtime 失败'
  bash "$SYNC_RUNTIME" --check || die 'sync-runtime --check 未通过：重跑 ./scripts/sync-runtime.sh --check 查看差异'
  ok '运行时已同步且一致'
fi

# ===========================================================================
say '4/6 安装方法技能（install-skills.sh）'
if [ "$SKIP_RUNTIME" -eq 1 ] || [ "$SKIP_SKILLS" -eq 1 ]; then
  note '--skip-runtime / --skip-skills：跳过 install-skills'
elif [ "$DRY_RUN" -eq 1 ]; then
  plan "会运行：bash $(printf '%q' "$INSTALL_SKILLS")"
  plan "会运行：bash $(printf '%q' "$INSTALL_SKILLS") --check"
else
  [ -f "$INSTALL_SKILLS" ] || die "找不到 install-skills 脚本：$INSTALL_SKILLS"
  bash "$INSTALL_SKILLS" || die 'install-skills 失败'
  bash "$INSTALL_SKILLS" --check || die 'install-skills --check 未通过：检查 ~/.agents/skills 下不一致的技能（--force 覆盖）'
  ok '方法技能已安装到 ~/.agents/skills'
fi

# ===========================================================================
say '5/6 全局初始化（chief 3 条 + watcher 守护 + stall.conf + zombie-reap）'
if [ "$SKIP_GLOBAL" -eq 1 ]; then
  note '--skip-global：跳过'
elif [ "$DRY_RUN" -eq 1 ]; then
  plan "会运行：bash $(printf '%q' "$INIT_GLOBAL")"
  plan '（创建 4 条全局 automation；写 stall.conf / plist；拉起 stall-watch；已存在项跳过）'
else
  [ -f "$INIT_GLOBAL" ] || die "找不到 init-global 脚本：$INIT_GLOBAL"
  bash "$INIT_GLOBAL" || die 'init-global 失败'
  ok '全局运行时已初始化'
fi

# ===========================================================================
say '6/6 可选 demo 项目与收尾自检'
if [ -n "$DEMO_DIR" ]; then
  if [ "$DRY_RUN" -eq 1 ]; then
    if [ -f "$CREATE_DEMO" ]; then
      plan "会运行：bash $(printf '%q' "$CREATE_DEMO") $(printf '%q' "$DEMO_DIR")"
    else
      plan "（会运行 demo 生成器 ${CREATE_DEMO}；当前仓库尚未提供该脚本）"
    fi
    plan "会运行：bash $(printf '%q' "$INIT_PROJECT") demo $(printf '%q' "$DEMO_DIR") --watcher none"
  else
    [ -f "$CREATE_DEMO" ] || die "找不到 demo 生成脚本：${CREATE_DEMO}（--demo 需要它；见 README「最小 demo 项目」）"
    bash "$CREATE_DEMO" "$DEMO_DIR" || die 'create-demo-project 失败'
    bash "$INIT_PROJECT" demo "$DEMO_DIR" --watcher none || die 'init-project demo 失败'
    ok "demo 项目已就绪：${DEMO_DIR}"
  fi
else
  note '未指定 --demo <目录>：跳过 demo 项目'
fi

if [ "$DRY_RUN" -eq 1 ]; then
  if [ "$SKIP_RUNTIME" -eq 0 ]; then
    plan "会运行：bash $(printf '%q' "$SYNC_RUNTIME") --check"
  fi
  if [ "$SKIP_RUNTIME" -eq 0 ] || [ "$SKIP_GLOBAL" -eq 0 ]; then
    plan "会运行 runtime-health --check：bash $(printf '%q' "$RUNTIME_HEALTH") --check"
  fi
  plan '会统计：orca automations list --json 的自动化（automation）数量'
  [ "$RUN_TESTS" -eq 1 ] && plan "会运行：bash $(printf '%q' "$TEST_ALL")"
  printf '\n\033[1m以上为 --dry-run 计划，未做任何改动。\033[0m 去掉 --dry-run 即开始安装。\n'
  exit 0
fi

check_fail=0
if [ "$SKIP_RUNTIME" -eq 0 ]; then
  if bash "$SYNC_RUNTIME" --check >/dev/null 2>&1; then
    ok 'sync-runtime --check 一致'
  else
    note 'sync-runtime --check 不一致：重新运行 ./scripts/sync-runtime.sh 看差异'
    check_fail=1
  fi
fi
if { [ "$SKIP_RUNTIME" -eq 0 ] || [ "$SKIP_GLOBAL" -eq 0 ]; } && [ -f "$RUNTIME_HEALTH" ]; then
  rh_out="$(ORCA_CLI="$ORCA_CMD" bash "$RUNTIME_HEALTH" --check 2>&1)"
  rh_rc=$?
  rh_line="$(printf '%s\n' "$rh_out" | grep -E '^models-check:' | tail -1)"
  case "$rh_rc" in
    0) ok "runtime-health --check：${rh_line:-ok}" ;;
    3) note "runtime-health --check：部分不可核（${rh_line:-unverifiable}）；尚未建项目 automation 时正常，建项目后再核对" ;;
    1) note "runtime-health --check：模型与 live 不一致（${rh_line:-drift}）"
       printf '%s\n' "$rh_out" | grep -E '^DRIFT' | head -8 | sed 's/^/      /'
       note '按提示改 scripts/model-config.env 后重跑 ./scripts/sync-runtime.sh 与 ./scripts/init-global.sh --sync'
       check_fail=1 ;;
    *) note "runtime-health --check 退出 ${rh_rc}：${rh_line:-无摘要}"
       printf '%s\n' "$rh_out" | tail -5 | sed 's/^/      /'
       check_fail=1 ;;
  esac
fi
if command -v "$ORCA_CMD" >/dev/null 2>&1; then
  auto_count="$("$ORCA_CMD" automations list --json 2>/dev/null | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
    print(len((d.get("result") or {}).get("automations") or []))
except Exception:
    print("?")
')"
  ok "当前自动化（automation）共 ${auto_count} 条（orca automations list）"
fi
if [ "$RUN_TESTS" -eq 1 ]; then
  note '运行全量自测（约 5–6 分钟）……'
  if bash "$TEST_ALL"; then
    ok '全量自测通过'
  else
    note '全量自测有失败：看上面的汇总'
    check_fail=1
  fi
fi
if [ "$check_fail" -gt 0 ]; then
  die '收尾自检有未通过项（见上）'
fi

printf '\n\033[1;32m引导完成。\033[0m 下一步：\n'
printf '  ./scripts/init-project.sh <slug> /abs/path/to/project [默认分支] --dry-run   # 先看计划\n'
printf '  ./scripts/init-project.sh <slug> /abs/path/to/project [默认分支]             # 登记项目 + 5 条扫描 automation\n'
exit 0
