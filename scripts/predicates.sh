#!/usr/bin/env bash
# 共享 predicate 单一源（item 86）：状态机转移表、端口→目标、硬编码 scan/write 表、
# dev_wip / 并发上限语义。只定义函数，source 时无副作用。
#
# 消费方：
#   - scripts/ticket.sh               source，hardcoded_allowed_from / hardcoded_port_target 走本文件
#   - scripts/scan-claim-json.py     通过 `bash -c '. "$1"; predicate_hardcoded_json'` 读同一份表
#   - scripts/dev-precheck.sh        source，dev_wip / global_dev_wip 语义
#   - dev-butler/scripts/plan-gate.sh source，dev_wip 语义（0=此刻满员，in-progress=0 按默认容量放行）
#
# 分发：
#   - 运行时：sync-runtime.sh RUNTIME_TOOLS 安装到 ~/.orca/bin/predicates.sh
#   - 项目仓：scripts/predicates.sh 与 scripts/ticket.sh 一起复制到 <project>/scripts/
#     （register-project.sh / init-project.sh 安装；test-acceptance.sh 校验四份副本 sha256 一致，缺一失败）

# 旧字面量形式 status <state> 的合法来源（allowed_from）。
predicate_allowed_from() { # <target_status>
  case "$1" in
    ready-for-agent) printf 'needs-spec-rework needs-decision' ;;
    in-progress) printf 'changes-requested' ;;
    in-review) printf 'in-progress changes-requested' ;;
    review-approved) printf 'in-review' ;;
    ready-to-merge) printf 'review-approved' ;;
    changes-requested) printf 'in-review review-approved ready-to-merge' ;;
    needs-spec-rework) printf 'ready-for-agent in-progress in-review review-approved ready-to-merge' ;;
    needs-decision | hold) printf '*' ;;
    *) return 1 ;;
  esac
}

# 未配置项目的端口 → 目标状态（与 ticket.sh 的 hardcoded_port_target 同口径）。
predicate_port_target() { # <node> <port>
  case "$1:$2" in
    spec:pass) printf 'ready-for-agent' ;;
    dev:pass) printf 'in-review' ;;
    dev:fail) printf 'ready-for-agent' ;;
    dev:spec) printf 'needs-spec-rework' ;;
    review:pass) printf 'review-approved' ;;
    review:fail) printf 'changes-requested' ;;
    review:spec) printf 'needs-spec-rework' ;;
    qa:pass) printf 'ready-to-merge' ;;
    qa:fail) printf 'changes-requested' ;;
    qa:spec) printf 'needs-spec-rework' ;;
    merge:pass) printf 'done' ;;
    merge:fail) printf 'changes-requested' ;;
    merge:spec) printf 'needs-spec-rework' ;;
    *) return 1 ;;
  esac
}

# 硬编码 scan/write/working 表（scan-claim-json.py 的 write_round_snapshot 用）。
predicate_hardcoded_json() {
  cat <<'JSON'
{
  "spec": {"scan": ["needs-spec-rework"], "write": {"pass": "ready-for-agent"}},
  "dev": {
    "scan": ["ready-for-agent", "changes-requested"],
    "write": {"pass": "in-review", "fail": "ready-for-agent", "spec": "needs-spec-rework"},
    "working": "in-progress"
  },
  "review": {
    "scan": ["in-review"],
    "write": {"pass": "review-approved", "fail": "changes-requested", "spec": "needs-spec-rework"}
  },
  "qa": {
    "scan": ["review-approved"],
    "write": {"pass": "ready-to-merge", "fail": "changes-requested", "spec": "needs-spec-rework"}
  },
  "merge": {
    "scan": ["ready-to-merge"],
    "write": {"pass": "done", "fail": "changes-requested", "spec": "needs-spec-rework"}
  }
}
JSON
}

# 默认单项目并发容量（DEV_MAX_WORKERS，默认 2）。plan-gate 与 dev-precheck 共用。
predicate_default_dev_capacity() {
  case "${DEV_MAX_WORKERS:-2}" in
    '' | *[!0-9]*) echo 2 ;;
    *) echo "${DEV_MAX_WORKERS:-2}" ;;
  esac
}

# 有效 dev_wip：0 表示「此刻满员」，不是永久暂停；in-progress=0 时按默认容量放行
# （与 dev-precheck.sh a02da01 同口径）。真暂停用 override.md 的 hold。
# 非法/空 wip 按默认容量（与 dev-precheck 历史行为一致）。
predicate_effective_dev_wip() { # <raw_wip> <inprog> [default_capacity]
  local raw="$1" inprog="$2" def="${3:-}"
  [ -n "$def" ] || def="$(predicate_default_dev_capacity)"
  case "$raw" in
    '' | *[!0-9]*) echo "$def" ;;
    *)
      if [ "$raw" -eq 0 ] && [ "$inprog" -eq 0 ]; then echo "$def"; else echo "$raw"; fi
      ;;
  esac
}

# 返回 0 = 本项目 in-progress 已满（拦），1 = 未满（放行）。
predicate_dev_wip_blocks() { # <raw_wip> <inprog> [default_capacity]
  local eff
  case "$2" in '' | *[!0-9]*) return 1 ;; esac
  eff="$(predicate_effective_dev_wip "$1" "$2" "${3:-}")"
  [ "$2" -ge "$eff" ]
}

# override.md 的 global_dev_wip（缺省 3）。旧口径：只为尚未迁移的消费方保留，
# 新消费方改用 predicate_global_dev_cap（没写 = 不封顶）。
predicate_global_wip() { # <override_file>
  local n=""
  [ -f "${1:-}" ] && n="$(awk '$1 == "global_dev_wip" && $2 ~ /^[0-9]+$/ { print $2; exit }' "$1")"
  if [ -n "$n" ]; then echo "$n"; else echo 3; fi
}

# ---------------------------------------------------------------------------
# dev 并发单一源：override 每项目 dev_wip 解析、有效上限三元组、全局上限、
# 活跃 worker 按项目分桶、worker-list 降级标志。消费方只取结论、不各自判定。
# 被 $(...) 取值的函数 stdout 只打结果；诊断（如降级原因）走 stderr。

# override.md 的每项目 `dev_wip <slug> <n>`：同 slug 多行取最后一个合法值（0–999 整数）。
# 非法值（非 0–999 整数 / 缺字段）整行忽略，不影响其它行；0 = 硬暂停该项目派新工。
# 无该 slug（或文件缺失）→ 无输出、返回 1。
predicate_override_dev_wip() { # <override_file> <slug>
  local f="${1:-}" slug="${2:-}" v=""
  if [ -z "$slug" ] || [ ! -f "$f" ]; then return 1; fi
  v="$(awk -v s="$slug" '
    $1 == "dev_wip" && $2 == s && $3 ~ /^[0-9]+$/ && length($3) <= 3 { last = $3 + 0 }
    END { if (last != "") print last }' "$f" 2>/dev/null || true)"
  [ -n "$v" ] || return 1
  printf '%s\n' "$v"
}

# plan.md 表内本项目的 dev_wip（plan 有效时才有值）。
# plan 缺失 / 无 expires_epoch / 已过期 / 无本项目行 / 值非法 → 无输出、返回 1。
predicate_plan_dev_wip() { # <plan_file> <slug> [now_epoch]
  local plan="${1:-}" slug="${2:-}" now="${3:-}" exp wip
  if [ -z "$slug" ] || [ ! -f "$plan" ]; then return 1; fi
  exp="$(awk 'index($0, "# expires_epoch:") == 1 { v = substr($0, length("# expires_epoch:") + 1); gsub(/[^0-9]/, "", v); print v; exit }' "$plan" 2>/dev/null || true)"
  case "$exp" in '' | *[!0-9]*) return 1 ;; esac
  [ -n "$now" ] || now="$(date +%s)"
  case "$now" in '' | *[!0-9]*) return 1 ;; esac
  [ "$exp" -gt "$now" ] || return 1
  wip="$(awk -F'|' -v s="$slug" '
    /^\|/ {
      rank=$2; slug=$3; wip=$4
      gsub(/[ \t]/, "", rank); gsub(/[ \t]/, "", slug); gsub(/[ \t]/, "", wip)
      if (slug == s && rank ~ /^[0-9]+$/ && wip ~ /^[0-9]+$/ && length(wip) <= 3) { print wip + 0; exit }
    }' "$plan" 2>/dev/null || true)"
  case "$wip" in '' | *[!0-9]*) return 1 ;; esac
  [ "${#wip}" -le 3 ] || return 1
  printf '%s\n' "$wip"
}

# 有效上限三元组，TSV 一行：<cap>\t<source>\t<pause>。
#   override 有 dev_wip → cap 取 override；0 = 硬暂停（pause=yes）。
#   plan 有效且本项目值合法 → cap 取 plan（值 0 仍是软满员，由
#     predicate_effective_dev_wip 按「无活跃 worker 时放默认容量」解释）。
#   否则（plan 过期 / 无行 / 值非法 / 无 plan）→ 默认容量（DEV_MAX_WORKERS，缺省 2）。
predicate_resolve_dev_cap() { # <override_file> <plan_file> <slug> [now_epoch] [default_capacity]
  local ov="${1:-}" plan="${2:-}" slug="${3:-}" now="${4:-}" def="${5:-}" v
  [ -n "$def" ] || def="$(predicate_default_dev_capacity)"
  if v="$(predicate_override_dev_wip "$ov" "$slug")"; then
    if [ "$v" -eq 0 ]; then
      printf '%s\toverride\tyes\n' "$v"
    else
      printf '%s\toverride\tno\n' "$v"
    fi
    return 0
  fi
  if v="$(predicate_plan_dev_wip "$plan" "$slug" "$now")"; then
    printf '%s\tplan\tno\n' "$v"
    return 0
  fi
  printf '%s\tdefault\tno\n' "$def"
}

# 全局 dev 上限：只认 override.md 的 `global_dev_wip <n>`（同 slug 语义，多行取最后一行）。
# 没写 / 值非法 → unlimited（不封顶）；0 = 全局暂停派新工。
# plan 头部残留的 global_dev_wip 不参与判定。
predicate_global_dev_cap() { # <override_file>
  local f="${1:-}" v=""
  if [ -f "$f" ]; then
    v="$(awk '$1 == "global_dev_wip" && $2 ~ /^[0-9]+$/ && length($2) <= 3 { last = $2 + 0 }
      END { if (last != "") print last }' "$f" 2>/dev/null || true)"
  fi
  if [ -n "$v" ]; then printf '%s\n' "$v"; else printf 'unlimited\n'; fi
}

# 活跃 worker 按 workspace 路径的父目录名分桶（…/workspaces/<slug>/<票号>-<slug> → <slug>）。
# 输入：`orca orchestration worker-list --json` 的原始输出（文件或 stdin）。
# 输出 TSV：global <n> / unknown <n> / bucket <slug> <n>（按 slug 排序）；liveness=exited 不计。
# 快照读不到 / 不是合法 UTF-8 / 不是合法 JSON / 没有 workers 数组 → stdout 只输出
# `degraded`（原因走 stderr，N2），不猜数；调用方据此改用 predicate_inprogress_count 近似。
predicate_worker_buckets() { # [worker-list_json_file|-]
  local src="${1:--}"
  python3 -c '
import json, os, sys

src = sys.argv[1]

def fail(msg):
    print("degraded")
    sys.stderr.write(msg + "\n")
    raise SystemExit

try:
    if src == "-":
        raw = sys.stdin.buffer.read().decode("utf-8")
    else:
        with open(src, "rb") as fh:
            raw = fh.read().decode("utf-8")
except OSError:
    fail("读不到 worker 快照")
except UnicodeDecodeError:
    fail("worker 快照不是合法 UTF-8")

try:
    data = json.loads(raw)
    if not isinstance(data, dict):
        raise ValueError("top-level")
    body = data.get("result", data)
    workers = body.get("workers") if isinstance(body, dict) else None
    if not isinstance(workers, list):
        raise ValueError("workers")
except Exception:
    fail("worker-list 输出不是合法 JSON")

def out(*cols):
    print("\t".join(str(c) for c in cols))

buckets = {}
global_n = 0
unknown = 0
for w in workers:
    if not isinstance(w, dict):
        continue
    if w.get("liveness") == "exited":
        continue
    global_n += 1
    ws = str(w.get("workspace") or "")
    path = ws.split("::", 1)[-1].strip().rstrip("/")
    parent = os.path.basename(os.path.dirname(path)) if path else ""
    if not parent or parent in (".", ".."):
        unknown += 1
        continue
    buckets[parent] = buckets.get(parent, 0) + 1
out("global", global_n)
out("unknown", unknown)
for slug in sorted(buckets):
    out("bucket", slug, buckets[slug])
' "$src"
}

# 降级近似：项目 in-progress 票数（worker-list 不可用时替代活跃 worker 计数）。
predicate_inprogress_count() { # <project_path>
  local repo="${1:-}" n=0 f
  if [ -z "$repo" ] || [ ! -d "$repo" ]; then printf '0\n'; return 0; fi
  for f in "${repo}"/.scratch/*/issues/*.md; do
    [ -f "$f" ] || continue
    grep -qE '^\*\*Status:\*\*[[:space:]]*in-progress[[:space:]]*$' "$f" 2>/dev/null && n=$((n + 1))
  done
  printf '%s\n' "$n"
}
