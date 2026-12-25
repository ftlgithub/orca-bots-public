#!/usr/bin/env bash
# Deterministic ticket operations for the ticket-runner skill.
#
# Backends:
#   local   one markdown file per ticket under .scratch/<slug>/issues/
#   github  issues labelled ready-for-agent, with native blocking links
#
# The script only selects, claims, comments on, releases, and closes tickets.
# It never implements the ticket. pstack does that.
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" 2>/dev/null && pwd)"
# 共享 predicate 单一源（状态转移 / 端口表），与 ticket.sh 同目录分发（缺则明确失败）。
PREDICATES_SH="$SCRIPT_DIR/predicates.sh"
if [ ! -f "$PREDICATES_SH" ]; then
  echo "error: 缺少同目录 predicates.sh（${PREDICATES_SH}）；请随 ticket.sh 一起分发/同步" >&2
  exit 2
fi
# shellcheck disable=SC1090
. "$PREDICATES_SH"
SCAN_CLAIM_DIR="${SCAN_CLAIM_DIR:-$HOME/.orca/scan-locks}"
SCAN_CLAIM_TTL="${SCAN_CLAIM_TTL_SECONDS:-720}"

COMMAND="${1:-}"
[ "$#" -gt 0 ] && shift

BACKEND=auto
LOCAL_DIR=""
REPO=""
BODY=""
BODY_FILE=""
NOTE=""
FORCE=0
ALLOW_BRANCH=0
BRIEF=0
ID=""
TARGET=""
NODE=""
PORT=""
ROUND=""
BADGE_CHECK=0
BADGE_PATHS=()

usage() {
  cat <<'EOF'
usage: ticket.sh <command> [options]

commands:
  next                 print the first startable ticket
  show <id> [--brief]  print the ticket body (--brief: status / MR / 验收摘要 / 交接尾段)
  claim <id>           assign the ticket and mark it in progress
  status <id> <state>  move the ticket to <state> (validated transition)
  status <id> --node <n> --port <pass|fail|spec> --round <claimed_at>
                       resolve <state> from this round's snapshot in the scan
                       lock, then apply the same transition check
  comment <id>         append a comment
  release <id>         return a claimed ticket to the ready state
  close <id>           comment with evidence and close the ticket
  badge [--check] <path>...
                       repair (or verify with --check) the status badge line
                       directly above **Status:** in each ticket file

options:
  --local <dir>        use local markdown tickets in <dir>
  --github             use GitHub issues
  --repo <owner/repo>  GitHub repository (default: infer from the clone)
  --body <text>        comment or evidence text
  --body-file <path>   read the text from a file
  --note <text>        append ", <text>" to the status commit subject
  --node <n>           node id for the snapshot-driven status form
  --port <p>           pass | fail | spec (requires --node and --round)
  --round <claimed_at> round id to verify against the snapshot's claimed_at
  --allow-branch       write even when HEAD is not the default branch
  --force              close even when acceptance boxes are unchecked
  -h, --help           show this help

exit codes:
  0  success
  1  operation failed
  2  usage error
  3  no startable ticket
EOF
}

die() {
  printf 'error: %s\n' "$*" >&2
  exit 1
}

usage_error() {
  printf 'error: %s\n' "$*" >&2
  usage >&2
  exit 2
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --local)
      [ "$#" -ge 2 ] || usage_error "--local needs a directory"
      LOCAL_DIR="$2"
      BACKEND=local
      shift 2
      ;;
    --github)
      BACKEND=github
      shift
      ;;
    --repo)
      [ "$#" -ge 2 ] || usage_error "--repo needs owner/repo"
      REPO="$2"
      shift 2
      ;;
    --body)
      [ "$#" -ge 2 ] || usage_error "--body needs text"
      BODY="$2"
      shift 2
      ;;
    --body-file)
      [ "$#" -ge 2 ] || usage_error "--body-file needs a path"
      BODY_FILE="$2"
      shift 2
      ;;
    --check)
      BADGE_CHECK=1
      shift
      ;;
    --brief)
      BRIEF=1
      shift
      ;;
    --note)
      [ "$#" -ge 2 ] || usage_error "--note needs text"
      NOTE="$2"
      shift 2
      ;;
    --node)
      [ "$#" -ge 2 ] || usage_error "--node needs a node id"
      NODE="$2"
      shift 2
      ;;
    --port)
      [ "$#" -ge 2 ] || usage_error "--port needs pass, fail or spec"
      PORT="$2"
      shift 2
      ;;
    --round)
      [ "$#" -ge 2 ] || usage_error "--round needs the snapshot claimed_at"
      ROUND="$2"
      shift 2
      ;;
    --allow-branch)
      ALLOW_BRANCH=1
      shift
      ;;
    --force)
      FORCE=1
      shift
      ;;
    -h | --help)
      usage
      exit 0
      ;;
    --)
      shift
      break
      ;;
    -*)
      usage_error "unknown option: $1"
      ;;
    *)
      if [ "$COMMAND" = badge ]; then
        BADGE_PATHS+=("$1")
      elif [ -z "$ID" ]; then
        ID="$1"
      elif [ -z "$TARGET" ]; then
        TARGET="$1"
      else
        usage_error "unexpected argument: $1"
      fi
      shift
      ;;
  esac
done

read_body() {
  if [ -n "$BODY_FILE" ]; then
    [ -f "$BODY_FILE" ] || die "body file not found: $BODY_FILE"
    [ -z "$BODY" ] || die "use either --body or --body-file, not both"
    BODY="$(cat "$BODY_FILE")"
  fi
}

# Tickets are the shared handoff channel: every bot reads them from the default
# branch, so every write has to land there. A feature branch that carries ticket
# edits is invisible to the other bots and conflicts on merge.
# 读项目注册表 default_branch（按真实路径匹配；注册表不存在/未登记返回空）。
registry_default_branch() { # <project-root>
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

# 默认分支：TICKET_DEFAULT_BRANCH env > 注册表 default_branch（权威）> 本地 origin/HEAD > main。
default_branch() {
  local name="${TICKET_DEFAULT_BRANCH:-}" repo_root
  if [ -z "$name" ] && git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    repo_root="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
    name="$(registry_default_branch "$repo_root")"
  fi
  if [ -z "$name" ] && git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    name="$(git symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null | sed 's|^origin/||')"
  fi
  printf '%s' "${name:-main}"
}

default_worktree_of() {
  local branch="$1" path=""
  while IFS= read -r line; do
    case "$line" in
      "worktree "*) path="${line#worktree }" ;;
      "branch refs/heads/$branch")
        printf '%s\n' "$path"
        return 0
        ;;
      "") path="" ;;
    esac
  done < <(git worktree list --porcelain 2>/dev/null)
  return 1
}

enter_default_worktree() {
  [ "$ALLOW_BRANCH" -eq 1 ] && return 0
  git rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0
  local branch current target suffix
  branch="$(default_branch)"
  current="$(git rev-parse --abbrev-ref HEAD 2>/dev/null)"
  [ "$current" = "$branch" ] && return 0
  target="$(default_worktree_of "$branch")" ||
    die "HEAD 是 ${current}，票只能写在 ${branch}；没有 ${branch} 的 worktree，先把共享 checkout 切回 ${branch}（或加 --allow-branch）"
  case "$LOCAL_DIR" in
    *".scratch/"*)
      suffix="${LOCAL_DIR#*.scratch/}"
      LOCAL_DIR="${target}/.scratch/${suffix}"
      ;;
  esac
  cd "$target" || die "无法进入 $target"
  printf 'note: 在 %s（%s worktree）写票；当前 checkout 在 %s\n' \
    "$target" "$branch" "$current" >&2
}

require_default_branch() {
  [ "$ALLOW_BRANCH" -eq 1 ] && return 0
  git rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0
  local branch current target
  branch="$(default_branch)"
  current="$(git rev-parse --abbrev-ref HEAD 2>/dev/null)"
  [ "$current" = "$branch" ] && return 0
  target="$(default_worktree_of "$branch")" || target=""
  die "HEAD 是 ${current}，票只能写在 ${branch}；请在 ${target:-一个 ${branch} 的 checkout} 里重跑这条命令（或加 --allow-branch）"
}

pull_default_branch() {
  git rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0
  git rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' >/dev/null 2>&1 || return 0
  git pull --ff-only --quiet ||
    die "git pull --ff-only 失败：共享 checkout 有本地改动或已分叉，先处理再写票"
}

commit_and_push() {
  local file="$1" message="$2" branch
  git rev-parse --is-inside-work-tree >/dev/null 2>&1 || return 0
  branch="$(git rev-parse --abbrev-ref HEAD)"
  git add -- "$file" || die "git add 失败：$file"
  git commit --quiet -m "$message" -- "$file" || die "git commit 失败：$file"
  if ! git push --quiet origin "$branch"; then
    git pull --rebase --quiet || {
      git rebase --abort >/dev/null 2>&1
      die "push 被拒，rebase 也失败：手工处理后再推送"
    }
    git push --quiet origin "$branch" || die "push 被拒：检查分支保护或并发写入"
  fi
  git log -1 --format='commit %h %s'
}

need_id() {
  [ -n "$ID" ] || usage_error "$COMMAND needs a ticket id"
}

need_target() {
  [ -n "$TARGET" ] || usage_error "$COMMAND needs a target state"
}

detect_backend() {
  [ "$BACKEND" = auto ] || return 0
  if [ -n "$LOCAL_DIR" ]; then
    BACKEND=local
    return 0
  fi

  local dirs count
  dirs="$(find . -maxdepth 3 -type d -path './.scratch/*/issues' 2>/dev/null | LC_ALL=C sort)"
  count="$(printf '%s\n' "$dirs" | grep -c . || true)"
  if [ "$count" -eq 1 ]; then
    BACKEND=local
    LOCAL_DIR="$dirs"
  else
    BACKEND=github
  fi
}

lower() {
  printf '%s' "$1" | tr '[:upper:]' '[:lower:]'
}

local_files() {
  [ -d "$LOCAL_DIR" ] || die "local ticket directory not found: $LOCAL_DIR"
  find "$LOCAL_DIR" -maxdepth 1 -type f -name '*.md' | LC_ALL=C sort
}

local_number() {
  basename "$1" | sed -n 's/^\([0-9][0-9]*\).*/\1/p'
}

normalize_number() {
  printf '%s' "$1" | sed 's/^0*//'
}

local_title() {
  sed -n 's/^# //p' "$1" | head -n 1 | sed 's/^[0-9][0-9]*:[[:space:]]*//'
}

local_field() { # file field
  sed -n "s/^\*\*$2:\*\*[[:space:]]*//p" "$1" | head -n 1
}

# Status badge line (A-spec, item 51; emoji-only since item 52): the line directly
# above **Status:** is "> <emoji>" with no status text (the Status line below carries
# the raw value). It never starts with **Status:**, so every anchored parser
# (ticket-watch status_of, dev-precheck counters, scan-claim) reads the untouched
# Status line. Unknown statuses render ⚪. Every writer that sets **Status:** must
# call sync_badge.
badge_for() {
  # lowercased status -> emoji
  case "$1" in
    done) printf '🟢' ;;
    ready-for-agent) printf '🔵' ;;
    in-progress) printf '🟡' ;;
    in-review) printf '🟣' ;;
    review-approved) printf '✅' ;;
    ready-to-merge) printf '🚀' ;;
    changes-requested) printf '🔴' ;;
    needs-spec-rework) printf '🟠' ;;
    needs-decision) printf '❓' ;;
    hold) printf '⏸️' ;;
    *) printf '⚪' ;;
  esac
}

sync_badge() { # file raw_status_value
  local file="$1" raw="$2" tmp emoji
  emoji="$(badge_for "$(lower "$raw")")"
  tmp="$(mktemp "${file}.badge.XXXXXX")" || return 1
  awk -v badge="> $emoji" '
    # legacy two-token badges ("> <emoji> <status>") are accepted so backfill migrates them
    function is_badge(l) { return l ~ /^> [^ \t]+( [^ \t]+)?$/ }
    /^\*\*Status:\*\*/ {
      if (have && !is_badge(pending)) print pending
      if (!inserted) { print badge; inserted = 1 }
      print
      pending = ""
      have = 0
      seen = 1
      next
    }
    {
      # Drop stray badges in the header block (e.g. left above a Worktree line
      # inserted after the badge); body quotes after Status are untouched.
      if (!seen && is_badge($0)) next
      if (have) print pending
      pending = $0
      have = 1
    }
    END { if (have) print pending }
  ' "$file" >"$tmp" || { rm -f "$tmp"; return 1; }
  cat "$tmp" >"$file" || { rm -f "$tmp"; return 1; }
  rm -f "$tmp"
}

badge_actual() { # file -> line directly above the first Status line (empty if none)
  awk '/^\*\*Status:\*\*/ { if (NR > 1) print prev; exit } { prev = $0 }' "$1"
}

local_badge() {
  local check=0 total=0 fixed=0 bad=0 arg f raw exp act i
  local files=()
  if [ "${1:-}" = "--check" ]; then check=1; shift; fi
  [ "$#" -ge 1 ] || die "badge needs at least one file or directory"
  for arg in "$@"; do
    if [ -d "$arg" ]; then
      while IFS= read -r f; do files+=("$f"); done < <(find "$arg" -path '*/issues/*.md' -type f | sort)
    elif [ -f "$arg" ]; then
      files+=("$arg")
    else
      die "badge path not found: $arg"
    fi
  done
  for i in "${!files[@]}"; do
    f="${files[$i]}"
    raw="$(local_field "$f" Status)"
    [ -n "$raw" ] || continue
    total=$((total + 1))
    exp="> $(badge_for "$(lower "$raw")")"
    act="$(badge_actual "$f")"
    # Orphan badges in the header block (above a Worktree line) also count as drift.
    nbadges="$(awk '/^\*\*Status:\*\*/ { exit } /^> [^ \t]+( [^ \t]+)?$/ { c++ } END { print c + 0 }' "$f")"
    if [ "$check" -eq 1 ]; then
      if [ "$act" != "$exp" ] || [ "$nbadges" != "1" ]; then
        bad=$((bad + 1))
        printf 'BADGE-MISMATCH %s: expected [%s] actual [%s] header-badges=%s\n' "$f" "$exp" "$act" "$nbadges"
      fi
    elif [ "$act" != "$exp" ] || [ "$nbadges" != "1" ]; then
      sync_badge "$f" "$raw"
      act="$(badge_actual "$f")"
      nbadges="$(awk '/^\*\*Status:\*\*/ { exit } /^> [^ \t]+( [^ \t]+)?$/ { c++ } END { print c + 0 }' "$f")"
      if [ "$act" = "$exp" ] && [ "$nbadges" = "1" ]; then
        fixed=$((fixed + 1))
      else
        bad=$((bad + 1))
        printf 'BADGE-FAIL %s\n' "$f"
      fi
    fi
  done
  printf 'badge: checked %s ticket files, fixed %s, mismatched %s\n' "$total" "$fixed" "$bad"
  [ "$bad" -eq 0 ]
}

local_unchecked() {
  awk '
    /^## (Outcome|Comment|Release)/ { exit }
    /^[[:space:]]*- \[ \]/ { count++ }
    END { print count + 0 }
  ' "$1"
}

local_find_by_number() {
  local want f number
  local IFS=$' \t\n'
  want="$(normalize_number "$1")"
  for f in $(local_files); do
    number="$(local_number "$f")"
    [ -n "$number" ] || continue
    if [ "$(normalize_number "$number")" = "$want" ]; then
      printf '%s\n' "$f"
      return 0
    fi
  done
  return 1
}

local_find_by_id() {
  local id="$1" f base number title matches count
  local IFS=$' \t\n'
  if [ -f "$id" ]; then
    printf '%s\n' "$id"
    return 0
  fi

  number="$(printf '%s' "$id" | sed -n 's/^#\{0,1\}\([0-9][0-9]*\).*/\1/p')"
  if [ -n "$number" ]; then
    local_find_by_number "$number"
    return $?
  fi

  for f in $(local_files); do
    base="$(basename "$f")"
    case "$base" in
      "$id" | "$id".md | "$id"-* | "$id"-*.md)
        printf '%s\n' "$f"
        return 0
        ;;
    esac
  done

  matches=""
  count=0
  for f in $(local_files); do
    title="$(lower "$(local_title "$f")")"
    case "$title" in
      *"$(lower "$id")"*)
        matches="$f"
        count=$((count + 1))
        ;;
    esac
  done
  if [ "$count" -eq 1 ]; then
    printf '%s\n' "$matches"
    return 0
  fi
  return 1
}

local_resolve_blocker() {
  local ref="$1" number f title needle matches count
  local IFS=$' \t\n'
  ref="$(printf '%s' "$ref" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
  [ -z "$ref" ] && return 0
  case "$ref" in
    [Nn]one*) return 0 ;;
  esac

  number="$(printf '%s' "$ref" | sed -n 's/^#\{0,1\}\([0-9][0-9]*\).*/\1/p')"
  if [ -n "$number" ]; then
    local_find_by_number "$number"
    return $?
  fi

  needle="$(lower "$ref")"
  matches=""
  count=0
  for f in $(local_files); do
    title="$(lower "$(local_title "$f")")"
    case "$title" in
      *"$needle"*)
        matches="$f"
        count=$((count + 1))
        ;;
    esac
  done
  if [ "$count" -eq 1 ]; then
    printf '%s\n' "$matches"
    return 0
  fi
  return 1
}

local_is_done() {
  local file="$1" status unchecked
  status="$(lower "$(local_field "$file" Status)")"
  [ "$status" = "done" ] || return 1
  unchecked="$(local_unchecked "$file")"
  [ "$unchecked" -eq 0 ]
}

local_blockers_done() {
  local file="$1" raw ref blocker
  raw="$(local_field "$file" "Blocked by")"
  [ -z "$raw" ] && return 0
  case "$raw" in
    [Nn]one*) return 0 ;;
  esac

  raw="${raw//、/,}"
  raw="${raw//，/,}"
  raw="${raw//；/;}"
  local IFS=',;'
  for ref in $raw; do
    ref="$(printf '%s' "$ref" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
    [ -z "$ref" ] && continue
    blocker="$(local_resolve_blocker "$ref")" || return 1
    [ -n "$blocker" ] || continue
    local_is_done "$blocker" || return 1
  done
  return 0
}

local_startable() {
  local file="$1" status assignee
  status="$(lower "$(local_field "$file" Status)")"
  [ "$status" = "ready-for-agent" ] || return 1
  assignee="$(local_field "$file" Assignee)"
  [ -z "$assignee" ] || return 1
  local_blockers_done "$file"
}

local_skip_reason() {
  local file="$1" status assignee raw ref blocker
  status="$(lower "$(local_field "$file" Status)")"
  if [ -z "$status" ]; then
    printf 'missing Status'
    return
  fi
  if [ "$status" != "ready-for-agent" ]; then
    printf 'status %s' "$status"
    return
  fi
  assignee="$(local_field "$file" Assignee)"
  if [ -n "$assignee" ]; then
    printf 'assigned to %s' "$assignee"
    return
  fi
  raw="$(local_field "$file" "Blocked by")"
  if [ -n "$raw" ]; then
    case "$raw" in
      [Nn]one*) ;;
      *)
        raw="${raw//、/,}"
        raw="${raw//，/,}"
        raw="${raw//；/;}"
        local IFS=',;'
        for ref in $raw; do
          ref="$(printf '%s' "$ref" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
          [ -z "$ref" ] && continue
          blocker="$(local_resolve_blocker "$ref")" || {
            printf 'unresolved blocker %s' "$ref"
            return
          }
          local_is_done "$blocker" || {
            printf 'blocked by %s' "$(basename "$blocker")"
            return
          }
        done
        ;;
    esac
  fi
  printf 'not startable'
}

print_local_ticket() {
  local file="$1"
  printf 'ticket: %s\n' "$(local_number "$file")"
  printf 'title: %s\n' "$(local_title "$file")"
  printf 'source: local\n'
  printf 'path: %s\n' "$file"
}

local_next() {
  local f number reason
  local IFS=$' \t\n'
  for f in $(local_files); do
    if local_startable "$f"; then
      print_local_ticket "$f"
      return 0
    fi
    number="$(local_number "$f")"
    reason="$(local_skip_reason "$f")"
    printf 'skip %s: %s\n' "${number:-$(basename "$f")}" "$reason" >&2
  done
  printf 'no startable ticket in %s\n' "$LOCAL_DIR" >&2
  exit 3
}

# --brief：只留状态、MR、验收摘要（含未勾项）与交接尾段；正文中段丢掉。
# 同时兼容 local 票面与 github_show 的 ticket:/title:/... 元信息块。
brief_filter() {
  awk '
    /^# / { print; next }
    /^\*\*(Status|MR|Surface|模块|Part of):\*\*/ { print; next }
    /^(ticket|title|source|url|labels|assignees):/ { print; next }
    /^---$/ { next }
    /^- \[[ x]\]/ {
      total++
      if ($0 ~ /^- \[x\]/) done++
      else open[++n] = $0
      next
    }
    /^## 交接/ { hand = 1; next }
    /^## / { hand = 0 }
    hand && NF { buf[++m] = $0 }
    END {
      if (total) {
        printf "验收: %d/%d 已勾", done, total
        if (n) {
          printf "；未勾 %d：", n
          for (i = 1; i <= n && i <= 8; i++) printf "\n%s", open[i]
          if (n > 8) printf "\n… 还有 %d 条", n - 8
        }
        printf "\n"
      }
      if (m) {
        print "## 交接（尾 12 行）"
        start = (m > 12) ? m - 11 : 1
        for (i = start; i <= m; i++) print buf[i]
      }
    }'
}

local_show() {
  local file
  file="$(local_find_by_id "$ID")" || die "ticket not found: $ID"
  if [ "$BRIEF" -eq 1 ]; then
    brief_filter <"$file"
  else
    cat "$file"
  fi
}

local_claim() {
  local file status assignee has_assignee tmp
  file="$(local_find_by_id "$ID")" || die "ticket not found: $ID"
  status="$(lower "$(local_field "$file" Status)")"
  [ "$status" = "ready-for-agent" ] ||
    die "cannot claim $(basename "$file"): status is ${status:-missing}"
  assignee="$(local_field "$file" Assignee)"
  [ -z "$assignee" ] ||
    die "cannot claim $(basename "$file"): assigned to $assignee"
  local_blockers_done "$file" ||
    die "cannot claim $(basename "$file"): a blocker is still open"

  has_assignee=0
  grep -q '^\*\*Assignee:\*\*' "$file" && has_assignee=1
  tmp="$(mktemp "${file}.tmp.XXXXXX")"
  awk -v has_assignee="$has_assignee" '
    /^\*\*Status:\*\*/ {
      print "**Status:** in-progress"
      if (has_assignee == 0) print "**Assignee:** @me"
      next
    }
    /^\*\*Assignee:\*\*/ {
      print "**Assignee:** @me"
      next
    }
    { print }
  ' "$file" >"$tmp" || {
    rm -f "$tmp"
    die "failed to update $(basename "$file")"
  }
  cat "$tmp" >"$file"
  rm -f "$tmp"
  sync_badge "$file" "in-progress"
  printf 'claimed %s\n' "$(basename "$file")"
}

local_release() {
  local file status tmp
  file="$(local_find_by_id "$ID")" || die "ticket not found: $ID"
  status="$(lower "$(local_field "$file" Status)")"
  [ "$status" = "in-progress" ] ||
    die "cannot release $(basename "$file"): status is ${status:-missing}"

  tmp="$(mktemp "${file}.tmp.XXXXXX")"
  awk '
    /^\*\*Status:\*\*/ { print "**Status:** ready-for-agent"; next }
    /^\*\*Assignee:\*\*/ { next }
    { print }
  ' "$file" >"$tmp" || {
    rm -f "$tmp"
    die "failed to update $(basename "$file")"
  }
  cat "$tmp" >"$file"
  rm -f "$tmp"
  sync_badge "$file" "ready-for-agent"

  if [ -n "$BODY" ]; then
    printf '\n## Release\n\n%s\n' "$BODY" >>"$file"
  fi
  printf 'released %s\n' "$(basename "$file")"
}

local_close() {
  local file status unchecked tmp
  file="$(local_find_by_id "$ID")" || die "ticket not found: $ID"
  status="$(lower "$(local_field "$file" Status)")"
  [ -n "$status" ] ||
    die "cannot close $(basename "$file"): missing Status"
  if [ "$status" = "done" ]; then
    sync_badge "$file" "done"
    printf 'already done: %s\n' "$(basename "$file")"
    return 0
  fi
  local_blockers_done "$file" ||
    die "cannot close $(basename "$file"): a blocker is still open"

  [ -n "$BODY" ] || die "close needs --body with verification evidence"
  unchecked="$(local_unchecked "$file")"
  if [ "$unchecked" -gt 0 ] && [ "$FORCE" -ne 1 ]; then
    die "cannot close $(basename "$file"): $unchecked acceptance box(es) unchecked"
  fi

  tmp="$(mktemp "${file}.tmp.XXXXXX")"
  awk '
    /^\*\*Status:\*\*/ { print "**Status:** done"; next }
    { print }
  ' "$file" >"$tmp" || {
    rm -f "$tmp"
    die "failed to update $(basename "$file")"
  }
  cat "$tmp" >"$file"
  rm -f "$tmp"
  sync_badge "$file" "done"

  if grep -q '^## Outcome' "$file"; then
    printf '\n%s\n' "$BODY" >>"$file"
  else
    printf '\n## Outcome\n\n%s\n' "$BODY" >>"$file"
  fi
  printf 'closed %s\n' "$(basename "$file")"
}

local_comment() {
  local file
  file="$(local_find_by_id "$ID")" || die "ticket not found: $ID"
  [ -n "$BODY" ] || die "comment needs --body"
  printf '\n## Comment\n\n%s\n' "$BODY" >>"$file"
  printf 'commented on %s\n' "$(basename "$file")"
}

# Transitions owned by claim / release / close are rejected here on purpose, so
# each edge of the state machine has exactly one writer.
# 实现在共享 predicates.sh（单一源）；保留函数名供既有测试/调用方使用。
hardcoded_allowed_from() {
  predicate_allowed_from "$1"
}

# Gate for the needs-decision -> ready-for-agent edge (item 57): a human-decided
# ticket may only come back when its Design evidence is real in this repo.
# Prints the blocking reason and returns 1 when any check fails:
#   Design field must read "<path> @ <sha>", the file must exist under the repo
#   root, and the sha must resolve to a commit in this repo.
design_gate_reason() { # file
  local file="$1" design path sha root
  design="$(local_field "$file" Design)"
  case "$design" in
    *" @ "*) ;;
    *) printf 'Design 字段不是 "<path> @ <sha>" 形态（当前：%s）' "${design:-缺失}"; return 1 ;;
  esac
  path="$(printf '%s' "$design" | sed -E 's/^[` ]+//; s/[` ].*$//')"
  sha="$(printf '%s' "$design" | sed -nE 's/.*@ *`?([0-9a-f]{7,40}).*/\1/p')"
  if [ -z "$path" ] || [ -z "$sha" ]; then
    printf 'Design 字段无法解析出 path/sha（当前：%s）' "$design"
    return 1
  fi
  root="$(cd "$(dirname "$file")" 2>/dev/null && git rev-parse --show-toplevel 2>/dev/null)" || root=""
  if [ -z "$root" ] || [ ! -f "$root/$path" ]; then
    printf 'Design 文件不存在：%s（仓根内相对路径）' "$path"
    return 1
  fi
  if ! git -C "$root" cat-file -e "${sha}^{commit}" >/dev/null 2>&1; then
    printf 'Design sha 在仓内不可达：%s' "$sha"
    return 1
  fi
  return 0
}

local_status_apply() {
  local target="$1" allowed="$2" file current tmp message number
  pull_default_branch
  file="$(local_find_by_id "$ID")" || die "ticket not found: $ID"
  current="$(lower "$(local_field "$file" Status)")"
  [ -n "$current" ] || die "$(basename "$file") 缺少 **Status:** 行"
  if [ "$current" = "$target" ]; then
    sync_badge "$file" "$target"
    if ! git diff --quiet -- "$file" 2>/dev/null; then
      number="$(local_number "$file")"
      commit_and_push "$file" "ticket(${number:-$ID}): badge"
    fi
    printf 'unchanged %s: already %s\n' "$(basename "$file")" "$target"
    return 0
  fi
  if [ "$allowed" != "*" ]; then
    case " $allowed " in
      *" $current "*) ;;
      *) die "非法状态转移：$(basename "$file") ${current} → ${target}（${target} 只能来自：${allowed}）" ;;
    esac
  fi
  if [ "$target" = "ready-for-agent" ] && [ "$current" = "needs-decision" ]; then
    local gate_reason
    gate_reason="$(design_gate_reason "$file")" ||
      die "needs-decision → ready-for-agent 被拒：$gate_reason"
  fi

  pull_default_branch
  tmp="$(mktemp "${file}.tmp.XXXXXX")" || die "mktemp 失败"
  if ! awk -v status="$target" '
    /^\*\*Status:\*\*/ { print "**Status:** " status; next }
    { print }
  ' "$file" >"$tmp"; then
    rm -f "$tmp"
    die "写入 $(basename "$file") 失败"
  fi
  cat "$tmp" >"$file" || {
    rm -f "$tmp"
    die "写入 $(basename "$file") 失败"
  }
  rm -f "$tmp"
  sync_badge "$file" "$target"

  number="$(local_number "$file")"
  message="ticket(${number:-$ID}): $target"
  [ -n "$NOTE" ] && message="$message, $NOTE"
  printf '%s: %s → %s\n' "$(basename "$file")" "$current" "$target"
  commit_and_push "$file" "$message"
}

local_status() {
  local target allowed
  target="$(lower "$TARGET")"
  allowed="$(hardcoded_allowed_from "$target")" ||
    die "status 不能设置 \"$TARGET\"：ready-for-agent→in-progress 用 claim，in-progress→ready-for-agent 用 release，→done 用 close"
  local_status_apply "$target" "$allowed"
}

# Round snapshot contract with scripts/scan-claim.sh (ticket 03 writes it; this
# script only reads it): <SCAN_CLAIM_DIR>/<project-basename>-<cksum>/<node>.lock/round.json
# holds source, source_hash, ref, read_at, claimed_at (immutable round id),
# heartbeat (epoch seconds), scan, write, and optional working. The target
# state is write.<port>; scan (plus working) is the allowed current state.
ticket_project_root() {
  local dir="$LOCAL_DIR" root
  case "$dir" in
    */.scratch/*) root="${dir%%/.scratch/*}" ;;
    .scratch/*) root="." ;;
    *) return 1 ;;
  esac
  [ -n "$root" ] || root="."
  ( cd "$root" 2>/dev/null && pwd -P )
}

runtime_reader() {
  local candidate
  for candidate in "$SCRIPT_DIR/effective.sh" "${ORCA_BIN_DIR:-$HOME/.orca/bin}/effective.sh"; do
    if [ -f "$candidate" ]; then
      printf '%s' "$candidate"
      return 0
    fi
  done
  return 1
}

# Seam with the shared reader (ticket 02): effective_has_config exit 0 =
# configured, 3 = unconfigured, anything else = probe failed.
probe_project_config() {
  local reader rc
  reader="$(runtime_reader)" || {
    printf 'unavailable'
    return 0
  }
  bash --noprofile --norc -c '
    source "$1" >/dev/null 2>&1 || exit 70
    command -v effective_has_config >/dev/null 2>&1 || exit 71
    effective_has_config "$2"
  ' _ "$reader" "$1" >/dev/null 2>&1
  rc=$?
  case "$rc" in
    0) printf 'configured' ;;
    3) printf 'unconfigured' ;;
    70 | 71) printf 'unavailable' ;;
    *) printf 'failed:%s' "$rc" ;;
  esac
}

hardcoded_port_target() {
  predicate_port_target "$1" "$2"
}

round_snapshot_fields() {
  python3 - "$1" "$2" <<'PY'
import json
import sys

path, port = sys.argv[1], sys.argv[2]
try:
    with open(path, encoding="utf-8") as handle:
        data = json.load(handle)
except Exception:
    sys.exit(65)
if not isinstance(data, dict):
    sys.exit(65)
scan = data.get("scan") or []
write = data.get("write") or {}
if not isinstance(scan, list) or not isinstance(write, dict):
    sys.exit(65)


def text(value):
    return "" if value is None else str(value)


print("\n".join([
    text(data.get("claimed_at")),
    text(data.get("heartbeat")),
    " ".join(text(item) for item in scan),
    text(data.get("working")),
    text(write.get(port)),
    " ".join(sorted(text(key) for key in write)),
]))
PY
}

# review 置 review-approved / QA 置 ready-to-merge 前置闸（item 88，2026-12-23 扩到 QA）：
# 复用 scripts/review-gate.sh 查未 resolve review thread。QA 自己的验收说明也是可 resolve
# 的 discussion（GitLab `orca bot reply` 生成的 DiscussionNote），不 resolve 会在 merge 门禁
# 被打回 changes-requested 卡住整条链路，所以前置到 QA 收口这一刻拦住。
# 有未 resolve（rc=1）或查询失败/无凭据（rc=3）都拒绝写票（不静默放行、不假装有线程）。
review_gate_precheck() { # <node> <target> <project> <ticket-id>
  local node="$1" target="$2" project="$3" id="$4" gate="${REVIEW_GATE_BIN:-}" ticket out rc candidate
  if [ "$node" = "review" ] && [ "$target" = "review-approved" ]; then
    :
  elif [ "$node" = "qa" ] && [ "$target" = "ready-to-merge" ]; then
    :
  else
    return 0
  fi
  if [ -z "$gate" ]; then
    for candidate in "$SCRIPT_DIR/review-gate.sh" "${ORCA_BIN_DIR:-$HOME/.orca/bin}/review-gate.sh"; do
      if [ -f "$candidate" ]; then gate="$candidate"; break; fi
    done
  fi
  [ -n "$gate" ] && [ -f "$gate" ] ||
    die "review-gate.sh 不存在（${gate:-}）；拒绝置 ${target}（先 sync-runtime 安装 review-gate.sh）"
  ticket="$(local_find_by_id "$id" 2>/dev/null || true)"
  [ -n "$ticket" ] && [ -f "$ticket" ] || die "review-gate：找不到票 ${id}，拒绝置 ${target}"
  out="$(bash "$gate" --ticket "$ticket" --repo "$project" 2>&1)"; rc=$?
  if [ "$rc" -ne 0 ]; then
    printf '%s\n' "$out" >&2
    if [ "$rc" -eq 1 ]; then
      die "review-gate 拦截：仍有未 resolve review thread，拒绝置 ${target}（节点 ${node}；先 resolve 自己发的说明帖/评审线程，或改 changes-requested）"
    fi
    die "review-gate 查询失败（rc=${rc}）：不静默放行；先解决凭据/API 后重试，或改 changes-requested"
  fi
  return 0
}

local_status_port() {
  local node port project key lock snapshot vals line idx claimed heartbeat held_session
  local scan working target write_keys allowed probe age
  node="$(lower "$NODE")"
  node="${node%-butler}"
  port="$(lower "$PORT")"

  project="$(ticket_project_root)" ||
    die "无法从票据目录推导项目根：${LOCAL_DIR}（需要 <project>/.scratch/<slug>/issues）"
  key="$(basename "$project")-$(printf '%s' "$project" | cksum | awk '{print $1}')"
  lock="$SCAN_CLAIM_DIR/$key/$node.lock"
  snapshot="$lock/round.json"

  if [ -f "$snapshot" ]; then
    command -v python3 >/dev/null 2>&1 ||
      die "缺少 python3，无法解析 ${snapshot}；本轮不做票操作"
    vals="$(round_snapshot_fields "$snapshot" "$port")" ||
      die "快照无法解析：${snapshot}（需要 claimed_at / heartbeat / scan / write）"
    claimed="" heartbeat="" scan="" working="" target="" write_keys=""
    idx=0
    while IFS= read -r line; do
      case "$idx" in
        0) claimed="$line" ;;
        1) heartbeat="$line" ;;
        2) scan="$line" ;;
        3) working="$line" ;;
        4) target="$line" ;;
        5) write_keys="$line" ;;
      esac
      idx=$((idx + 1))
    done <<EOF
$vals
EOF

    [ -n "$claimed" ] ||
      die "快照缺少 claimed_at：${snapshot}；本轮已被回收，停止，让下一轮接手"
    [ "$ROUND" = "$claimed" ] ||
      die "轮次不符：--round ${ROUND} ≠ 快照 claimed_at ${claimed}；本轮已被回收，停止，让下一轮接手"
    case "$heartbeat" in
      '' | *[!0-9]*)
        die "快照 heartbeat 非法：${heartbeat:-（空）}；本轮已被回收，停止，让下一轮接手"
        ;;
    esac
    age=$(( $(date +%s) - heartbeat ))
    if [ "$age" -ge "$SCAN_CLAIM_TTL" ]; then
      # 与 scan-claim 的 renew/round 同口径（owner 2026-12-18）：租约过期但锁内 session
      # 就是调用者本人 → 放行；查活是主判据，不靠 session 记得续租。旧锁（无 session 文件）
      # 或他人 session 维持 fail-closed。
      held_session=""
      [ -f "$lock/session" ] && held_session="$(tr -d '[:space:]' < "$lock/session" 2>/dev/null || true)"
      if [ -n "${ORCA_AGENT_SESSION_ID:-}" ] && [ "$held_session" = "$ORCA_AGENT_SESSION_ID" ]; then
        printf 'note：租约已过期 %ss，持有人 session %s 本人写票\n' "$age" "$held_session" >&2
      else
        die "快照过期：heartbeat 距今 ${age}s ≥ TTL ${SCAN_CLAIM_TTL}s；本轮已被回收，停止，让下一轮接手"
      fi
    fi
    [ -n "$target" ] ||
      die "端口 ${port} 不属于节点 ${node}：快照 write 只有 ${write_keys:-（空）}；不写票"
    [ "$target" != "done" ] ||
      die "端口形式不接受 done：done 只由 close 写（${node}.${port} → done）"

    review_gate_precheck "$node" "$target" "$project" "$ID"
    allowed="$scan${working:+ $working}"
    local_status_apply "$target" "$allowed"
    return 0
  fi

  probe="$(probe_project_config "$project")"
  case "$probe" in
    unconfigured)
      target="$(hardcoded_port_target "$node" "$port")" ||
        die "端口 ${port} 不属于节点 ${node}：项目未配置，端口映射只覆盖 spec/dev/review/qa/merge 的 pass|fail|spec；不写票"
      [ "$target" != "done" ] ||
        die "端口形式不接受 done：done 只由 close 写（${node}.${port} → done）"
      allowed="$(hardcoded_allowed_from "$target")" ||
        die "status 不能设置 \"${target}\"：ready-for-agent→in-progress 用 claim，in-progress→ready-for-agent 用 release，→done 用 close"
      review_gate_precheck "$node" "$target" "$project" "$ID"
      local_status_apply "$target" "$allowed"
      ;;
    configured)
      if [ -d "$lock" ]; then
        die "快照缺失：$snapshot 不存在；本轮已被回收，停止，让下一轮接手"
      fi
      die "锁已被回收：$lock 不存在；本轮已被回收，停止，让下一轮接手"
      ;;
    unavailable)
      die "缺少运行时读取器（scripts/effective.sh 或 \$ORCA_BIN_DIR/effective.sh 提供 effective_has_config）：无法判定项目是否配置，本轮不做票操作"
      ;;
    failed:*)
      die "探测项目是否配置失败（effective_has_config 退出 ${probe#failed:}）：本轮不做票操作"
      ;;
  esac
}

repo_api_path() {
  if [ -n "$REPO" ]; then
    printf 'repos/%s' "$REPO"
  else
    printf 'repos/{owner}/{repo}'
  fi
}

gh_issue() {
  if [ -n "$REPO" ]; then
    gh issue "$@" -R "$REPO"
  else
    gh issue "$@"
  fi
}

github_summary() {
  gh api "$(repo_api_path)/issues/$1" \
    --jq '[(.issue_dependencies_summary.blocked_by // 0), (.sub_issues_summary.total // 0)] | join("\u001f")'
}

github_next() {
  local list num title assignees url summary blocked sub
  if ! list="$(gh_issue list --label ready-for-agent --state open --limit 100 \
    --json number,title,assignees,url \
    --jq '.[] | [(.number|tostring), .title, ([.assignees[].login] | join(",")), .url] | join("\u001f")')"; then
    die "gh issue list failed"
  fi

  [ -n "$list" ] || {
    printf 'no startable ticket\n' >&2
    exit 3
  }

  while IFS=$'\x1f' read -r num title assignees url; do
    [ -n "$num" ] || continue
    if [ -n "$assignees" ]; then
      printf 'skip %s: assigned to %s\n' "$num" "$assignees" >&2
      continue
    fi

    if ! summary="$(github_summary "$num")"; then
      die "gh api failed for issue $num"
    fi
    IFS=$'\x1f' read -r blocked sub <<EOF
$summary
EOF
    if [ "${blocked:-0}" -gt 0 ]; then
      printf 'skip %s: %s open blocker(s)\n' "$num" "$blocked" >&2
      continue
    fi
    if [ "${sub:-0}" -gt 0 ]; then
      printf 'skip %s: parent issue with %s sub-issue(s)\n' "$num" "$sub" >&2
      continue
    fi

    printf 'ticket: %s\n' "$num"
    printf 'title: %s\n' "$title"
    printf 'source: github\n'
    printf 'url: %s\n' "$url"
    return 0
  done <<EOF
$list
EOF

  printf 'no startable ticket\n' >&2
  exit 3
}

github_show() {
  local out
  out="$(gh_issue view "$ID" \
    --json number,title,url,body,labels,assignees \
    --jq '"ticket: \(.number)\ntitle: \(.title)\nsource: github\nurl: \(.url)\nlabels: \([.labels[].name] | join(","))\nassignees: \([.assignees[].login] | join(","))\n---\n\(.body)"')" || die "gh issue view failed for $ID"
  if [ "$BRIEF" -eq 1 ]; then
    printf '%s\n' "$out" | brief_filter
  else
    printf '%s\n' "$out"
  fi
}

github_claim() {
  local meta state assignees labels me summary blocked sub
  if ! summary="$(github_summary "$ID")"; then
    die "gh api failed for issue $ID"
  fi
  IFS=$'\x1f' read -r blocked sub <<EOF
$summary
EOF
  [ "${blocked:-0}" -eq 0 ] ||
    die "cannot claim #$ID: $blocked open blocker(s)"
  [ "${sub:-0}" -eq 0 ] ||
    die "cannot claim #$ID: parent issue with $sub sub-issue(s)"

  if ! meta="$(gh_issue view "$ID" --json state,assignees,labels \
    --jq '[.state, ([.assignees[].login] | join(",")), ([.labels[].name] | join(","))] | join("\u001f")')"; then
    die "gh issue view failed for issue $ID"
  fi
  IFS=$'\x1f' read -r state assignees labels <<EOF
$meta
EOF
  [ "$state" = "OPEN" ] || die "cannot claim #$ID: state is $state"

  if [ -n "$assignees" ]; then
    me="$(gh api user --jq .login)" || die "cannot read the current gh user"
    [ "$assignees" = "$me" ] ||
      die "cannot claim #$ID: assigned to $assignees"
    printf 'already assigned to %s\n' "$me"
  else
    gh_issue edit "$ID" --add-assignee @me || die "failed to assign #$ID"
  fi

  case ",$labels," in
    *,ready-for-agent,*)
      gh_issue edit "$ID" --remove-label ready-for-agent ||
        die "failed to remove ready-for-agent from #$ID"
      ;;
  esac
  printf 'claimed #%s\n' "$ID"
}

github_comment() {
  [ -n "$BODY" ] || die "comment needs --body"
  gh_issue comment "$ID" --body "$BODY" || die "failed to comment on #$ID"
  printf 'commented on #%s\n' "$ID"
}

github_release() {
  [ -n "$BODY" ] && {
    gh_issue comment "$ID" --body "$BODY" || die "failed to comment on #$ID"
  }
  gh_issue edit "$ID" --remove-assignee @me --add-label ready-for-agent ||
    die "failed to release #$ID"
  printf 'released #%s\n' "$ID"
}

github_close() {
  local state body unchecked summary blocked sub
  state="$(gh_issue view "$ID" --json state --jq .state)" ||
    die "gh issue view failed for issue $ID"
  if [ "$state" = "CLOSED" ]; then
    printf 'already closed: #%s\n' "$ID"
    return 0
  fi

  if ! summary="$(github_summary "$ID")"; then
    die "gh api failed for issue $ID"
  fi
  IFS=$'\x1f' read -r blocked sub <<EOF
$summary
EOF
  [ "${blocked:-0}" -eq 0 ] ||
    die "cannot close #$ID: $blocked open blocker(s)"
  [ "${sub:-0}" -eq 0 ] ||
    die "cannot close #$ID: parent issue with $sub sub-issue(s)"

  [ -n "$BODY" ] || die "close needs --body with verification evidence"
  body="$(gh_issue view "$ID" --json body --jq .body)" ||
    die "gh issue view failed for issue $ID"
  unchecked="$(printf '%s\n' "$body" | grep -cE '^[[:space:]]*- \[ \]' || true)"
  if [ "$unchecked" -gt 0 ] && [ "$FORCE" -ne 1 ]; then
    die "cannot close #$ID: $unchecked acceptance box(es) unchecked"
  fi

  gh_issue comment "$ID" --body "$BODY" || die "failed to comment on #$ID"
  gh_issue close "$ID" || die "failed to close #$ID"
  printf 'closed #%s\n' "$ID"
}

case "$COMMAND" in
  status | "" | -h | --help | help) ;;
  *)
    [ -z "$NODE$PORT$ROUND" ] ||
      usage_error "--node/--port/--round only apply to status"
    ;;
esac

case "$COMMAND" in
  next)
    detect_backend
    if [ "$BACKEND" = local ]; then
      local_next
    else
      github_next
    fi
    ;;
  show)
    need_id
    detect_backend
    if [ "$BACKEND" = local ]; then
      local_show
    else
      github_show
    fi
    ;;
  claim)
    need_id
    detect_backend
    if [ "$BACKEND" = local ]; then
      require_default_branch
      local_claim
    else
      github_claim
    fi
    ;;
  status)
    need_id
    detect_backend
    [ "$BACKEND" = local ] ||
      usage_error "status is local-only; use GitHub issue labels for the github backend"
    if [ -n "$NODE$PORT$ROUND" ]; then
      [ -z "$TARGET" ] || usage_error "use either <id> <state> or --node/--port, not both"
      [ -n "$NODE" ] || usage_error "--node is required with --port"
      [ -n "$PORT" ] || usage_error "--port is required with --node"
      [ -n "$ROUND" ] || usage_error "--round is required with --port (the round id is the snapshot claimed_at)"
      case "$(lower "$PORT")" in
        pass | fail | spec) ;;
        *) usage_error "--port must be pass, fail or spec" ;;
      esac
      enter_default_worktree
      local_status_port
    else
      need_target
      enter_default_worktree
      local_status
    fi
    ;;
  comment)
    need_id
    read_body
    detect_backend
    if [ "$BACKEND" = local ]; then
      require_default_branch
      local_comment
    else
      github_comment
    fi
    ;;
  release)
    need_id
    read_body
    detect_backend
    if [ "$BACKEND" = local ]; then
      require_default_branch
      local_release
    else
      github_release
    fi
    ;;
  close)
    need_id
    read_body
    detect_backend
    if [ "$BACKEND" = local ]; then
      require_default_branch
      local_close
    else
      github_close
    fi
    ;;
  badge)
    [ "${#BADGE_PATHS[@]}" -ge 1 ] || usage_error "badge needs at least one file or directory"
    if [ "$BADGE_CHECK" -eq 1 ]; then
      local_badge --check "${BADGE_PATHS[@]}"
    else
      local_badge "${BADGE_PATHS[@]}"
    fi
    ;;
  "" | -h | --help | help)
    usage
    ;;
  *)
    usage_error "unknown command: $COMMAND"
    ;;
esac
