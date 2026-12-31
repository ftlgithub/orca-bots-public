#!/usr/bin/env bash
# review-tier.sh — review 风险定级（R0/R1/R2；只读，不写票面、不跑测试）
#
# 用法：
#   review-tier.sh classify --ticket <票文件> --numstat <file|->
#   review-tier.sh classify --ticket <票文件> --diff-stat <file|->
#   review-tier.sh classify --ticket <票文件> --repo <dir> --base <rev> --head <rev>
#   （suggest 是 classify 的别名）
#
# 输入：票面（必填）+ 一份 diff 统计。diff 来源三选一：--numstat 读
#   `git diff --numstat base...head` 的输出；--diff-stat 读 `git diff --stat`；
#   --repo/--base/--head 直接跑 `git diff --numstat base...head`。- 表示 stdin。
# 输出：默认每行一个 key=val（tier / reasons / 计数 / 阈值 …）；--json 输出同一份 JSON。
#   tier=R0|R1|R2；reasons 用分号分隔，每条写明规则、路径或阈值。
#
# 定级顺序（严格按 spec）：
#   ① --force R2 或 REVIEW_TIER_FORCE=R2 → R2（逃生口；其它值不认，--force 其它值 exit 2）
#   ② 命中敏感面（清单见下方 REVIEW_TIER_SENSITIVE_RULES，唯一一份）→ R2
#   ③ qa 返工票（## 交接 任一相邻节点对 qa → dev，或 **Status:** changes-requested）/
#     不可判定（截断或重命名的 diff-stat 路径等）→ R2
#   ④ 非测试可执行改动 0 行（只剩 *.md、测试文件、fixture、.scratch 票面）→ R0
#   ⑤ 非测试 ≤ --max-lines 行且代码文件 ≤ --max-files（文档/fixture/票面不计文件数）、
#      非返工、无敏感面、Worker Report `risks:` 无自报风险 → R1
#   ⑥ 其余 → R2
#
# 票面解析：**Status:**；## 交接 全节的相邻节点对（qa → dev 视为返工）；## Worker Report 的
#   `risks:`（空 / 无 / none / n/a 视为无自报风险；整行缺失同样视为未自报）。
#   --ticket 文件不存在 / 缺 **Status:** / 没有 --ticket → R2 并写明理由（不 exit 2）。
#   测试文件排除口径与 qa-tier.sh 一致；numstat 里 `-` `-` 的二进制行按 0 行计。
#   票面 .scratch/<slug>/issues/*.md 与 .scratch/<slug>/spec.md 仅计 changed_files，
#   不计 doc_files / exec_files / non_test_files / non_test_lines；.scratch 下其它路径正常评。
#   diff-stat 里截断（...）或无法还原全路径的重命名（{old => new}）记不可判定 → R2。
#
# 阈值：--max-lines / --max-files 或 REVIEW_TIER_MAX_LINES / REVIEW_TIER_MAX_FILES（默认 30 / 3；
#   文件数只数代码文件，文档/fixture/票面不计）。
# 显式标记：--sensitive 直接升 R2；--sensitive-path <substr>（可重复）命中任一改动路径才升 R2。
# 退出码：0 完成定级（含 fail-safe R2 与异常兜底 tier=R2）；2 用法错误（未知子命令/参数、坏 --force、坏阈值）。
# ---
set -uo pipefail

# 敏感面清单（唯一一份）：每行 `标签 正则`（首个空格分隔）；内嵌 Python 读同一个变量，
# 别处（测试/文档）引用本清单或它的标签，不复制第二份。
# 覆盖 spec：流水线/共享脚本、公开仓独有的部署/引导脚本、~/.orca/bin、
# ticket-watch/stall 配置；锁/并发、数据删除或迁移、认证与密钥、网络请求、
# 跨仓分发 sha、新增依赖/构建/CI。
# runtime-bootstrap 是公开仓独有的安装/引导/全局 state 脚本面（改它们影响
# bootstrap/preflight/init-global/init-project/install-skills/sync-runtime/demo），
# 与 pipeline-script 一样按敏感面处理。
REVIEW_TIER_SENSITIVE_RULES='pipeline-script (^|/)(ticket|predicates|plan-gate|dev-precheck|dispatch-once|scan-claim|stall-watch|stall-notify)\.sh$
pipeline-helper (^|/)(scan-claim-lock|scan-claim-effective|scan-claim-claim)\.sh$|(^|/)scan-claim-json\.py$
runtime-bootstrap (^|/)(bootstrap|init-global|init-project|preflight|install-skills|sync-runtime|create-demo-project)\.sh$
runtime-bin (^|/)\.orca/bin/
ticket-watch-config (^|/)[^/]*ticket-watch[^/]*$
stall-config (^|/)[^/]*stall[^/]*\.(conf|plist|sh|env)$
lock-concurrency (^|/|[._-])(lock|locks|locking|mutex|semaphore|concurr[ae]?n[tc]?[a-z]*|race)([._/-]|$)
data-delete-migration (^|/|[._-])(migrat[a-z]*|schemas?|delete|deletion|purge|backfill|truncate|drop)([._/-]|$)|(^|/)db/
auth-secrets (^|/|[._-])(auth|authn|authz|oauth|jwt|login|secret|secrets|credential|credentials|password|crypto|encrypt|encryption|decrypt|tls|ssl|rbac|permission|permissions)([._/-]|$)
network (^|/|[._-])(http|https|fetch|request|requests|webhook|webhooks|socket|curl|wget)([._/-]|$)
cross-repo-sha (^|/|[._-])(sha256|sha1|checksum|checksums|multi-copy|multicopy|cross-repo|fanout|distribute)([._/-]|$)
deps-build-ci (^|/)(package\.json|package-lock\.json|yarn\.lock|pnpm-lock\.yaml|bun\.lockb?|requirements[^/]*\.txt|pyproject\.toml|poetry\.lock|Pipfile(\.lock)?|Cargo\.toml|Cargo\.lock|go\.mod|go\.sum|Gemfile(\.lock)?|composer\.(json|lock)|setup\.py|Makefile|makefile|Dockerfile[^/]*|docker-compose[^/]*|build\.gradle(\.kts)?|pom\.xml|CMakeLists\.txt|justfile|Taskfile[^/]*)$|(^|/)\.github/workflows/|(^|/)\.gitlab-ci\.ya?ml$|(^|/)(vite|webpack|rollup|esbuild|tsup|babel)\.config\.[^/]+$|(^|/)[^/]*\.(mk|gradle)$'
export REVIEW_TIER_SENSITIVE_RULES

usage() {
  sed -n '2,/^set -uo pipefail$/p' "$0" | sed -e 's/^# \{0,1\}//' -e '/^set -uo pipefail$/d'
}
die_usage() { printf 'review-tier.sh: %s\n' "$*" >&2; exit 2; }

[ $# -ge 1 ] || { usage >&2; exit 2; }
CMD="$1"; shift
case "$CMD" in
  classify | suggest) ;;
  -h | --help) usage; exit 0 ;;
  *) die_usage "未知子命令：${CMD}（只支持 classify / suggest）" ;;
esac

DATA_TMP=""
PY_OUT=""
PY_ERR=""
cleanup() {
  [ -n "$DATA_TMP" ] && rm -f "$DATA_TMP"
  [ -n "$PY_OUT" ] && rm -f "$PY_OUT"
  [ -n "$PY_ERR" ] && rm -f "$PY_ERR"
  return 0
}
trap cleanup EXIT

NUMSTAT=""
DIFF_STAT=""
REPO=""
BASE=""
HEAD_REF=""
TICKET=""
FORCE=""
SENSITIVE_FLAG=0
SENSITIVE_EXTRA=""
JSON_OUT=0
MAX_LINES="${REVIEW_TIER_MAX_LINES:-30}"
MAX_FILES="${REVIEW_TIER_MAX_FILES:-3}"

while [ $# -gt 0 ]; do
  case "$1" in
    --ticket) [ $# -ge 2 ] || die_usage "--ticket 缺值"; TICKET="$2"; shift 2 ;;
    --numstat) [ $# -ge 2 ] || die_usage "--numstat 缺值"; NUMSTAT="$2"; shift 2 ;;
    --diff-stat) [ $# -ge 2 ] || die_usage "--diff-stat 缺值"; DIFF_STAT="$2"; shift 2 ;;
    --repo) [ $# -ge 2 ] || die_usage "--repo 缺值"; REPO="$2"; shift 2 ;;
    --base) [ $# -ge 2 ] || die_usage "--base 缺值"; BASE="$2"; shift 2 ;;
    --head) [ $# -ge 2 ] || die_usage "--head 缺值"; HEAD_REF="$2"; shift 2 ;;
    --force) [ $# -ge 2 ] || die_usage "--force 缺值"; FORCE="$2"; shift 2 ;;
    --sensitive-path) [ $# -ge 2 ] || die_usage "--sensitive-path 缺值"; SENSITIVE_EXTRA="${SENSITIVE_EXTRA}${SENSITIVE_EXTRA:+,}$2"; shift 2 ;;
    --max-lines) [ $# -ge 2 ] || die_usage "--max-lines 缺值"; MAX_LINES="$2"; shift 2 ;;
    --max-files) [ $# -ge 2 ] || die_usage "--max-files 缺值"; MAX_FILES="$2"; shift 2 ;;
    --sensitive) SENSITIVE_FLAG=1; shift ;;
    --json) JSON_OUT=1; shift ;;
    -h | --help) usage; exit 0 ;;
    *) die_usage "未知参数：$1" ;;
  esac
done

[ -z "$FORCE" ] || [ "$FORCE" = "R2" ] || die_usage "--force 只接受 R2：${FORCE}"
ENV_FORCE="${REVIEW_TIER_FORCE:-}"
[ "$ENV_FORCE" = "R2" ] || ENV_FORCE=""
case "$MAX_LINES" in '' | *[!0-9]*) die_usage "--max-lines / REVIEW_TIER_MAX_LINES 必须是非负整数：${MAX_LINES}" ;; esac
case "$MAX_FILES" in '' | *[!0-9]*) die_usage "--max-files / REVIEW_TIER_MAX_FILES 必须是非负整数：${MAX_FILES}" ;; esac

MODE=""
DATA_FILE=""
DIAG=""
SOURCE="none"
if [ -n "$REPO" ] || [ -n "$BASE" ] || [ -n "$HEAD_REF" ]; then
  [ -n "$REPO" ] && [ -n "$BASE" ] && [ -n "$HEAD_REF" ] ||
    die_usage "git 模式需要 --repo <dir> --base <rev> --head <rev>"
  [ -z "$NUMSTAT" ] && [ -z "$DIFF_STAT" ] ||
    die_usage "git 模式不能与 --numstat / --diff-stat 同时使用"
  DATA_TMP="$(mktemp "${TMPDIR:-/tmp}/review-tier.XXXXXX")" || die_usage "无法创建临时文件"
  if git -C "$REPO" diff --numstat "${BASE}...${HEAD_REF}" >"$DATA_TMP" 2>/dev/null; then
    MODE=numstat
    DATA_FILE="$DATA_TMP"
    SOURCE=git
  else
    DIAG="undecidable(git_diff_failed:${BASE}...${HEAD_REF})"
    SOURCE=git
  fi
else
  if [ -n "$NUMSTAT" ] && [ -n "$DIFF_STAT" ]; then
    die_usage "只能给 --numstat 或 --diff-stat 之一"
  fi
  if [ -n "$NUMSTAT" ]; then
    MODE=numstat
    SOURCE=numstat
    if [ "$NUMSTAT" = "-" ]; then
      DATA_TMP="$(mktemp "${TMPDIR:-/tmp}/review-tier.XXXXXX")" || die_usage "无法创建临时文件"
      cat >"$DATA_TMP"
      DATA_FILE="$DATA_TMP"
    elif [ -f "$NUMSTAT" ]; then
      DATA_FILE="$NUMSTAT"
    else
      DIAG="undecidable(numstat_not_found:${NUMSTAT})"
    fi
  elif [ -n "$DIFF_STAT" ]; then
    MODE=diffstat
    SOURCE=diffstat
    if [ "$DIFF_STAT" = "-" ]; then
      DATA_TMP="$(mktemp "${TMPDIR:-/tmp}/review-tier.XXXXXX")" || die_usage "无法创建临时文件"
      cat >"$DATA_TMP"
      DATA_FILE="$DATA_TMP"
    elif [ -f "$DIFF_STAT" ]; then
      DATA_FILE="$DIFF_STAT"
    else
      DIAG="undecidable(diffstat_not_found:${DIFF_STAT})"
    fi
  fi
fi

text_output_valid() {
  grep -qE '^tier=R[012]$' "$1"
}

json_output_valid() {
  local first last
  first="$(awk 'NF { print; exit }' "$1")"
  last="$(awk 'NF { line = $0 } END { print line }' "$1")"
  case "$first" in \{*) ;; *) return 1 ;; esac
  case "$last" in *\}) ;; *) return 1 ;; esac
  grep -qE '"tier"[[:space:]]*:[[:space:]]*"R[012]"' "$1" &&
    grep -qE '"reason"[[:space:]]*:' "$1" &&
    grep -qE '"reasons"[[:space:]]*:' "$1"
}

print_python_failed() {
  if [ "$JSON_OUT" = "1" ]; then
    printf '{"tier":"R2","reason":"error(python_failed)","reasons":["error(python_failed)"]}\n'
  else
    printf 'tier=R2\nreason=error(python_failed)\nreasons=error(python_failed)\n'
  fi
}

PY_OUT="$(mktemp "${TMPDIR:-/tmp}/review-tier.out.XXXXXX")" || die_usage "无法创建临时文件"
PY_ERR="$(mktemp "${TMPDIR:-/tmp}/review-tier.err.XXXXXX")" || die_usage "无法创建临时文件"

python3 - "$MODE" "$DATA_FILE" "$JSON_OUT" "$TICKET" "$FORCE" "$ENV_FORCE" \
  "$SENSITIVE_FLAG" "$SENSITIVE_EXTRA" "$MAX_LINES" "$MAX_FILES" "$DIAG" "$SOURCE" <<'PY' >"$PY_OUT" 2>"$PY_ERR"
import json
import os
import re
import sys

def main():
    (mode, data_file, json_out, ticket, force_flag, env_force,
     sensitive_flag, sensitive_extra, max_lines_s, max_files_s, diag, source) = sys.argv[1:13]

    json_out = json_out == "1"
    sensitive_flag = sensitive_flag == "1"
    max_lines = int(max_lines_s)
    max_files = int(max_files_s)

    TEST_DIR_RE = re.compile(r"(^|/)(test|tests|__tests__|spec)/")
    TEST_FILE_RES = (
        re.compile(r"\.(test|spec)\.[^/]+$"),
        re.compile(r"^test_[^/]+$"),
        re.compile(r"_test\.[^/]+$"),
        re.compile(r"_spec\.[^/]+$"),
    )
    DOC_RE = re.compile(r"\.(md|mdx)$", re.IGNORECASE)
    FIXTURE_RE = re.compile(r"(^|/)(fixtures?|__fixtures__)/")
    TICKET_RE = re.compile(r"(^|/)\.scratch/[^/]+/(?:issues/[^/]+\.md|spec\.md)$")


    def is_test(path):
        if TEST_DIR_RE.search(path):
            return True
        base = path.rsplit("/", 1)[-1]
        return any(r.search(base) for r in TEST_FILE_RES)


    SENSITIVE_RULES = []
    for raw in os.environ.get("REVIEW_TIER_SENSITIVE_RULES", "").splitlines():
        raw = raw.strip()
        if not raw:
            continue
        label, _, expr = raw.partition(" ")
        if not label or not expr:
            continue
        SENSITIVE_RULES.append((label, re.compile(expr, re.IGNORECASE)))


    def add_reason(bucket, reason):
        if reason not in bucket:
            bucket.append(reason)


    def parse_numstat(path):
        entries = []
        with open(path, encoding="utf-8", errors="replace") as fh:
            for raw in fh:
                line = raw.rstrip("\r\n")
                if not line.strip():
                    continue
                parts = line.split("\t")
                if len(parts) < 3:
                    raise ValueError(line)
                adds_s, dels_s = parts[0], parts[1]
                p = "\t".join(parts[2:]).strip()
                if adds_s.isdigit() and dels_s.isdigit():
                    adds, dels = int(adds_s), int(dels_s)
                elif adds_s == "-" and dels_s == "-":
                    adds, dels = 0, 0
                else:
                    raise ValueError(line)
                entries.append((p, adds, dels))
        return entries


    def parse_diffstat(path):
        entries = []
        undecidable = []
        with open(path, encoding="utf-8", errors="replace") as fh:
            for raw in fh:
                line = raw.rstrip("\r\n")
                if "|" not in line:
                    continue
                left, right = line.split("|", 1)
                p = left.strip()
                if not p:
                    continue
                # git --stat 会把长路径截成 `.../tail`；截断路径无法还原全路径，
                # 既不能判敏感面也不能可信计数，一律不可判定 → R2。
                if p.startswith("...") or ".../" in p:
                    add_reason(undecidable, "undecidable(diffstat_truncated_path:%s)" % p)
                    continue
                # 重命名写法 `{old => new}` 同样无法还原全路径 → 不可判定。
                if "{" in p and "=>" in p and "}" in p:
                    add_reason(undecidable, "undecidable(diffstat_rename_path:%s)" % p)
                    continue
                right = right.strip()
                m = re.match(r"^(\d+)", right)
                if m:
                    n = int(m.group(1))
                elif right.startswith("Bin"):
                    n = 0
                else:
                    n = right.count("+") + right.count("-")
                entries.append((p, n, 0))
        return entries, undecidable


    def section(lines, title):
        start = None
        for i, ln in enumerate(lines):
            if re.match(r"^##\s+" + re.escape(title) + r"\s*$", ln):
                start = i + 1
                break
        if start is None:
            return None
        out = []
        for ln in lines[start:]:
            if re.match(r"^##\s+\S", ln):
                break
            out.append(ln)
        return out


    DIRECTION_RE = re.compile(
        r"(dev|qa|merge|review|design|spec|architect|chief|owner)\s*(?:→|->|=>|➜)\s*"
        r"(dev|qa|merge|review|design|spec|architect|chief|owner)",
        re.IGNORECASE,
    )


    def iter_direction_pairs(line):
        # 从一个节点续扫（而不是从整段匹配之后），链式 `dev → qa → dev` 的第二对相邻
        # 节点也能看到；finditer 非重叠会漏掉这一对。
        pos = 0
        while True:
            m = DIRECTION_RE.search(line, pos)
            if not m:
                return
            yield m.group(1).lower(), m.group(2).lower()
            pos = m.start(2)


    RISKS_RE = re.compile(r"^\s*(?:[-*]\s*)?risks\s*:\s*(.*)$", re.IGNORECASE)
    NO_RISK = {"", "无", "none", "n/a", "na", "-", "—", "null"}

    status = ""
    rework = []
    risks_state = "unknown"
    undecidable = []
    if diag:
        undecidable.append(diag)
    if not ticket:
        undecidable.append("undecidable(ticket_required)")
    elif not os.path.isfile(ticket):
        undecidable.append("undecidable(ticket_not_found:%s)" % ticket)
    else:
        try:
            with open(ticket, encoding="utf-8", errors="replace") as fh:
                tlines = fh.read().splitlines()
        except OSError:
            tlines = None
        if tlines is None:
            undecidable.append("undecidable(ticket_not_found:%s)" % ticket)
        else:
            risks_state = "none"
            for ln in tlines:
                m = re.match(r"^\*\*Status:\*\*\s*(.*?)\s*$", ln)
                if m:
                    status = m.group(1)
                    break
            if not status:
                undecidable.append("undecidable(ticket_status_missing)")
            handoff = section(tlines, "交接")
            if handoff is not None:
                for ln in handoff:
                    for src_node, dst_node in iter_direction_pairs(ln):
                        if src_node == "qa" and dst_node == "dev":
                            add_reason(rework, "rework(handoff:qa->dev)")
            if status.strip().lower() == "changes-requested":
                rework.append("rework(status:changes-requested)")
            report = section(tlines, "Worker Report")
            if report is not None:
                for ln in report:
                    m = RISKS_RE.match(ln)
                    if m:
                        norm = re.sub(r"[。．.，,；;]+$", "", m.group(1).strip()).strip().lower()
                        risks_state = "reported" if norm not in NO_RISK else "none"
                        break

    entries = []
    if mode == "numstat" and data_file:
        try:
            entries = parse_numstat(data_file)
        except ValueError as exc:
            undecidable.append("undecidable(numstat_parse_error:%s)" % exc)
            entries = []
    elif mode == "diffstat" and data_file:
        try:
            entries, diffstat_skips = parse_diffstat(data_file)
        except OSError as exc:
            undecidable.append("undecidable(diffstat_parse_error:%s)" % exc)
            entries = []
        else:
            for skip in diffstat_skips:
                add_reason(undecidable, skip)
    elif not mode and not diag:
        undecidable.append("undecidable(no_diff_input)")
        source = "none"

    changed_files = len(entries)
    test_files = doc_files = exec_files = 0
    non_test_files = 0
    exec_lines = non_test_lines = 0
    sensitive_hits = []
    sensitive_labels = []
    extra_terms = [t.strip().lower() for t in (sensitive_extra or "").split(",") if t.strip()]

    for path, adds, dels in entries:
        p = path.replace("\\", "/")
        low = p.lower()
        if is_test(p):
            test_files += 1
        elif not TICKET_RE.search(p):
            non_test_lines += adds + dels
            if DOC_RE.search(p):
                doc_files += 1
            elif not FIXTURE_RE.search(p):
                exec_files += 1
                exec_lines += adds + dels
                non_test_files += 1
        for label, rx in SENSITIVE_RULES:
            if rx.search(low):
                reason = "sensitive_path(%s:%s)" % (label, p)
                if reason not in sensitive_hits:
                    sensitive_hits.append(reason)
                if label not in sensitive_labels:
                    sensitive_labels.append(label)
        for term in extra_terms:
            if term in low:
                reason = "sensitive_path(extra:%s)" % term
                if reason not in sensitive_hits:
                    sensitive_hits.append(reason)
                if "extra:" + term not in sensitive_labels:
                    sensitive_labels.append("extra:" + term)

    forced = False
    force_reasons = []
    if force_flag == "R2":
        forced = True
        force_reasons.append("force_R2(--force)")
    elif env_force == "R2":
        forced = True
        force_reasons.append("force_R2(REVIEW_TIER_FORCE)")

    over_reasons = []
    if non_test_lines > max_lines:
        over_reasons.append("non_test_lines_over(max=%d,actual=%d)" % (max_lines, non_test_lines))
    if non_test_files > max_files:
        over_reasons.append("non_test_files_over(max=%d,actual=%d)" % (max_files, non_test_files))

    risk_reasons = []
    if risks_state == "reported":
        risk_reasons.append("worker_report_risks_reported")

    if sensitive_flag:
        sensitive_hits.append("sensitive_flagged(--sensitive)")
        if "--sensitive" not in sensitive_labels:
            sensitive_labels.append("--sensitive")

    reasons = []
    for bucket in (force_reasons, sensitive_hits, undecidable, rework):
        for reason in bucket:
            add_reason(reasons, reason)

    if forced or sensitive_hits or undecidable or rework:
        tier = "R2"
    elif exec_lines == 0:
        tier = "R0"
    elif non_test_lines <= max_lines and non_test_files <= max_files and not risk_reasons:
        tier = "R1"
    else:
        tier = "R2"

    if tier == "R2":
        for reason in over_reasons:
            add_reason(reasons, reason)
        for reason in risk_reasons:
            add_reason(reasons, reason)

    reason_one = reasons[0] if reasons else "ok"
    result = {
        "tier": tier,
        "reason": reason_one,
        "reasons": reasons,
        "source": source,
        "ticket": ticket,
        "status": status,
        "rework": bool(rework),
        "risks": risks_state,
        "sensitive": sensitive_labels,
        "changed_files": changed_files,
        "test_files": test_files,
        "doc_files": doc_files,
        "exec_files": exec_files,
        "exec_lines": exec_lines,
        "non_test_files": non_test_files,
        "non_test_lines": non_test_lines,
        "max_lines": max_lines,
        "max_files": max_files,
        "thresholds": {"max_lines": max_lines, "max_files": max_files},
        "forced": forced,
    }

    if json_out:
        print(json.dumps(result, ensure_ascii=False, indent=2))
    else:
        lines = [
            "tier=" + result["tier"],
            "reason=" + reason_one,
            "reasons=" + ";".join(reasons),
            "source=" + source,
            "ticket=" + ticket,
            "status=" + status,
            "rework=" + ("true" if result["rework"] else "false"),
            "risks=" + risks_state,
            "sensitive=" + ",".join(sensitive_labels),
            "changed_files=" + str(changed_files),
            "test_files=" + str(test_files),
            "doc_files=" + str(doc_files),
            "exec_files=" + str(exec_files),
            "exec_lines=" + str(exec_lines),
            "non_test_files=" + str(non_test_files),
            "non_test_lines=" + str(non_test_lines),
            "max_lines=" + str(max_lines),
            "max_files=" + str(max_files),
            "forced=" + ("true" if forced else "false"),
        ]
        print("\n".join(lines))

def emit_error(exc):
    json_mode = len(sys.argv) > 3 and sys.argv[3] == "1"
    try:
        summary = " ".join(str(exc).split())[:200]
    except BaseException:
        summary = ""
    reason = "error(%s:%s)" % (type(exc).__name__, summary)
    if json_mode:
        print(json.dumps({"tier": "R2", "reason": reason, "reasons": [reason]},
                         ensure_ascii=False, indent=2))
    else:
        print("tier=R2")
        print("reason=" + reason)
        print("reasons=" + reason)


try:
    main()
except BaseException as exc:
    emit_error(exc)
PY
PY_RC=$?
py_ok=0
if [ "$PY_RC" -eq 0 ] && [ -s "$PY_OUT" ]; then
  if [ "$JSON_OUT" = "1" ]; then
    json_output_valid "$PY_OUT" && py_ok=1
  else
    text_output_valid "$PY_OUT" && py_ok=1
  fi
fi
if [ "$py_ok" -eq 1 ]; then
  cat "$PY_OUT"
else
  print_python_failed
fi
exit 0
