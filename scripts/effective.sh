#!/usr/bin/env bash
# runtime-effective 读取器：判定项目「有无配置」，有配置就读 effective，无配置走硬编码。
#
# 这是 S3 的唯一失败分类点（ADR-0003）：探测为是之后任何读取失败都 fail-closed，
# 探测为否就走今天的硬编码，探测本身失败先做一次有界 fetch 重探、仍失败才 fail-closed。
# 永远不读旧 effective、不缓存、不回落到内置默认图。
#
# 用法：
#   effective.sh resolve --project <dir> [--node <id>]
#   effective.sh -h | --help
#
# 成功时 stdout 输出一份 JSON（退出码 0；可被 `jq` 或脚本直接解析）：
#   {
#     "source":        "effective" | "hardcoded",
#     "source_hash":   "sha256:..." | null,      # 仅 effective
#     "default_branch": "main",                  # 注册表 default_branch 优先，其次 git origin/HEAD/ls-remote
#     "ref":           "origin/main",
#     "ref_commit":    "<sha>",                  # 该 ref 的 commit
#     "read_at":       "2026-12-13T07:40:24Z",   # 读取时间（UTC）
#     "node": { "id", "enabled", "mode", "scan", "write" } | null,   # 传 --node 时
#     "nodes": { ... } | null                     # 仅 effective，完整节点表
#   }
#
# 失败时不在 stdout 输出空值，而是在 stderr 打一行原因 + 一行 `error=<code>`，退出码 1。
# 用法错误退出码 2。明确退出码：0 成功；1 fail-closed；2 用法错误。
#
# 接缝（被 source 时；03/04 照这张表消费）：
#   effective_has_config <project-root>   只探测、不读 effective、不校验 effective_version、不调 CLI
#     0  已配置：origin/<default> ref 存在且其上有 pipeline.yaml
#     3  未配置：ref 存在但没有 pipeline.yaml（0 次 CLI 调用、上层走硬编码）
#     1  探测失败：无仓库 / 无 origin / 默认分支无法派生 / ref 不存在且一次有界 fetch
#        重探后仍不存在 / git 不可用等 —— 上层 fail-closed
#     70 / 71 保留给 ticket.sh 的 wrapper（source 失败 / 缺命令）；读取器自己不返回这两个码。
#   被 source 时：不跑 main、不解析参数、不输出、不退出，且不改调用方的 shell 选项（含 errexit）。
#   调用方应把非 0 退出码当数据读取（放在 `|| rc=$?` 或 `if` 里），别让 `set -e` 直接终止。
#
# 环境变量（主要给测试用）：
#   PIPELINE_LAUNCHER                 CLI 启动器，默认 ~/.orca/bin/pipeline
#   EFFECTIVE_STATE_DIR               fetch.stamp / fetch.lock 所在目录，
#                                     默认 ~/.orca/runtime/<项目目录名>
#   EFFECTIVE_FETCH_DEBOUNCE_SECONDS  按项目 fetch 去抖，默认 60
#   EFFECTIVE_FETCH_TIMEOUT_SECONDS   git fetch 超时秒数，默认 10
#   EFFECTIVE_FETCH_LOCK_TTL_SECONDS  fetch 锁回收 TTL 秒数，默认 60
#   EFFECTIVE_CLI_TIMEOUT_SECONDS     pipeline show --json 超时秒数，默认 30
#   EFFECTIVE_NOW                     覆盖「当前时间」（epoch 秒），仅测试用
#
# 依赖：bash、git、node（effective 路径上 CLI 本身也依赖 node，故成功调用 CLI 后 node 必在 PATH）。
# macOS 没有 `timeout`，所有超时用后台 + 轮询 kill 的可移植写法。

# 只在直接执行时启用严格模式；被 source 时保持调用方的 shell 选项不变。
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  set -euo pipefail
fi
_EFFECTIVE_SELF="${BASH_SOURCE[0]}"

PROJECT=""
NODE=""
PROBE_STATE=""
PROBE_BRANCH=""
PROBE_FIRST=""
REPO=""
CANONICAL_NODES="spec dev review qa merge"

FETCH_TIMEOUT="${EFFECTIVE_FETCH_TIMEOUT_SECONDS:-10}"
FETCH_DEBOUNCE="${EFFECTIVE_FETCH_DEBOUNCE_SECONDS:-60}"
FETCH_LOCK_TTL="${EFFECTIVE_FETCH_LOCK_TTL_SECONDS:-60}"
CLI_TIMEOUT="${EFFECTIVE_CLI_TIMEOUT_SECONDS:-30}"
LAUNCHER="${PIPELINE_LAUNCHER:-$HOME/.orca/bin/pipeline}"

TMP_DIR=""
cleanup() { if [ -n "$TMP_DIR" ]; then rm -rf "$TMP_DIR"; fi; return 0; }
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  trap cleanup EXIT
fi

show_help() {
  awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$_EFFECTIVE_SELF"
}

usage() { show_help; exit 2; }

die_usage() { printf 'effective.sh: %s\n' "$1" >&2; exit 2; }

# fail-closed：有明确退出码（1），stderr 一行原因 + 一行机器可读的 error code。
fail() {
  local msg="$1" code="${2:-read-failed}"
  printf 'effective.sh: %s\n' "$msg" >&2
  printf 'error=%s\n' "$code" >&2
  exit 1
}

effective_now() { printf '%s\n' "${EFFECTIVE_NOW:-$(date +%s)}"; }
iso_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# 可移植超时：后台启动、按 100ms 轮询，超时则 TERM（再 KILL）。返回 124 表示超时。
run_with_timeout() {
  local seconds="$1"; shift
  local ticks=$(( seconds * 10 ))
  "$@" &
  local pid=$! waited=0 i
  while kill -0 "$pid" 2>/dev/null; do
    if [ "$waited" -ge "$ticks" ]; then
      kill -TERM "$pid" 2>/dev/null || true
      i=0
      while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 20 ]; do sleep 0.05; i=$((i + 1)); done
      kill -KILL "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
      return 124
    fi
    sleep 0.1
    waited=$((waited + 1))
  done
  wait "$pid"
}

# 读项目注册表 default_branch（按真实路径匹配；注册表不存在/未登记返回空）。
registry_default_branch() { # <repo>
  local want="${1:-}" registry="${ORCA_BOT_PROJECTS:-$HOME/.orca/bot-projects.md}"
  [ -n "$want" ] && [ -f "$registry" ] || return 0
  want="$(cd "$want" 2>/dev/null && pwd -P || printf '%s' "$want")"
  local path br real_path
  while IFS=$'\t' read -r path br; do
    [ -n "$path" ] || continue
    real_path="$(cd "$path" 2>/dev/null && pwd -P || printf '%s' "$path")"
    if [ "$real_path" = "$want" ]; then
      [ -n "$br" ] && printf '%s' "$br"
      return 0
    fi
  done < <(awk -F'|' '
    /^## / { inproj = ($0 ~ /^## 项目/) ; next }
    inproj && /^\|/ {
      p=$3; b=$5; gsub(/^ +| +$/, "", p); gsub(/^ +| +$/, "", b);
      if (p != "" && p !~ /^---/) print p "\t" b
    }' "$registry" 2>/dev/null)
  return 0
}

# 默认分支：注册表 default_branch（权威）> 本地 origin/HEAD > ls-remote --symref origin HEAD。
derive_branch() {
  local repo="$1" name
  if name="$(registry_default_branch "$repo")" && [ -n "$name" ]; then
    printf '%s\n' "$name"
    return 0
  fi
  if name="$(git -C "$repo" symbolic-ref --quiet refs/remotes/origin/HEAD 2>/dev/null)" && [ -n "$name" ]; then
    printf '%s\n' "${name#refs/remotes/origin/}"
    return 0
  fi
  local out branch
  if out="$(run_with_timeout "$FETCH_TIMEOUT" git -C "$repo" ls-remote --symref origin HEAD 2>/dev/null)"; then
    branch="$(printf '%s\n' "$out" | sed -n 's#^ref:[[:space:]]*refs/heads/\([^[:space:]]*\).*#\1#p' | head -n1)"
    if [ -n "$branch" ]; then
      printf '%s\n' "$branch"
      return 0
    fi
  fi
  return 1
}

# 离线探测三态。设置 PROBE_STATE / PROBE_BRANCH / REPO。
#   configured | notconfigured | missingref | norepo | noorigin | nodefault
probe_once() {
  local project="$1" prefix cfg_path
  PROBE_STATE=""
  PROBE_BRANCH=""
  REPO=""
  if ! git -C "$project" rev-parse --git-dir >/dev/null 2>&1; then
    PROBE_STATE=norepo
    return 0
  fi
  REPO="$(git -C "$project" rev-parse --show-toplevel 2>/dev/null || printf '%s' "$project")"
  if ! git -C "$REPO" remote get-url origin >/dev/null 2>&1; then
    PROBE_STATE=noorigin
    return 0
  fi
  if ! PROBE_BRANCH="$(derive_branch "$REPO")"; then
    PROBE_STATE=nodefault
    return 0
  fi
  if ! git -C "$REPO" rev-parse --verify --quiet "refs/remotes/origin/$PROBE_BRANCH" >/dev/null 2>&1; then
    PROBE_STATE=missingref
    return 0
  fi
  # 配置路径按项目相对仓库根的目录算，和 CLI 读 ref 的口径一致（S3 项目根 == 仓库根）。
  prefix="$(git -C "$project" rev-parse --show-prefix 2>/dev/null || true)"
  cfg_path="${prefix}pipeline.yaml"
  if git -C "$REPO" cat-file -e "refs/remotes/origin/$PROBE_BRANCH:$cfg_path" 2>/dev/null; then
    PROBE_STATE=configured
  else
    PROBE_STATE=notconfigured
  fi
}

# 探测失败时的唯一一次有界 fetch 重探（不做无界重试）。失败被忽略，交给重探定状态。
recover_fetch() {
  local repo="$1" branch="${2:-}"
  if [ -n "$branch" ]; then
    run_with_timeout "$FETCH_TIMEOUT" git -C "$repo" fetch --quiet origin "$branch" >/dev/null 2>&1 || true
  else
    run_with_timeout "$FETCH_TIMEOUT" git -C "$repo" fetch --quiet origin >/dev/null 2>&1 || true
  fi
}

# 探测有无配置，探测失败时做唯一一次有界 fetch 重探；resolve 与 effective_has_config 共用此路径。
# 设置 PROBE_STATE / PROBE_BRANCH / REPO；PROBE_FIRST 记录首次探测状态供报错。
probe_project() {
  local project="$1"
  probe_once "$project"
  PROBE_FIRST="$PROBE_STATE"
  case "$PROBE_STATE" in
    configured | notconfigured) return 0 ;;
  esac
  recover_fetch "$project" "$PROBE_BRANCH"
  probe_once "$project"
  return 0
}

# 接缝：只探测有无配置，不读 effective、不校验版本、不调 CLI。
# 0 = 已配置；3 = 未配置；1 = 探测失败（上层 fail-closed）。
effective_has_config() {
  local project="${1:-}"
  if [ -z "$project" ] || [ ! -d "$project" ]; then
    return 1
  fi
  probe_project "$project"
  case "$PROBE_STATE" in
    configured) return 0 ;;
    notconfigured) return 3 ;;
    *) return 1 ;;
  esac
}

# 有配置路径的新鲜度 fetch：60 秒去抖 + 带 TTL 的 mkdir 锁。
# 抢不到锁 → 读现有 ref、不阻塞；持锁者崩溃 → TTL 后回收。
# fetch 失败 / 超时 → fail-closed（不读旧 effective）。
freshness_fetch() {
  local repo="$1" branch="$2"
  local state_dir="${EFFECTIVE_STATE_DIR:-$HOME/.orca/runtime/$(basename "$repo")}"
  local lock="$state_dir/fetch.lock" stamp="$state_dir/fetch.stamp"
  local now last age started rc=0
  mkdir -p "$state_dir"

  now="$(effective_now)"

  if [ -f "$stamp" ]; then
    last="$(cat "$stamp" 2>/dev/null || printf '0')"
    case "$last" in ''|*[!0-9]*) last=0 ;; esac
    if [ $((now - last)) -lt "$FETCH_DEBOUNCE" ]; then
      return 0
    fi
  fi

  if ! mkdir "$lock" 2>/dev/null; then
    started=""
    [ -f "$lock/started" ] && started="$(cat "$lock/started" 2>/dev/null || true)"
    case "$started" in ''|*[!0-9]*) age="$FETCH_LOCK_TTL" ;; *) age=$((now - started)) ;; esac
    if [ "$age" -lt "$FETCH_LOCK_TTL" ]; then
      # 别人正在 fetch：读现有 ref、不阻塞。
      return 0
    fi
    # 持锁者崩溃留下的锁：mv 只有一个赢家，回收后重抢一次。
    if mv "$lock" "$lock.stale.$$" 2>/dev/null; then
      rm -rf "$lock.stale.$$"
    fi
    if ! mkdir "$lock" 2>/dev/null; then
      return 0
    fi
  fi

  printf '%s\n' "$now" > "$lock/started"

  # 抢到锁后再看一次去抖：等待期间可能已被别人 fetch 过。
  if [ -f "$stamp" ]; then
    last="$(cat "$stamp" 2>/dev/null || printf '0')"
    case "$last" in ''|*[!0-9]*) last=0 ;; esac
    if [ $((now - last)) -lt "$FETCH_DEBOUNCE" ]; then
      rm -rf "$lock"
      return 0
    fi
  fi

  # 记录本次尝试起点（失败也去抖，避免每 tick 打远端）。
  printf '%s\n' "$now" > "$stamp"

  if run_with_timeout "$FETCH_TIMEOUT" git -C "$repo" fetch --quiet origin "$branch" >/dev/null 2>&1; then
    rc=0
  else
    rc=$?
  fi
  rm -rf "$lock"

  if [ "$rc" -eq 124 ]; then
    fail "git fetch origin $branch 超时（${FETCH_TIMEOUT}s）" fetch-timeout
  fi
  if [ "$rc" -ne 0 ]; then
    fail "git fetch origin $branch 失败（rc=${rc}）" fetch-failed
  fi
}

# 无配置：0 次 CLI 调用、不 fetch、不查启动器，输出 hardcoded（不把内置默认图当 fallback）。
emit_hardcoded() {
  local repo="$1" branch="$2" commit read_at
  commit="$(git -C "$repo" rev-parse --verify --quiet "refs/remotes/origin/$branch" 2>/dev/null || true)"
  read_at="$(iso_now)"
  printf '{\n'
  printf '  "source": "hardcoded",\n'
  printf '  "source_hash": null,\n'
  printf '  "default_branch": "%s",\n' "$branch"
  printf '  "ref": "origin/%s",\n' "$branch"
  printf '  "ref_commit": "%s",\n' "$commit"
  printf '  "read_at": "%s",\n' "$read_at"
  printf '  "node": null,\n'
  printf '  "nodes": null\n'
  printf '}\n'
}

# 有配置路径：启动器检查 → 新鲜度 fetch → pipeline show --json → 校验 effective_version。
configured_read() {
  local repo="$1" branch="$2" commit json_file err_file rc=0
  local node_arg="$NODE"

  [ -x "$LAUNCHER" ] || fail "启动器缺失或不可执行：$LAUNCHER" launcher-missing

  freshness_fetch "$repo" "$branch"

  commit="$(git -C "$repo" rev-parse --verify --quiet "refs/remotes/origin/$branch" 2>/dev/null || true)"
  [ -n "$commit" ] || fail "无法解析 ref commit：origin/$branch" ref-commit-missing

  mkdir -p "$TMP_DIR"
  json_file="$TMP_DIR/effective.json"
  err_file="$TMP_DIR/effective.err"

  if run_with_timeout "$CLI_TIMEOUT" "$LAUNCHER" show --json --project "$PROJECT" --ref "origin/$branch" >"$json_file" 2>"$err_file"; then
    rc=0
  else
    rc=$?
  fi
  if [ "$rc" -eq 124 ]; then
    fail "pipeline show --json 超时（${CLI_TIMEOUT}s）" cli-timeout
  fi
  if [ "$rc" -ne 0 ]; then
    fail "pipeline show --json 退出 ${rc}：$(tr '\n' ' ' < "$err_file" | sed 's/  */ /g')" cli-failed
  fi

  # 校验并整形；node 退出码映射到明确的 fail-closed 原因。
  local out nrc=0
  out="$(node - "$json_file" "$node_arg" "$branch" "origin/$branch" "$commit" "$(iso_now)" <<'NODE'
const fs = require('fs')
const [file, nodeId, branch, ref, commit, readAt] = process.argv.slice(2)
let doc
try { doc = JSON.parse(fs.readFileSync(file, 'utf8')) } catch (e) { process.exit(10) }
if (!doc || typeof doc !== 'object' || Array.isArray(doc)) process.exit(10)
if (doc.effective_version !== 1) process.exit(11)
if (typeof doc.source_hash !== 'string' || doc.source_hash.length === 0) process.exit(12)
if (!doc.nodes || typeof doc.nodes !== 'object' || Array.isArray(doc.nodes)) process.exit(13)
let node = null
if (nodeId) {
  const n = doc.nodes[nodeId]
  if (!n || typeof n !== 'object' || Array.isArray(n)) process.exit(14)
  node = {
    id: nodeId,
    enabled: n.enabled === true,
    mode: n.mode,
    scan: Array.isArray(n.scan) ? n.scan : [],
    write: (n.write && typeof n.write === 'object' && !Array.isArray(n.write)) ? n.write : {}
  }
}
const out = {
  source: 'effective',
  source_hash: doc.source_hash,
  default_branch: branch,
  ref,
  ref_commit: commit,
  read_at: readAt,
  node,
  nodes: doc.nodes
}
process.stdout.write(JSON.stringify(out, null, 2) + '\n')
NODE
)" || nrc=$?

  case "$nrc" in
    0) printf '%s\n' "$out" ;;
    10) fail "pipeline show --json 输出不是合法 JSON" invalid-json ;;
    11) fail "effective_version 不受支持（只支持 1）" unsupported-effective-version ;;
    12|13) fail "effective 文档缺少 source_hash 或 nodes" invalid-effective ;;
    14) fail "effective 里没有节点 '$NODE'" node-not-found ;;
    *) fail "effective 解析失败（node rc=${nrc}）" invalid-json ;;
  esac
}

main() {
  local arg
  [ $# -ge 1 ] || usage
  case "$1" in
    -h|--help) show_help; exit 0 ;;
    resolve) shift ;;
    *) die_usage "未知子命令：$1（只支持 resolve）" ;;
  esac

  while [ $# -gt 0 ]; do
    arg="$1"
    case "$arg" in
      --project)
        [ $# -ge 2 ] || die_usage "--project 缺少参数"
        PROJECT="$2"; shift 2 ;;
      --node)
        [ $# -ge 2 ] || die_usage "--node 缺少参数"
        NODE="$2"; shift 2 ;;
      -h|--help) show_help; exit 0 ;;
      *) die_usage "未知参数：$arg" ;;
    esac
  done

  [ -n "$PROJECT" ] || die_usage "缺少 --project <dir>"
  [ -d "$PROJECT" ] || die_usage "项目目录不存在：$PROJECT"

  if [ -n "$NODE" ]; then
    case " $CANONICAL_NODES " in
      *" $NODE "*) ;;
      *) fail "节点 id 不在 canonical 集合（spec/dev/review/qa/merge）：$NODE" node-not-canonical ;;
    esac
  fi

  TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/effective.XXXXXX")"

  probe_project "$PROJECT"
  case "$PROBE_STATE" in
    configured)
      configured_read "$REPO" "$PROBE_BRANCH"
      ;;
    notconfigured)
      emit_hardcoded "$REPO" "$PROBE_BRANCH"
      ;;
    *)
      fail "探测失败（${PROBE_FIRST}；有界 fetch 重探后仍为 ${PROBE_STATE}）" "probe-${PROBE_STATE}"
      ;;
  esac
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
fi
