#!/usr/bin/env bash
# review-gate.sh — review 置 review-approved 前的未 resolve thread 预闸（item 88）。
#
# 用法：
#   review-gate.sh --ticket <票文件> [--repo <项目绝对路径>]
#   review-gate.sh <MR 编号|MR URL> [--repo <项目绝对路径>]
#   review-gate.sh --mr <MR 编号|MR URL> --repo <项目绝对路径>
#
# 输入：票面 `**MR:**` 行解析 provider/编号/owner/repo，或直接给 MR 编号/URL（此时 --repo 用来取 origin）。
# 查询口径与 merge-gate.sh / merge-once.sh 一致：
#   - GitHub: gh api graphql reviewThreads（isResolved 为准；gh CLI auth 或 git credential fill 的 GH_TOKEN）
#   - GitLab: glab api merge_requests/<iid>/discussions（resolvable && !resolved）
# 输出 key=val：
#   provider=github|gitlab  mr=<n>  total_threads=<n>  unresolved=<n>  result=pass|block|error
#   未 resolve 时逐行：thread id=<id> path=<path> outdated=<bool> author=<login> summary=<首条评论摘要>
# 本地 demo（严格判定）：票面 `**MR:**` 明确写 `n/a` 或 `local`，且项目 origin 是本机路径
#   （非 http/ssh 托管 remote）→ 无可查 thread，输出 `result=ok reason=local-no-mr`，退出 0。
#   真实项目（托管 remote）即使 MR: n/a / local 仍按缺 MR 处理，退出 2 不放行。
# 退出码：0 = 放行（0 unresolved 或本地 demo local-no-mr）；1 = 有未 resolve（拦住）；
#         2 = 用法/输入错误（缺 MR、不能识别 provider 等）；3 = 查询失败/无凭据（不静默放行，不假装有线程）。
#
# 只读：不 resolve thread、不改票、不 merge。
set -uo pipefail

usage() { sed -n '2,23p' "$0" | sed 's/^# \{0,1\}//'; }

TICKET_FILE=""
REPO=""
MR_ARG=""
while [ $# -gt 0 ]; do
  case "$1" in
    --ticket) [ $# -ge 2 ] || { usage >&2; exit 2; }; TICKET_FILE="$2"; shift 2 ;;
    --repo) [ $# -ge 2 ] || { usage >&2; exit 2; }; REPO="$2"; shift 2 ;;
    --mr) [ $# -ge 2 ] || { usage >&2; exit 2; }; MR_ARG="$2"; shift 2 ;;
    -h | --help) usage; exit 0 ;;
    -*) echo "未知参数：$1" >&2; usage >&2; exit 2 ;;
    *)
      [ -z "$MR_ARG" ] || { echo "多余参数：$1" >&2; usage >&2; exit 2; }
      MR_ARG="$1"; shift ;;
  esac
done

die_usage() { echo "error=$1" >&2; [ -n "${2:-}" ] && echo "detail=$2" >&2; echo "result=error"; exit 2; }
die_query() { echo "error=$1" >&2; [ -n "${2:-}" ] && echo "detail=$2" >&2; echo "result=error"; exit 3; }

if [ -n "$TICKET_FILE" ]; then
  [ -f "$TICKET_FILE" ] || die_usage "ticket-not-found" "读不到票文件：$TICKET_FILE"
  if [ -z "$REPO" ]; then
    case "$TICKET_FILE" in
      */.scratch/*) REPO="${TICKET_FILE%%/.scratch/*}" ;;
      .scratch/*) REPO="." ;;
    esac
  fi
  MR_LINE="$(grep -m1 '^\*\*MR:\*\*' "$TICKET_FILE" 2>/dev/null | sed 's/^\*\*MR:\*\* *//' || true)"
  if [ -z "$MR_ARG" ]; then
    MR_ARG="$(printf '%s' "$MR_LINE" | grep -oE 'https?://[^ ]+' | head -n 1 || true)"
    if [ -z "$MR_ARG" ]; then
      MR_ARG="$(printf '%s' "$MR_LINE" | sed -n 's/.*\([!#][0-9][0-9]*\).*/\1/p' | head -n 1 || true)"
    fi
  fi
  if [ -z "$MR_ARG" ]; then
    MR_MARK="$(printf '%s' "$MR_LINE" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//; s/^`+//; s/`+$//' | tr '[:upper:]' '[:lower:]')"
    case "$MR_MARK" in
      n/a | local)
        if [ -n "$REPO" ] && [ -d "$REPO" ]; then
          ORIGIN_URL="$(git -C "$REPO" remote get-url origin 2>/dev/null || true)"
          case "$ORIGIN_URL" in
            /* | file:///*)
              printf 'provider=local\nmr=%s\nresult=ok reason=local-no-mr\n' "$MR_MARK"
              exit 0
              ;;
          esac
        fi
        ;;
    esac
    die_usage "no-mr" "票面没有可解析的 **MR:** 行：$TICKET_FILE"
  fi
fi

[ -n "$MR_ARG" ] || { usage >&2; exit 2; }

PROVIDER=""
SLUG=""
NUM=""
case "$MR_ARG" in
  *github.com*"/pull/"*)
    PROVIDER=github
    SLUG="$(printf '%s' "$MR_ARG" | sed -E 's#.*github\.com[:/]([^/]+/[^/]+)/pull/.*#\1#; s#\.git$##')"
    NUM="$(printf '%s' "$MR_ARG" | sed -nE 's#.*/pull/([0-9]+).*#\1#p')"
    ;;
  *"/merge_requests/"*)
    PROVIDER=gitlab
    SLUG="$(printf '%s' "$MR_ARG" | sed -E 's#^[a-z+]+://[^/]+/##; s#/-/merge_requests/.*$##; s#/merge_requests/.*$##; s#\.git$##')"
    NUM="$(printf '%s' "$MR_ARG" | sed -nE 's#.*[!/]([0-9]+).*#\1#p' | head -n 1)"
    ;;
  *"!"[0-9]*)
    PROVIDER=gitlab
    NUM="$(printf '%s' "$MR_ARG" | sed -nE 's#.*!([0-9]+).*#\1#p' | head -n 1)"
    ;;
  *)
    NUM="$(printf '%s' "$MR_ARG" | sed -nE 's#^[#!]?([0-9]+)$#\1#p')"
    ;;
esac

if [ -z "$NUM" ]; then
  die_usage "bad-mr" "无法解析 MR 编号：$MR_ARG"
fi

if [ -z "$PROVIDER" ] || [ -z "$SLUG" ]; then
  [ -n "$REPO" ] && [ -d "$REPO" ] || die_usage "repo-required" "需要 --repo <项目绝对路径> 来解析 remote：$MR_ARG"
  url="$(git -C "$REPO" remote get-url origin 2>/dev/null)" || die_usage "no-origin" "仓库没有 origin：$REPO"
  case "$url" in
    *github.com*) PROVIDER=github ;;
    *) PROVIDER=gitlab ;;
  esac
  SLUG="$(printf '%s' "$url" | sed -E 's#^[a-z+]+://[^/]+/##; s#^[^@]+@[^:]+:##; s#\.git$##')"
  # GitHub 的 ssh 写法 git@github.com:owner/repo.git 已在上面剥掉 host 前缀；
  # HTTPS 的 github.com/owner/repo 同样剥掉 scheme+host。
fi

[ -n "$SLUG" ] || die_usage "bad-remote" "无法从 remote 解析 owner/repo（repo=${REPO:-}）"
[ -n "$REPO" ] || REPO=""

TMP="$(mktemp -d "${TMPDIR:-/tmp}/review-gate.XXXXXX")"
trap 'rm -rf "$TMP"' EXIT

if [ "$PROVIDER" = github ]; then
  command -v gh >/dev/null 2>&1 || die_query "gh-missing" "GitHub 查询需要 gh CLI"
  # 复用 merge-gate.sh 的凭据口径：GH_TOKEN/GITHUB_TOKEN 优先，否则 git credential fill。
  if [ -z "${GH_TOKEN:-}" ] && [ -z "${GITHUB_TOKEN:-}" ]; then
    GH_TOKEN="$(printf 'protocol=https\nhost=github.com\n\n' | git credential fill 2>/dev/null | sed -n 's/^password=//p' || true)"
    [ -n "$GH_TOKEN" ] && export GH_TOKEN
  fi
  query='query($o:String!,$n:String!,$num:Int!){repository(owner:$o,name:$n){pullRequest(number:$num){reviewThreads(first:100){nodes{isResolved isOutdated path comments(first:10){nodes{databaseId author{login} body}}}}}}}'
  if ! gh api graphql -f query="$query" \
    -F o="${SLUG%%/*}" -F n="${SLUG##*/}" -F num="$NUM" >"$TMP/threads.json" 2>"$TMP/gh.err"; then
    detail="$(tr '\n' ' ' <"$TMP/gh.err" | cut -c1-200)"
    code="api-failed"
    if [ -z "${GH_TOKEN:-}" ] && [ -z "${GITHUB_TOKEN:-}" ] && grep -qiE 'auth|login|401|403|credential|not logged' "$TMP/gh.err" 2>/dev/null; then
      code="no-credentials"
    fi
    die_query "$code" "$detail"
  fi
  printf 'provider=github\nmr=%s\n' "$NUM"
  python3 - "$TMP/threads.json" <<'PY'
import json
import sys

try:
    doc = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception as exc:
    print("error=invalid-json", file=sys.stderr)
    print("detail=" + str(exc), file=sys.stderr)
    print("result=error")
    sys.exit(3)
data = doc.get("data") if isinstance(doc, dict) else None
repo = (data or {}).get("repository") if isinstance(data, dict) else None
pr = (repo or {}).get("pullRequest") if isinstance(repo, dict) else None
if not isinstance(pr, dict):
    print("error=bad-response", file=sys.stderr)
    print("result=error")
    sys.exit(3)
nodes = (((pr.get("reviewThreads") or {}).get("nodes")) or [])
unresolved = [n for n in nodes if isinstance(n, dict) and not n.get("isResolved")]
print("total_threads=" + str(len(nodes)))
print("unresolved=" + str(len(unresolved)))
for t in unresolved:
    comments = (((t.get("comments") or {}).get("nodes")) or [])
    first = comments[0] if comments else {}
    author = ((first.get("author") or {}).get("login") or "?") if isinstance(first, dict) else "?"
    dbid = first.get("databaseId") if isinstance(first, dict) else None
    body = ((first.get("body") or "") if isinstance(first, dict) else "").replace("\n", " ")
    body = " ".join(body.split())[:80]
    print("thread id=%s path=%s outdated=%s author=%s summary=%s" % (
        dbid if dbid is not None else "?", t.get("path") or "", "true" if t.get("isOutdated") else "false", author, body))
print("result=" + ("block" if unresolved else "pass"))
sys.exit(1 if unresolved else 0)
PY
  exit $?
fi

# GitLab
command -v glab >/dev/null 2>&1 || die_query "glab-missing" "GitLab 查询需要 glab CLI"
if [ -z "${GLAB_CONFIG_DIR:-}" ]; then
  for _glab_dir in "$HOME/Library/Application Support/glab-cli" "${XDG_CONFIG_HOME:-$HOME/.config}/glab-cli"; do
    [ -f "$_glab_dir/config.yml" ] || continue
    export GLAB_CONFIG_DIR="$_glab_dir"
    break
  done
  unset _glab_dir
fi
ENC="$(printf '%s' "$SLUG" | sed 's#/#%2F#g')"
if ! glab api "projects/$ENC/merge_requests/$NUM/discussions" >"$TMP/disc.json" 2>"$TMP/glab.err"; then
  detail="$(tr '\n' ' ' <"$TMP/glab.err" | cut -c1-200)"
  die_query "api-failed" "$detail"
fi
printf 'provider=gitlab\nmr=%s\n' "$NUM"
python3 - "$TMP/disc.json" <<'PY'
import json
import sys

try:
    discussions = json.load(open(sys.argv[1], encoding="utf-8"))
except Exception as exc:
    print("error=invalid-json", file=sys.stderr)
    print("detail=" + str(exc), file=sys.stderr)
    print("result=error")
    sys.exit(3)
if not isinstance(discussions, list):
    print("error=bad-response", file=sys.stderr)
    print("result=error")
    sys.exit(3)
notes = 0
unresolved = []
for d in discussions:
    for n in (d.get("notes") or []):
        if not isinstance(n, dict) or not n.get("resolvable"):
            continue
        notes += 1
        if not n.get("resolved"):
            unresolved.append(n)
print("total_threads=" + str(len(discussions)))
print("unresolved=" + str(len(unresolved)))
for n in unresolved:
    pos = n.get("position") or {}
    path = pos.get("new_path") or pos.get("old_path") or ""
    author = ((n.get("author") or {}).get("username") or "?")
    body = " ".join((n.get("body") or "").replace("\n", " ").split())[:80]
    print("thread id=%s path=%s outdated=%s author=%s summary=%s" % (
        n.get("id") or "?", path, "true" if n.get("resolved") is False else "false", author, body))
print("result=" + ("block" if unresolved else "pass"))
sys.exit(1 if unresolved else 0)
PY
exit $?
