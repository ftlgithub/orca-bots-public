#!/usr/bin/env bash
# ticket-brief.sh <ticket-id> --repo-path <dir> [--for review|qa] [--tests <cmd>] [--json]
#
# 把评审 / 验收阶段要「机械采集」的材料一次摆好：票面字段、验收清单、交接尾段、
# MR 元数据 / 改动文件 / 检查状态 / 未解决线程，以及（可选）在 MR head 的独立
# worktree 上跑一次测试的结论。判断仍然留给 Bot，脚本只负责取证。
#
# provider：远程是 github.com 走 gh；GitLab（URL 带 merge_requests 或 `!7` 写法）走 glab。
#
# 身份自动建立（item 91）：review/qa 会话首个动作常是 ticket-brief；非 PREFIRE 且带
# $ORCA_AGENT_SESSION_ID 时，若当前轮无主锁覆盖本票，会自动把 session 写进锁（调用 scan-claim.sh
# identify，失败/无锁静默跳过，不影响取证输出与退出码）。
#
# 退出码：0 全部取到（含测试通过或未跑）/ 1 有源失败或测试失败 / 2 用法或环境问题
#
# 例：
#   ticket-brief.sh board/10 --repo-path /path/to/repo --for review
#   ticket-brief.sh 01 --repo-path /path/to/other-repo --for qa --tests 'npm test'
set -uo pipefail

usage() { sed -n '2,18p' "$0" | sed 's/^# \{0,1\}//'; }

TICKET="${1:-}"
[ -n "$TICKET" ] || { usage >&2; exit 2; }
shift || true

REPO=""
FOCUS="review"
TESTS=""
JSON_OUT=0
while [ $# -gt 0 ]; do
  case "$1" in
    --repo-path) REPO="${2:-}"; shift ;;
    --for) FOCUS="${2:-}"; shift ;;
    --tests) TESTS="${2:-}"; shift ;;
    --json) JSON_OUT=1 ;;
    -h | --help) usage; exit 0 ;;
    *) echo "未知参数：$1" >&2; exit 2 ;;
  esac
  shift
done

case "$FOCUS" in review | qa) ;; *) echo "--for 只认 review|qa" >&2; exit 2 ;; esac
[ -n "$REPO" ] || { echo "需要 --repo-path <项目目录>" >&2; exit 2; }
REPO="$(cd "$REPO" 2>/dev/null && git rev-parse --show-toplevel 2>/dev/null)" || {
  echo "不是 git 仓库：${REPO:-<空>}" >&2
  exit 2
}

SLUG="${TICKET%%/*}"
NUM="${TICKET##*/}"
[ "$SLUG" = "$NUM" ] && SLUG=""

FILE=""
for f in "$REPO"/.scratch/*/issues/"$NUM"*.md; do
  [ -f "$f" ] || continue
  if [ -n "$SLUG" ]; then
    case "$f" in *"/$SLUG/issues/"*) FILE="$f"; break ;; esac
  else
    FILE="$f"
    break
  fi
done
[ -n "$FILE" ] || { echo "找不到票：${TICKET}（$REPO/.scratch/*/issues/）" >&2; exit 2; }

# item 91：继承锁首个动作为 ticket-brief 时自动建立身份（只写当前轮无主锁；PREFIRE/无 session 不写）。
auto_identity_from_brief() {
  local sc="" candidate
  [ -n "${ORCA_AGENT_SESSION_ID:-}" ] || return 0
  [ "${SCAN_CLAIM_PREFIRE:-0}" != 1 ] || return 0
  sc="${SCAN_CLAIM_BIN:-}"
  if [ -z "$sc" ]; then
    for candidate in "$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd -P)/scan-claim.sh" "${ORCA_BIN_DIR:-$HOME/.orca/bin}/scan-claim.sh"; do
      if [ -f "$candidate" ]; then sc="$candidate"; break; fi
    done
  fi
  [ -n "$sc" ] && [ -f "$sc" ] || return 0
  bash --noprofile --norc "$sc" identify "$FOCUS" "$REPO" --ticket "$FILE" >/dev/null 2>&1 || true
  return 0
}
auto_identity_from_brief

field() { grep -m1 "^\*\*$1:\*\*" "$FILE" 2>/dev/null | sed "s/^\*\*$1:\*\* *//"; }
section() {
  awk -v title="$1" '$0 ~ "^## " title { f=1; next } /^## / { f=0 } f' "$FILE"
}

STATUS="$(field Status)"
MR="$(field MR)"
SURFACE="$(field Surface)"
MODULE="$(field 模块)"
QA_LEVEL="$(section 交接 | grep -m1 '^- QA:' | sed 's/^- QA: *//')"

mr_provider() {
  case "$MR" in
    *'merge_requests/'* | *'!'[0-9]*) echo gitlab ;;
    *'pull/'* | *'#'[0-9]*) echo github ;;
    *)
      case "$(git -C "$REPO" remote get-url origin 2>/dev/null)" in
        *github.com*) echo github ;;
        *) echo none ;;
      esac
      ;;
  esac
}
MR_NO="$(printf '%s' "$MR" | sed -n 's/.*[!#/]\([0-9][0-9]*\).*/\1/p' | tail -1)"
PROVIDER="$(mr_provider)"

# GitLab：glab 的登录配置未必在默认 ~/.config/glab-cli。本机自建实例的凭据在
# macOS Application Support 下；merge 脚本已经这样做，这里不设会 404。
if [ "$PROVIDER" = gitlab ] && [ -z "${GLAB_CONFIG_DIR:-}" ]; then
  for _glab_dir in "$HOME/Library/Application Support/glab-cli" "${XDG_CONFIG_HOME:-$HOME/.config}/glab-cli"; do
    [ -f "$_glab_dir/config.yml" ] || continue
    export GLAB_CONFIG_DIR="$_glab_dir"
    break
  done
  unset _glab_dir
fi

FAIL=0
emit() { [ "$JSON_OUT" -eq 1 ] || printf '%s\n' "$*"; }

emit "# 票 $SLUG/$NUM"
emit "status=$STATUS${SURFACE:+ surface=$SURFACE}${MODULE:+ 模块=$MODULE}${QA_LEVEL:+ QA=$QA_LEVEL}"
emit "MR=$MR"
emit ""

CHECKBOX="$(grep -E '^- \[[ x]\]' "$FILE" || true)"
ACCEPT_SECTION="$(section 验收 | sed '/^$/d')"
if [ -n "$CHECKBOX" ]; then ACCEPT="$CHECKBOX"; else ACCEPT="$ACCEPT_SECTION"; fi
ACC_TOTAL="$(printf '%s' "$ACCEPT" | grep -c '^- \[' || true)"
ACC_DONE="$(printf '%s' "$ACCEPT" | grep -ci '^- \[x\]' || true)"
DIGEST="$(section 'Review Digest')"
HANDOFF="$(section 交接 | sed '/^$/d' | tail -15)"

if [ "$FOCUS" = qa ]; then
  emit "## 验收标准（$ACC_DONE/$ACC_TOTAL 已勾）"
  emit "$ACCEPT"
  emit ""
  if [ -n "$DIGEST" ]; then
    emit "## Review Digest"
    emit "$DIGEST"
    emit ""
  fi
else
  emit "## 交接（尾 15 行）"
  emit "$HANDOFF"
  emit ""
fi

PR_SUMMARY=""
PR_FILES=""
CHECK_ROWS=""
CHECKS=""
THREADS="unknown"
RAW_MR="{}"

collect_github() {
  local remote owner_repo json
  remote="$(git -C "$REPO" remote get-url origin 2>/dev/null)"
  owner_repo="$(printf '%s' "$remote" | sed -n 's#.*github\.com[:/]\([^/]*/[^/]*\)\.git$#\1#p; s#.*github\.com[:/]\([^/]*/[^/]*\)$#\1#p')"
  [ -n "$owner_repo" ] || { emit "拿不到 GitHub owner/repo（remote=${remote}）"; return 1; }

  json="$(gh pr view "$MR_NO" -R "$owner_repo" --json number,title,state,isDraft,mergeable,mergeStateStatus,reviewDecision,baseRefName,headRefName,headRefOid,additions,deletions,changedFiles,files,statusCheckRollup,url 2>&1)"
  printf '%s' "$json" | jq -e . >/dev/null 2>&1 || {
    emit "gh pr view 失败：$(printf '%s' "$json" | head -3)"
    return 1
  }
  RAW_MR="$json"
  CHECKS="$(printf '%s' "$json" | jq -r '[.statusCheckRollup[]?] | group_by(.conclusion // .state // "PENDING") | map("\(.[0].conclusion // .[0].state // "PENDING")=\(length)") | join(" ")')"
  THREADS="$(gh api graphql -f query='
query($o:String!,$r:String!,$n:Int!){
  repository(owner:$o,name:$r){ pullRequest(number:$n){ reviewThreads(first:100){ nodes { isResolved } } } }
}' -F o="${owner_repo%%/*}" -F r="${owner_repo##*/}" -F n="$MR_NO" \
    --jq '[.data.repository.pullRequest.reviewThreads.nodes[] | select(.isResolved == false)] | length' 2>/dev/null)" || THREADS="unknown"
  [ -n "$THREADS" ] || THREADS="unknown"

  PR_SUMMARY="$(printf '%s' "$json" | jq -r '"state=\(.state) draft=\(.isDraft) mergeable=\(.mergeable // "?") mergeState=\(.mergeStateStatus // "?") review=\(.reviewDecision // "-")", "base=\(.baseRefName) <- \(.headRefName) head=\(.headRefOid[0:7])", "+\(.additions) -\(.deletions) · \(.changedFiles) files"')"
  PR_FILES="$(printf '%s' "$json" | jq -r '"### 改动文件（\(.changedFiles)）", (.files[] | " \(.path)  +\(.additions) -\(.deletions)")')"
  CHECK_ROWS="$(printf '%s' "$json" | jq -r '.statusCheckRollup[]? | " \(.conclusion // .state // "PENDING")  \(.name // .context // "-")"')"
}

collect_gitlab() {
  local remote path enc json base head base_ref base_sha head_sha numstat add del nf disc pipe pipe_id jobs
  remote="$(git -C "$REPO" remote get-url origin 2>/dev/null)"
  path="$(printf '%s' "$remote" | sed -n 's#.*[:/]\([^/]*/[^/]*\)\.git$#\1#p; s#.*[:/]\([^/]*/[^/]*\)$#\1#p')"
  [ -n "$path" ] || { emit "拿不到 GitLab 项目路径（remote=${remote}）"; return 1; }
  enc="${path//\//%2F}"

  json="$(cd "$REPO" && glab api "projects/${enc}/merge_requests/${MR_NO}" 2>&1)"
  printf '%s' "$json" | jq -e . >/dev/null 2>&1 || {
    emit "glab api 失败：$(printf '%s' "$json" | head -3)"
    return 1
  }
  RAW_MR="$json"
  base="$(printf '%s' "$json" | jq -r '.target_branch // "main"')"
  head="$(printf '%s' "$json" | jq -r '.sha // ""')"

  base_ref="origin/$base"
  git -C "$REPO" rev-parse --verify -q "$base_ref" >/dev/null || base_ref="$base"
  base_sha="$(printf '%s' "$json" | jq -r '.diff_refs.base_sha // ""')"
  head_sha="$(printf '%s' "$json" | jq -r '.diff_refs.head_sha // .sha // ""')"
  # 已合并的 MR 不能拿 origin/<base> 当基准：head 已经在 base 历史里，三点 diff 会是空的。
  # GitLab 给了 diff_refs 的 base_sha/head_sha，就按这两个提交直接比。
  numstat=""
  if [ -n "$base_sha" ] && [ -n "$head_sha" ] &&
    git -C "$REPO" fetch -q origin "$base_sha" "$head_sha" 2>/dev/null; then
    numstat="$(git -C "$REPO" diff --numstat "$base_sha" "$head_sha" 2>/dev/null)"
  fi
  if [ -z "$numstat" ] && git -C "$REPO" fetch -q origin "merge-requests/$MR_NO/head" 2>/dev/null; then
    numstat="$(git -C "$REPO" diff --numstat "$base_ref...FETCH_HEAD" 2>/dev/null)"
  fi
  add="$(printf '%s\n' "$numstat" | awk -F'\t' '$1 ~ /^[0-9]+$/ {s+=$1} END {print s+0}')"
  del="$(printf '%s\n' "$numstat" | awk -F'\t' '$2 ~ /^[0-9]+$/ {s+=$2} END {print s+0}')"
  nf="$(printf '%s\n' "$numstat" | awk -F'\t' 'NF>=3 {n++} END {print n+0}')"

  disc="$(cd "$REPO" && glab api "projects/${enc}/merge_requests/${MR_NO}/discussions" 2>/dev/null |
    jq '[.[] | select(.notes[0].resolvable == true and (.notes[0].resolved | not))] | length' 2>/dev/null)" || disc="unknown"
  pipe="$(cd "$REPO" && glab api "projects/${enc}/merge_requests/${MR_NO}/pipelines" 2>/dev/null |
    jq -r '.[0] | if . == null then "none" else "\(.status) \(.id)" end' 2>/dev/null)"
  [ -n "$pipe" ] || pipe="unknown"

  THREADS="${disc:-unknown}"
  CHECKS="pipeline=${pipe%% *}"
  PR_SUMMARY="state=$(printf '%s' "$json" | jq -r '.state') draft=$(printf '%s' "$json" | jq -r '.draft') merge=$(printf '%s' "$json" | jq -r '.merge_status // .detailed_merge_status // "?"') conflicts=$(printf '%s' "$json" | jq -r '.has_conflicts // "?"') pipeline=${pipe%% *}
base=$base <- $(printf '%s' "$json" | jq -r '.source_branch') head=${head:0:7}
+$add -$del · $nf files"
  PR_FILES="### 改动文件（${nf}）
$(printf '%s\n' "$numstat" | awk -F'\t' 'NF>=3 {printf " %s  +%s -%s\n", $3, $1, $2}')"

  if [ "$pipe" != "none" ] && [ "$pipe" != "unknown" ]; then
    pipe_id="${pipe##* }"
    jobs="$(cd "$REPO" && glab api "projects/${enc}/pipelines/${pipe_id}/jobs?scope[]=failed" 2>/dev/null | jq -r '.[].name' 2>/dev/null)"
    [ -n "$jobs" ] && CHECK_ROWS="失败作业：$(printf '%s' "$jobs" | tr '\n' ' ')"
  fi
  [ -n "$numstat" ] || { emit "（取不到 MR 的 diff：base_sha/head_sha 与 merge-requests/$MR_NO/head 都取不到）"; return 1; }
}

case "$PROVIDER" in
  github)
    collect_github || FAIL=1
    emit "## PR #$MR_NO"
    ;;
  gitlab)
    collect_gitlab || FAIL=1
    emit "## MR !${MR_NO}（GitLab）"
    ;;
  *)
    emit "## MR"
    emit "票面没有可解析的 MR；先补 **MR:** 行。"
    exit 1
    ;;
esac

if [ -n "$PR_SUMMARY" ]; then
  emit "$PR_SUMMARY"
  emit ""
  emit "$PR_FILES"
  emit "checks: $CHECKS"
  emit "未解决 review 线程: $THREADS"
  if [ "$FOCUS" = review ] && [ -n "$CHECK_ROWS" ]; then
    emit "### 检查明细"
    emit "$CHECK_ROWS"
  fi
fi

TESTS_RC="skipped"
TESTS_LOG=""
if [ -n "$TESTS" ]; then
  WT="$(mktemp -d "${TMPDIR:-/tmp}/ticket-brief.XXXXXX")"
  rmdir "$WT" 2>/dev/null || true
  REF=""
  case "$PROVIDER" in
    github) REF="pull/$MR_NO/head" ;;
    gitlab) REF="merge-requests/$MR_NO/head" ;;
  esac
  if [ -n "$REF" ] && git -C "$REPO" fetch -q origin "$REF" 2>/dev/null &&
    git -C "$REPO" worktree add -q --detach "$WT" FETCH_HEAD 2>/dev/null; then
    TESTS_LOG="$(mktemp "${TMPDIR:-/tmp}/ticket-brief-test.XXXXXX")"
    (cd "$WT" && bash -lc "$TESTS") >"$TESTS_LOG" 2>&1
    TESTS_RC=$?
    git -C "$REPO" worktree remove --force "$WT" >/dev/null 2>&1
  else
    TESTS_RC="worktree-failed"
  fi
  emit ""
  emit "## 复测（MR head，独立 worktree）"
  emit "cmd: $TESTS"
  emit "exit: $TESTS_RC"
  if [ -n "$TESTS_LOG" ]; then
    emit "$(tail -15 "$TESTS_LOG" | sed 's/^/  /')"
  fi
  rm -f "$TESTS_LOG"
  [ "$TESTS_RC" = 0 ] || FAIL=1
fi

if [ "$JSON_OUT" -eq 1 ]; then
  jq -n --arg provider "$PROVIDER" --arg slug "$SLUG" --arg num "$NUM" --arg status "$STATUS" \
    --arg mr "$MR" --arg surface "$SURFACE" --arg qa "$QA_LEVEL" --arg checks "$CHECKS" \
    --arg threads "$THREADS" --arg tests "$TESTS_RC" --argjson raw "${RAW_MR:-{\}}" \
    --argjson acc_total "${ACC_TOTAL:-0}" --argjson acc_done "${ACC_DONE:-0}" \
    '{ticket:{slug:$slug,number:$num,status:$status,mr:$mr,surface:$surface,qa:$qa,acceptance:{done:$acc_done,total:$acc_total}},
      provider:$provider, mr:$raw, checks:$checks, unresolvedThreads:$threads, tests:$tests}'
fi

exit "$FAIL"
