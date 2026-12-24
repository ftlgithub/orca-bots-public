#!/usr/bin/env bash
# merge-gate.sh <mr-iid> [repo-path] [ticket-repo-path]
#
# 逐项打印合并门禁结果，最后一行给结论。只读：不发合并请求、不改票、不碰工作树。
# 退出码：0 全绿 / 1 有检查不过 / 2 环境或取数问题
#
# repo-path 是 MR 所在的代码仓（门禁取数、冲突面都看它）；ticket-repo-path 是
# 票仓（含 .scratch 的那个），省略时等于 repo-path。跨仓票两者不同，票面验收框
# 只能从票仓读，所以单独透传——判定项本身不变。
#
# 用法（repo 省略时取当前目录的仓库根）：
#   scripts/merge-gate.sh 24 /path/to/acme-api
#   scripts/merge-gate.sh 15 /path/orca-bots /path/acme-plugin
#
# 输出每行 `CHECK <name> PASS|FAIL <detail>`，便于人工逐项复核；
# 判定规则仍以 phases/gate.md 为准，本脚本只负责把事实取齐、结论算出来。

set -uo pipefail

IID="${1:-}"
REPO="${2:-$(git rev-parse --show-toplevel 2>/dev/null || true)}"
TICKET_REPO="${3:-$REPO}"

if [ -z "$IID" ] || ! [[ "$IID" =~ ^[0-9]+$ ]]; then
  echo "usage: merge-gate.sh <mr-iid> [repo-path] [ticket-repo-path]" >&2
  exit 2
fi
if [ -z "$REPO" ] || [ ! -d "$REPO" ]; then
  echo "ERROR: repo not found: ${REPO:-<empty>}" >&2
  exit 2
fi
[ -z "$TICKET_REPO" ] || [ -d "$TICKET_REPO" ] || {
  echo "ERROR: ticket repo not found: $TICKET_REPO" >&2
  exit 2
}

url="$(git -C "$REPO" remote get-url origin 2>/dev/null)" || {
  echo "ERROR: no origin remote in $REPO" >&2
  exit 2
}

# ---- provider：GitHub(gh) / GitLab(glab) ------------------------------------
PROVIDER=gitlab
GIT_REMOTE=origin
case "$url" in
  *github.com*) PROVIDER=github ;;
esac
if [ "$PROVIDER" = github ]; then
  for r in $(git -C "$REPO" remote 2>/dev/null); do
    case "$(git -C "$REPO" remote get-url "$r" 2>/dev/null)" in
      *github.com*) GIT_REMOTE="$r" && break ;;
    esac
  done
  url="$(git -C "$REPO" remote get-url "$GIT_REMOTE" 2>/dev/null)"
  command -v gh >/dev/null 2>&1 || {
    echo "ERROR: GitHub 项目需要 gh，本机没有" >&2
    exit 2
  }
  if [ -z "${GH_TOKEN:-}" ] && [ -z "${GITHUB_TOKEN:-}" ]; then
    GH_TOKEN="$(printf 'protocol=https\nhost=github.com\n\n' | git credential fill 2>/dev/null |
      sed -n 's/^password=//p')"
    [ -n "$GH_TOKEN" ] && export GH_TOKEN
  fi
fi
slug="$(printf '%s' "$url" |
  sed -E 's#^[a-z+]+://[^/]+/##; s#^[^@]+@[^:]+:##; s#\.git$##')"
enc="$(printf '%s' "$slug" | sed 's#/#%2F#g')"

# 默认分支：优先项目注册表，取不到按 main（脚本只用于报告，最终仍以注册表为准）
target="$(awk -F'|' -v p="$REPO" '
  {
    path=$3; br=$5
    gsub(/^[ \t]+|[ \t]+$/, "", path)
    gsub(/^[ \t]+|[ \t]+$/, "", br)
    if (path == p) { print br; exit }
  }' "$HOME/.orca/bot-projects.md" 2>/dev/null)"
[ -n "$target" ] || target="main"

# 引用这张 MR 的票（正常应恰好一张）
TICKET="$(grep -rlE "(merge_requests|pull)/${IID}([^0-9]|$)" "$TICKET_REPO"/.scratch/*/issues/*.md 2>/dev/null | head -1)"

tmpd="$(mktemp -d)"
trap 'rm -rf "$tmpd"' EXIT

if [ "$PROVIDER" = github ]; then
  # mergeable 常常先是 unknown（GitHub 刚收到 push 还没算完）：等它算，等不到就交给门禁判 FAIL
  i=0
  while :; do
    if ! gh api "repos/$slug/pulls/$IID" >"$tmpd/pr.json" 2>"$tmpd/mr.err"; then
      echo "GATE FAIL pr-fetch: $(tr '\n' ' ' <"$tmpd/mr.err" | cut -c1-160)"
      exit 2
    fi
    mstate="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1])).get("mergeable_state") or "unknown")' "$tmpd/pr.json")"
    [ "$mstate" != "unknown" ] && break
    i=$((i + 1))
    [ "$i" -ge 4 ] && break
    sleep 3
  done
  hsha="$(python3 -c 'import json,sys;print(((json.load(open(sys.argv[1])).get("head") or {}).get("sha")) or "")' "$tmpd/pr.json")"
  gh api "repos/$slug/commits/$hsha/check-runs" >"$tmpd/checks.json" 2>/dev/null || echo '{}' >"$tmpd/checks.json"
  gh api "repos/$slug/commits/$hsha/status" >"$tmpd/status.json" 2>/dev/null || echo '{}' >"$tmpd/status.json"
  # 未解决讨论只有 GraphQL 给（REST 没有 reviewThreads 的 resolved 状态）
  gh api graphql -f query='query($o:String!,$n:String!,$num:Int!){repository(owner:$o,name:$n){pullRequest(number:$num){reviewThreads(first:100){nodes{isResolved isOutdated path comments(first:10){nodes{databaseId author{login}}}}}}}}' \
    -F o="${slug%%/*}" -F n="${slug#*/}" -F num="$IID" >"$tmpd/threads.json" 2>"$tmpd/th.err" ||
    echo '{}' >"$tmpd/threads.json"

  # 归一化成 GitLab MR / discussions 的形状，下面的判定逻辑原样复用
  python3 - "$tmpd" <<'PY'
import json
import os
import sys

d = sys.argv[1]
pr = json.load(open(os.path.join(d, "pr.json"), encoding="utf-8"))
head = pr.get("head") or {}
base = pr.get("base") or {}

try:
    runs = json.load(open(os.path.join(d, "checks.json"), encoding="utf-8")).get("check_runs") or []
except Exception:
    runs = []
try:
    st = json.load(open(os.path.join(d, "status.json"), encoding="utf-8"))
except Exception:
    st = {}

concl = [(r.get("conclusion") or r.get("status") or "") for r in runs]
# 注意：/status 在没有配置任何 status 时也会回 state=pending、total_count=0，不能用它判断 CI 存在
st_total = st.get("total_count") or len(st.get("statuses") or [])
st_state = (st.get("state") or "") if st_total else ""
pending = {"", "queued", "in_progress", "waiting", "pending", "requested"}

if pr.get("draft"):
    merge_status = "draft"
elif pr.get("mergeable") is True and pr.get("mergeable_state") == "clean":
    merge_status = "can_be_merged"
else:
    # blocked / behind / unstable / dirty / unknown 原样上报，门禁会 FAIL 并显示原因
    merge_status = str(pr.get("mergeable_state") or "unknown")

if not runs and not st_state:
    pipeline = {}
else:
    bad = [c for c in concl if c not in ("success", "neutral", "skipped")]
    if any(c in pending for c in concl) or st_state == "pending":
        ps = "pending"
    elif bad or st_state in ("failure", "error"):
        ps = "failure"
    else:
        ps = "success"
    pipeline = {"status": ps}

mr = {
    "state": "merged" if pr.get("merged") else ("opened" if pr.get("state") == "open" else "closed"),
    "target_branch": base.get("ref") or "",
    "has_conflicts": (pr.get("mergeable") is False) or (pr.get("mergeable_state") == "dirty"),
    "merge_status": merge_status,
    "head_pipeline": pipeline,
    "sha": head.get("sha") or "",
    "source_branch": head.get("ref") or "",
    "title": pr.get("title") or "",
    "description": pr.get("body") or "",
    "labels": [{"name": l.get("name") if isinstance(l, dict) else str(l)} for l in (pr.get("labels") or [])],
}
json.dump(mr, open(os.path.join(d, "mr.json"), "w", encoding="utf-8"), ensure_ascii=False)

try:
    th = json.load(open(os.path.join(d, "threads.json"), encoding="utf-8"))
except Exception:
    th = {}
prd = ((th.get("data") or {}).get("repository") or {}).get("pullRequest") or {}
nodes = (prd.get("reviewThreads") or {}).get("nodes") or []
disc = []
for t in nodes:
    notes = [{"resolvable": True, "resolved": bool(t.get("isResolved")),
              "id": c.get("databaseId"), "path": t.get("path") or ""}
             for c in ((t.get("comments") or {}).get("nodes") or [])]
    disc.append({"notes": notes})
json.dump(disc, open(os.path.join(d, "disc.json"), "w", encoding="utf-8"), ensure_ascii=False)
PY
else
  if ! glab api "projects/$enc/merge_requests/$IID" >"$tmpd/mr.json" 2>"$tmpd/mr.err"; then
    echo "GATE FAIL mr-fetch: $(tr '\n' ' ' <"$tmpd/mr.err" | cut -c1-160)"
    exit 2
  fi
  glab api "projects/$enc/merge_requests/$IID/discussions" >"$tmpd/disc.json" 2>/dev/null ||
    echo '[]' >"$tmpd/disc.json"
fi

# ---- 票面 / 冲突面：策略 2026-12-12（PR 分支不带 .scratch 票面）----------------
# 读 head 与 target 的文件差异，区分「票面文件」与「代码冲突」：
#   票面文件出现在 PR 里 → 不算门禁失败，合并时取 main 版（merge-once 负责还原）
#   冲突只在票面      → provider 仍拒绝合并，但标成非代码冲突，不要当成代码冲突退回 Dev
python3 - "$tmpd" "$REPO" "${target:-main}" "$GIT_REMOTE" "$PROVIDER" "$IID" <<'PY'
import json
import os
import re
import subprocess
import sys

tmpd, repo, target, remote, provider, iid = sys.argv[1:7]
out = {"ok": False, "tickets": [], "conflicts": [], "error": ""}
FACE = re.compile(r"^\.scratch/[^/]+/(issues/.+\.md|spec\.md)$")


def git(*args):
    return subprocess.run(["git", "-C", repo, *args], capture_output=True, text=True)


try:
    mr = json.load(open(os.path.join(tmpd, "mr.json"), encoding="utf-8"))
    sha = mr.get("sha") or ""
    src = mr.get("source_branch") or ""
    if not sha:
        raise RuntimeError("mr 缺 head sha")
    ref = f"refs/pull/{iid}/head" if provider == "github" else src
    fet = git("fetch", "--quiet", remote, ref)
    if fet.returncode != 0:
        raise RuntimeError((fet.stderr or "").strip()[:120] or "fetch head 失败")
    head = git("rev-parse", "FETCH_HEAD").stdout.strip()
    tgt = git("rev-parse", f"origin/{target}").stdout.strip() or git("rev-parse", target).stdout.strip()
    base = git("merge-base", tgt, head).stdout.strip()
    if not (head and tgt and base):
        raise RuntimeError("缺 merge-base（target/head 不在同一历史？）")
    changed = [p for p in git("diff", "--name-only", base, head).stdout.splitlines() if p.strip()]
    out["tickets"] = [p for p in changed if FACE.match(p)]
    # 输出：第一行 tree oid，接着冲突路径（到空行结束），之后是 Auto-merging / CONFLICT 说明
    mt = git("merge-tree", "--write-tree", "--name-only", tgt, head)
    conf = []
    for line in (mt.stdout or "").splitlines()[1:]:
        if not line.strip():
            break
        conf.append(line.strip())
    out["conflicts"] = conf
    out["ok"] = True
except Exception as e:
    out["error"] = str(e)[:160]

json.dump(out, open(os.path.join(tmpd, "face.json"), "w", encoding="utf-8"), ensure_ascii=False)
PY
[ -f "$tmpd/face.json" ] || echo '{"ok":false,"tickets":[],"conflicts":[],"error":"face 未生成"}' >"$tmpd/face.json"

python3 - "$IID" "$TICKET" "$target" "$tmpd/mr.json" "$tmpd/disc.json" "$tmpd/face.json" "$TICKET_REPO" <<'PY'
import glob
import json
import os
import re
import sys

iid, ticket, target, mr_file, disc_file, face_file, ticket_repo = sys.argv[1:8]
mr = json.load(open(mr_file, encoding="utf-8"))

# 票面文件（.scratch/<slug>/issues/*.md、spec.md）。.scratch 里的 fixtures 等测试数据不算票面
FACE_RE = re.compile(r"^\.scratch/[^/]+/(issues/.+\.md|spec\.md)$")

face = {}
try:
    face = json.load(open(face_file, encoding="utf-8"))
except Exception:
    pass
face_tickets = face.get("tickets") or []
face_conflicts = face.get("conflicts") or []
face_ok = bool(face.get("ok"))

fails = []


def check(name, ok, detail):
    print(f"CHECK {name:18s} {'PASS' if ok else 'FAIL'}  {detail}")
    if not ok:
        fails.append(name)


def find_holds(text):
    """只认结构化叫停：`Hold:` 行、`Status: hold` / `Status: needs-decision`、任意位置的 DO NOT MERGE。

    散文里提到的状态名不算（票面列举状态域时会写「ready-for-agent/done/hold/needs-decision 不标」），
    代码块与行内代码也不看。状态本身由 ticket-status 单独把关。
    """
    t = re.sub(r"```.*?```", " ", text, flags=re.S)
    t = re.sub(r"`[^`\n]*`", " ", t)
    hits = set()
    if re.search(r"do\s+not\s+merge", t, re.I):
        hits.add("do not merge")
    for m in re.finditer(
        r"^\s*(?:[-*+]\s*)?\**\s*(status|hold|状态)\**\s*[:：]\s*(.*)$", t, re.I | re.M
    ):
        key = m.group(1).lower()
        value = m.group(2).strip().strip("*`_ ").lower()
        if key == "hold":
            hits.add("hold")
        elif value.startswith("hold") or value.startswith("needs-decision"):
            hits.add(value.split()[0])
    return sorted(hits)


def label_holds(labels):
    names = {(l.get("name") if isinstance(l, dict) else str(l)).strip().lower() for l in labels}
    return sorted(n for n in names if n in ("hold", "needs-decision", "do-not-merge", "do not merge"))


# ---- 票面 ----
status = None
boxes = None
ticket_holds = []
if ticket:
    text = open(ticket, encoding="utf-8", errors="replace").read()
    m = re.search(r"^\*\*Status:\*\*\s*(.+)$", text, re.M)
    status = m.group(1).strip().lower() if m else ""
    boxes = len(re.findall(r"^- \[ \]", text, re.M))
    ticket_holds = find_holds(text)

check("ticket-found", bool(ticket), ticket or f"no ticket references !{iid}")
check("ticket-status", status == "ready-to-merge", f"Status={status or 'missing'}")
check("acceptance-boxes", boxes == 0, f"{'?' if boxes is None else boxes} unchecked")
check("ticket-hold", not ticket_holds,
      "none" if not ticket_holds else ",".join(sorted(set(ticket_holds))))

# ---- MR ----
check("mr-state", mr.get("state") == "opened", f"state={mr.get('state')}")
check("mr-target", mr.get("target_branch") == target,
      f"target={mr.get('target_branch')} expected={target}")

conflicts = bool(mr.get("has_conflicts"))
merge_status = mr.get("merge_status")
check("mr-mergeable", (not conflicts) and merge_status in ("can_be_merged", "checked"),
      f"conflicts={conflicts} merge_status={merge_status}")

try:
    discussions = json.load(open(disc_file, encoding="utf-8"))
except Exception:
    discussions = []
unresolved = [n for d in discussions for n in d.get("notes", [])
              if n.get("resolvable") and not n.get("resolved")]
detail = f"{len(discussions)} threads, {len(unresolved)} unresolved"
if unresolved:
    detail += " ids=" + ",".join(str(n.get("id")) for n in unresolved[:3])
check("discussions", not unresolved, detail)

pipeline = mr.get("head_pipeline") or {}
p_status = pipeline.get("status")
check("pipeline", p_status in (None, "success"),
      "none" if not p_status else f"status={p_status} {pipeline.get('web_url', '')}".strip())

mr_text = " ".join(filter(None, [mr.get("title"), mr.get("description")]))
mr_holds = sorted(set(find_holds(mr_text)) | set(label_holds(mr.get("labels", []))))
check("mr-hold", not mr_holds, "none" if not mr_holds else ",".join(set(mr_holds)))

# ---- 票面 / 冲突面（策略：PR 分支不带 .scratch 票面）----
if not face_ok:
    detail = (face.get("error") or "取不到 head").replace("target=", "target:")
    check("scratch-ticket", True, f"skipped: {detail}")
else:
    check("scratch-ticket", True,
          "none" if not face_tickets
          else f"{len(face_tickets)} 票面文件（合并时取 main 版）: " + ",".join(face_tickets[:3]))
    if face_conflicts:
        hard = [c for c in face_conflicts if not FACE_RE.match(c)]
        if hard:
            check("mr-conflict-face", False, f"代码冲突 {len(hard)}: " + ",".join(hard[:3]))
        else:
            check("mr-conflict-face", False,
                  "仅在票面（非代码）: " + ",".join(face_conflicts[:3]))

# ---- 唯一票引用 ----
pattern = re.compile(rf"(merge_requests|pull)/{iid}([^0-9]|$)")
referencing = []
for f in glob.glob(os.path.join(ticket_repo, ".scratch", "*", "issues", "*.md")):
    try:
        if pattern.search(open(f, encoding="utf-8", errors="replace").read()):
            referencing.append(f)
    except OSError:
        pass
check("single-ticket", len(referencing) == 1, f"{len(referencing)} ticket(s) reference !{iid}")

sha = mr.get("sha") or ""
source = mr.get("source_branch") or ""
if fails:
    print(f"GATE FAIL {len(fails)} check(s): {','.join(fails)}")
    sys.exit(1)
print(f"GATE OK iid={iid} sha={sha[:8]} full_sha={sha} source={source} target={target}")
PY
