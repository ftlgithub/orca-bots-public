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

# override.md 的 global_dev_wip（缺省 3）。
predicate_global_wip() { # <override_file>
  local n=""
  [ -f "${1:-}" ] && n="$(awk '$1 == "global_dev_wip" && $2 ~ /^[0-9]+$/ { print $2; exit }' "$1")"
  if [ -n "$n" ]; then echo "$n"; else echo 3; fi
}
