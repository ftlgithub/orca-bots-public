#!/usr/bin/env bash
# merge-once.sh <mr-iid> [repo-path] [--no-close] [--force]
# merge-once.sh --next [repo-path] [--no-close] [--force] [--dry-run]
# merge-once.sh --ticket=<票文件> [--dry-run]
#
# 把 SCAN → GATE → TEST → MERGE → CLOSE 的 happy path 收成一次调用，正常路径只回几行。
# 任何一步不过就停：打印失败步骤 + 原始输出尾部，然后退出，由模型按
# phases/gate.md 的映射退回或升级。脚本不猜、不重试、不改业务代码。
#
#   --next     自己找第一张 ready-to-merge 的票（抢锁、读 MR iid），不需要模型先扫描
#   --no-close 只合到「main 复测通过 + MR note」，不置 done、不清 worktree、不放锁
#   --force    merge 节点 mode: manual 时也自动合并；不加就在 manual 下拒绝
#   --dry-run  只解析：选票 + 选链接 + 解析代码仓，打 PICK 行后退出 0；
#              不合并、不改票、不 fetch 分支、不建 worktree。配合 --next 扫票，
#              或用 --ticket=<票文件> 直接演练指定的票（iid 跨仓重号时唯一不歧义的做法）。
#
# 票仓（含 .scratch 的那个，也是 --next 的仓库参数）只读票、写票状态、收口；
# 代码仓由 `**MR:**` 链接反查：本仓链接 → 代码仓 = 票仓（和以前一样）；别仓链接 →
# 按链接 remote 去 ~/.orca/bot-projects.md 的 remote 列反查 path（BOT_PROJECTS 覆盖路径），
# 查不到就 error=unregistered-remote 停手。门禁、复测、合并、合并后 main 复测都在代码仓跑。
#
# 远端按 origin URL 自动分派：github.com 走 gh（PR），其余走 glab（MR）。
# GitHub 侧不需要 gh auth login：gh 未登录时用 git credential 里的 token 现取。
# 票里的链接两种都认：merge_requests/<n> 或 pull/<n>。
#
# 它做的是 phases 里已有动作的串联，判定规则仍以 phases/*.md 为准。
# 退出码：0 完成或无事可做（会打印 MERGE-ONCE IDLE）/ 1 某步失败已停手 / 2 参数或环境问题

set -uo pipefail

BIN="$(cd "$(dirname "$0")" && pwd)"
CLAIM="$HOME/.orca/bin/scan-claim.sh"
NO_CLOSE=0
NEXT=0
FORCE=0
DRY_RUN=0
TICKET_ARG=""
POS=()
for a in "$@"; do
  case "$a" in
    --no-close) NO_CLOSE=1 ;;
    --next) NEXT=1 ;;
    --force) FORCE=1 ;;
    --dry-run) DRY_RUN=1 ;;
    --ticket=*) TICKET_ARG="${a#--ticket=}" ;;
    -h | --help)
      sed -n '2,27p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    -*) echo "ERROR: unknown option $a" >&2; exit 2 ;;
    *) POS+=("$a") ;;
  esac
done

IID="${POS[0]:-}"
REPO="${POS[1]:-$(git rev-parse --show-toplevel 2>/dev/null || true)}"
if [ "$NEXT" -eq 1 ] && [ -n "$IID" ] && [ -d "$IID" ]; then
  REPO="$IID" # --next <repo>：第一个位置参数是仓库
  IID=""
fi

if [ -n "$TICKET_ARG" ] && [ "$NEXT" -eq 1 ]; then
  echo "ERROR: --next 和 --ticket 二选一" >&2
  exit 2
fi
if [ -n "$TICKET_ARG" ]; then
  [ "$DRY_RUN" -eq 1 ] || { echo "ERROR: --ticket 只和 --dry-run 一起用（只演练，不收口）" >&2; exit 2; }
  case "$TICKET_ARG" in
    */.scratch/*) REPO="${TICKET_ARG%%/.scratch/*}" ;;
    *) echo "ERROR: --ticket 必须是 <repo>/.scratch/ 下的票文件：$TICKET_ARG" >&2; exit 2 ;;
  esac
  [ -f "$TICKET_ARG" ] || { echo "ERROR: ticket not found: $TICKET_ARG" >&2; exit 2; }
  [ -d "$REPO/.scratch" ] || { echo "ERROR: 票所在的票仓没有 .scratch：$REPO" >&2; exit 2; }
fi

if [ "$NEXT" -eq 0 ] && [ -z "$TICKET_ARG" ] && ! [[ "$IID" =~ ^[0-9]+$ ]]; then
  echo "usage: merge-once.sh <mr-iid> [repo-path] [--no-close] | --next [repo-path] | --ticket=<票文件> --dry-run" >&2
  exit 2
fi
if [ "$DRY_RUN" -eq 1 ] && [ -z "$TICKET_ARG" ] && [ "$NEXT" -eq 0 ]; then
  echo "ERROR: --dry-run 需要 --next <票仓> 或 --ticket=<票文件>（没有票就解析不出代码仓）" >&2
  exit 2
fi
if [ -z "$REPO" ] || [ ! -d "$REPO" ] || [ ! -d "$REPO/.scratch" ]; then
  echo "ERROR: repo not found or missing .scratch: ${REPO:-<empty>}" >&2
  exit 2
fi
TICKET_REPO="$REPO"
BOT_PROJECTS="${BOT_PROJECTS:-$HOME/.orca/bot-projects.md}"

# merge 节点 mode: manual 时由人合并；这里再挡一次，让「不自动合并」是运行时不变量，
# 而不是「Bot 恰好没调用」。只有显式 --force 放行。读取器没装 / 读不到图就不拦：
# precheck 已经对读失败 fail-closed，这里的职责只是 manual 的二次拦截。
manual_guard() {
  [ "$FORCE" -eq 1 ] && return 0
  local reader out rc mode
  reader="${ORCA_BIN_DIR:-$HOME/.orca/bin}/effective.sh"
  [ -f "$reader" ] || return 0
  rc=0
  out="$(bash --noprofile --norc "$reader" resolve --project "$TICKET_REPO" --node merge 2>/dev/null)" || rc=$?
  [ "$rc" -eq 0 ] || return 0
  mode="$(printf '%s' "$out" | python3 -c '
import json, sys
try:
    doc = json.load(sys.stdin)
except Exception:
    print("")
    raise SystemExit
node = doc.get("node") if isinstance(doc, dict) else None
print(node.get("mode") or "" if isinstance(node, dict) else "")
' 2>/dev/null)"
  [ "$mode" = "manual" ] || return 0
  printf 'MERGE-REFUSE manual: merge 节点是 mode: manual，merge-once 不自动合并；人合并 MR 后跑 scripts/ticket.sh close <票号> --body <证据>。确实要自动合并请显式加 --force\n'
  exit 1
}

# --dry-run 不合并，manual 的二次拦截没有意义，解析完直接退出
[ "$DRY_RUN" -eq 1 ] || manual_guard

START=$SECONDS
WARN=""
DID=""
warn() { WARN="${WARN}${WARN:+; }$*"; }
did() { DID="${DID}${DID:+,}$1"; }
fail() {
  local phase="$1"
  shift
  printf 'MERGE-FAIL %s: %s\n' "$phase" "$*"
  exit 1
}

# ---- provider：GitHub(gh) / GitLab(glab)，按仓库的 origin URL 分派 --------------
# 只看 origin：origin 指向 GitHub 才是 GitHub 项目，其余按 GitLab。
# 设 PROVIDER / GIT_REMOTE / url / slug / enc / remote_id；票仓和代码仓各调一次。
derive_remote() {
  local r="$1" x
  url="$(git -C "$r" remote get-url origin 2>/dev/null)" ||
    { echo "ERROR: no origin remote in $r" >&2; exit 2; }
  PROVIDER=gitlab
  GIT_REMOTE=origin
  case "$url" in
    *github.com*) PROVIDER=github ;;
  esac
  if [ "$PROVIDER" = github ]; then
    # 远端名不一定是 origin（本机可能还挂着一个 file:// 镜像），按 URL 找 GitHub 远端
    for x in $(git -C "$r" remote 2>/dev/null); do
      case "$(git -C "$r" remote get-url "$x" 2>/dev/null)" in
        *github.com*) GIT_REMOTE="$x" && break ;;
      esac
    done
    url="$(git -C "$r" remote get-url "$GIT_REMOTE" 2>/dev/null)"
    command -v gh >/dev/null 2>&1 ||
      { echo "ERROR: GitHub 项目需要 gh，本机没有" >&2; exit 2; }
    # gh 未登录也能干活：token 从 git credential 取（owner 不必跑 gh auth login）
    if [ -z "${GH_TOKEN:-}" ] && [ -z "${GITHUB_TOKEN:-}" ]; then
      GH_TOKEN="$(printf 'protocol=https\nhost=github.com\n\n' | git credential fill 2>/dev/null |
        sed -n 's/^password=//p')"
      [ -n "$GH_TOKEN" ] && export GH_TOKEN
    fi
  fi
  slug="$(printf '%s' "$url" |
    sed -E 's#^[a-z+]+://[^/]+/##; s#^[^@]+@[^:]+:##; s#\.git$##')"
  enc="$(printf '%s' "$slug" | sed 's#/#%2F#g')"
  host="$(printf '%s' "$url" |
    sed -nE 's#^[a-z+]+://([^@/]+@)?([^/:]+)(:[0-9]+)?/.*#\2#p; s#^[^@/]+@([^:/]+):.*#\1#p')"
  remote_id="${host:+$host/}$slug"
}

derive_remote "$TICKET_REPO"
T_SLUG="$slug"
T_ENC="$enc"
T_REMOTE="$GIT_REMOTE"
T_REMOTE_ID="$remote_id"

# <state> <sha> <target>：GitHub 把 merged 折成 state=merged，其余调用方无需分支
mr_state() {
  if [ "$PROVIDER" = github ]; then
    gh api "repos/$slug/pulls/$IID" 2>/dev/null |
      python3 -c 'import json,sys
d=json.load(sys.stdin)
st="merged" if d.get("merged") else ("opened" if d.get("state")=="open" else "closed")
sha=d.get("merge_commit_sha") or ((d.get("head") or {}).get("sha") or "")
print(st, sha, (d.get("base") or {}).get("ref") or "")' 2>/dev/null
  else
    glab api "projects/$enc/merge_requests/$IID" 2>/dev/null |
      python3 -c 'import json,sys;d=json.load(sys.stdin);print(d.get("state",""),d.get("merge_commit_sha") or d.get("sha") or "",d.get("target_branch") or "")' 2>/dev/null
  fi
}

# ---- 0. SCAN（--next 选票；--ticket 指定一张票演练） ------------------------
TICKET=""
CLAIMED=0
CROSS=0
CODE_REPO="$TICKET_REPO"
REMOTE="$T_REMOTE_ID"
if [ "$NEXT" -eq 1 ]; then
  claim_out="$("$CLAIM" claim merge ready-to-merge "$TICKET_REPO" 2>&1)"
  claim_rc=$?
  if [ "$claim_rc" -eq 0 ]; then
    TICKET="$(printf '%s\n' "$claim_out" | grep -E '/\.scratch/.*\.md$' | head -1)"
    CLAIMED=1
    did "claim"
  else
    # automation precheck 在派活前已经抢过锁：短龄的锁就是本轮的
    st="$("$CLAIM" status merge "$TICKET_REPO" 2>&1)"
    age="$(printf '%s' "$st" | sed -n 's/.*age=\([0-9]\{1,\}\)s.*/\1/p')"
    if [ -n "$age" ] && [ "$age" -lt 600 ]; then
      TICKET="$(printf '%s\n' "$st" | sed -n 's/^  \(\/.*\.md\)$/\1/p' | head -1)"
      # 锁里记的票可能已被上一轮退回（本 session 刚把它从 ready-to-merge 改走），
      # 状态不再匹配就不要接着跑，否则每轮都撞同一个 GATE FAIL。
      if [ -n "$TICKET" ] &&
         ! grep -qE '^\*\*Status:\*\*[[:space:]]*ready-to-merge[[:space:]]*$' "$TICKET" 2>/dev/null; then
        echo "SKIP  $(basename "$TICKET") 已不是 ready-to-merge（$(sed -n 's/^\*\*Status:\*\*[[:space:]]*//p' "$TICKET" | head -1)），锁是上一轮的残留" >&2
        TICKET=""
      fi
      [ -n "$TICKET" ] && warn "锁由 precheck 持有（age=${age}s），按本轮处理"
    fi
  fi
  [ -n "$TICKET" ] || {
    echo "MERGE-ONCE IDLE no ticket with Status: ready-to-merge"
    exit 0
  }
fi

[ -z "$TICKET_ARG" ] || TICKET="$TICKET_ARG"

if [ "$NEXT" -eq 1 ] || [ -n "$TICKET_ARG" ]; then
  # 只看票面的 MR 行（正文/Evidence 里常引用别的 PR，不能拿来判定）；没有 MR 行才退回全文。
  # 本仓/别仓按票仓的 slug 分；混着好几个时只认「恰好一个本仓」。
  PICK_ERR=""
  PICK_IID=""
  CODE_URL=""
  pick_out="$(python3 - "$TICKET" "$T_SLUG" "$T_ENC" <<'PY'
import re
import sys

text = open(sys.argv[1], encoding="utf-8", errors="replace").read()
slug, enc = sys.argv[2], sys.argv[3]
mr_lines = [ln for ln in text.splitlines()
            if re.match(r"^\s*(?:[-*]\s*)?\*{0,2}MR\*{0,2}\s*[:：]", ln, re.I)]
text = "\n".join(mr_lines) if mr_lines else text
pat = re.compile(r"https?://[^\s)\]>'\"，；、]+?/(?:pull|merge_requests)/(\d+)"
                   r"|(?<![\w/-])(?:pull|merge_requests)/(\d+)")
mine, foreign = {}, {}
for m in pat.finditer(text):
    n = m.group(1) or m.group(2)
    if m.group(1) is None:  # 不带 URL 的裸链接：算本仓
        mine.setdefault(n, "")
        continue
    u = m.group(0)
    if slug in u or enc in u:
        mine.setdefault(n, "")
    else:
        foreign.setdefault(n, u)

if len(mine) == 1:
    print("IID=" + next(iter(mine)))
    print("CODE_URL=")
elif len(mine) > 1:
    print("ERR=有多个本仓 MR 链接（%s）" % ",".join(sorted(mine)))
elif len(foreign) == 1:
    iid, url = next(iter(foreign.items()))
    print("IID=" + iid)
    print("CODE_URL=" + url)
elif len(foreign) > 1:
    print("ERR=有多个别仓 MR 链接（%s）" % ",".join(sorted(foreign)))
else:
    print("ERR=没有 merge_requests/<iid> 或 pull/<n> 链接")
PY
)"
  while IFS='=' read -r pk pv; do
    case "$pk" in
      IID) PICK_IID="$pv" ;;
      CODE_URL) CODE_URL="$pv" ;;
      ERR) PICK_ERR="$pv" ;;
    esac
  done <<<"$pick_out"
  [ -z "$PICK_ERR" ] || fail scan "票 $(basename "$TICKET") ${PICK_ERR}，不猜"
  IID="$PICK_IID"

  if [ -n "$CODE_URL" ]; then
    # 别仓链接：按 remote 去注册表反查 path（大小写 / .git / https 与 ssh 写法先归一）
    MISS_REMOTE=""
    reg_out="$(python3 - "$BOT_PROJECTS" "$CODE_URL" <<'PY'
import re
import sys

reg, link = sys.argv[1], sys.argv[2]


def norm(u):
    u = u.strip().lower()
    u = re.sub(r"\.git$", "", u)
    u = re.sub(r"/+$", "", u)
    m = re.match(r"^[a-z+]+://(?:[^@/]+@)?([^/:]+)(?::\d+)?/(.+)$", u)
    if m:
        return m.group(1) + "/" + m.group(2).strip("/")
    m = re.match(r"^(?:[^@/]+@)?([^:/]+):(.+)$", u)
    if m:
        return m.group(1) + "/" + m.group(2).strip("/")
    return u


m = re.match(r"^(.*?)(?:/-)?/(?:pull|merge_requests)/\d+$", link.rstrip("/"))
want = norm(m.group(1) if m else link)
try:
    lines = open(reg, encoding="utf-8", errors="replace").read().splitlines()
except OSError:
    lines = []
path = ""
for line in lines:
    if not line.lstrip().startswith("|"):
        continue
    cols = [c.strip() for c in line.strip().strip("|").split("|")]
    if len(cols) < 3 or not set(cols[0]) - set("-: "):
        continue
    if norm(cols[2]) == want:
        path = cols[1]
        break
if path:
    print("PATH=" + path)
    print("REMOTE=" + want)
else:
    print("MISS=" + want)
PY
)"
    CODE_REPO=""
    while IFS='=' read -r rk rv; do
      case "$rk" in
        PATH) CODE_REPO="$rv" ;;
        REMOTE) REMOTE="$rv" ;;
        MISS) MISS_REMOTE="$rv" ;;
      esac
    done <<<"$reg_out"
    if [ -z "$CODE_REPO" ]; then
      echo "ERROR: MR 链接所在仓的 remote 不在注册表 ${BOT_PROJECTS}（${MISS_REMOTE:-$CODE_URL}）；先登记，不猜路径" >&2
      echo "error=unregistered-remote" >&2
      exit 1
    fi
    [ -d "$CODE_REPO" ] || {
      echo "ERROR: 注册表登记的 path 不存在：$CODE_REPO" >&2
      echo "error=code-repo-missing" >&2
      exit 2
    }
    CROSS=1
  fi
fi

pick_name="-"
[ -n "$TICKET" ] && pick_name="$(basename "$TICKET")"
echo "PICK ticket=$pick_name iid=$IID code_repo=$CODE_REPO remote=$REMOTE"
[ "$CROSS" -eq 1 ] && echo "CROSS-REPO ticket_repo=$TICKET_REPO"

if [ "$DRY_RUN" -eq 1 ]; then
  [ "$CLAIMED" -eq 1 ] && "$CLAIM" release merge "$TICKET_REPO" >/dev/null 2>&1
  echo "DRY-RUN 只解析：未合并、未改票、未 fetch 分支、未建 worktree"
  exit 0
fi

# 之后所有 MR 操作（MR 状态、门禁、复测、合并、合并后复测）都跑在代码仓
REPO="$CODE_REPO"
[ "$REPO" = "$TICKET_REPO" ] || derive_remote "$REPO"

# ---- 0.5 已合并但票没 done（幂等恢复） --------------------------------------
read -r pre_state pre_sha pre_target < <(mr_state) || true
ALREADY=0
msha=""
sha=""
cmd=""
tests=""
SCRATCH_NORM=""
if [ "$pre_state" = "merged" ] && [ -n "$pre_sha" ]; then
  ALREADY=1
  msha="$pre_sha"
  target="${pre_target:-main}"
  echo "SKIP already merged !$IID sha=${msha:0:8}（直接复验 + 收口）"
else
  # ---- 0.8 票面归一：分支上的票面取 main 版，再进门禁（owner 2026-12-12 批准）----
  # 只动 .scratch/<slug>/issues/*.md 与 spec.md；夹具、架构稿、原型页不碰。
  # 这样票面冲突在合并前就消失，不必退回 Dev；推送是非 force 的普通提交。
  SCRATCH_NORM=""
  tgt="${pre_target:-main}"
  if [ "$CROSS" -eq 1 ]; then
    echo "SCRATCH SKIP cross-repo: 票面在票仓，代码仓 $REPO 没有票面可归一"
    head_branch=""
  elif [ "$PROVIDER" = github ]; then
    pr_json="$(gh api "repos/$slug/pulls/$IID" 2>/dev/null)"
    head_branch="$(printf '%s' "$pr_json" |
      python3 -c 'import json,sys;d=json.load(sys.stdin);print((d.get("head") or {}).get("ref") or "")' 2>/dev/null)"
    same_repo="$(printf '%s' "$pr_json" |
      python3 -c 'import json,sys
d=json.load(sys.stdin)
h=((d.get("head") or {}).get("repo") or {}).get("full_name")
b=((d.get("base") or {}).get("repo") or {}).get("full_name")
print("yes" if h and h==b else "no")' 2>/dev/null)"
    ref="refs/pull/$IID/head"
  else
    head_branch="$(glab api "projects/$enc/merge_requests/$IID" 2>/dev/null |
      python3 -c 'import json,sys;print(json.load(sys.stdin).get("source_branch") or "")' 2>/dev/null)"
    same_repo="yes"
    ref="$head_branch"
  fi
  if [ -n "$head_branch" ]; then
    git -C "$REPO" fetch --quiet "$GIT_REMOTE" "$tgt" 2>/dev/null || true
    tgt_sha="$(git -C "$REPO" rev-parse FETCH_HEAD 2>/dev/null || true)"
    git -C "$REPO" fetch --quiet "$GIT_REMOTE" "$ref" 2>/dev/null || true
    head_sha="$(git -C "$REPO" rev-parse FETCH_HEAD 2>/dev/null || true)"
    base_sha=""
    [ -n "$tgt_sha" ] && [ -n "$head_sha" ] &&
      base_sha="$(git -C "$REPO" merge-base "$tgt_sha" "$head_sha" 2>/dev/null || true)"
    face_files=""
    [ -n "$base_sha" ] && face_files="$(git -C "$REPO" diff --name-only "$base_sha" "$head_sha" 2>/dev/null |
      grep -E '^\.scratch/[^/]+/(issues/.+\.md|spec\.md)$' || true)"
    if [ -n "$face_files" ]; then
      if [ "$same_repo" != "yes" ]; then
        warn "票面改动在跨仓 PR 分支上，不能代改；若冲突需人工让分支取 main 版"
      else
        NW="$(mktemp -d)"
        if git -C "$REPO" worktree add --detach "$NW" "$head_sha" >/dev/null 2>&1; then
          n=0
          while IFS= read -r f; do
            [ -n "$f" ] || continue
            if git -C "$NW" cat-file -e "$tgt_sha:$f" 2>/dev/null; then
              git -C "$NW" checkout --quiet "$tgt_sha" -- "$f" || warn "票面 $f 取 main 版失败"
            else
              git -C "$NW" rm -q --ignore-unmatch -- "$f" || warn "票面 $f 删除失败"
            fi
            n=$((n + 1))
          done <<<"$face_files"
          rc_norm=0
          if [ -z "$(git -C "$NW" status --porcelain)" ]; then
            : # 分支票面已与 main 一致，无需提交
          elif git -C "$NW" commit --quiet -m "chore(scratch): 票面取 main 版（$n 个文件，PR 不导入分支票面）"; then
            if git -C "$NW" push --quiet "$GIT_REMOTE" "HEAD:$head_branch"; then
              SCRATCH_NORM="$n"
              echo "SCRATCH NORMALIZE $n ticket file(s) 取 main 版，已推到分支 $head_branch"
              did "scratch-normalize"
            else
              rc_norm=1
            fi
          else
            rc_norm=2
          fi
          git -C "$REPO" worktree remove --force "$NW" >/dev/null 2>&1 || rm -rf "$NW"
          [ "$rc_norm" -eq 1 ] && fail scan "票面归一提交推送被拒（分支在动？），未合并"
          [ "$rc_norm" -eq 2 ] && warn "票面归一提交失败，继续进门禁"
        else
          warn "建不了临时 worktree，票面未归一"
        fi
      fi
    fi
  fi

  # ---- 1. GATE ----
  # 门禁跑在代码仓，但票面验收框要读票仓的票 → 第三参数把票仓透传过去
  gate_out="$("$BIN/merge-gate.sh" "$IID" "$REPO" "$TICKET_REPO" 2>&1)"
  gate_rc=$?
  if [ "$gate_rc" -ne 0 ]; then
    printf '%s\n' "$gate_out" | tail -n 15
    [ "$gate_rc" -eq 2 ] && fail gate "门禁取数失败（环境/凭据），未合并"
    case "$gate_out" in
      *"仅在票面"*) fail gate "冲突仅在票面文件（非代码）：未合并，也不退回 Dev；分支票面无法代改（跨仓/推送被拒）" ;;
    esac
    fail gate "门禁未通过，未合并"
  fi
  sha="$(printf '%s' "$gate_out" | sed -n 's/.*full_sha=\([0-9a-f]*\).*/\1/p' | tail -1)"
  target="$(printf '%s' "$gate_out" | sed -n 's/.* target=\([^ ]*\).*/\1/p' | tail -1)"
  [ -n "$target" ] || target="main"
  echo "GATE OK !$IID sha=${sha:0:8} target=$target"

  # ---- 2. TEST（MR head） ----
  v_out="$("$BIN/merge-verify.sh" "$IID" "$REPO" 2>&1)"
  case "$v_out" in
    *"VERIFY PASS"*) ;;
    *)
      printf '%s\n' "$v_out" | tail -n 12
      fail test "MR head 复测未通过，未合并"
      ;;
  esac
  v_line="$(printf '%s\n' "$v_out" | grep -E '^VERIFY PASS' | tail -1)"
  if [ -n "$sha" ]; then
    case "$v_line" in
      *"sha=${sha:0:8}"*) ;;
      *) fail test "复测的 SHA 与门禁读到的 head 不一致（MR 动了？），未合并" ;;
    esac
  fi
  cmd="$(printf '%s' "$v_line" | sed -n 's/.*cmd="\([^"]*\)".*/\1/p')"
  tests="$(printf '%s' "$v_line" | sed -n 's/.*tests=\([^ ]*\).*/\1/p')"
  echo "TEST OK sha=${sha:0:8} cmd=\"${cmd:-?}\" tests=${tests:-?}"

  # ---- 3. MERGE ----
  # 记下合并前的 target：票面还原要用它取 main 版内容
  git -C "$REPO" fetch --quiet "$GIT_REMOTE" "$target" 2>/dev/null && prev_sha="$(git -C "$REPO" rev-parse FETCH_HEAD)" || prev_sha=""
  cd "$REPO" || { echo "ERROR: cannot cd $REPO" >&2; exit 2; }
  if [ "$PROVIDER" = github ]; then
    # 合并方式按仓设置选：优先真 merge commit，其次 squash/rebase（会 warn 出来）
    method="$(gh api "repos/$slug" --jq \
      'if .allow_merge_commit then "--merge" elif .allow_squash_merge then "--squash" else "--rebase" end' 2>/dev/null)"
    [ -n "$method" ] || method="--merge"
    [ "$method" = "--merge" ] || warn "仓不允许 merge commit，改用 ${method}（丢掉合并点）"
    m_out="$(gh pr merge "$IID" -R "$slug" "$method" 2>&1)"
    m_rc=$?
  else
    m_out="$(glab mr merge "$IID" --remove-source-branch --auto-merge=false --yes 2>&1)"
    m_rc=$?
  fi
  if [ "$m_rc" -ne 0 ]; then
    printf '%s\n' "$m_out" | tail -n 6
    fail merge "$([ "$PROVIDER" = github ] && echo 'gh pr merge' || echo 'glab mr merge') 返回 ${m_rc}（不重试，读上面的 stderr）"
  fi

  # ---- 4a. 等 MR 变 merged ----
  state=""
  for _ in 1 2 3 4 5 6 7 8 9 10 11 12; do
    read -r state msha _ < <(mr_state) || true
    if [ "$state" = "merged" ]; then
      [ -n "$msha" ] && break
      sleep 2
      continue
    fi
    sleep 5
  done
  [ "$state" = "merged" ] || fail postmerge "轮询 60s 后 MR 仍未 merged（state=${state:-unknown}）"
  [ -n "$msha" ] || fail postmerge "MR 已 merged 但没有 merge_commit_sha"

  # 源分支删除：跨仓 PR 的 head 在别人仓里，不碰；本地分支交给 CLOSE 的 worktree 清理
  if [ "$PROVIDER" = github ]; then
    srcb="$(gh api "repos/$slug/pulls/$IID" --jq \
      'if ((.head.repo.full_name // "") == (.base.repo.full_name // "")) and .head.ref != .base.ref then .head.ref else "" end' 2>/dev/null)"
    if [ -n "$srcb" ]; then
      gh api -X DELETE "repos/$slug/git/refs/heads/$srcb" >/dev/null 2>&1 ||
        warn "远端源分支 $srcb 删除失败（不影响合并结果）"
    fi
  fi
fi

# ---- 4b. main 上按 merge commit 复验 ----
git -C "$REPO" fetch --quiet "$GIT_REMOTE" "$target" 2>/dev/null || true
p_out="$("$BIN/merge-verify.sh" --sha "$msha" "$REPO" 2>&1)"
case "$p_out" in
  *"VERIFY PASS"*) ;;
  *)
    printf '%s\n' "$p_out" | tail -n 12
    fail postmerge "main 上复测 ${msha:0:8} 未通过（MR 已合并，需人工介入）"
    ;;
esac
p_line="$(printf '%s\n' "$p_out" | grep -E '^VERIFY PASS' | tail -1)"
: "${cmd:=$(printf '%s' "$p_line" | sed -n 's/.*cmd="\([^"]*\)".*/\1/p')}"
: "${tests:=$(printf '%s' "$p_line" | sed -n 's/.*tests=\([^ ]*\).*/\1/p')}"
echo "MERGE OK !$IID merge_commit=${msha:0:8}"
echo "MAIN OK $p_line"

# ---- 4c. 票面取 main 版（策略 2026-12-12：PR 分支不带 .scratch 票面）--------
# 分支把票面带进 main 时，还原成合并前 main 的内容并单独推一个提交；代码目录（含 .scratch 里的 fixtures）不碰。
STRIP=""
if [ "$CROSS" -eq 1 ]; then
  echo "SCRATCH SKIP cross-repo: 票面在票仓，代码仓 main 没有票面要还原"
elif [ -n "${prev_sha:-}" ] && [ -n "$msha" ]; then
  face_files="$(git -C "$REPO" diff --name-only "$prev_sha" "$msha" 2>/dev/null |
    grep -E '^\.scratch/[^/]+/(issues/.+\.md|spec\.md)$' || true)"
  if [ -n "$face_files" ]; then
    SW="$(mktemp -d)"
    if git -C "$REPO" worktree add --detach "$SW" "$msha" >/dev/null 2>&1; then
      n=0
      while IFS= read -r f; do
        [ -n "$f" ] || continue
        if git -C "$SW" cat-file -e "$prev_sha:$f" 2>/dev/null; then
          git -C "$SW" checkout --quiet "$prev_sha" -- "$f" || warn "还原票面 $f 失败"
        else
          git -C "$SW" rm -q --ignore-unmatch -- "$f" || warn "删除新增票面 $f 失败"
        fi
        n=$((n + 1))
      done <<<"$face_files"
      if [ -z "$(git -C "$SW" status --porcelain)" ]; then
        : # 分支票面与 main 一致，无需提交
      elif git -C "$SW" commit --quiet -m "chore(scratch): 票面取 main 版（$n 个文件，PR 不导入分支票面）"; then
        if git -C "$SW" push --quiet "$GIT_REMOTE" "HEAD:$target"; then
          STRIP="$n"
          echo "SCRATCH STRIP $n ticket file(s) 取 main 版，未导入分支票面"
          did "scratch-strip"
        else
          warn "票面还原提交推送被拒（本地 $(git -C "$SW" log -1 --format=%h)），main 上带了分支票面"
        fi
      else
        warn "票面还原提交失败"
      fi
      git -C "$REPO" worktree remove --force "$SW" >/dev/null 2>&1 || rm -rf "$SW"
    else
      warn "建不了临时 worktree，未还原票面（main 可能带了分支票面改动）"
    fi
  fi
fi

cur="$(git -C "$REPO" rev-parse --abbrev-ref HEAD 2>/dev/null)"
if [ "$cur" = "$target" ]; then
  if git -C "$REPO" pull --ff-only --quiet "$GIT_REMOTE" "$target" >/dev/null 2>&1; then
    did "pull"
  else
    warn "pull --ff-only 失败"
  fi
else
  warn "共享 checkout 在 $cur 而非 $target"
fi

# ---- 5. MR 留证据（幂等：已有同 sha 的 note 就跳过） ------------------------
note_body="merged by merge-butler at ${msha:0:7}; ${cmd:-npm test} ${tests:+${tests} }PASS"
[ -n "$STRIP" ] && note_body="${note_body}; 票面取 main 版（${STRIP} 个文件，PR 不导入分支票面）"
[ -n "$SCRATCH_NORM" ] && note_body="${note_body}; 分支票面已归一取 main 版（${SCRATCH_NORM} 个文件）"
if [ "$PROVIDER" = github ]; then
  if gh api "repos/$slug/issues/$IID/comments?per_page=100" --paginate \
    --jq '.[].body' 2>/dev/null | grep -q "${msha:0:7}"; then
    echo "NOTE SKIP !$IID already noted"
  elif gh pr comment "$IID" -R "$slug" --body "$note_body" >/dev/null 2>&1; then
    echo "NOTE OK !$IID"
    did "mr-note"
  else
    warn "PR note 失败"
  fi
elif glab api "projects/$enc/merge_requests/$IID/notes?per_page=100" 2>/dev/null |
  grep -q "${msha:0:7}"; then
  echo "NOTE SKIP !$IID already noted"
else
  if glab mr note "$IID" -m "$note_body" >/dev/null 2>&1; then
    echo "NOTE OK !$IID"
    did "mr-note"
  else
    warn "MR note 失败"
  fi
fi

# ---- 6. CLOSE ----
if [ "$NO_CLOSE" -eq 1 ]; then
  echo "CLOSE SKIPPED (--no-close) merge_commit=${msha:0:7}"
  echo "MERGE-ONCE DONE $((SECONDS - START))s iid=$IID sha=${msha:0:7} tests=${tests:-?} did=${DID:-none} warnings=${WARN:-none}"
  echo "NO RECHECK: pull / mr-note 已由脚本完成，不要再查；未收口是 --no-close 的要求。"
  exit 0
fi

[ -n "$TICKET" ] || TICKET="$(grep -rlE "(merge_requests|pull)/${IID}([^0-9]|$)" "$TICKET_REPO"/.scratch/*/issues/*.md 2>/dev/null | head -1)"
[ -n "$TICKET" ] || fail close "找不到引用 !$IID 的票"
base="$(basename "$TICKET")"
ID="${base%%-*}"
STEM="${base%.md}" # worktree 显示名通常就是票文件名去掉 .md（如 09-docs）
SLUG="$(printf '%s' "${TICKET#"$TICKET_REPO"/}" | awk -F/ '{print $2}')"
[ -f "$TICKET_REPO/scripts/ticket.sh" ] ||
  fail close "票仓没有 scripts/ticket.sh，按 phases/close.md 手动收口（MR 已合并并通过 main 复测 ${msha:0:7}）"

st="$(sed -n 's/^\*\*Status:\*\* *\(.*\)$/\1/p' "$TICKET" | tail -1 | tr -d '\r' | tr 'A-Z' 'a-z')"
[ "$st" = "ready-to-merge" ] ||
  fail close "票 $base 状态已是 ${st:-missing}（别的 session 动过？），未改票；MR 已合并 ${msha:0:7}"

c_out="$( (cd "$TICKET_REPO" &&
  scripts/ticket.sh close "$ID" --local ".scratch/$SLUG/issues" \
    --body "MR !$IID merged by merge-butler at ${msha:0:7}; tests: ${cmd:-?} PASS") 2>&1)"
c_rc=$?
if [ "$c_rc" -ne 0 ]; then
  printf '%s\n' "$c_out" | tail -n 8
  fail close "scripts/ticket.sh close 返回 ${c_rc}；MR 已合并 ${msha:0:7}"
fi
perl -pi -e 's/^(- 阶段：).*merge.*$/$1merge → done/' "$TICKET"

# 只提交这张票，不把别的 session 的 .scratch 改动一起卷进去
git -C "$TICKET_REPO" add -- "$TICKET"
if git -C "$TICKET_REPO" diff --cached --quiet; then
  warn "票改动无 diff（可能已 done）"
else
  git -C "$TICKET_REPO" commit --quiet -m "ticket($ID): done (MR !$IID merged by merge-butler)" ||
    fail close "git commit 失败；MR 已合并 ${msha:0:7}"
  # 显式推默认分支：共享 checkout 的本地分支未必有 upstream。
  # 同仓沿用 MR 的 target；跨仓票仓有自己的分支，按票仓当前分支推。
  TICKET_BRANCH="$target"
  [ "$CROSS" -eq 0 ] || TICKET_BRANCH="$(git -C "$TICKET_REPO" rev-parse --abbrev-ref HEAD 2>/dev/null)"
  case "$TICKET_BRANCH" in "" | HEAD) TICKET_BRANCH=main ;; esac
  if ! git -C "$TICKET_REPO" push --quiet "$T_REMOTE" "$TICKET_BRANCH"; then
    git -C "$TICKET_REPO" pull --ff-only --quiet "$T_REMOTE" "$TICKET_BRANCH" >/dev/null 2>&1 || true
    git -C "$TICKET_REPO" push --quiet "$T_REMOTE" "$TICKET_BRANCH" ||
      fail close "push 被拒：票已本地提交 $(git -C "$TICKET_REPO" log -1 --format=%h) 但未推送，需人工"
  fi
  did "push"
fi
done_commit="$(git -C "$TICKET_REPO" log -1 --format=%h)"

wt_path=""
wt_name=""
if command -v orca >/dev/null 2>&1; then
  wt_json="$(orca worktree list --json 2>/dev/null || true)"
  IFS=$'\t' read -r wt_name wt_path < <(printf '%s' "$wt_json" | python3 -c '
import json, sys
stem, prefix = sys.argv[1], sys.argv[2]
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for w in (d.get("result") or {}).get("worktrees") or []:
    dn = w.get("displayName") or ""
    if dn == stem or dn.startswith(prefix + "-"):
        print(dn, w.get("path") or "", sep="\t")
        break
' "$STEM" "$ID") || true
fi
if [ -n "$wt_path" ]; then
  # 只清理代码仓的 worktree（跨仓时同名的票仓 worktree 不该删、更不该删它的分支）
  wt_slug="$(printf '%s' "$(git -C "$wt_path" remote get-url origin 2>/dev/null)" |
    sed -E 's#^[a-z+]+://[^/]+/##; s#^[^@]+@[^:]+:##; s#\.git$##')"
  if [ -n "$wt_slug" ] && [ "$wt_slug" != "$slug" ]; then
    warn "worktree ${wt_name} 属于 ${wt_slug}（不是代码仓 ${slug}），未清理"
  elif [ -n "$(git -C "$wt_path" status --short 2>/dev/null)" ]; then
    warn "worktree $wt_name 有未提交改动，未清理"
  elif orca worktree rm --worktree "name:$wt_name" --delete-branch >/dev/null 2>&1; then
    did "worktree"
  else
    warn "worktree $wt_name 清理失败"
  fi
fi

if "$CLAIM" release merge "$TICKET_REPO" >/dev/null 2>&1; then
  did "release"
else
  warn "扫描锁释放失败"
fi

echo "CLOSE OK ticket=$ID commit=$done_commit"

# ---- 6.5 合并后回流评估（只调用一次 post-merge-followup.sh notify） --------
# 评估/去重/发送/留 pending 全在 post-merge-followup.sh；这里不重试、不直发 handoff、
# 不碰去重账本。回流失败只打一行 FOLLOWUP warn，不改变合并结果与退出码。
FOLLOWUP_TIMEOUT="${MERGE_FOLLOWUP_TIMEOUT:-90}"
case "$FOLLOWUP_TIMEOUT" in '' | *[!0-9]*) FOLLOWUP_TIMEOUT=90 ;; esac
[ "$FOLLOWUP_TIMEOUT" -gt 0 ] || FOLLOWUP_TIMEOUT=90

followup_notify() {
  local bin="${POST_MERGE_BIN:-}" files_tmp out_tmp rc pid ticks waited i
  local status reason key msg_id detail
  if [ -z "$bin" ]; then
    if [ -f "$HOME/.orca/bin/post-merge-followup.sh" ]; then
      bin="$HOME/.orca/bin/post-merge-followup.sh"
    else
      bin="$TICKET_REPO/scripts/post-merge-followup.sh"
    fi
  fi
  if [ ! -f "$bin" ]; then
    printf 'FOLLOWUP warn evaluator_not_found=%s; handoff 发送与去重只在 post-merge-followup.sh\n' "$bin"
    return 0
  fi
  files_tmp="$(mktemp "${TMPDIR:-/tmp}/merge-followup-files.XXXXXX" 2>/dev/null)" || files_tmp=""
  out_tmp="$(mktemp "${TMPDIR:-/tmp}/merge-followup-out.XXXXXX" 2>/dev/null)" || out_tmp=""
  if [ -z "$files_tmp" ] || [ -z "$out_tmp" ]; then
    [ -n "$files_tmp" ] && rm -f "$files_tmp"
    [ -n "$out_tmp" ] && rm -f "$out_tmp"
    printf 'FOLLOWUP warn mktemp_failed; handoff 发送与去重只在 post-merge-followup.sh\n'
    return 0
  fi
  # --files 用合并点第一父 diff（msha^1..msha），不复用 prev_sha（票面还原基准）。
  git -C "$REPO" diff --name-only "$msha^1" "$msha" > "$files_tmp" 2>/dev/null || : > "$files_tmp"
  bash "$bin" notify --trigger merge --project "$TICKET_REPO" --ticket "$ID" \
    --mr "$IID" --commit "$msha" --files "$files_tmp" >"$out_tmp" 2>&1 &
  pid=$!
  ticks=$((FOLLOWUP_TIMEOUT * 10))
  waited=0
  while kill -0 "$pid" 2>/dev/null; do
    if [ "$waited" -ge "$ticks" ]; then
      kill -TERM "$pid" 2>/dev/null || true
      i=0
      while kill -0 "$pid" 2>/dev/null && [ "$i" -lt 20 ]; do
        sleep 0.05
        i=$((i + 1))
      done
      kill -KILL "$pid" 2>/dev/null || true
      wait "$pid" 2>/dev/null || true
      rm -f "$files_tmp" "$out_tmp"
      printf 'FOLLOWUP warn timeout=%ss; handoff 发送与去重只在 post-merge-followup.sh\n' "$FOLLOWUP_TIMEOUT"
      return 0
    fi
    sleep 0.1
    waited=$((waited + 1))
  done
  wait "$pid" 2>/dev/null
  rc=$?
  status="$(sed -n 's/^followup=//p' "$out_tmp" 2>/dev/null | head -1 | tr -d '\r')"
  reason="$(sed -n 's/^reason=//p' "$out_tmp" 2>/dev/null | head -1 | tr -d '\r')"
  key="$(sed -n 's/^key=//p' "$out_tmp" 2>/dev/null | head -1 | tr -d '\r')"
  msg_id="$(sed -n 's/^msg_id=//p' "$out_tmp" 2>/dev/null | head -1 | tr -d '\r')"
  rm -f "$files_tmp" "$out_tmp"
  if [ "$rc" -ne 0 ]; then
    detail="evaluator_rc=$rc"
    [ -n "$reason" ] && detail="$detail reason=$reason"
    printf 'FOLLOWUP warn %s; handoff 发送与去重只在 post-merge-followup.sh\n' "$detail"
    return 0
  fi
  case "$status" in
    sent)
      detail="key=${key:--}"
      [ -n "$msg_id" ] && detail="$detail msg_id=$msg_id"
      printf 'FOLLOWUP sent %s\n' "$detail"
      ;;
    duplicate)
      detail="key=${key:--}"
      [ -n "$reason" ] && detail="$detail reason=$reason"
      printf 'FOLLOWUP duplicate %s\n' "$detail"
      ;;
    noop)
      detail="reason=${reason:-no-hit}"
      printf 'FOLLOWUP noop %s\n' "$detail"
      ;;
    *)
      detail="followup=${status:-missing}"
      [ -n "$reason" ] && detail="$detail reason=$reason"
      printf 'FOLLOWUP warn %s; handoff 发送与去重只在 post-merge-followup.sh\n' "$detail"
      ;;
  esac
  return 0
}

followup_notify
echo "MERGE-ONCE DONE $((SECONDS - START))s iid=$IID sha=${msha:0:7} tests=${tests:-?} did=${DID:-none} warnings=${WARN:-none}"
echo "NO RECHECK: pull / push / worktree / release / mr-note 已由脚本完成；不要再 pull、不要查 worktree、不要重跑 git status，直接按 phases/report.md 汇报。"
