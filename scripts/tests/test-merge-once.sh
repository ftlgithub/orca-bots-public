#!/usr/bin/env bash
# merge-once.sh 的自检：manual 守卫、跨仓 MR 解析（--dry-run）、代码仓透传、
# 跨仓 CLOSE 段（ticket.sh close 在票仓执行 + 按票仓分支推送 + worktree slug 守卫）。
#
# 用临时票仓 + 临时代码仓 + 临时 bare remote + 临时注册表 + 桩 effective.sh /
# scan-claim.sh / gh / orca；两个仓的 origin 直接指向本地 bare 仓（路径里带
# github.com，让 derive_remote 仍走 GitHub 分支），不连远端、不碰真实
# ~/.orca/bot-projects.md、不碰真实票、不跑真实门禁（除非用例自带桩）。
# 集成用例再用 GIT_ALLOW_PROTOCOL=file 把漏网的网络传输变成立即失败。
#
# 用法：./scripts/tests/test-merge-once.sh
# 退出码：0 全过；1 有失败。
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
MERGE_ONCE="$ROOT/merge-butler/scripts/merge-once.sh"
[ -f "$MERGE_ONCE" ] || { echo "找不到 $MERGE_ONCE" >&2; exit 2; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/merge-once-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0
FAILED_NAMES=""
CASE=""
OUT=""
RC=0
REPO=""
CODE=""
CASE_DIR=""
HOME_DIR=""
BIN=""
CALLS=""
GH_CALLS=""
GATE_ARGS=""
BOT_PROJECTS=""

ok() { PASS=$((PASS + 1)); printf '  \033[32m✓\033[0m %s\n' "$1"; }
bad() {
  FAIL=$((FAIL + 1))
  FAILED_NAMES="$FAILED_NAMES
  - $CASE: $1${2:+（$2）}"
  printf '  \033[31m✗\033[0m %s\n' "$1"
  [ -n "${2:-}" ] && printf '      %s\n' "$2"
}
section() { printf '\n\033[1m%s\033[0m\n' "$1"; }

write_reader() { # mode
  cat > "$BIN/effective.sh" <<STUB
#!/usr/bin/env bash
case "\${1:-}" in
  resolve) ;;
  *) echo "stub: 只支持 resolve" >&2; exit 2 ;;
esac
printf '{"source":"effective","source_hash":"sha256:stub","default_branch":"main","ref":"origin/main","ref_commit":"deadbeef","read_at":"2026-12-13T00:00:00Z","node":{"id":"merge","enabled":true,"mode":"$1","scan":["ready-to-merge"],"write":{"pass":"done"}},"nodes":{"merge":{"id":"merge","enabled":true,"mode":"$1","scan":["ready-to-merge"],"write":{"pass":"done"}}}}\n'
STUB
  chmod +x "$BIN/effective.sh"
}

new_case() {
  CASE="$1"
  local d="$WORK/$CASE"
  CASE_DIR="$d"
  REPO="$d/repo"
  CODE=""
  HOME_DIR="$d/home"
  BIN="$d/bin"
  CALLS="$d/claim.calls"
  GH_CALLS="$d/gh.calls"
  GATE_ARGS="$d/gate.args"
  BOT_PROJECTS=""
  mkdir -p "$REPO/.scratch/demo/issues" "$HOME_DIR/.orca/bin" "$BIN" "$d/remote.git"
  git init -q --bare "$d/remote.git"
  git -C "$REPO" init -q -b main
  git -C "$REPO" config user.email test@example.com
  git -C "$REPO" config user.name "merge-once test"
  git -C "$REPO" config commit.gpgsign false
  printf '# 06\n\n**Status:** ready-to-merge\n\n- [x] box\n' > "$REPO/.scratch/demo/issues/06-x.md"
  git -C "$REPO" add -A
  git -C "$REPO" commit -q -m init
  git -C "$REPO" remote add origin "$d/remote.git"
  write_claim_stub
  : > "$CALLS"
  : > "$GH_CALLS"
  : > "$GATE_ARGS"
  printf '\n--- %s ---\n' "$CASE"
}

# 跨仓夹具：票仓（github 链接）+ 代码仓 + 临时注册表（remote 用 ssh/大小写变体）
new_cross_case() { # <case> <MR 行内容> [正文一行] [注册表里代码仓 remote]
  CASE="$1"
  local d="$WORK/$CASE"
  CASE_DIR="$d"
  REPO="$d/ticket"
  CODE="$d/code"
  HOME_DIR="$d/home"
  BIN="$d/bin"
  CALLS="$d/claim.calls"
  GH_CALLS="$d/gh.calls"
  GATE_ARGS="$d/gate.args"
  BOT_PROJECTS="$d/bot-projects.md"
  mkdir -p "$REPO/.scratch/demo/issues" "$CODE" "$HOME_DIR/.orca/bin" "$BIN"
  git -C "$REPO" init -q -b main
  git -C "$REPO" config user.email test@example.com
  git -C "$REPO" config user.name "merge-once test"
  git -C "$REPO" config commit.gpgsign false
  {
    printf '# 06\n\n**Status:** ready-to-merge\n\n**MR:** %s\n' "$2"
    [ -n "${3:-}" ] && printf '\n%s\n' "$3"
  } > "$REPO/.scratch/demo/issues/06-x.md"
  git -C "$REPO" add -A
  git -C "$REPO" commit -q -m init
  git -C "$REPO" remote add origin https://github.com/acme/ticket-repo.git
  git -C "$CODE" init -q -b main
  git -C "$CODE" config user.email test@example.com
  git -C "$CODE" config user.name "merge-once test"
  git -C "$CODE" config commit.gpgsign false
  printf 'code\n' > "$CODE/README.md"
  git -C "$CODE" add -A
  git -C "$CODE" commit -q -m init
  git -C "$CODE" remote add origin https://github.com/Acme/Code-Repo.git
  printf '%s\n' \
    '| slug | path | remote | default_branch | test_cmd |' \
    '|---|---|---|---|---|' \
    "| ticket-repo | $REPO | https://github.com/acme/ticket-repo.git | main | - |" \
    "| code-repo | $CODE | ${4:-git@github.com:acme/code-repo.git} | main | - |" > "$BOT_PROJECTS"
  write_claim_stub
  write_gh_stub
  : > "$CALLS"
  : > "$GH_CALLS"
  : > "$GATE_ARGS"
  printf '\n--- %s ---\n' "$CASE"
}

write_claim_stub() {
  cat > "$HOME_DIR/.orca/bin/scan-claim.sh" <<STUB
#!/usr/bin/env bash
case "\${1:-}" in
  claim)
    printf 'claim\n' >> "$CALLS"
    echo "$REPO/.scratch/demo/issues/06-x.md"
    exit 0
    ;;
  status) echo "free"; exit 0 ;;
  *) exit 0 ;;
esac
STUB
  chmod +x "$HOME_DIR/.orca/bin/scan-claim.sh"
}

write_gh_stub() {
  cat > "$BIN/gh" <<STUB
#!/usr/bin/env bash
printf 'gh %s\n' "\$*" >> "$GH_CALLS"
case "\$*" in
  *pulls*) printf '{"state":"open","merge_commit_sha":"","base":{"ref":"main"},"head":{"sha":"abcdef1234567890","ref":"feat/x","repo":{"full_name":"acme/code-repo"}}}\n' ;;
  *) echo '{}' ;;
esac
STUB
  chmod +x "$BIN/gh"
  cp "$BIN/gh" "$BIN/glab"
}

run() {
  OUT="$(HOME="$HOME_DIR" ORCA_BIN_DIR="$BIN" BOT_PROJECTS="${BOT_PROJECTS:-}" GH_TOKEN=test \
    POST_MERGE_BIN="${POST_MERGE_BIN:-}" MERGE_FOLLOWUP_TIMEOUT="${MERGE_FOLLOWUP_TIMEOUT:-}" \
    PATH="$BIN:$PATH" bash "$MERGE_ONCE" "$@" 2>&1)"
  RC=$?
}

# 把 merge-once 复制到夹具里，旁边放桩门禁：用来断言透传的是代码仓
run_copy() {
  OUT="$(HOME="$HOME_DIR" ORCA_BIN_DIR="$BIN" BOT_PROJECTS="${BOT_PROJECTS:-}" GH_TOKEN=test \
    POST_MERGE_BIN="${POST_MERGE_BIN:-}" MERGE_FOLLOWUP_TIMEOUT="${MERGE_FOLLOWUP_TIMEOUT:-}" \
    PATH="$BIN:$PATH" bash "$CASE_DIR/merge-butler/scripts/merge-once.sh" "$@" 2>&1)"
  RC=$?
}

write_gate_stub() {
  mkdir -p "$CASE_DIR/merge-butler/scripts"
  cp "$MERGE_ONCE" "$CASE_DIR/merge-butler/scripts/merge-once.sh"
  cat > "$CASE_DIR/merge-butler/scripts/merge-gate.sh" <<STUB
#!/usr/bin/env bash
printf '%s|%s|%s\n' "\$1" "\$2" "\$3" >> "$GATE_ARGS"
echo "GATE FAIL stub"
exit 1
STUB
  chmod +x "$CASE_DIR/merge-butler/scripts/merge-gate.sh"
}

expect_rc() {
  if [ "$RC" = "$1" ]; then ok "$2（rc=${RC}）"; else bad "$2" "期望 rc=$1 实际 rc=${RC}，输出：$(printf '%s' "$OUT" | tr '\n' '|')"; fi
}
expect_out() {
  if printf '%s' "$OUT" | grep -qE "$1"; then ok "$2"; else bad "$2" "输出里没有 /$1/：$(printf '%s' "$OUT" | tr '\n' '|')"; fi
}
expect_no_out() {
  if printf '%s' "$OUT" | grep -qE "$1"; then bad "$2" "输出里不该有 /$1/：$(printf '%s' "$OUT" | tr '\n' '|')"; else ok "$2"; fi
}
expect_claimed() { # 0/1
  local n
  n="$(wc -l < "$CALLS" 2>/dev/null | tr -d ' ')"
  if [ "$1" = 0 ]; then
    if [ "${n:-0}" = 0 ]; then ok '没有进入 SCAN（没 claim）'; else bad '没有进入 SCAN（没 claim）' "claim 被调了 $n 次"; fi
  else
    if [ "${n:-0}" -gt 0 ]; then ok '进入 SCAN（claim 被调用）'; else bad '进入 SCAN（claim 被调用）' 'claim 没被调用'; fi
  fi
}
expect_gh_calls() { # <期望次数>
  local n
  n="$(wc -l < "$GH_CALLS" 2>/dev/null | tr -d ' ')"
  if [ "${n:-0}" = "$1" ]; then ok "gh 调用 $1 次"; else bad "gh 调用 $1 次" "实际 $n 次：$(cat "$GH_CALLS" 2>/dev/null | tr '\n' '|')"; fi
}
expect_gate_args() { # "iid|code|ticket"
  local got
  got="$(head -1 "$GATE_ARGS" 2>/dev/null)"
  if [ "$got" = "$1" ]; then ok '门禁收到 iid|代码仓|票仓'; else bad '门禁收到 iid|代码仓|票仓' "期望 $1 实际 ${got:-<空>}"; fi
}
expect_ticket_same() { # 与运行前指纹相同
  if [ "$(cksum "$REPO/.scratch/demo/issues/06-x.md" | awk '{print $1}')" = "$1" ]; then
    ok '票一行未改'
  else
    bad '票一行未改' '票文件被改写了'
  fi
}
expect_dry_run_untouched() {
  if [ -e "$CODE/.git/FETCH_HEAD" ]; then bad '没有 fetch' '代码仓出现了 FETCH_HEAD'; else ok '没有 fetch'; fi
  if [ "$(git -C "$CODE" worktree list | wc -l | tr -d ' ')" = 1 ]; then ok '没有建 worktree'; else bad '没有建 worktree' '代码仓多了 worktree'; fi
}

# ---------------------------------------------------------------------------
# 跨仓 CLOSE 夹具：完整走完 GATE → TEST → MERGE 才进 CLOSE 段。
# origin 直接是本地 bare 路径，但路径里带 github.com，让 derive_remote 走 GitHub
# 分支、桩 gh 拦掉 API；GIT_ALLOW_PROTOCOL=file 让任何网络传输立即失败而不是等网络。
CLOSE_HEAD_SHA="abcdef1234567890abcdef1234567890abcdef12"
CLOSE_MERGE_SHA="1234567890abcdef1234567890abcdef12345678"

write_ticket_close_stub() { # <ticket-repo> <记录目录>
  mkdir -p "$1/scripts"
  cat > "$1/scripts/ticket.sh" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$@" > "$2/ticket-close.args"
printf '%s\n' "\$PWD" > "$2/ticket-close.pwd"
printf '%s\n' "\$(git rev-parse --abbrev-ref HEAD 2>/dev/null)" > "$2/ticket-close.branch"
perl -pi -e 's/ready-to-merge/done/' .scratch/demo/issues/06-x.md
exit 0
STUB
  chmod +x "$1/scripts/ticket.sh"
}

write_orca_stub() { # <worktrees JSON> <调用记录文件>
  cat > "$BIN/orca" <<STUB
#!/usr/bin/env bash
printf 'orca %s\n' "\$*" >> "$2"
if [ "\${1:-}" = worktree ] && [ "\${2:-}" = list ]; then
  printf '%s\n' '$1'
fi
exit 0
STUB
  chmod +x "$BIN/orca"
}

write_close_gate_stubs() {
  mkdir -p "$CASE_DIR/merge-butler/scripts"
  cp "$MERGE_ONCE" "$CASE_DIR/merge-butler/scripts/merge-once.sh"
  cat > "$CASE_DIR/merge-butler/scripts/merge-gate.sh" <<STUB
#!/usr/bin/env bash
printf '%s|%s|%s\n' "\$1" "\$2" "\$3" >> "$GATE_ARGS"
echo "full_sha=$CLOSE_HEAD_SHA target=main"
STUB
  cat > "$CASE_DIR/merge-butler/scripts/merge-verify.sh" <<STUB
#!/usr/bin/env bash
echo "VERIFY PASS sha=$CLOSE_HEAD_SHA cmd=\"make check\" tests=7"
STUB
  chmod +x "$CASE_DIR/merge-butler/scripts/merge-gate.sh" "$CASE_DIR/merge-butler/scripts/merge-verify.sh"
}

write_gh_stateful_stub() { # [premerged] 合并前回 open，桩记下 pr merge 后回 merged
  local pre="${1:-}"
  local merge_sha="${CASE_MERGE_SHA:-$CLOSE_MERGE_SHA}"
  cat > "$BIN/gh" <<STUB
#!/usr/bin/env bash
printf 'gh %s\n' "\$*" >> "$GH_CALLS"
case "\$*" in
  *"--jq"*) exit 0 ;;
  *"pr merge "*) : > "$CASE_DIR/merged.marker"; exit 0 ;;
  *"pr comment "*) exit 0 ;;
  *"/pulls/"*)
    if [ -n "$pre" ] || [ -f "$CASE_DIR/merged.marker" ]; then
      printf '{"merged":true,"state":"closed","merge_commit_sha":"$merge_sha","base":{"ref":"main"},"head":{"sha":"$CLOSE_HEAD_SHA","ref":"feat/x","repo":{"full_name":"acme/code-repo"}}}\n'
    else
      printf '{"merged":false,"state":"open","merge_commit_sha":"","base":{"ref":"main"},"head":{"sha":"$CLOSE_HEAD_SHA","ref":"feat/x","repo":{"full_name":"acme/code-repo"}}}\n'
    fi ;;
  *) echo '{}' ;;
esac
STUB
  chmod +x "$BIN/gh"
  cp "$BIN/gh" "$BIN/glab"
}

new_cross_close_case() { # <用例> <ok|no-ticket-sh|push-fail|wt-guard|ticket-branch|real-merge|real-squash|recovery>
  CASE="$1"
  local variant="${2:-ok}"
  local ticket_branch=main
  CASE_MERGE_SHA="$CLOSE_MERGE_SHA"
  if [ "$variant" = "ticket-branch" ]; then ticket_branch=tickets/main; fi
  local d="$WORK/$CASE"
  CASE_DIR="$d"
  REPO="$d/ticket"
  CODE="$d/code"
  HOME_DIR="$d/home"
  BIN="$d/bin"
  CALLS="$d/claim.calls"
  GH_CALLS="$d/gh.calls"
  GATE_ARGS="$d/gate.args"
  BOT_PROJECTS="$d/bot-projects.md"
  TICKET_REMOTE="$d/remotes/github.com/acme/ticket-repo.git"
  CODE_REMOTE="$d/remotes/github.com/acme/code-repo.git"
  mkdir -p "$REPO/.scratch/demo/issues" "$CODE" "$HOME_DIR/.orca/bin" "$BIN" "$d/remotes/github.com/acme"
  git init -q --bare "$TICKET_REMOTE"
  git init -q --bare "$CODE_REMOTE"
  git -C "$REPO" init -q -b "$ticket_branch"
  git -C "$REPO" config user.email test@example.com
  git -C "$REPO" config user.name "merge-once test"
  git -C "$REPO" config commit.gpgsign false
  printf '# 06\n\n**Status:** ready-to-merge\n\n**MR:** https://github.com/acme/code-repo/pull/42\n\n- [x] box\n' \
    > "$REPO/.scratch/demo/issues/06-x.md"
  [ "$variant" = "no-ticket-sh" ] || write_ticket_close_stub "$REPO" "$d"
  git -C "$REPO" add -A
  git -C "$REPO" commit -q -m init
  git -C "$REPO" remote add origin "$TICKET_REMOTE"
  git -C "$REPO" push -q origin "$ticket_branch"
  if [ "$variant" = "ticket-branch" ]; then
    # PR target 是 main，票仓当前分支是 tickets/main，两者并存于本地与远端：
    # 删掉 TICKET_BRANCH 取值行会误推 main 且 push 仍成功，只有钉远端 tickets/main 才能红。
    git -C "$REPO" branch main
    git -C "$REPO" push -q origin main
  fi
  if [ "$variant" = "push-fail" ]; then
    mkdir -p "$TICKET_REMOTE/hooks"
    printf '#!/bin/sh\nexit 1\n' > "$TICKET_REMOTE/hooks/pre-receive"
    chmod +x "$TICKET_REMOTE/hooks/pre-receive"
  fi
  git -C "$CODE" init -q -b main
  git -C "$CODE" config user.email test@example.com
  git -C "$CODE" config user.name "merge-once test"
  git -C "$CODE" config commit.gpgsign false
  printf 'code\n' > "$CODE/README.md"
  git -C "$CODE" add -A
  git -C "$CODE" commit -q -m init
  git -C "$CODE" remote add origin "$CODE_REMOTE"
  git -C "$CODE" push -q origin main
  if [ "$variant" = "real-merge" ] || [ "$variant" = "real-squash" ] || [ "$variant" = "recovery" ]; then
    git -C "$CODE" checkout -q -b feat/change
    mkdir -p "$CODE/docs"
    printf 'new doc\n' > "$CODE/docs/note.md"
    printf 'run\n' > "$CODE/run.sh"
    git -C "$CODE" add -A
    git -C "$CODE" commit -q -m "feat: change"
    git -C "$CODE" checkout -q main
    printf 'other pr\n' > "$CODE/other-main.txt"
    git -C "$CODE" add -A
    git -C "$CODE" commit -q -m "other main change"
    if [ "$variant" = "real-squash" ]; then
      git -C "$CODE" merge -q --squash feat/change >/dev/null 2>&1
      git -C "$CODE" commit -q -m "feat: squash"
    else
      git -C "$CODE" merge -q --no-ff feat/change -m "merge feat/change" >/dev/null 2>&1
    fi
    CASE_MERGE_SHA="$(git -C "$CODE" rev-parse HEAD)"
    git -C "$CODE" push -q origin main
  fi
  printf '%s\n' \
    '| slug | path | remote | default_branch | test_cmd |' \
    '|---|---|---|---|---|' \
    "| ticket-repo | $REPO | https://github.com/acme/ticket-repo.git | main | - |" \
    "| code-repo | $CODE | git@github.com:acme/code-repo.git | main | - |" > "$BOT_PROJECTS"
  write_claim_stub
  if [ "$variant" = "recovery" ]; then
    write_gh_stateful_stub premerged
  else
    write_gh_stateful_stub
  fi
  if [ "$variant" = "wt-guard" ]; then
    write_orca_stub "{\"result\":{\"worktrees\":[{\"displayName\":\"06-x\",\"path\":\"$REPO\"}]}}" "$d/orca.calls"
  else
    write_orca_stub '{"result":{"worktrees":[]}}' "$d/orca.calls"
  fi
  write_close_gate_stubs
  : > "$CALLS"
  : > "$GH_CALLS"
  : > "$GATE_ARGS"
  : > "$d/orca.calls"
  printf '\n--- %s ---\n' "$CASE"
}

run_close() {
  OUT="$(HOME="$HOME_DIR" ORCA_BIN_DIR="$BIN" BOT_PROJECTS="$BOT_PROJECTS" GH_TOKEN=test \
    POST_MERGE_BIN="${POST_MERGE_BIN:-}" MERGE_FOLLOWUP_TIMEOUT="${MERGE_FOLLOWUP_TIMEOUT:-}" \
    GIT_ALLOW_PROTOCOL=file GIT_TERMINAL_PROMPT=0 GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null \
    PATH="$BIN:$PATH" bash "$CASE_DIR/merge-butler/scripts/merge-once.sh" "$@" 2>&1)"
  RC=$?
}

expect_close_arg_exact() {
  if grep -qxF -- "$1" "$CASE_DIR/ticket-close.args" 2>/dev/null; then
    ok "$2"
  else
    bad "$2" "ticket.sh close 参数：$(tr '\n' '|' < "$CASE_DIR/ticket-close.args" 2>/dev/null)"
  fi
}
expect_close_arg_contains() {
  if grep -qF -- "$1" "$CASE_DIR/ticket-close.args" 2>/dev/null; then
    ok "$2"
  else
    bad "$2" "ticket.sh close 参数：$(tr '\n' '|' < "$CASE_DIR/ticket-close.args" 2>/dev/null)"
  fi
}
expect_close_pwd() {
  local got want
  got="$(cat "$CASE_DIR/ticket-close.pwd" 2>/dev/null)"
  want="$(cd "$REPO" && pwd)"
  if [ "$got" = "$want" ]; then ok 'ticket.sh close 在票仓执行（cwd = 票仓）'; else bad 'ticket.sh close 在票仓执行（cwd = 票仓）' "实际 cwd=${got:-<无>}"; fi
}
expect_close_branch() {
  local got
  got="$(cat "$CASE_DIR/ticket-close.branch" 2>/dev/null)"
  if [ "$got" = "$1" ]; then ok "ticket.sh close 时票仓在分支 $1"; else bad "ticket.sh close 时票仓在分支 $1" "实际分支：${got:-<无>}"; fi
}
expect_mr_note_body() {
  local want_body="merged by merge-butler at ${CLOSE_MERGE_SHA:0:7}; make check 7 PASS"
  local line
  line="$(grep -E '^gh pr comment 42 ' "$GH_CALLS" 2>/dev/null | head -1)"
  if printf '%s' "$line" | grep -qF -- "--body $want_body"; then
    ok 'MR note body 含短 sha 与 PR/测试关键字段'
  else
    bad 'MR note body 含短 sha 与 PR/测试关键字段' "期望 pr comment 42 的 --body 含：${want_body}；实际 gh 调用：$(tr '\n' '|' < "$GH_CALLS" 2>/dev/null)"
  fi
}
expect_ticket_pushed() { # [branch，默认 main]
  local branch="${1:-main}" lh rh subj
  lh="$(git -C "$REPO" rev-parse HEAD 2>/dev/null)"
  rh="$(git -C "$TICKET_REMOTE" rev-parse "$branch" 2>/dev/null)"
  subj="$(git -C "$TICKET_REMOTE" log -1 --format=%s "$branch" 2>/dev/null)"
  if [ -n "$lh" ] && [ "$lh" = "$rh" ]; then ok "按票仓分支 $branch 推到 T_REMOTE"; else bad "按票仓分支 $branch 推到 T_REMOTE" "本地 ${lh:-<空>} 远端 ${rh:-<空>}"; fi
  if [ "$subj" = 'ticket(06): done (MR !42 merged by merge-butler)' ]; then ok "远端 $branch 上是收口提交"; else bad "远端 $branch 上是收口提交" "实际：${subj:-<空>}"; fi
  if git -C "$TICKET_REMOTE" show "$branch:.scratch/demo/issues/06-x.md" 2>/dev/null | grep -qE '^\*\*Status:\*\* *done'; then ok '远端票面 Status: done'; else bad '远端票面 Status: done' '远端票面没改成 done'; fi
}
expect_no_worktree_rm() {
  if grep -qE 'worktree rm' "$CASE_DIR/orca.calls" 2>/dev/null; then
    bad "$1" "orca 被调用 rm：$(tr '\n' '|' < "$CASE_DIR/orca.calls")"
  else
    ok "$1"
  fi
}

write_followup_stub() { # <noop|sent|duplicate|pending|fail|sleep> [dest]
  local variant="$1" dest="${2:-$CASE_DIR/stub-followup.sh}"
  mkdir -p "$(dirname "$dest")"
  cat > "$dest" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$CASE_DIR/followup.calls"
prev=""
for a in "\$@"; do
  if [ "\$prev" = "--files" ]; then
    cp "\$a" "$CASE_DIR/followup.files" 2>/dev/null || true
  fi
  prev="\$a"
done
case "$variant" in
  noop) printf 'followup=noop\nreason=no-hit\nkey=demo|06|code-repo#42\n'; exit 0 ;;
  sent) printf 'followup=sent\nreason=-\nkey=demo|06|code-repo#42\nmsg_id=msg_stub\n'; exit 0 ;;
  duplicate) printf 'followup=duplicate\nreason=already-sent\nkey=demo|06|code-repo#42\nmsg_id=msg_stub\n'; exit 0 ;;
  pending) printf 'followup=pending\nreason=send-failed:rc=1\nkey=demo|06|code-repo#42\n'; exit 0 ;;
  fail) echo "boom" >&2; exit 3 ;;
  sleep) exec sleep 5 ;;
esac
STUB
  chmod +x "$dest"
}

expect_followup_calls() { # <expected>
  local n=0
  if [ -f "$CASE_DIR/followup.calls" ]; then
    n="$(wc -l < "$CASE_DIR/followup.calls" | tr -d ' ')"
  fi
  if [ "${n:-0}" = "$1" ]; then ok "评估器调用 $1 次"; else bad "评估器调用 $1 次" "实际 ${n:-0} 次：$(tr '\n' '|' < "$CASE_DIR/followup.calls" 2>/dev/null)"; fi
}
expect_followup_args() { # <expected commit sha> [ticket] [mr]
  local sha="$1" ticket="${2:-06}" mr="${3:-42}" line
  line="$(head -1 "$CASE_DIR/followup.calls" 2>/dev/null)"
  case "$line" in
    "notify --trigger merge --project $REPO --ticket $ticket --mr $mr --commit $sha --files "*) ok '参数：notify --trigger merge --project <票仓> --ticket <NN> --mr <iid> --commit <merge_sha> --files <list>' ;;
    *) bad '评估器参数符合约定' "实际：${line:-<无>}" ;;
  esac
}
expect_followup_files() { # <expected space-separated sorted lines>
  local got want
  got="$(sort "$CASE_DIR/followup.files" 2>/dev/null | tr '\n' ' ' | sed 's/ *$//')"
  want="$(printf '%s\n' "$1" | sort | tr '\n' ' ' | sed 's/ *$//')"
  if [ "$got" = "$want" ]; then ok "--files 是合并点第一父 diff（不含合并间隙的 main 改动）"; else bad "--files 是合并点第一父 diff" "期望 [$want] 实际 [$got]"; fi
}
expect_followup_lines() { # <count>
  local n
  n="$(printf '%s\n' "$OUT" | grep -cE '^FOLLOWUP ')"
  if [ "$n" = "$1" ]; then ok "FOLLOWUP 行数=$1"; else bad "FOLLOWUP 行数=$1" "实际 ${n}：$(printf '%s' "$OUT" | tr '\n' '|')"; fi
}
expect_order() { # <first substring> <second substring>
  if printf '%s\n' "$OUT" | awk -v a="$1" -v b="$2" 'index($0,a){ia=NR} index($0,b){ib=NR} END{exit !(ia && ib && ia<ib)}'; then
    ok "输出顺序：$1 → $2"
  else
    bad "输出顺序：$1 → $2" "$(printf '%s' "$OUT" | tr '\n' '|')"
  fi
}

printf 'merge-once.sh 自检（临时仓 + 桩）\n'

# ---------------------------------------------------------------------------
section '1. mode: manual：拒绝，只有 --force 放行'

new_case 'manual-refuse'
write_reader manual
run --next "$REPO"
expect_rc 1 'manual：拒绝自动合并'
expect_out '^MERGE-REFUSE manual' '明确提示 manual'
expect_out 'ticket.sh close' '给出人工收口命令'
expect_out '加 --force' '说明 --force 才放行'
expect_no_out '^PICK ticket=' '没有开始处理票'
expect_claimed 0 '拒绝发生在 SCAN 之前'

new_case 'manual-force'
write_reader manual
run --next "$REPO" --force
expect_no_out 'MERGE-REFUSE' '--force 放行'
expect_out 'MERGE-FAIL scan: 票 06-x.md' '过了守卫，按票继续（票面缺 MR 链接才停）'
expect_claimed 1 '--force 后 claim 照常执行'

new_case 'manual-explicit-iid'
write_reader manual
run 12 "$REPO"
expect_rc 1 '带 MR iid 也拒绝'
expect_out '^MERGE-REFUSE manual' '同样提示 manual'

new_case 'manual-explicit-iid-force'
write_reader manual
run 12 "$REPO" --force
expect_no_out 'MERGE-REFUSE' '显式 iid + --force 放行'
expect_out '^PICK ticket=- iid=12 ' '显式 iid 不扫票（ticket=-）'

# ---------------------------------------------------------------------------
section '2. mode: auto / 读不到图：不拦'

new_case 'auto-allow'
write_reader auto
run --next "$REPO"
expect_no_out 'MERGE-REFUSE' 'auto 不拦'
expect_out 'MERGE-FAIL scan: 票 06-x.md' 'auto 正常进 SCAN'
expect_claimed 1 'auto 正常 claim'

new_case 'reader-missing'
rm -f "$BIN/effective.sh"
run --next "$REPO"
expect_no_out 'MERGE-REFUSE' '没有读取器：不拦（保持今天的行为）'
expect_out 'MERGE-FAIL scan: 票 06-x.md' '照常进 SCAN'

new_case 'reader-fail'
cat > "$BIN/effective.sh" <<'STUB'
#!/usr/bin/env bash
echo "stub: 探测失败" >&2
echo "error=probe-failed" >&2
exit 1
STUB
chmod +x "$BIN/effective.sh"
run --next "$REPO"
expect_no_out 'MERGE-REFUSE' '读失败：这里不拦（precheck 负责 fail-closed）'
expect_out 'MERGE-FAIL scan: 票 06-x.md' '照常进 SCAN'

# ---------------------------------------------------------------------------
section '3. 跨仓 MR：按链接实际所在仓解析（--dry-run）'

new_cross_case 'cross-dry-run' 'https://github.com/Acme/Code-Repo/pull/42'
t_before="$(cksum "$REPO/.scratch/demo/issues/06-x.md" | awk '{print $1}')"
run --next "$REPO" --dry-run
expect_rc 0 '跨仓：--dry-run 退出 0'
expect_out "^PICK ticket=06-x.md iid=42 code_repo=$CODE remote=github.com/acme/code-repo$" 'PICK 给出 iid 与代码仓（ssh/大小写 remote 归一）'
expect_out "^CROSS-REPO ticket_repo=$REPO$" '跨仓多打一行票仓'
expect_out '^DRY-RUN ' '说明只解析'
expect_claimed 1 '--next 照常选票'
expect_gh_calls 0 'dry-run 不碰 gh'
expect_ticket_same "$t_before"
expect_dry_run_untouched

new_cross_case 'cross-registry-https' 'https://github.com/acme/code-repo/pull/7' '' 'https://GitHub.com/Acme/Code-Repo.git'
run --next "$REPO" --dry-run
expect_rc 0 '注册表 https 写法 + .git + 大小写也认'
expect_out "^PICK ticket=06-x.md iid=7 code_repo=$CODE " '同样解出代码仓'

new_cross_case 'cross-dry-run-explicit-ticket' 'https://github.com/Acme/Code-Repo/pull/42'
run --ticket="$REPO/.scratch/demo/issues/06-x.md" --dry-run
expect_rc 0 '指定票的演练：退出 0'
expect_out "^PICK ticket=06-x.md iid=42 code_repo=$CODE " '不看票状态，直接解析出代码仓'
expect_claimed 0 '指定票不 claim'

new_cross_case 'dry-run-needs-ticket' 'https://github.com/Acme/Code-Repo/pull/42'
run --dry-run
expect_rc 2 '--dry-run 没有 --next 也没有 --ticket：参数错误'

new_cross_case 'ticket-needs-dry-run' 'https://github.com/Acme/Code-Repo/pull/42'
run --ticket="$REPO/.scratch/demo/issues/06-x.md"
expect_rc 2 '--ticket 不带 --dry-run：拒绝（防止误当收口）'

new_cross_case 'unregistered-remote' 'https://github.com/acme/other-repo/pull/9'
t_before="$(cksum "$REPO/.scratch/demo/issues/06-x.md" | awk '{print $1}')"
run --next "$REPO" --dry-run
expect_rc 1 '未登记的 remote：退出 1'
expect_out '不在注册表' 'stderr 一行原因'
expect_out '^error=unregistered-remote$' '给出 error=unregistered-remote'
expect_no_out '^PICK ticket=' '没有 PICK（不猜路径）'
expect_ticket_same "$t_before"
expect_gh_calls 0

new_cross_case 'mixed-one-mine' 'https://github.com/acme/ticket-repo/pull/7 ; https://github.com/acme/code-repo/pull/42'
run --next "$REPO" --dry-run
expect_rc 0 '混着但有恰好一个本仓链接 → 用本仓'
expect_out "^PICK ticket=06-x.md iid=7 code_repo=$REPO remote=github.com/acme/ticket-repo$" 'iid 取本仓那个'
expect_no_out '^CROSS-REPO' '代码仓 = 票仓，不打 CROSS-REPO'

new_cross_case 'mixed-no-mine' 'https://github.com/acme/code-repo/pull/42 ; https://github.com/acme/other-repo/pull/9'
run --next "$REPO" --dry-run
expect_rc 1 '两个别仓链接：AMBIG 停'
expect_out 'MERGE-FAIL scan: 票 06-x.md 有多个别仓 MR 链接' '说明是 AMBIG'
expect_no_out '^PICK ticket=' '不猜哪个是这轮的'

new_cross_case 'multiple-mine' 'https://github.com/acme/ticket-repo/pull/7 ; https://github.com/acme/ticket-repo/pull/8'
run --next "$REPO" --dry-run
expect_rc 1 '两个本仓链接：AMBIG 停'
expect_out '有多个本仓 MR 链接' '说明是 AMBIG'

new_cross_case 'body-link-ignored' 'https://github.com/acme/code-repo/pull/42' 'See also https://github.com/acme/ticket-repo/pull/7'
run --next "$REPO" --dry-run
expect_rc 0 '正文里的链接不参与判定'
expect_out "^PICK ticket=06-x.md iid=42 code_repo=$CODE " '仍取 MR 行的 42'

new_cross_case 'same-repo-dry-run' 'https://github.com/acme/ticket-repo/pull/9'
run --next "$REPO" --dry-run
expect_rc 0 '同仓票照常解析'
expect_out "^PICK ticket=06-x.md iid=9 code_repo=$REPO remote=github.com/acme/ticket-repo$" '代码仓 = 票仓'
expect_no_out '^CROSS-REPO' '同仓不打 CROSS-REPO'

# ---------------------------------------------------------------------------
section '4. 非 dry-run：门禁跑在代码仓，票仓透传'

new_cross_case 'cross-gate-args' 'https://github.com/Acme/Code-Repo/pull/42'
write_gate_stub
run_copy --next "$REPO"
expect_rc 1 '门禁桩失败即停（没往下合并）'
expect_out '^PICK ticket=06-x.md iid=42 ' '先打 PICK'
expect_out '^SCRATCH SKIP cross-repo' '跨仓跳过票面归一并说明'
expect_gate_args "42|$CODE|$REPO"
expect_no_out '^MERGE OK' '没有执行合并'

# ---------------------------------------------------------------------------
section '5. 跨仓 CLOSE：取值链、ticket.sh close 与推送目标一致、失败路径'

new_cross_close_case 'cross-close-ok'
run_close --next "$REPO"
expect_rc 0 '跨仓收口退出 0'
expect_out '^CROSS-REPO ticket_repo=' '识别为跨仓'
expect_out '^CLOSE OK ticket=06 ' '打出 CLOSE OK 与票号'
expect_out '^NOTE OK !42$' 'MR note 已留（NOTE OK）'
expect_mr_note_body
expect_gate_args "42|$CODE|$REPO"
expect_close_pwd
expect_close_arg_exact 'close' 'close 子命令'
expect_close_arg_exact '06' '票号 06'
expect_close_arg_exact '--local' '--local 透传'
expect_close_arg_exact '.scratch/demo/issues' '--local 指向票仓 .scratch'
expect_close_arg_exact '--body' '--body 透传'
expect_close_arg_contains "MR !42 merged by merge-butler at ${CLOSE_MERGE_SHA:0:7}; tests: make check PASS" 'body 带上 MR 号、合并 sha 与测试命令'
expect_ticket_pushed
expect_out 'did=.*push' 'did 记下 push'
expect_no_worktree_rm '没有动真实 worktree'

new_cross_close_case 'cross-close-ticket-branch' ticket-branch
remote_main_before="$(git -C "$TICKET_REMOTE" rev-parse main 2>/dev/null)"
run_close --next "$REPO"
expect_rc 0 '票仓分支 ≠ target：跨仓收口退出 0'
expect_out '^CLOSE OK ticket=06 ' '票仓分支 ≠ target：打出 CLOSE OK'
expect_close_branch 'tickets/main'
expect_ticket_pushed tickets/main
if [ "$(git -C "$TICKET_REMOTE" rev-parse main 2>/dev/null)" = "$remote_main_before" ]; then ok '远端 main 未被推（推送目标不是 PR target）'; else bad '远端 main 未被推（推送目标不是 PR target）' '远端 main 动了'; fi

new_cross_close_case 'cross-close-no-ticket-sh' no-ticket-sh
t_before="$(cksum "$REPO/.scratch/demo/issues/06-x.md" | awk '{print $1}')"
rh_before="$(git -C "$TICKET_REMOTE" rev-parse main 2>/dev/null)"
run_close --next "$REPO"
expect_rc 1 '票仓没有 scripts/ticket.sh：退出 1'
expect_out '^MERGE-FAIL close: 票仓没有 scripts/ticket\.sh' '错误消息符合约定'
expect_out 'MR 已合并并通过 main 复测' '消息带上已合并的 sha 提示'
expect_no_out '^CLOSE OK' '没有收口'
expect_ticket_same "$t_before"
if [ ! -e "$CASE_DIR/ticket-close.args" ]; then ok '没有调用 ticket.sh'; else bad '没有调用 ticket.sh' 'ticket.sh 竟被执行'; fi
if [ "$(git -C "$TICKET_REMOTE" rev-parse main 2>/dev/null)" = "$rh_before" ]; then ok '没有推送'; else bad '没有推送' '远端 main 动了'; fi

new_cross_close_case 'cross-close-push-rejected' push-fail
rh_before="$(git -C "$TICKET_REMOTE" rev-parse main 2>/dev/null)"
run_close --next "$REPO"
expect_rc 1 'push 被拒：退出 1'
expect_out '^MERGE-FAIL close: push 被拒：票已本地提交' '错误消息符合约定'
expect_out '未推送，需人工' '提示需要人工'
if [ "$(git -C "$REPO" log -1 --format=%s)" = 'ticket(06): done (MR !42 merged by merge-butler)' ]; then ok '本地已提交收口'; else bad '本地已提交收口' "本地 HEAD：$(git -C "$REPO" log -1 --format=%s)"; fi
if [ "$(git -C "$TICKET_REMOTE" rev-parse main 2>/dev/null)" = "$rh_before" ]; then ok '远端没收到被拒的提交'; else bad '远端没收到被拒的提交' '远端 main 动了'; fi

new_cross_close_case 'cross-close-wt-guard' wt-guard
run_close --next "$REPO"
expect_rc 0 'worktree slug 守卫不符只警告，整体成功'
wt_slug="$(printf '%s' "$(git -C "$REPO" remote get-url origin)" | sed -E 's#^[a-z+]+://[^/]+/##; s#^[^@]+@[^:]+:##; s#\.git$##')"
code_slug="$(printf '%s' "$(git -C "$CODE" remote get-url origin)" | sed -E 's#^[a-z+]+://[^/]+/##; s#^[^@]+@[^:]+:##; s#\.git$##')"
expect_out "worktree 06-x 属于 ${wt_slug}（不是代码仓 ${code_slug}），未清理" '守卫消息符合约定'
expect_out '^CLOSE OK ticket=06 ' '照常打出 CLOSE OK'
expect_ticket_pushed
expect_no_worktree_rm '没有清理不属于代码仓的 worktree'

# ---------------------------------------------------------------------------
section '6. 合并后回流：CLOSE 成功后调用评估器一次'

new_cross_close_case 'followup-noop' real-merge
write_followup_stub noop "$CASE_DIR/stub-followup.sh"
POST_MERGE_BIN="$CASE_DIR/stub-followup.sh" run_close --next "$REPO"
expect_rc 0 '普通合入（noop）：整体成功'
expect_out '^CLOSE OK ticket=06 ' '仍有 CLOSE OK'
expect_out '^FOLLOWUP noop ' '输出 FOLLOWUP noop 一行'
expect_out '^MERGE-ONCE DONE ' '仍有 MERGE-ONCE DONE'
expect_followup_lines 1 '只输出一行 FOLLOWUP'
expect_order 'CLOSE OK' 'FOLLOWUP noop' 'FOLLOWUP 在 CLOSE OK 之后'
expect_order 'FOLLOWUP noop' 'MERGE-ONCE DONE' 'FOLLOWUP 在 MERGE-ONCE DONE 之前'
expect_followup_calls 1 '评估器只调用一次'
expect_followup_args "$CASE_MERGE_SHA"
expect_followup_files 'docs/note.md
run.sh'
expect_ticket_pushed

new_cross_close_case 'followup-squash-files' real-squash
write_followup_stub noop "$CASE_DIR/stub-followup.sh"
POST_MERGE_BIN="$CASE_DIR/stub-followup.sh" run_close --next "$REPO"
expect_rc 0 '单父 squash commit：整体成功'
expect_out '^FOLLOWUP noop ' 'squash：输出 FOLLOWUP noop'
expect_followup_calls 1 'squash：评估器只调用一次'
expect_followup_args "$CASE_MERGE_SHA"
expect_followup_files 'docs/note.md
run.sh'

new_cross_close_case 'followup-sent' real-merge
write_followup_stub sent "$CASE_DIR/stub-followup.sh"
POST_MERGE_BIN="$CASE_DIR/stub-followup.sh" run_close --next "$REPO"
expect_rc 0 '命中发送成功：整体成功'
expect_out '^FOLLOWUP sent key=demo\|06\|code-repo#42 msg_id=msg_stub$' '输出 FOLLOWUP sent 一行'
expect_out '^MERGE-ONCE DONE ' 'sent：仍有 MERGE-ONCE DONE'
expect_followup_lines 1 'sent：只输出一行 FOLLOWUP'
expect_followup_calls 1 'sent：评估器只调用一次'

new_cross_close_case 'followup-duplicate' real-merge
write_followup_stub duplicate "$CASE_DIR/stub-followup.sh"
POST_MERGE_BIN="$CASE_DIR/stub-followup.sh" run_close --next "$REPO"
expect_rc 0 '重复事件：整体成功'
expect_out '^FOLLOWUP duplicate key=demo\|06\|code-repo#42 reason=already-sent$' '输出 FOLLOWUP duplicate 一行'
expect_followup_lines 1 'duplicate：只输出一行 FOLLOWUP'
expect_followup_calls 1 'duplicate：评估器只调用一次'

new_cross_close_case 'followup-pending' real-merge
write_followup_stub pending "$CASE_DIR/stub-followup.sh"
POST_MERGE_BIN="$CASE_DIR/stub-followup.sh" run_close --next "$REPO"
expect_rc 0 '发送失败（pending）：仍退出 0'
expect_out '^FOLLOWUP warn followup=pending reason=send-failed:rc=1; handoff 发送与去重只在 post-merge-followup\.sh$' '发送失败：输出 FOLLOWUP warn 并提示单点'
expect_out '^MERGE-ONCE DONE ' 'pending：仍有 MERGE-ONCE DONE'
expect_followup_lines 1 'pending：只输出一行 FOLLOWUP'
expect_followup_calls 1 'pending：评估器只调用一次（不重试）'
expect_ticket_pushed

new_cross_close_case 'followup-fail' real-merge
write_followup_stub fail "$CASE_DIR/stub-followup.sh"
POST_MERGE_BIN="$CASE_DIR/stub-followup.sh" run_close --next "$REPO"
expect_rc 0 '评估器非 0：合并仍成功退出 0'
expect_out '^FOLLOWUP warn evaluator_rc=3; handoff 发送与去重只在 post-merge-followup\.sh$' '评估器非 0：输出 FOLLOWUP warn 并提示单点'
expect_out '^MERGE-ONCE DONE ' 'fail：仍有 MERGE-ONCE DONE'
expect_followup_lines 1 'fail：只输出一行 FOLLOWUP'
expect_followup_calls 1 'fail：评估器只调用一次（不重试）'
expect_ticket_pushed

new_cross_close_case 'followup-timeout' real-merge
write_followup_stub sleep "$CASE_DIR/stub-followup.sh"
POST_MERGE_BIN="$CASE_DIR/stub-followup.sh" MERGE_FOLLOWUP_TIMEOUT=1 run_close --next "$REPO"
expect_rc 0 '评估器超时：合并仍成功退出 0'
expect_out '^FOLLOWUP warn timeout=1s; handoff 发送与去重只在 post-merge-followup\.sh$' '超时：输出 FOLLOWUP warn 并提示单点'
expect_out '^MERGE-ONCE DONE ' 'timeout：仍有 MERGE-ONCE DONE'
expect_followup_lines 1 'timeout：只输出一行 FOLLOWUP'
expect_followup_calls 1 'timeout：只调用一次'
expect_ticket_pushed

new_cross_close_case 'followup-recovery' recovery
write_followup_stub sent "$CASE_DIR/stub-followup.sh"
POST_MERGE_BIN="$CASE_DIR/stub-followup.sh" run_close --next "$REPO"
expect_rc 0 '已合并恢复路径：整体成功'
expect_out '^SKIP already merged !42 ' '走上 SKIP already merged 恢复路径'
expect_out '^CLOSE OK ticket=06 ' '补完 CLOSE'
expect_out '^FOLLOWUP sent ' '补完 CLOSE 后调用评估器一次'
expect_followup_calls 1 '恢复路径：评估器只调用一次'
expect_followup_args "$CASE_MERGE_SHA"
expect_followup_files 'docs/note.md
run.sh'
expect_ticket_pushed

new_cross_close_case 'followup-no-close' real-merge
write_followup_stub noop "$CASE_DIR/stub-followup.sh"
POST_MERGE_BIN="$CASE_DIR/stub-followup.sh" run_close --next "$REPO" --no-close
expect_rc 0 '--no-close：退出 0'
expect_out '^CLOSE SKIPPED' '--no-close：照常跳过 CLOSE'
expect_no_out '^FOLLOWUP' '--no-close：不调用评估器（无 FOLLOWUP 行）'
expect_followup_calls 0 '--no-close：评估器 0 次调用'

new_cross_close_case 'followup-home-default' real-merge
write_followup_stub noop "$HOME_DIR/.orca/bin/post-merge-followup.sh"
run_close --next "$REPO"
expect_rc 0 '默认路径 ~/.orca/bin：整体成功'
expect_out '^FOLLOWUP noop ' '默认路径 HOME 下评估器被调用'
expect_followup_calls 1 '默认路径：评估器只调用一次'

new_cross_close_case 'followup-ticket-repo-fallback' real-merge
write_followup_stub noop "$REPO/scripts/post-merge-followup.sh"
run_close --next "$REPO"
expect_rc 0 'HOME 无评估器时回退票仓 scripts：整体成功'
expect_out '^FOLLOWUP noop ' '回退 $TICKET_REPO/scripts/post-merge-followup.sh'
expect_followup_calls 1 '回退路径：评估器只调用一次'

new_case 'followup-manual'
write_reader manual
write_followup_stub noop "$CASE_DIR/stub-followup.sh"
POST_MERGE_BIN="$CASE_DIR/stub-followup.sh" run 12 "$REPO"
expect_rc 1 'manual：仍拒绝自动合并'
expect_out '^MERGE-REFUSE manual' 'manual：仍输出 MERGE-REFUSE'
expect_no_out '^FOLLOWUP' 'MERGE-REFUSE manual：不调用评估器'
expect_followup_calls 0 'MERGE-REFUSE manual：评估器 0 次调用'

new_cross_case 'followup-gate-fail' 'https://github.com/Acme/Code-Repo/pull/42'
write_gate_stub
write_followup_stub noop "$CASE_DIR/stub-followup.sh"
POST_MERGE_BIN="$CASE_DIR/stub-followup.sh" run_copy --next "$REPO"
expect_rc 1 '门禁失败停在合并前：退出 1'
expect_no_out '^FOLLOWUP' '门禁失败：不调用评估器'
expect_followup_calls 0 '门禁失败：评估器 0 次调用'

# ---------------------------------------------------------------------------
section '7. 结构断言：handoff 发送与去重只在 post-merge-followup.sh'

if grep -qE 'orca[[:space:]]+orchestration[[:space:]]+send' "$MERGE_ONCE"; then
  bad 'merge-once.sh 不直发 dev-butler handoff' 'handoff 发送与去重只在 post-merge-followup.sh'
else
  ok 'merge-once.sh 不直接调用 orca orchestration send（handoff 发送与去重只在 post-merge-followup.sh）'
fi
if grep -q 'post-merge-followup\.tsv' "$MERGE_ONCE"; then
  bad 'merge-once.sh 不碰去重账本' 'handoff 发送与去重只在 post-merge-followup.sh'
else
  ok 'merge-once.sh 不写 post-merge-followup.tsv 去重账本（handoff 发送与去重只在 post-merge-followup.sh）'
fi
if grep -q 'post-merge-followup\.sh' "$MERGE_ONCE"; then
  ok 'merge-once.sh 只调用 post-merge-followup.sh'
else
  bad 'merge-once.sh 只调用 post-merge-followup.sh' 'handoff 发送与去重只在 post-merge-followup.sh'
fi
if grep -q 'handoff 发送与去重只在 post-merge-followup\.sh' "$MERGE_ONCE"; then
  ok '失败信息提示 handoff 发送与去重只在 post-merge-followup.sh'
else
  bad '失败信息提示 handoff 发送与去重只在 post-merge-followup.sh' '源码里缺提示文本'
fi

# ---------------------------------------------------------------------------
printf '\n\033[1m结果：%d 通过，%d 失败\033[0m\n' "$PASS" "$FAIL"
if [ "$FAIL" -gt 0 ]; then
  printf '%s\n' "$FAILED_NAMES"
  exit 1
fi
