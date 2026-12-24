#!/usr/bin/env bash
# qa-tier.sh — QA 分档建议与预算计时器（item 93；只读，不改票面 Status）
#
# 用法：
#   qa-tier.sh suggest --numstat <file|-> [options]
#   qa-tier.sh suggest --diff-stat <file|-> [options]
#   qa-tier.sh suggest --repo <dir> --base <rev> --head <rev> [options]
#   qa-tier.sh budget --started-at <epoch> --tier <T0|T1|full> [--now <epoch>] [options]
#
# suggest：按 review 同一口径（非测试文件 numstat）建议 QA 档位 T0|T1|full、理由与预算阈值。
#   T0（smoke）须同时满足：交接 `- QA: smoke`（或 --review-suggest smoke）、非测试文件
#   ≤30 行且 ≤2 文件、无敏感面/新依赖/视觉变化（UI 纯文案/token 用 --ui-copy-only）、
#   CI green（--ci green）、MR iid 不 %10==0；任一不满足或拿不准 → T1（只升不降）。
#   --release / --high-risk / --exploratory / --cross-browser → full。
#   --ticket <file> 解析 **Surface:**、**MR:**、交接 `- QA: smoke|full`；--surface/--iid 可覆盖。
#   --numstat 读 `git diff --numstat base...head`；--diff-stat 读 `git diff --stat`；
#   --repo/--base/--head 直接跑 git diff --numstat。默认 key=val；--json 输出 JSON。
#   --max-lines / --max-files 或 QA_TIER_MAX_LINES / QA_TIER_MAX_FILES（默认 30 / 2）。
#   --sensitive / --sensitive-path <substr>（可重复）/ --new-deps / --visual-change 显式标记。
#
# budget：输出已用/剩余预算（已用 elapsed_seconds、剩余 remaining_seconds、是否超预算 exceeded）。
#   默认预算：T0=300s（5 分钟，≤15 工具调用）、T1=1800s、full=3600s；可用
#   --budget-seconds 或 QA_TIER_T0_BUDGET_SECONDS / QA_TIER_T1_BUDGET_SECONDS /
#   QA_TIER_FULL_BUDGET_SECONDS 覆盖。超预算 exit 1，并给出 upgrade_to：
#   T0→T1、T1→full；full 超时 action=finish。--now 或 QA_TIER_NOW 注入时间（测试用）。
#   --log <file> 追加一行计时记录（只写日志，不写票面 Status）；--label <text> 标注日志行。
#   退出码：0 未超预算 / 1 超预算 / 2 用法或输入错误。
# ---
set -uo pipefail

usage() {
  sed -n '2,/^set -uo pipefail$/p' "$0" | sed -e 's/^# \{0,1\}//' -e '/^set -uo pipefail$/d'
}
die_usage() { printf 'qa-tier.sh: %s\n' "$*" >&2; exit 2; }

[ $# -ge 1 ] || { usage >&2; exit 2; }
CMD="$1"; shift
case "$CMD" in
  suggest | budget) ;;
  -h | --help) usage; exit 0 ;;
  *) die_usage "未知子命令：${CMD}（只支持 suggest / budget）" ;;
esac

DATA_TMP=""
cleanup() { [ -n "$DATA_TMP" ] && rm -f "$DATA_TMP"; return 0; }
trap cleanup EXIT

if [ "$CMD" = suggest ]; then
  NUMSTAT=""
  DIFF_STAT=""
  REPO=""
  BASE=""
  HEAD_REF=""
  TICKET=""
  REVIEW_SUGGEST=""
  SURFACE=""
  IID=""
  CI="unknown"
  NEW_DEPS=0
  VISUAL_CHANGE=0
  UI_COPY_ONLY=0
  SENSITIVE_FLAG=0
  RELEASE=0
  HIGH_RISK=0
  EXPLORATORY=0
  CROSS_BROWSER=0
  JSON_OUT=0
  MAX_LINES="${QA_TIER_MAX_LINES:-30}"
  MAX_FILES="${QA_TIER_MAX_FILES:-2}"
  SENSITIVE_EXTRA=""

  while [ $# -gt 0 ]; do
    case "$1" in
      --numstat) [ $# -ge 2 ] || die_usage "--numstat 缺值"; NUMSTAT="$2"; shift 2 ;;
      --diff-stat) [ $# -ge 2 ] || die_usage "--diff-stat 缺值"; DIFF_STAT="$2"; shift 2 ;;
      --repo) [ $# -ge 2 ] || die_usage "--repo 缺值"; REPO="$2"; shift 2 ;;
      --base) [ $# -ge 2 ] || die_usage "--base 缺值"; BASE="$2"; shift 2 ;;
      --head) [ $# -ge 2 ] || die_usage "--head 缺值"; HEAD_REF="$2"; shift 2 ;;
      --ticket) [ $# -ge 2 ] || die_usage "--ticket 缺值"; TICKET="$2"; shift 2 ;;
      --review-suggest) [ $# -ge 2 ] || die_usage "--review-suggest 缺值"; REVIEW_SUGGEST="$2"; shift 2 ;;
      --surface) [ $# -ge 2 ] || die_usage "--surface 缺值"; SURFACE="$2"; shift 2 ;;
      --iid) [ $# -ge 2 ] || die_usage "--iid 缺值"; IID="$2"; shift 2 ;;
      --ci) [ $# -ge 2 ] || die_usage "--ci 缺值"; CI="$2"; shift 2 ;;
      --sensitive-path) [ $# -ge 2 ] || die_usage "--sensitive-path 缺值"; SENSITIVE_EXTRA="${SENSITIVE_EXTRA}${SENSITIVE_EXTRA:+,}$2"; shift 2 ;;
      --max-lines) [ $# -ge 2 ] || die_usage "--max-lines 缺值"; MAX_LINES="$2"; shift 2 ;;
      --max-files) [ $# -ge 2 ] || die_usage "--max-files 缺值"; MAX_FILES="$2"; shift 2 ;;
      --new-deps) NEW_DEPS=1; shift ;;
      --visual-change) VISUAL_CHANGE=1; shift ;;
      --ui-copy-only) UI_COPY_ONLY=1; shift ;;
      --sensitive) SENSITIVE_FLAG=1; shift ;;
      --release) RELEASE=1; shift ;;
      --high-risk) HIGH_RISK=1; shift ;;
      --exploratory) EXPLORATORY=1; shift ;;
      --cross-browser) CROSS_BROWSER=1; shift ;;
      --json) JSON_OUT=1; shift ;;
      -h | --help) usage; exit 0 ;;
      *) die_usage "未知参数：$1" ;;
    esac
  done

  case "$CI" in green | red | unknown) ;; *) die_usage "--ci 只认 green|red|unknown：$CI" ;; esac
  case "$MAX_LINES" in '' | *[!0-9]*) die_usage "--max-lines 必须是非负整数：$MAX_LINES" ;; esac
  case "$MAX_FILES" in '' | *[!0-9]*) die_usage "--max-files 必须是非负整数：$MAX_FILES" ;; esac
  if [ -n "$IID" ]; then
    case "$IID" in *[!0-9]*) die_usage "--iid 必须是数字：$IID" ;; esac
  fi

  if [ -n "$TICKET" ]; then
    [ -f "$TICKET" ] || die_usage "票文件不存在：$TICKET"
    if [ -z "$REVIEW_SUGGEST" ]; then
      REVIEW_SUGGEST="$(grep -E '^- QA:[[:space:]]*(smoke|full)' "$TICKET" 2>/dev/null | tail -1 |
        sed -E 's/^- QA:[[:space:]]*(smoke|full).*/\1/')"
    fi
    if [ -z "$SURFACE" ]; then
      SURFACE="$(grep -m1 '^\*\*Surface:\*\*' "$TICKET" 2>/dev/null |
        sed -E 's/^\*\*Surface:\*\*[[:space:]]*//; s/[[:space:]]*$//')"
    fi
    if [ -z "$IID" ]; then
      MR_LINE="$(grep -m1 '^\*\*MR:\*\*' "$TICKET" 2>/dev/null | sed 's/^\*\*MR:\*\* *//' || true)"
      if [ -n "$MR_LINE" ]; then
        IID="$(printf '%s' "$MR_LINE" | sed -nE 's#.*(/pull/|/merge_requests/|!|\#)([0-9]+).*#\2#p' | head -1)"
        case "$IID" in *[!0-9]*) IID="" ;; esac
      fi
    fi
  fi
  [ -n "$REVIEW_SUGGEST" ] || REVIEW_SUGGEST=unknown
  case "$REVIEW_SUGGEST" in smoke | full | unknown) ;; *) die_usage "--review-suggest 只认 smoke|full：$REVIEW_SUGGEST" ;; esac
  [ -n "$SURFACE" ] || SURFACE=unknown

  DATA_MODE=""
  DATA_FILE=""
  if [ -n "$REPO" ] || [ -n "$BASE" ] || [ -n "$HEAD_REF" ]; then
    [ -n "$REPO" ] && [ -n "$BASE" ] && [ -n "$HEAD_REF" ] ||
      die_usage "git 模式需要 --repo <dir> --base <rev> --head <rev>"
    [ -d "$REPO" ] || die_usage "repo 目录不存在：$REPO"
    DATA_TMP="$(mktemp "${TMPDIR:-/tmp}/qa-tier.XXXXXX")" || die_usage "无法创建临时文件"
    if ! git -C "$REPO" diff --numstat "${BASE}...${HEAD_REF}" >"$DATA_TMP" 2>/dev/null; then
      die_usage "git diff --numstat ${BASE}...${HEAD_REF} 失败：$REPO"
    fi
    DATA_MODE=numstat
    DATA_FILE="$DATA_TMP"
  else
    if [ -n "$NUMSTAT" ] && [ -n "$DIFF_STAT" ]; then
      die_usage "只能给 --numstat 或 --diff-stat 之一"
    fi
    if [ -z "$NUMSTAT" ] && [ -z "$DIFF_STAT" ]; then
      die_usage "需要 --numstat/--diff-stat 或 --repo+--base+--head"
    fi
    if [ -n "$NUMSTAT" ]; then
      DATA_MODE=numstat
      if [ "$NUMSTAT" = "-" ]; then
        DATA_TMP="$(mktemp "${TMPDIR:-/tmp}/qa-tier.XXXXXX")" || die_usage "无法创建临时文件"
        cat >"$DATA_TMP"
        DATA_FILE="$DATA_TMP"
      else
        [ -f "$NUMSTAT" ] || die_usage "numstat 文件不存在：$NUMSTAT"
        DATA_FILE="$NUMSTAT"
      fi
    else
      DATA_MODE=diffstat
      if [ "$DIFF_STAT" = "-" ]; then
        DATA_TMP="$(mktemp "${TMPDIR:-/tmp}/qa-tier.XXXXXX")" || die_usage "无法创建临时文件"
        cat >"$DATA_TMP"
        DATA_FILE="$DATA_TMP"
      else
        [ -f "$DIFF_STAT" ] || die_usage "diff-stat 文件不存在：$DIFF_STAT"
        DATA_FILE="$DIFF_STAT"
      fi
    fi
  fi

  python3 - "$DATA_MODE" "$DATA_FILE" "$JSON_OUT" "$REVIEW_SUGGEST" "$SURFACE" "$IID" "$CI" \
    "$NEW_DEPS" "$VISUAL_CHANGE" "$UI_COPY_ONLY" "$SENSITIVE_FLAG" \
    "$RELEASE" "$HIGH_RISK" "$EXPLORATORY" "$CROSS_BROWSER" \
    "$MAX_LINES" "$MAX_FILES" "$SENSITIVE_EXTRA" <<'PY'
import json
import os
import re
import sys

(mode, data_file, json_out, review_suggest, surface, iid, ci,
 new_deps, visual_change, ui_copy_only, sensitive_flag,
 release, high_risk, exploratory, cross_browser,
 max_lines, max_files, sensitive_extra) = sys.argv[1:19]
json_out = json_out == "1"
new_deps = new_deps == "1"
visual_change = visual_change == "1"
ui_copy_only = ui_copy_only == "1"
sensitive_flag = sensitive_flag == "1"
release = release == "1"
high_risk = high_risk == "1"
exploratory = exploratory == "1"
cross_browser = cross_browser == "1"
max_lines = int(max_lines)
max_files = int(max_files)
surface_l = (surface or "unknown").strip().lower()

entries = []
with open(data_file, encoding="utf-8", errors="replace") as fh:
    for raw in fh:
        line = raw.rstrip("\r\n")
        if not line.strip():
            continue
        if mode == "numstat":
            parts = line.split("\t", 2)
            if len(parts) < 3:
                print("qa-tier.sh: numstat 行格式非法：" + line, file=sys.stderr)
                sys.exit(2)
            adds_s, dels_s, path = parts
            if adds_s.isdigit() and dels_s.isdigit():
                adds, dels = int(adds_s), int(dels_s)
            elif adds_s == "-" and dels_s == "-":
                adds, dels = 0, 0
            else:
                print("qa-tier.sh: numstat 行数字非法：" + line, file=sys.stderr)
                sys.exit(2)
            entries.append((path.strip(), adds, dels))
        else:
            if "|" not in line:
                continue
            left, right = line.split("|", 1)
            path = left.strip()
            if not path or path.startswith("..."):
                continue
            right = right.strip()
            m = re.match(r"^(\d+)", right)
            if m:
                n = int(m.group(1))
            elif right.startswith("Bin"):
                n = 0
            else:
                n = right.count("+") + right.count("-")
            entries.append((path, n, 0))

TEST_DIR_RE = re.compile(r"(^|/)(test|tests|__tests__|spec)/")
TEST_FILE_RES = (
    re.compile(r"\.(test|spec)\.[^/]+$"),
    re.compile(r"^test_[^/]+$"),
    re.compile(r"_test\.[^/]+$"),
    re.compile(r"_spec\.[^/]+$"),
)


def is_test(path):
    p = path.replace("\\", "/")
    if TEST_DIR_RE.search(p):
        return True
    base = p.rsplit("/", 1)[-1]
    return any(r.search(base) for r in TEST_FILE_RES)


SENSITIVE_RULES = (
    (re.compile(r"(^|/)(auth|authn|authz|permissions?|rbac)(/|\.|_|-)"), "auth/permission"),
    (re.compile(r"(^|/)(payment|payments|billing|checkout)(/|\.|_|-)"), "payment"),
    (re.compile(r"(^|/)(migrations?|migrate|schema|schemas)(/|\.|_|-)"), "migration/schema"),
    (re.compile(r"(^|/)\.github/workflows/"), "infra/ci"),
    (re.compile(r"(^|/)\.gitlab-ci\.ya?ml$"), "infra/ci"),
    (re.compile(r"(^|/)(Dockerfile|docker-compose[^/]*|k8s|helm|terraform|infra)(/|\.|_|-)"), "infra/ci"),
    (re.compile(r"(^|/)(secret|secrets|crypto|encrypt|encryption|decrypt|tls)(/|\.|_|-)"), "encryption/secrets"),
    (re.compile(r"(^|/)(delete|purge|backfill)(/|\.|_|-)"), "data delete/backfill"),
)
DEP_RE = re.compile(
    r"(^|/)(package\.json|package-lock\.json|yarn\.lock|pnpm-lock\.yaml|requirements\.txt|"
    r"pyproject\.toml|poetry\.lock|Pipfile(\.lock)?|Cargo\.toml|Cargo\.lock|go\.mod|go\.sum|"
    r"Gemfile(\.lock)?|composer\.(json|lock))$"
)

non_test_lines = 0
non_test_files = 0
test_files = 0
sensitive_paths = []
deps_manifest = False
extra_terms = [t.strip().lower() for t in (sensitive_extra or "").split(",") if t.strip()]

for path, adds, dels in entries:
    p = path.replace("\\", "/")
    if is_test(p):
        test_files += 1
        continue
    non_test_files += 1
    non_test_lines += adds + dels
    for rx, label in SENSITIVE_RULES:
        if rx.search(p):
            if label not in sensitive_paths:
                sensitive_paths.append(label)
            break
    if DEP_RE.search(p):
        deps_manifest = True
    for term in extra_terms:
        if term in p.lower() and ("sensitive_path:" + term) not in sensitive_paths:
            sensitive_paths.append("sensitive_path:" + term)

reasons = []
full_reasons = []
if review_suggest != "smoke":
    reasons.append("review_suggest_not_smoke(%s)" % review_suggest)
if non_test_lines > max_lines:
    reasons.append("non_test_lines_over(max=%d,actual=%d)" % (max_lines, non_test_lines))
if non_test_files > max_files:
    reasons.append("non_test_files_over(max=%d,actual=%d)" % (max_files, non_test_files))
for label in sensitive_paths:
    reasons.append("sensitive_path(%s)" % label)
if deps_manifest:
    reasons.append("dependency_manifest")
if new_deps:
    reasons.append("new_deps")
if sensitive_flag:
    reasons.append("sensitive_flagged")
if visual_change:
    reasons.append("visual_change")
elif surface_l == "ui" and not ui_copy_only:
    reasons.append("ui_visual_unknown")
if ci != "green":
    reasons.append("ci_%s" % ci)
if iid and int(iid) % 10 == 0:
    reasons.append("iid_sampling(iid=%s)" % iid)

if release:
    full_reasons.append("release_requested")
if high_risk:
    full_reasons.append("high_risk_requested")
if exploratory:
    full_reasons.append("exploratory_requested")
if cross_browser:
    full_reasons.append("cross_browser_requested")

if full_reasons:
    tier = "full"
elif reasons:
    tier = "T1"
else:
    tier = "T0"

if tier == "T0":
    tier_label = "smoke"
    budget_seconds = int(os.environ.get("QA_TIER_T0_BUDGET_SECONDS", "300") or 300)
    budget_tool_calls = 15
elif tier == "T1":
    tier_label = "standard"
    budget_seconds = int(os.environ.get("QA_TIER_T1_BUDGET_SECONDS", "1800") or 1800)
    budget_tool_calls = 0
else:
    tier_label = "full"
    budget_seconds = int(os.environ.get("QA_TIER_FULL_BUDGET_SECONDS", "3600") or 3600)
    budget_tool_calls = 0

all_reasons = full_reasons + reasons
smoke_eligible = tier == "T0"
iid_val = int(iid) if iid and iid.isdigit() else None
reason_one = all_reasons[0] if all_reasons else "ok"

if json_out:
    doc = {
        "tier": tier,
        "tier_label": tier_label,
        "budget_seconds": budget_seconds,
        "budget_tool_calls": budget_tool_calls,
        "review_suggest": review_suggest,
        "surface": surface_l,
        "iid": iid_val,
        "non_test_files": non_test_files,
        "non_test_lines": non_test_lines,
        "test_files": test_files,
        "smoke_eligible": smoke_eligible,
        "reason": reason_one,
        "reasons": all_reasons,
        "thresholds": {"max_lines": max_lines, "max_files": max_files, "budget_seconds": budget_seconds},
    }
    print(json.dumps(doc, ensure_ascii=False, indent=2))
else:
    lines = [
        "tier=" + tier,
        "tier_label=" + tier_label,
        "budget_seconds=" + str(budget_seconds),
        "budget_tool_calls=" + str(budget_tool_calls),
        "review_suggest=" + review_suggest,
        "surface=" + surface_l,
        "iid=" + (str(iid_val) if iid_val is not None else ""),
        "non_test_files=" + str(non_test_files),
        "non_test_lines=" + str(non_test_lines),
        "test_files=" + str(test_files),
        "smoke_eligible=" + ("true" if smoke_eligible else "false"),
        "reason=" + reason_one,
        "reasons=" + ";".join(all_reasons),
        "max_lines=" + str(max_lines),
        "max_files=" + str(max_files),
    ]
    print("\n".join(lines))
PY
  exit $?
fi

# ---- budget ----
STARTED_AT=""
TIER=""
NOW_VAL=""
BUDGET_OVERRIDE=""
JSON_OUT=0
LOG_FILE=""
LABEL=""
while [ $# -gt 0 ]; do
  case "$1" in
    --started-at) [ $# -ge 2 ] || die_usage "--started-at 缺值"; STARTED_AT="$2"; shift 2 ;;
    --tier) [ $# -ge 2 ] || die_usage "--tier 缺值"; TIER="$2"; shift 2 ;;
    --now) [ $# -ge 2 ] || die_usage "--now 缺值"; NOW_VAL="$2"; shift 2 ;;
    --budget-seconds) [ $# -ge 2 ] || die_usage "--budget-seconds 缺值"; BUDGET_OVERRIDE="$2"; shift 2 ;;
    --log) [ $# -ge 2 ] || die_usage "--log 缺值"; LOG_FILE="$2"; shift 2 ;;
    --label) [ $# -ge 2 ] || die_usage "--label 缺值"; LABEL="$2"; shift 2 ;;
    --json) JSON_OUT=1; shift ;;
    -h | --help) usage; exit 0 ;;
    *) die_usage "未知参数：$1" ;;
  esac
done

[ -n "$STARTED_AT" ] || die_usage "budget 需要 --started-at <epoch>"
[ -n "$TIER" ] || die_usage "budget 需要 --tier <T0|T1|full>"
case "$TIER" in T0 | T1 | full | T2) ;; *) die_usage "--tier 只认 T0|T1|full：$TIER" ;; esac
[ "$TIER" = T2 ] && TIER=full
case "$STARTED_AT" in '' | *[!0-9]*) die_usage "--started-at 必须是 epoch 秒：$STARTED_AT" ;; esac
if [ -z "$NOW_VAL" ]; then
  NOW_VAL="${QA_TIER_NOW:-$(date +%s)}"
fi
case "$NOW_VAL" in '' | *[!0-9]*) die_usage "--now 必须是 epoch 秒：$NOW_VAL" ;; esac

if [ -n "$BUDGET_OVERRIDE" ]; then
  case "$BUDGET_OVERRIDE" in '' | *[!0-9]*) die_usage "--budget-seconds 必须是非负整数：$BUDGET_OVERRIDE" ;; esac
  BUDGET="$BUDGET_OVERRIDE"
else
  case "$TIER" in
    T0) BUDGET="${QA_TIER_T0_BUDGET_SECONDS:-300}" ;;
    T1) BUDGET="${QA_TIER_T1_BUDGET_SECONDS:-1800}" ;;
    *) BUDGET="${QA_TIER_FULL_BUDGET_SECONDS:-3600}" ;;
  esac
  case "$BUDGET" in '' | *[!0-9]*) BUDGET=300 ;; esac
fi

case "$TIER" in
  T0) TIER_LABEL=smoke ;;
  T1) TIER_LABEL=standard ;;
  *) TIER_LABEL=full ;;
esac

ELAPSED=$((NOW_VAL - STARTED_AT))
[ "$ELAPSED" -lt 0 ] && ELAPSED=0
if [ "$BUDGET" -gt 0 ] && [ "$ELAPSED" -ge "$BUDGET" ]; then
  EXCEEDED=true
else
  EXCEEDED=false
fi
if [ "$BUDGET" -gt 0 ]; then
  REMAINING=$((BUDGET - ELAPSED))
  if [ "$REMAINING" -lt 0 ]; then REMAINING=0; fi
else
  REMAINING=0
fi
if [ "$EXCEEDED" = true ]; then
  case "$TIER" in
    T0) ACTION=upgrade; UPGRADE_TO=T1 ;;
    T1) ACTION=upgrade; UPGRADE_TO=full ;;
    *) ACTION=finish; UPGRADE_TO=full ;;
  esac
  BUDGET_RC=1
else
  ACTION=continue
  UPGRADE_TO=""
  BUDGET_RC=0
fi

if [ -n "$LOG_FILE" ]; then
  mkdir -p "$(dirname "$LOG_FILE")" 2>/dev/null || true
  printf '%s label=%s tier=%s started_at=%s now=%s elapsed_seconds=%s budget_seconds=%s remaining_seconds=%s exceeded=%s action=%s upgrade_to=%s\n' \
    "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" "${LABEL:-qa-tier}" "$TIER" "$STARTED_AT" "$NOW_VAL" \
    "$ELAPSED" "$BUDGET" "$REMAINING" "$EXCEEDED" "$ACTION" "$UPGRADE_TO" >>"$LOG_FILE"
fi

if [ "$JSON_OUT" -eq 1 ]; then
  python3 - "$TIER" "$TIER_LABEL" "$STARTED_AT" "$NOW_VAL" "$ELAPSED" "$BUDGET" "$REMAINING" "$EXCEEDED" "$ACTION" "$UPGRADE_TO" <<'PY'
import json
import sys

(tier, tier_label, started_at, now, elapsed, budget, remaining, exceeded,
 action, upgrade_to) = sys.argv[1:11]
print(json.dumps({
    "tier": tier,
    "tier_label": tier_label,
    "started_at": int(started_at),
    "now": int(now),
    "elapsed_seconds": int(elapsed),
    "budget_seconds": int(budget),
    "remaining_seconds": int(remaining),
    "exceeded": exceeded == "true",
    "action": action,
    "upgrade_to": upgrade_to,
}, ensure_ascii=False, indent=2))
PY
else
  printf 'tier=%s\ntier_label=%s\nstarted_at=%s\nnow=%s\nelapsed_seconds=%s\nbudget_seconds=%s\nremaining_seconds=%s\nexceeded=%s\naction=%s\nupgrade_to=%s\n' \
    "$TIER" "$TIER_LABEL" "$STARTED_AT" "$NOW_VAL" "$ELAPSED" "$BUDGET" "$REMAINING" "$EXCEEDED" "$ACTION" "$UPGRADE_TO"
fi
exit "$BUDGET_RC"
