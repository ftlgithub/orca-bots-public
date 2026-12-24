#!/usr/bin/env bash
# scripts/pipeline（~/.orca/bin/pipeline 启动器）的自检：读图路径按 commit 物化干净树、
# 缓存复用与回收、并发锁、闸门变化，以及不带 --ref 的旧路径。
#
# 全部在临时目录里跑：临时 registry + 临时共享 checkout + 临时 ORCA_MIRROR_DIR + 桩 CLI，
# 不碰真实 ~/.orca/mirror、不碰真实 checkout、不抢真实锁。
#
# 用法：
#   ./scripts/tests/test-pipeline-launcher.sh        # 跑全部用例
#   ./scripts/tests/test-pipeline-launcher.sh -v     # 额外打印每个用例
#
# 退出码：0 全过；1 有失败。
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
LAUNCHER="$ROOT/scripts/pipeline"
VERBOSE=0
[ "${1:-}" = "-v" ] && VERBOSE=1

[ -f "$LAUNCHER" ] || { echo "找不到 $LAUNCHER" >&2; exit 2; }
REAL_GIT="$(command -v git)"
[ -n "$REAL_GIT" ] || { echo "需要 git" >&2; exit 2; }
export REAL_GIT

TMPBASE="${TMPDIR:-/tmp}"
WORK="$(mktemp -d "${TMPBASE%/}/pipeline-launcher-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

# git 垫片：转发真实 git；顺带记录 worktree add 次数，并可按环境变量注入
# 物化后的验证失败（HEAD 不符 / 工作树脏）或让 worktree add 直接失败。
# 只作用于物化树（-C 在 $ORCA_MIRROR_DIR 下）；BREAK_ADD 对所有 worktree add 生效。
SHIM_BIN="$WORK/shim"
mkdir -p "$SHIM_BIN"
cat > "$SHIM_BIN/git" <<'SHIM'
#!/usr/bin/env bash
args="$*"
if [ -n "${GIT_SHIM_WT_LOG:-}" ]; then
  case " $args " in *" worktree add "*) printf '%s\n' "$args" >> "$GIT_SHIM_WT_LOG" ;; esac
fi
if [ "${GIT_SHIM_BREAK_ADD:-0}" = 1 ]; then
  case " $args " in *" worktree add "*) exit 1 ;; esac
fi
mirror="${ORCA_MIRROR_DIR:-}"
if [ -n "$mirror" ]; then
  case " $args " in
    *" -C $mirror"*)
      if [ "${GIT_SHIM_BREAK_HEAD:-0}" = 1 ]; then
        case " $args " in *" rev-parse HEAD"*) printf '0000000000000000000000000000000000000000\n'; exit 0 ;; esac
      fi
      if [ "${GIT_SHIM_DIRTY:-0}" = 1 ]; then
        case " $args " in *" status --porcelain -uno"*) printf ' M README.md\n'; exit 0 ;; esac
      fi
      ;;
  esac
fi
exec "$REAL_GIT" "$@"
SHIM
chmod +x "$SHIM_BIN/git"
export PATH="$SHIM_BIN:$PATH"

PASS=0
FAIL=0
FAILED_NAMES=""
CASE=""
OUT=""
ERRM=""
RC=0

ok() { PASS=$((PASS + 1)); printf '  \033[32m✓\033[0m %s\n' "$1"; }
bad() {
  FAIL=$((FAIL + 1))
  FAILED_NAMES="$FAILED_NAMES
  - $CASE: $1${2:+（$2）}"
  printf '  \033[31m✗\033[0m %s\n' "$1"
  [ -n "${2:-}" ] && printf '      %s\n' "$2"
}
section() { printf '\n\033[1m%s\033[0m\n' "$1"; }

new_case() {
  CASE="$1"
  D="$WORK/$CASE"
  REPO="$D/repo"
  MIRROR="$D/mirror"
  REG="$D/registry.md"
  mkdir -p "$D"
  : > "$D/wt.log"
  unset ORCA_MIRROR_KEEP ORCA_MIRROR_LOCK_WAIT_SECONDS ORCA_MIRROR_LOCK_TTL_SECONDS
  unset GIT_SHIM_BREAK_HEAD GIT_SHIM_DIRTY GIT_SHIM_BREAK_ADD
  export GIT_SHIM_WT_LOG="$D/wt.log"
  OUT=""
  ERRM=""
  RC=0
  [ "$VERBOSE" = 1 ] && printf '\n--- %s ---\n' "$CASE"
}

# setup_repo [with_cli:1|0]：建共享 checkout、一次初始提交、origin/main 与 registry。
setup_repo() {
  local with_cli="${1:-1}"
  git init -q "$REPO"
  git -C "$REPO" config user.email test@example.com
  git -C "$REPO" config user.name "pipeline launcher test"
  git -C "$REPO" config commit.gpgsign false
  mkdir -p "$REPO/bin"
  if [ "$with_cli" = 1 ]; then
    cat > "$REPO/bin/pipeline" <<'STUB'
#!/usr/bin/env bash
echo "MIRROR_SELF=$0"
echo "MIRROR_PWD=$(pwd)"
echo "MIRROR_HEAD=$(git rev-parse HEAD)"
echo "MIRROR_ARGS=$*"
STUB
    chmod +x "$REPO/bin/pipeline"
  fi
  printf 'readme\n' > "$REPO/README.md"
  git -C "$REPO" add -A
  git -C "$REPO" commit -q -m init
  git -C "$REPO" branch -M main
  git -C "$REPO" update-ref refs/remotes/origin/main HEAD
  git -C "$REPO" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
  write_registry
}

write_registry() {
  printf '# test registry\n\n| slug | path | remote | default_branch |\n|---|---|---|---|\n| acme-plugin | %s | none | main |\n' \
    "$REPO" > "$REG"
}

commit_repo() { # message -> new sha in $SHA
  git -C "$REPO" add -A
  git -C "$REPO" commit -q -m "$1"
  SHA="$(git -C "$REPO" rev-parse HEAD)"
}

run_launcher() { # args...
  local rc=0
  OUT="$(PIPELINE_SLUG=acme-plugin ORCA_BOT_PROJECTS="$REG" ORCA_MIRROR_DIR="$MIRROR" bash "$LAUNCHER" "$@" 2>"$WORK/.lerr")" || rc=$?
  RC=$rc
  ERRM="$(cat "$WORK/.lerr" 2>/dev/null || true)"
  [ "$VERBOSE" = 1 ] && printf 'rc=%s\nSTDOUT:\n%s\nSTDERR:\n%s\n' "$RC" "$OUT" "$ERRM"
}

expect_rc() { if [ "$RC" = "$1" ]; then ok "$2（rc=${RC}）"; else bad "$2" "期望 rc=${1}，实际 rc=${RC}；stderr=$(printf '%s' "$ERRM" | tr '\n' '|')"; fi; }
expect_out() { if printf '%s\n' "$OUT" | grep -qF -- "$1"; then ok "$2"; else bad "$2" "stdout 不含 [$1]：$(printf '%s' "$OUT" | tr '\n' '|')"; fi; }
expect_no_out() { if printf '%s\n' "$OUT" | grep -qF -- "$1"; then bad "$2" "stdout 不应含 [$1]：$(printf '%s' "$OUT" | tr '\n' '|')"; else ok "$2"; fi; }
expect_err() { if printf '%s\n' "$ERRM" | grep -qF -- "$1"; then ok "$2"; else bad "$2" "stderr 不含 [$1]：$(printf '%s' "$ERRM" | tr '\n' '|')"; fi; }
expect_reason_and_code() { # code
  if printf '%s\n' "$ERRM" | grep -qF 'pipeline launcher:' && printf '%s\n' "$ERRM" | grep -qF "error=$1"; then
    ok "原因一行 + error=$1"
  else
    bad "原因一行 + error=$1" "stderr=$(printf '%s' "$ERRM" | tr '\n' '|')"
  fi
}
wt_adds() { [ -f "$D/wt.log" ] && wc -l < "$D/wt.log" | tr -d ' ' || printf '0'; }
head_of() { git -C "$1" rev-parse HEAD 2>/dev/null || true; }

printf 'pipeline 启动器自检（临时 registry / checkout / mirror + 桩 CLI）\n'

# ---------------------------------------------------------------------------
section '1. --ref 解析：解析不出 commit 就 fail-closed'
new_case ref-commit-missing
setup_repo
run_launcher show --json --project "$REPO" --ref origin/nope
expect_rc 1 '--ref 解析失败退出 1'
expect_reason_and_code ref-commit-missing
if [ ! -d "$MIRROR/acme-plugin" ]; then ok '未物化（没有镜像目录）'; else bad '未物化（没有镜像目录）' "$MIRROR/acme-plugin"; fi

# ---------------------------------------------------------------------------
section '2. 共享 checkout 脏 / 在非默认分支都不再停摆，CLI 在镜像树里跑'
new_case read-dirty
setup_repo
C="$(head_of "$REPO")"
printf 'dirty\n' >> "$REPO/README.md"
run_launcher show --json --project "$REPO" --ref origin/main
expect_rc 0 '共享 checkout 有未提交改动仍读图成功'
expect_out "MIRROR_HEAD=$C" '物化树 HEAD 等于 ref commit'
expect_out "MIRROR_SELF=$MIRROR/acme-plugin/$C/bin/pipeline" "CLI 二进制来自镜像树"
expect_out "MIRROR_PWD=$MIRROR/acme-plugin/$C" "CLI 的工作目录是镜像树（pwd）"
expect_no_out "MIRROR_SELF=$REPO/bin/pipeline" 'CLI 不是共享 checkout 的那份'
expect_out "MIRROR_ARGS=show --json --project $REPO --ref origin/main" 'CLI 收到的参数原样不变'

new_case read-other-branch
setup_repo
C="$(head_of "$REPO")"
git -C "$REPO" checkout -q -b other
printf 'branch work\n' >> "$REPO/README.md"
commit_repo 'other branch commit'
OTHER="$(head_of "$REPO")"
run_launcher show --json --project "$REPO" --ref origin/main
expect_rc 0 '共享 checkout 在非默认分支仍读图成功'
expect_out "MIRROR_HEAD=$C" '物化的是 origin/main 的 commit（不是 other 分支 HEAD）'
if [ "$C" != "$OTHER" ]; then ok '共享 HEAD 与 ref commit 确实不同（证明没在共享树里跑）'; else bad '共享 HEAD 与 ref commit 不同' "both $C"; fi

new_case read-detached
setup_repo
C="$(head_of "$REPO")"
git -C "$REPO" checkout -q --detach HEAD
run_launcher show --json --project "$REPO" --ref origin/main
expect_rc 0 '共享 checkout detached 仍读图成功'
expect_out "MIRROR_HEAD=$C" '物化树 HEAD 等于 ref commit'

# ---------------------------------------------------------------------------
section '3. 同一 commit 复用：不重复 git worktree add'
new_case reuse
setup_repo
C="$(head_of "$REPO")"
run_launcher show --json --project "$REPO" --ref origin/main
expect_rc 0 '首次读图成功'
FIRST_WT="$(wt_adds)"
FIRST_OUT="$OUT"
run_launcher show --json --project "$REPO" --ref origin/main
expect_rc 0 '同 commit 第二次读图成功'
if [ "$FIRST_WT" = "1" ] && [ "$(wt_adds)" = "1" ]; then
  ok '两次调用只发生 1 次 git worktree add（复用了镜像）'
else
  bad '两次调用只发生 1 次 git worktree add（复用了镜像）' "first=$FIRST_WT after=$(wt_adds)"
fi
if [ "$FIRST_OUT" = "$OUT" ]; then ok '两次输出一致（同一镜像目录）'; else bad '两次输出一致' "first=$(printf '%s' "$FIRST_OUT" | tr '\n' '|') now=$(printf '%s' "$OUT" | tr '\n' '|')"; fi

# ---------------------------------------------------------------------------
section '4. 两个 commit 各自独立目录，先物化的不被改写'
new_case two-commits
setup_repo
C1="$(head_of "$REPO")"
run_launcher show --json --project "$REPO" --ref "$C1"
expect_rc 0 'commit1 读图成功'
expect_out "MIRROR_HEAD=$C1" 'commit1 物化树 HEAD'
printf 'second\n' >> "$REPO/README.md"
commit_repo 'second commit'
C2="$SHA"
run_launcher show --json --project "$REPO" --ref "$C2"
expect_rc 0 'commit2 读图成功'
expect_out "MIRROR_HEAD=$C2" 'commit2 物化树 HEAD'
if [ -d "$MIRROR/acme-plugin/$C1" ] && [ -d "$MIRROR/acme-plugin/$C2" ]; then ok '两个 commit 目录同时存在'; else bad '两个 commit 目录同时存在' "$(ls "$MIRROR/acme-plugin" 2>/dev/null | tr '\n' ' ')"; fi
if [ "$(head_of "$MIRROR/acme-plugin/$C1")" = "$C1" ]; then ok '先物化的目录内容未被改写（HEAD 仍是 C1）'; else bad '先物化的目录内容未被改写' "head=$(head_of "$MIRROR/acme-plugin/$C1")"; fi
if [ "$(head_of "$MIRROR/acme-plugin/$C2")" = "$C2" ]; then ok '后物化的目录 HEAD 是 C2'; else bad '后物化的目录 HEAD 是 C2'; fi

# ---------------------------------------------------------------------------
section '5. 回收：超过 ORCA_MIRROR_KEEP 后最老的目录消失'
new_case keep-reclaim
setup_repo
export ORCA_MIRROR_KEEP=2
C1="$(head_of "$REPO")"
run_launcher show --json --project "$REPO" --ref "$C1"
expect_rc 0 'commit1 读图成功'
printf 'b\n' >> "$REPO/README.md"; commit_repo 'b'; C2="$SHA"
run_launcher show --json --project "$REPO" --ref "$C2"
expect_rc 0 'commit2 读图成功'
printf 'c\n' >> "$REPO/README.md"; commit_repo 'c'; C3="$SHA"
run_launcher show --json --project "$REPO" --ref "$C3"
expect_rc 0 'commit3 读图成功'
if [ ! -d "$MIRROR/acme-plugin/$C1" ]; then ok '最老的 C1 目录已被回收'; else bad '最老的 C1 目录已被回收' "$(ls "$MIRROR/acme-plugin" | tr '\n' ' ')"; fi
if [ -d "$MIRROR/acme-plugin/$C2" ] && [ -d "$MIRROR/acme-plugin/$C3" ]; then ok '最近两个目录保留'; else bad '最近两个目录保留' "$(ls "$MIRROR/acme-plugin" | tr '\n' ' ')"; fi
if git -C "$REPO" worktree list | grep -qF "$C1"; then bad 'worktree list 里不再有 C1' "$(git -C "$REPO" worktree list | tr '\n' '|')"; else ok 'worktree list 里不再有 C1'; fi

# ---------------------------------------------------------------------------
section '6. 物化后的验证失败：HEAD 不符 / 工作树脏 / CLI 缺失'
new_case verify-head-mismatch
setup_repo
export GIT_SHIM_BREAK_HEAD=1
run_launcher show --json --project "$REPO" --ref origin/main
unset GIT_SHIM_BREAK_HEAD
expect_rc 1 'HEAD != commit 退出 1'
expect_reason_and_code mirror-verify-failed

new_case verify-dirty
setup_repo
export GIT_SHIM_DIRTY=1
run_launcher show --json --project "$REPO" --ref origin/main
unset GIT_SHIM_DIRTY
expect_rc 1 '物化树脏退出 1'
expect_reason_and_code mirror-verify-failed

new_case verify-cli-missing
setup_repo 0
run_launcher show --json --project "$REPO" --ref origin/main
expect_rc 1 '物化树没有 CLI 退出 1'
expect_reason_and_code mirror-verify-failed

# ---------------------------------------------------------------------------
section '6b. 自愈：脏镜像重建一次 / 带外删目录 prune 重试 / 重建仍失败保持错误码'
new_case selfheal-dirty
setup_repo
C="$(head_of "$REPO")"
run_launcher show --json --project "$REPO" --ref origin/main
expect_rc 0 '先物化一次'
printf 'tamper\n' >> "$MIRROR/acme-plugin/$C/README.md"
run_launcher show --json --project "$REPO" --ref origin/main
expect_rc 0 '镜像树脏 → 移除重建后成功（不粘住）'
expect_out "MIRROR_HEAD=$C" '重建后 HEAD 仍是该 commit'
if [ -z "$(git -C "$MIRROR/acme-plugin/$C" status --porcelain -uno)" ]; then ok '重建后工作树干净（脏改动已丢弃）'; else bad '重建后工作树干净' "$(git -C "$MIRROR/acme-plugin/$C" status --porcelain -uno | tr '\n' '|')"; fi
if [ "$(wt_adds)" = 2 ]; then ok '重建恰好多做 1 次 git worktree add'; else bad '重建恰好多做 1 次 git worktree add' "wt_adds=$(wt_adds)"; fi
run_launcher show --json --project "$REPO" --ref origin/main
expect_rc 0 '愈合后同 commit 再次调用成功'
if [ "$(wt_adds)" = 2 ]; then ok '愈合后复用镜像（不再新增 add）'; else bad '愈合后复用镜像（不再新增 add）' "wt_adds=$(wt_adds)"; fi

new_case selfheal-orphan
setup_repo
C="$(head_of "$REPO")"
run_launcher show --json --project "$REPO" --ref origin/main
expect_rc 0 '先物化一次'
rm -rf "$MIRROR/acme-plugin/$C"
if [ "$(git -C "$REPO" worktree list --porcelain | grep -c '^worktree ')" = 2 ]; then ok '带外删除后旧 worktree 注册仍在（主仓 + 残留）'; else bad '带外删除后旧 worktree 注册仍在' "$(git -C "$REPO" worktree list --porcelain | tr '\n' '|')"; fi
run_launcher show --json --project "$REPO" --ref origin/main
expect_rc 0 '带外删除后 prune + 重试物化成功'
expect_out "MIRROR_HEAD=$C" '重建的镜像 HEAD 等于该 commit'
if [ -d "$MIRROR/acme-plugin/$C" ] && [ -f "$MIRROR/acme-plugin/$C/bin/pipeline" ]; then ok '镜像目录已重新物化'; else bad '镜像目录已重新物化'; fi
if git -C "$REPO" worktree list --porcelain | awk -v s="$C" '$1 == "worktree" && $2 ~ ("/" s "$") { found = 1 } END { exit(found ? 0 : 1) }'; then ok '同一路径已重新注册为有效 worktree'; else bad '同一路径已重新注册为有效 worktree' "$(git -C "$REPO" worktree list --porcelain | tr '\n' '|')"; fi
if git -C "$REPO" worktree list --porcelain | awk -v s="$C" '$1 == "worktree" { inblock = ($2 ~ ("/" s "$")) } inblock && $1 == "prunable" { found = 1 } END { exit(found ? 1 : 0) }'; then ok '残留已清：该具体路径不再标 prunable（非条目计数）'; else bad '该具体路径不再标 prunable' "$(git -C "$REPO" worktree list --porcelain | tr '\n' '|')"; fi
PRUNABLE="$(git -C "$REPO" worktree list --porcelain | grep -c 'prunable' || true)"
if [ "$PRUNABLE" = 0 ]; then ok '愈合后无 prunable 残留'; else bad '愈合后无 prunable 残留' "prunable=$PRUNABLE"; fi

new_case materialize-add-fails
setup_repo
export GIT_SHIM_BREAK_ADD=1
run_launcher show --json --project "$REPO" --ref origin/main
unset GIT_SHIM_BREAK_ADD
expect_rc 1 'worktree add 持续失败退出 1'
expect_reason_and_code mirror-materialize-failed
if [ "$(wt_adds)" = 2 ]; then ok 'prune 后重试过一次（2 次 add 尝试）'; else bad 'prune 后重试过一次（2 次 add 尝试）' "wt_adds=$(wt_adds)"; fi

new_case verify-fail-rebuild-add-fails
setup_repo
C="$(head_of "$REPO")"
run_launcher show --json --project "$REPO" --ref origin/main
expect_rc 0 '先物化一次'
printf 'tamper\n' >> "$MIRROR/acme-plugin/$C/README.md"
export GIT_SHIM_BREAK_ADD=1
run_launcher show --json --project "$REPO" --ref origin/main
unset GIT_SHIM_BREAK_ADD
expect_rc 1 '脏镜像自愈重建时 worktree add 失败退出 1'
expect_reason_and_code mirror-materialize-failed
if [ "$(wt_adds)" = 3 ]; then ok '命中重建分支（首建 1 次 + 重建 prune 后重试共 2 次 add）'; else bad '命中重建分支' "wt_adds=$(wt_adds)"; fi
if [ ! -e "$MIRROR/acme-plugin/$C" ]; then ok '脏镜像已移除且未留下半成品目录'; else bad '脏镜像已移除且未留半成品' "$MIRROR/acme-plugin/$C"; fi

# ---------------------------------------------------------------------------
section '6c. remove_mirror 不可删：不静默退出，报 mirror-verify-failed'
new_case remove-undeletable
setup_repo
C="$(head_of "$REPO")"
run_launcher show --json --project "$REPO" --ref origin/main
expect_rc 0 '先物化一次'
if [ "$(id -u)" = 0 ]; then
  printf '  \033[33m⊘ SKIP remove-undeletable：root 下 chmod 无法构造不可删目录（显式跳过，不计通过）\033[0m\n'
else
  printf 'tamper\n' >> "$MIRROR/acme-plugin/$C/README.md"
  chmod 500 "$MIRROR/acme-plugin/$C"
  run_launcher show --json --project "$REPO" --ref origin/main
  chmod -R u+w "$MIRROR/acme-plugin/$C" 2>/dev/null || true
  expect_rc 1 '目录不可删时退出 1（不静默）'
  expect_reason_and_code mirror-verify-failed
  expect_err '无法移除物化树' 'stderr 有移除失败原因行'
  if [ -d "$MIRROR/acme-plugin/$C" ]; then ok '不可删目录仍在（失败如实暴露）'; else bad '不可删目录仍在' '目录不见了'; fi
fi

# ---------------------------------------------------------------------------
section '7. 物化锁：抢不到且未就绪 → mirror-busy；已就绪 → 直接用'
new_case busy-not-ready
setup_repo
C="$(head_of "$REPO")"
mkdir -p "$MIRROR/acme-plugin/.lock"
date +%s > "$MIRROR/acme-plugin/.lock/started"
export ORCA_MIRROR_LOCK_WAIT_SECONDS=0
run_launcher show --json --project "$REPO" --ref origin/main
unset ORCA_MIRROR_LOCK_WAIT_SECONDS
expect_rc 1 '抢不到锁且目录未就绪退出 1'
expect_reason_and_code mirror-busy
if [ ! -d "$MIRROR/acme-plugin/$C" ]; then ok '未在半途物化出目录'; else bad '未在半途物化出目录'; fi

new_case busy-but-ready
setup_repo
C="$(head_of "$REPO")"
run_launcher show --json --project "$REPO" --ref origin/main
expect_rc 0 '先物化一次'
mkdir -p "$MIRROR/acme-plugin/.lock"
date +%s > "$MIRROR/acme-plugin/.lock/started"
export ORCA_MIRROR_LOCK_WAIT_SECONDS=0
run_launcher show --json --project "$REPO" --ref origin/main
unset ORCA_MIRROR_LOCK_WAIT_SECONDS
expect_rc 0 '锁被占用但目录已就绪 → 直接复用'
expect_out "MIRROR_HEAD=$C" '复用的是同一 commit 的镜像目录'

# ---------------------------------------------------------------------------
section '7b. 物化锁：started 缺失/非法不判陈旧（mtime 兜底），并发不互抢'
new_case lock-started-missing
setup_repo
C="$(head_of "$REPO")"
mkdir -p "$MIRROR/acme-plugin/.lock" # 有锁目录、没有 started（mkdir 与写 started 之间的窗口）
export ORCA_MIRROR_LOCK_WAIT_SECONDS=1     # 有界等待（不判陈旧、不抢锁），等不到就 fail-closed
run_launcher show --json --project "$REPO" --ref origin/main
unset ORCA_MIRROR_LOCK_WAIT_SECONDS
expect_rc 1 'started 缺失不被当成陈旧锁 → 退出 1'
expect_reason_and_code mirror-busy
if [ -d "$MIRROR/acme-plugin/.lock" ]; then ok '别人的锁目录仍在（没被抢走/删除）'; else bad '别人的锁目录仍在' '锁被删除'; fi
if [ ! -d "$MIRROR/acme-plugin/$C" ]; then ok '未抢锁物化（没有镜像目录）'; else bad '未抢锁物化' "$MIRROR/acme-plugin/$C"; fi

new_case lock-started-garbage
setup_repo
C="$(head_of "$REPO")"
mkdir -p "$MIRROR/acme-plugin/.lock"
printf 'not-a-number\n' > "$MIRROR/acme-plugin/.lock/started" # started 是垃圾内容
export ORCA_MIRROR_LOCK_WAIT_SECONDS=0
run_launcher show --json --project "$REPO" --ref origin/main
unset ORCA_MIRROR_LOCK_WAIT_SECONDS
expect_rc 1 'started 非法不被当成陈旧锁 → 退出 1'
expect_reason_and_code mirror-busy
if [ -d "$MIRROR/acme-plugin/.lock" ]; then ok '别人的锁目录仍在（没被抢走/删除）'; else bad '别人的锁目录仍在' '锁被删除'; fi
if [ ! -d "$MIRROR/acme-plugin/$C" ]; then ok '未抢锁物化（没有镜像目录）'; else bad '未抢锁物化' "$MIRROR/acme-plugin/$C"; fi

new_case lock-mtime-stale
setup_repo
C="$(head_of "$REPO")"
mkdir -p "$MIRROR/acme-plugin/.lock"
printf 'garbage\n' > "$MIRROR/acme-plugin/.lock/started" # started 不可用，只能靠 mtime
touch -t 200001010000 "$MIRROR/acme-plugin/.lock"       # mtime 远老过 TTL：确属陈旧锁
export ORCA_MIRROR_LOCK_TTL_SECONDS=60
run_launcher show --json --project "$REPO" --ref origin/main
unset ORCA_MIRROR_LOCK_TTL_SECONDS
expect_rc 0 'mtime 老过 TTL → 回收陈旧锁并正常物化'
expect_out "MIRROR_HEAD=$C" '物化树 HEAD 等于 ref commit'
if [ ! -e "$MIRROR/acme-plugin/.lock" ]; then ok '回收后锁已释放（无 .lock 残留）'; else bad '回收后锁已释放' '仍有 .lock'; fi
if ls "$MIRROR/acme-plugin"/.lock.stale.* >/dev/null 2>&1; then bad '.lock.stale 临时目录已清理'; else ok '.lock.stale 临时目录已清理'; fi

new_case lock-concurrent
setup_repo
C="$(head_of "$REPO")"
PIPELINE_SLUG=acme-plugin ORCA_BOT_PROJECTS="$REG" ORCA_MIRROR_DIR="$MIRROR" ORCA_MIRROR_LOCK_WAIT_SECONDS=15 \
  bash "$LAUNCHER" show --json --project "$REPO" --ref origin/main >"$D/c1.out" 2>"$D/c1.err" &
P1=$!
PIPELINE_SLUG=acme-plugin ORCA_BOT_PROJECTS="$REG" ORCA_MIRROR_DIR="$MIRROR" ORCA_MIRROR_LOCK_WAIT_SECONDS=15 \
  bash "$LAUNCHER" show --json --project "$REPO" --ref origin/main >"$D/c2.out" 2>"$D/c2.err" &
P2=$!
R1=0; wait "$P1" || R1=$?
R2=0; wait "$P2" || R2=$?
if [ "$R1" = 0 ] && [ "$R2" = 0 ]; then ok '两个并发读者都成功（rc=0）'; else bad '两个并发读者都成功' "rc1=${R1} rc2=${R2}；err1=$(tr '\n' '|' <"$D/c1.err")；err2=$(tr '\n' '|' <"$D/c2.err")"; fi
if [ "$(wt_adds)" = "1" ]; then ok '并发同 commit 只发生 1 次 git worktree add'; else bad '并发同 commit 只发生 1 次 git worktree add' "wt_adds=$(wt_adds)"; fi
if [ ! -e "$MIRROR/acme-plugin/.lock" ]; then ok '收尾无 .lock 残留'; else bad '收尾无 .lock 残留' "$(ls -a "$MIRROR/acme-plugin" | tr '\n' ' ')"; fi
if [ -d "$MIRROR/acme-plugin/$C" ] && [ "$(head_of "$MIRROR/acme-plugin/$C")" = "$C" ]; then ok '两个读者落到同一 commit 镜像目录'; else bad '两个读者落到同一 commit 镜像目录' "head=$(head_of "$MIRROR/acme-plugin/$C")"; fi

# ---------------------------------------------------------------------------
section '8. 不带 --ref：旧路径不变（走共享 checkout + 旧检查，不物化）'
new_case legacy-clean
setup_repo
run_launcher validate --project "$REPO"
expect_rc 0 '无 --ref 且 checkout 干净 → 成功'
expect_out "MIRROR_SELF=$REPO/bin/pipeline" '走共享 checkout 的 CLI'
expect_out "MIRROR_ARGS=validate --project $REPO" '参数原样传给 CLI'
if [ ! -d "$MIRROR/acme-plugin" ]; then ok '不物化（没有镜像目录）'; else bad '不物化（没有镜像目录）' "$MIRROR/acme-plugin"; fi

new_case legacy-dirty
setup_repo
printf 'dirty\n' >> "$REPO/README.md"
run_launcher validate --project "$REPO"
expect_rc 1 '无 --ref 且 checkout 脏 → 仍退出 1'
expect_err '未提交改动' '仍报工作树有未提交改动'
if [ ! -d "$MIRROR/acme-plugin" ]; then ok '不物化'; else bad '不物化'; fi

new_case legacy-other-branch
setup_repo
git -C "$REPO" checkout -q -b other
printf 'wip\n' > "$REPO/wip.tmp"
git -C "$REPO" add -A
git -C "$REPO" commit -q -m 'other'
run_launcher validate --project "$REPO"
expect_rc 1 '无 --ref 且 checkout 在非默认分支 → 仍退出 1'
expect_err '不在默认分支' '仍报分支不对'

# ---------------------------------------------------------------------------
section '9. remove_mirror 静默清理：不可删镜像不泄漏 stderr 也不打断 reclaim'

# 构造前提自检：chmod 只读后 rm 真的删不掉吗？root 下删得掉时显式 SKIP，不静默通过。
UNDELETABLE=1
PROBE="$WORK/.undeletable-probe"
mkdir -p "$PROBE/sub"
printf 'x\n' > "$PROBE/sub/f"
chmod -R a-w "$PROBE"
rm -rf "$PROBE" >/dev/null 2>&1 || true
if [ -e "$PROBE" ]; then
  chmod -R u+w "$PROBE"
  rm -rf "$PROBE"
else
  UNDELETABLE=0
fi

err_lines() { if [ -z "$ERRM" ]; then printf '0'; else printf '%s\n' "$ERRM" | wc -l | tr -d ' '; fi; }
expect_err_lines() {
  if [ "$(err_lines)" = "$1" ]; then ok "$2（stderr 恰 $1 行）"; else bad "$2" "期望 stderr 恰 $1 行，实际 $(err_lines) 行：$(printf '%s' "$ERRM" | tr '\n' '|')"; fi
}
expect_no_err() { if printf '%s' "$ERRM" | grep -qF -- "$1"; then bad "$2" "stderr 不应含 [$1]：$(printf '%s' "$ERRM" | tr '\n' '|')"; else ok "$2"; fi; }

if [ "$UNDELETABLE" = 1 ]; then
  new_case undeletable-current
  setup_repo
  C="$(head_of "$REPO")"
  run_launcher show --json --project "$REPO" --ref "$C"
  expect_rc 0 '先物化一次当前镜像'
  rm -f "$MIRROR/acme-plugin/$C/bin/pipeline" # 让它不再 ready，逼启动器走移除重建
  chmod -R a-w "$MIRROR/acme-plugin/$C"
  run_launcher show --json --project "$REPO" --ref "$C"
  expect_rc 1 '当前镜像不可删且重建不了 → 退出 1'
  expect_err_lines 2 'stderr 恰两行（原因行 + error= 行）'
  expect_reason_and_code mirror-verify-failed
  expect_no_err 'Permission denied' 'stderr 无 rm 的 Permission denied 泄漏'
  expect_no_err 'rm: ' 'stderr 无 rm: 前缀泄漏'
  if [ -d "$MIRROR/acme-plugin/$C" ]; then ok '不可删残留目录仍在盘上（构造前提成立）'; else bad '不可删残留目录仍在盘上' '目录已被删，构造未成立'; fi
  chmod -R u+w "$MIRROR/acme-plugin/$C"
else
  printf '  \033[33mSKIP\033[0m undeletable-current：chmod 只读在当前用户下仍可删（疑似 root），本用例跳过\n'
fi

if [ "$UNDELETABLE" = 1 ]; then
  new_case undeletable-old-reclaim
  setup_repo
  export ORCA_MIRROR_KEEP=1
  C1="$(head_of "$REPO")"
  run_launcher show --json --project "$REPO" --ref "$C1"
  expect_rc 0 '旧镜像 C1 先物化'
  printf 'b\n' >> "$REPO/README.md"; commit_repo 'b'; C2="$SHA"
  chmod -R a-w "$MIRROR/acme-plugin/$C1"
  run_launcher show --json --project "$REPO" --ref "$C2"
  expect_rc 0 '旧镜像不可删不打断本次读图（C2 正常物化）'
  expect_out "MIRROR_HEAD=$C2" 'C2 镜像可用'
  if [ -z "$ERRM" ]; then ok 'stderr 为空（无 rm 泄漏）'; else bad 'stderr 为空（无 rm 泄漏）' "stderr=$(printf '%s' "$ERRM" | tr '\n' '|')"; fi
  RECENT="$MIRROR/acme-plugin/.recent"
  if grep -qxF -- "$C2" "$RECENT" 2>/dev/null; then ok '.recent 含当前 C2'; else bad '.recent 含当前 C2' "$(cat "$RECENT" 2>/dev/null | tr '\n' '|')"; fi
  if grep -qxF -- "$C1" "$RECENT" 2>/dev/null; then bad '.recent 不再含不可删的旧 C1' "$(cat "$RECENT" 2>/dev/null | tr '\n' '|')"; else ok '.recent 不再含不可删的旧 C1'; fi
  if [ -d "$MIRROR/acme-plugin/$C1" ]; then ok '旧 C1 残留仍在盘上（尽力清理没删掉）'; else bad '旧 C1 残留仍在盘上' '目录已被删，构造未成立'; fi
  run_launcher show --json --project "$REPO" --ref "$C1"
  expect_rc 1 '点名不可删残留的 C1 → 退出 1（不复用残留）'
  expect_err_lines 2 'stderr 恰两行（原因行 + error= 行）'
  expect_reason_and_code mirror-verify-failed
  expect_no_err 'Permission denied' 'stderr 无 rm 的 Permission denied 泄漏'
  expect_no_out 'MIRROR_HEAD=' '残留目录的 CLI 没有被跑（残留不被复用为可用镜像）'
  chmod -R u+w "$MIRROR/acme-plugin/$C1"
  unset ORCA_MIRROR_KEEP
else
  printf '  \033[33mSKIP\033[0m undeletable-old-reclaim：chmod 只读在当前用户下仍可删（疑似 root），本用例跳过\n'
fi

# ---------------------------------------------------------------------------
printf '\n\033[1m结果：%d 通过，%d 失败\033[0m\n' "$PASS" "$FAIL"
if [ "$FAIL" -gt 0 ]; then
  printf '%s\n' "$FAILED_NAMES"
  exit 1
fi
