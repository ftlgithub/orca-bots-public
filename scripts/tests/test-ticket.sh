#!/usr/bin/env bash
# ticket.sh 的自检：端口化 status（round 快照）+ 旧字面量形式回归。
#
# 用临时 git 仓（带 bare origin）+ 夹具票面 + 桩 effective.sh，不碰真实 Orca，
# 也不碰真实 ~/.orca/scan-locks（SCAN_CLAIM_DIR 指向临时目录）。
#
# 覆盖：
#   - dev/review/qa/spec 的 pass 从快照 write.pass 解析目标（dev 用非默认映射证明不走硬编码表）
#   - 四类拒绝：端口不属于节点、--round 不符、无快照、快照过期；另测锁已被回收
#   - 未配置项目回旧表；读取器缺失 / 探测失败 fail-closed
#   - 旧 <id> <state>、非法转移、done 只由 close 写、claim 仍只写 in-progress
#
# 用法：
#   ./scripts/tests/test-ticket.sh          # 跑全部用例
#
# 退出码：0 全过；1 有失败。
set -uo pipefail

ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TICKET="$ROOT/scripts/ticket.sh"
[ -f "$TICKET" ] || { echo "找不到 $TICKET" >&2; exit 2; }

WORK="$(mktemp -d "${TMPDIR:-/tmp}/ticket-test.XXXXXX")"
trap 'rm -rf "$WORK"' EXIT

PASS=0
FAIL=0
FAILED_NAMES=""
CASE=""
P=""
REMOTE=""
LOCKS=""
BIN=""
PP=""
OUT=""
RC=0
BEFORE_HEAD=""
BEFORE_FILE=""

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
  local d="$WORK/$CASE"
  P="$d/proj"
  REMOTE="$d/remote.git"
  LOCKS="$d/locks"
  BIN="$d/bin"
  mkdir -p "$P/.scratch/demo/issues" "$LOCKS" "$BIN"
  git init -q --bare "$REMOTE"
  git -C "$P" init -q -b main
  git -C "$P" config user.email test@example.com
  git -C "$P" config user.name "ticket test"
  git -C "$P" config commit.gpgsign false
  printf 'demo\n' > "$P/README.md"
  git -C "$P" add README.md
  git -C "$P" commit -q -m init
  git -C "$P" remote add origin "$REMOTE"
  git -C "$P" push -q -u origin main
  cp "$TICKET" "$BIN/ticket.sh"
  chmod +x "$BIN/ticket.sh"
  cp "$ROOT/scripts/predicates.sh" "$BIN/predicates.sh"
  cp "$ROOT/scripts/review-gate.sh" "$BIN/review-gate.sh"
  chmod +x "$BIN/review-gate.sh"
  cat > "$BIN/gh" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = api ] && [ "${2:-}" = graphql ]; then
  if [ "${STUB_GH_FAIL:-0}" = 1 ]; then
    echo "gh: auth failed" >&2
    exit 1
  fi
  json="${STUB_GH_JSON:-}"
  [ -n "$json" ] || json='{"data":{"repository":{"pullRequest":{"reviewThreads":{"nodes":[]}}}}}'
  printf '%s\n' "$json"
  exit 0
fi
echo "stub gh: unexpected args: $*" >&2
exit 9
SH
  chmod +x "$BIN/gh"
  PP="$(cd "$P" && pwd -P)"
  export TICKET_DEFAULT_BRANCH=main SCAN_CLAIM_DIR="$LOCKS" STUB_EFFECTIVE=yes ORCA_BIN_DIR="$BIN" GH_TOKEN=test PATH="$BIN:$PATH"
  unset STUB_GH_FAIL STUB_GH_JSON ORCA_BOT_PROJECTS
  printf '\n--- %s ---\n' "$CASE"
}

reader() { # 桩读取器：yes=有配置 no=无配置 fail=探测失败
  cat > "$BIN/effective.sh" <<'STUB'
effective_has_config() {
  case "${STUB_EFFECTIVE:-yes}" in
    yes) return 0 ;;
    no) return 3 ;;
    *) return 1 ;;
  esac
}
STUB
}

ticket() { # id status
  printf '# %s\n\n**Status:** %s\n\n- [ ] box\n' "$1" "$2" > "$P/.scratch/demo/issues/$1.md"
  git -C "$P" add -A
  git -C "$P" commit -q -m "fixture $1"
}

ticket_mr() { # id status mr
  printf '# %s\n\n**Status:** %s\n\n**MR:** %s\n\n- [ ] box\n' "$1" "$2" "$3" > "$P/.scratch/demo/issues/$1.md"
  git -C "$P" add -A
  git -C "$P" commit -q -m "fixture $1"
}

lockkey() {
  printf '%s-%s' "$(basename "$PP")" "$(printf '%s' "$PP" | cksum | awk '{print $1}')"
}

snapshot() { # node claimed heartbeat scan_json write_json [working]
  local node="$1" claimed="$2" hb="$3" scan="$4" write="$5" working="${6:-}"
  mkdir -p "$LOCKS/$(lockkey)/$node.lock"
  printf '{"source":"effective","source_hash":"sha256:test","ref":"deadbeef","read_at":%s,"claimed_at":"%s","heartbeat":%s,"node":"%s","scan":%s,"write":%s,"working":"%s"}\n' \
    "$(date +%s)" "$claimed" "$hb" "$node" "$scan" "$write" "$working" \
    > "$LOCKS/$(lockkey)/$node.lock/round.json"
}

run() { ( cd "$P" && "$BIN/ticket.sh" "$@" --local "$P/.scratch/demo/issues" ) 2>&1; }
run_all() { OUT="$(run "$@")"; RC=$?; }

status_of() { sed -n 's/^\*\*Status:\*\*[[:space:]]*//p' "$P/.scratch/demo/issues/$1.md" | head -1; }
freeze() {
  BEFORE_HEAD="$(git -C "$P" rev-parse HEAD)"
  BEFORE_FILE="$(cat "$P/.scratch/demo/issues/$1.md")"
}

expect_rc() {
  if [ "$RC" = "$1" ]; then ok "$2（rc=${RC}）"; else bad "$2" "期望 rc=$1 实际 rc=${RC}，输出：$(printf '%s' "$OUT" | tr '\n' '|')"; fi
}
expect_out() {
  if printf '%s' "$OUT" | grep -qE "$1"; then ok "$2"; else bad "$2" "输出里没有 /$1/：$(printf '%s' "$OUT" | tr '\n' '|')"; fi
}
expect_status() {
  local got
  got="$(status_of "$1")"
  if [ "$got" = "$2" ]; then ok "$3"; else bad "$3" "期望 $2 实际 ${got:-（空）}"; fi
}
expect_no_write() {
  if [ "$(git -C "$P" rev-parse HEAD)" = "$BEFORE_HEAD" ] && [ "$(cat "$P/.scratch/demo/issues/$1.md")" = "$BEFORE_FILE" ]; then
    ok "$2"
  else
    bad "$2" "票面或提交被改动了"
  fi
}

printf 'ticket.sh 自检（夹具 + 桩）\n'

# ---------------------------------------------------------------------------
section '1. 目标状态来自快照 write.<port>'
new_case 'dev-pass'
reader
ticket 01-a in-progress
C="$(date +%s)"
snapshot dev "$C" "$C" '["ready-for-agent","changes-requested"]' \
  '{"pass":"review-approved","fail":"ready-for-agent","spec":"needs-spec-rework"}' in-progress
run_all status 01-a --node dev --port pass --round "$C"
expect_rc 0 'dev pass 写入成功'
expect_status 01-a review-approved 'dev pass 解析为 review-approved（不是硬编码的 in-review）'
if [ "$(git --git-dir="$REMOTE" rev-parse main)" = "$(git -C "$P" rev-parse HEAD)" ]; then
  ok 'commit 已推送到 origin'
else
  bad 'commit 已推送到 origin'
fi

new_case 'review-pass'
reader
ticket_mr 01-a in-review 'https://github.com/acme/repo/pull/7'
C="$(date +%s)"
snapshot review "$C" "$C" '["in-review"]' '{"pass":"review-approved"}' ''
run_all status 01-a --node review --port pass --round "$C"
expect_rc 0 'review pass 写入成功（0 unresolved）'
expect_status 01-a review-approved 'review pass 解析为 review-approved'

new_case 'review-gate-resolved-pass'
reader
ticket_mr 01-a in-review 'https://github.com/acme/repo/pull/8'
C="$(date +%s)"
snapshot review "$C" "$C" '["in-review"]' '{"pass":"review-approved"}' ''
export STUB_GH_JSON='{"data":{"repository":{"pullRequest":{"reviewThreads":{"nodes":[{"isResolved":true,"isOutdated":false,"path":"src/a.ts","comments":{"nodes":[{"databaseId":120,"author":{"login":"alice"},"body":"resolved"}]}}]}}}}}'
run_all status 01-a --node review --port pass --round "$C"
unset STUB_GH_JSON
expect_rc 0 'review-gate：只有 resolved thread → 放行'
expect_status 01-a review-approved 'resolved thread 不拦 review-approved'

new_case 'review-gate-blocked'
reader
ticket_mr 01-a in-review 'https://github.com/acme/repo/pull/9'
C="$(date +%s)"
snapshot review "$C" "$C" '["in-review"]' '{"pass":"review-approved"}' ''
export STUB_GH_JSON='{"data":{"repository":{"pullRequest":{"reviewThreads":{"nodes":[{"isResolved":false,"isOutdated":false,"path":"src/a.ts","comments":{"nodes":[{"databaseId":123,"author":{"login":"alice"},"body":"fix this"}]}}]}}}}}'
freeze 01-a
run_all status 01-a --node review --port pass --round "$C"
unset STUB_GH_JSON
expect_rc 1 'review-gate：>0 unresolved → 拒绝置 review-approved'
expect_out 'review-gate 拦截' '输出 review-gate 拦截'
expect_out 'unresolved=1' '输出未 resolve 数量'
expect_out 'thread id=123 path=src/a.ts' '输出 thread id 与路径摘要'
expect_status 01-a in-review '被拦后票面仍 in-review'
expect_no_write 01-a '被拦后票面与 commit 不变'

new_case 'review-gate-api-fail'
reader
ticket_mr 01-a in-review 'https://github.com/acme/repo/pull/10'
C="$(date +%s)"
snapshot review "$C" "$C" '["in-review"]' '{"pass":"review-approved"}' ''
export STUB_GH_FAIL=1
freeze 01-a
run_all status 01-a --node review --port pass --round "$C"
unset STUB_GH_FAIL
expect_rc 1 'review-gate：API 失败不静默放行'
expect_out 'review-gate 查询失败' '输出查询失败'
expect_out 'error=api-failed' '携带明确错误码 error=api-failed'
expect_status 01-a in-review 'API 失败后票面仍 in-review'
expect_no_write 01-a 'API 失败后票面与 commit 不变'

new_case 'review-gate-no-mr'
reader
ticket 01-a in-review
C="$(date +%s)"
snapshot review "$C" "$C" '["in-review"]' '{"pass":"review-approved"}' ''
freeze 01-a
run_all status 01-a --node review --port pass --round "$C"
expect_rc 1 'review-gate：票面无 MR → 拒绝（不假装无 thread）'
expect_out 'error=no-mr' '输出 error=no-mr'
expect_status 01-a in-review '无 MR 被拦后票面仍 in-review'
expect_no_write 01-a '无 MR 被拦后票面与 commit 不变'

new_case 'review-gate-local-demo'
reader
ticket_mr 01-a in-review 'n/a'
C="$(date +%s)"
snapshot review "$C" "$C" '["in-review"]' '{"pass":"review-approved"}' ''
RG_OUT="$(cd "$P" && bash "$BIN/review-gate.sh" --ticket "$P/.scratch/demo/issues/01-a.md" --repo "$PP" 2>&1)"; RG_RC=$?
[ "$RG_RC" -eq 0 ] && ok 'review-gate 本地 demo 放行（rc=0）' || bad 'review-gate 本地 demo 应 rc=0' "rc=$RG_RC $RG_OUT"
printf '%s' "$RG_OUT" | grep -q 'result=ok reason=local-no-mr' && ok '输出 result=ok reason=local-no-mr' || bad '缺 result=ok reason=local-no-mr' "$RG_OUT"
run_all status 01-a --node review --port pass --round "$C"
expect_rc 0 'review pass 在本地 demo 上通过'
expect_status 01-a review-approved '本地 demo review pass → review-approved'

new_case 'review-gate-local-demo-qa-local'
reader
ticket_mr 01-a review-approved 'local'
C="$(date +%s)"
snapshot qa "$C" "$C" '["review-approved"]' '{"pass":"ready-to-merge"}' ''
run_all status 01-a --node qa --port pass --round "$C"
expect_rc 0 'qa pass 在本地 demo（MR: local）上通过'
expect_status 01-a ready-to-merge '本地 demo qa pass → ready-to-merge'

new_case 'review-gate-hosted-remote-n-a-denied'
reader
ticket_mr 01-a in-review 'n/a'
git -C "$P" remote set-url origin https://github.com/acme/repo.git
C="$(date +%s)"
snapshot review "$C" "$C" '["in-review"]' '{"pass":"review-approved"}' ''
freeze 01-a
run_all status 01-a --node review --port pass --round "$C"
expect_rc 1 '真实项目托管 remote + MR: n/a 仍拒绝'
expect_out 'error=no-mr' '输出 error=no-mr'
expect_status 01-a in-review '被拒后票面仍 in-review'
expect_no_write 01-a '被拒后票面与 commit 不变'

new_case 'review-gate-hosted-remote-local-denied'
reader
ticket_mr 01-a in-review 'local'
git -C "$P" remote set-url origin git@github.com:acme/repo.git
C="$(date +%s)"
snapshot review "$C" "$C" '["in-review"]' '{"pass":"review-approved"}' ''
freeze 01-a
run_all status 01-a --node review --port pass --round "$C"
expect_rc 1 '真实项目 ssh remote + MR: local 仍拒绝'
expect_out 'error=no-mr' '输出 error=no-mr'
expect_status 01-a in-review '被拒后票面仍 in-review'
expect_no_write 01-a '被拒后票面与 commit 不变'

new_case 'qa-pass'
reader
ticket_mr 01-a review-approved 'https://github.com/acme/repo/pull/11'
C="$(date +%s)"
snapshot qa "$C" "$C" '["review-approved"]' '{"pass":"ready-to-merge"}' ''
run_all status 01-a --node qa --port pass --round "$C"
expect_rc 0 'qa pass 写入成功（0 unresolved）'
expect_status 01-a ready-to-merge 'qa pass 解析为 ready-to-merge'

new_case 'qa-gate-blocked'
reader
ticket_mr 01-a review-approved 'https://github.com/acme/repo/pull/12'
C="$(date +%s)"
snapshot qa "$C" "$C" '["review-approved"]' '{"pass":"ready-to-merge"}' ''
export STUB_GH_JSON='{"data":{"repository":{"pullRequest":{"reviewThreads":{"nodes":[{"isResolved":false,"isOutdated":false,"path":"","comments":{"nodes":[{"databaseId":12465,"author":{"login":"alice"},"body":"QA 验收说明未 resolve"}]}}]}}}}}'
freeze 01-a
run_all status 01-a --node qa --port pass --round "$C"
unset STUB_GH_JSON
expect_rc 1 'qa-gate：未 resolve 说明帖 → 拒绝置 ready-to-merge'
expect_out 'review-gate 拦截' '输出 review-gate 拦截'
expect_out 'unresolved=1' '输出未 resolve 数量'
expect_status 01-a review-approved '被拦后票面仍 review-approved'
expect_no_write 01-a '被拦后票面与 commit 不变'

new_case 'spec-pass'
reader
ticket 01-a needs-spec-rework
C="$(date +%s)"
snapshot spec "$C" "$C" '["needs-spec-rework"]' '{"pass":"ready-for-agent"}' ''
run_all status 01-a --node spec --port pass --round "$C"
expect_rc 0 'spec pass 写入成功'
expect_status 01-a ready-for-agent 'spec pass 解析为 ready-for-agent'

# ---------------------------------------------------------------------------
section '2. 四类拒绝各自失败、不写票'
new_case 'reject-port'
reader
ticket 01-a in-progress
C="$(date +%s)"
snapshot dev "$C" "$C" '["ready-for-agent","changes-requested"]' '{"pass":"in-review"}' in-progress
freeze 01-a
run_all status 01-a --node dev --port fail --round "$C"
expect_rc 1 '端口不属于节点：非零退出'
expect_out '端口 fail 不属于节点 dev' '错误写明端口不属于节点'
expect_no_write 01-a '端口拒绝不写票'

new_case 'reject-round'
reader
ticket 01-a in-progress
C="$(date +%s)"
snapshot dev "$C" "$C" '["ready-for-agent","changes-requested"]' '{"pass":"in-review"}' in-progress
freeze 01-a
run_all status 01-a --node dev --port pass --round "$((C - 1))"
expect_rc 1 '--round 不符：非零退出'
expect_out '轮次不符' '错误写明轮次不符'
expect_no_write 01-a '轮次拒绝不写票'

new_case 'reject-nosnapshot'
reader
ticket 01-a in-progress
mkdir -p "$LOCKS/$(lockkey)/dev.lock"
freeze 01-a
run_all status 01-a --node dev --port pass --round "$(date +%s)"
expect_rc 1 '无快照：非零退出'
expect_out '快照缺失' '错误写明快照缺失'
expect_no_write 01-a '无快照不写票'

new_case 'reject-expired'
reader
ticket 01-a in-progress
C="$(date +%s)"
snapshot dev "$C" "$((C - 1000))" '["ready-for-agent","changes-requested"]' '{"pass":"in-review"}' in-progress
freeze 01-a
run_all status 01-a --node dev --port pass --round "$C"
expect_rc 1 '快照过期：非零退出'
expect_out '快照过期' '错误写明快照过期'
expect_no_write 01-a '过期不写票'

new_case 'reject-reclaimed'
reader
ticket 01-a in-progress
freeze 01-a
run_all status 01-a --node dev --port pass --round "$(date +%s)"
expect_rc 1 '锁已被回收：非零退出'
expect_out '锁已被回收' '错误写明锁已被回收'
expect_no_write 01-a '锁回收不写票'

# ---------------------------------------------------------------------------
section '3. 未配置项目回旧表；读取器缺失 / 探测失败 fail-closed'
new_case 'unconfigured-dev-pass'
export STUB_EFFECTIVE=no
reader
ticket 01-a in-progress
run_all status 01-a --node dev --port pass --round "$(date +%s)"
expect_rc 0 '未配置项目端口写入成功'
expect_status 01-a in-review '未配置 dev pass 走硬编码映射 in-review'

new_case 'unconfigured-merge-pass'
export STUB_EFFECTIVE=no
reader
ticket 01-a ready-to-merge
freeze 01-a
run_all status 01-a --node merge --port pass --round "$(date +%s)"
expect_rc 1 '端口形式拒绝 done'
expect_out '不接受 done' '错误写明 done 只由 close 写'
expect_no_write 01-a 'done 拒绝不写票'

new_case 'reader-missing'
rm -f "$BIN/effective.sh"
ticket 01-a in-progress
freeze 01-a
run_all status 01-a --node dev --port pass --round "$(date +%s)"
expect_rc 1 '读取器缺失：非零退出'
expect_out '缺少运行时读取器' '错误提示读取器缺失'
expect_no_write 01-a '读取器缺失不写票'

new_case 'probe-failed'
export STUB_EFFECTIVE=fail
reader
ticket 01-a in-progress
freeze 01-a
run_all status 01-a --node dev --port pass --round "$(date +%s)"
expect_rc 1 '探测失败：非零退出'
expect_out '探测项目是否配置失败' '错误写明探测失败'
expect_no_write 01-a '探测失败不写票'

# ---------------------------------------------------------------------------
section '4. 旧 <id> <state> 形式与原转移表不变'
new_case 'legacy-ok'
reader
ticket 01-a in-progress
run_all status 01-a in-review
expect_rc 0 '旧形式写入成功'
expect_status 01-a in-review '旧形式仍按字面量写'

new_case 'legacy-illegal'
reader
ticket 01-a in-progress
freeze 01-a
run_all status 01-a review-approved
expect_rc 1 '旧形式非法转移：非零退出'
expect_out '非法状态转移' '错误仍是非法状态转移'
expect_no_write 01-a '非法转移不写票'

new_case 'legacy-done'
reader
ticket 01-a ready-to-merge
freeze 01-a
run_all status 01-a done
expect_rc 1 '旧形式 done：非零退出'
expect_out '用 close' '错误仍指向 close'
expect_no_write 01-a 'done 不写票'

new_case 'legacy-missing-target'
reader
ticket 01-a in-progress
run_all status 01-a
expect_rc 2 '缺目标状态：用法错误'
expect_out 'needs a target state' '错误写明缺目标状态'

# ---------------------------------------------------------------------------
section '5. 端口形式参数守卫'
new_case 'port-needs-round'
reader
ticket 01-a in-progress
run_all status 01-a --node dev --port pass
expect_rc 2 '缺 --round：用法错误'
expect_out 'round is required' '错误写明缺 --round'

new_case 'port-bad-value'
reader
ticket 01-a in-progress
run_all status 01-a --node dev --port maybe --round 1
expect_rc 2 '非法端口值：用法错误'
expect_out 'pass, fail or spec' '错误写明端口取值'

new_case 'port-with-literal'
reader
ticket 01-a in-progress
run_all status 01-a in-review --node dev --port pass --round 1
expect_rc 2 '混用两种形式：用法错误'
expect_out 'not both' '错误写明不能混用'

# ---------------------------------------------------------------------------
section '6. claim 仍只写 in-progress'
new_case 'claim-unchanged'
reader
ticket 01-a ready-for-agent
run_all claim 01-a
expect_rc 0 'claim 成功'
expect_status 01-a in-progress 'claim 仍写 in-progress'

# ---------------------------------------------------------------------------
section '6.1 非 main 默认分支：TICKET_DEFAULT_BRANCH 覆盖放行，默认 main 时拒绝'
new_case 'non-main-default-env'
git -C "$P" checkout -q -b sync/v0.4.2
reader
ticket 01-a ready-for-agent
freeze 01-a
run_all claim 01-a
expect_rc 1 '非默认分支且 TICKET_DEFAULT_BRANCH=main：claim 拒绝'
expect_out 'HEAD 是 sync/v0\.4\.2，票只能写在 main' '错误写明当前/默认分支'
expect_no_write 01-a '拒绝不写票'
OLD_TDB="$TICKET_DEFAULT_BRANCH"
export TICKET_DEFAULT_BRANCH=sync/v0.4.2
run_all claim 01-a
export TICKET_DEFAULT_BRANCH="$OLD_TDB"
expect_rc 0 'TICKET_DEFAULT_BRANCH=sync/v0.4.2：claim 放行'
expect_status 01-a in-progress 'claim 写 in-progress'
TICKET_DEFAULT_BRANCH=sync/v0.4.2 run_all status 01-a in-review
expect_rc 0 'TICKET_DEFAULT_BRANCH=sync/v0.4.2：status 放行'
export TICKET_DEFAULT_BRANCH=main

new_case 'non-main-registry-authority'
git -C "$P" checkout -q -b sync/v0.4.2
git -C "$P" update-ref refs/remotes/origin/main HEAD
git -C "$P" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
reader
ticket 01-a ready-for-agent
REG="$P/../registry.md"
cat > "$REG" <<REGEOF
# demo registry

## 项目

| slug | path | remote | default_branch |
|---|---|---|---|
| demo | $P | origin | sync/v0.4.2 |
REGEOF
unset TICKET_DEFAULT_BRANCH
export ORCA_BOT_PROJECTS="$REG"
run_all claim 01-a
expect_rc 0 '注册表 default_branch=sync/v0.4.2 覆盖 origin/HEAD=main：claim 放行'
expect_status 01-a in-progress 'claim 写 in-progress'
TICKET_DEFAULT_BRANCH=main run_all status 01-a in-review
expect_rc 1 'env TICKET_DEFAULT_BRANCH=main 仍覆盖注册表：拒绝'
unset ORCA_BOT_PROJECTS
export TICKET_DEFAULT_BRANCH=main

# ---------------------------------------------------------------------------
section '7. show --brief 只留状态 / MR / 验收摘要 / 交接尾段'
new_case 'show-brief'
reader
cat > "$P/.scratch/demo/issues/01-a.md" <<'T'
# 01: 示例票

**Status:** in-review
**MR:** https://example.test/pr/1
**Surface:** backend
**模块:** `lib/x.js`
**Part of:** `.scratch/demo/spec.md`

- [x] 第一条验收
- [ ] 第二条验收

## 风险

这一大段风险正文不该出现在简报里。

## 交接

- 阶段：dev → review
- 验证：npm test 全绿
T
git -C "$P" add -A
git -C "$P" commit -q -m 'fixture brief'
run_all show 01-a --brief
expect_rc 0 'show --brief 成功'
expect_out 'in-review' '含 Status'
expect_out 'https://example.test/pr/1' '含 MR'
expect_out '验收: 1/2 已勾' '验收摘要'
expect_out '未勾 1' '未勾数'
expect_out '阶段：dev → review' '交接尾段'
case "$OUT" in
  *'这一大段风险正文'*) bad '不含正文中段（风险段）' ;;
  *) ok '不含正文中段（风险段）' ;;
esac

# ---------------------------------------------------------------------------
section '7. 状态徽章行：写状态同步维护、解析不受影响、badge 子命令幂等'
badge_of() { awk '/^\*\*Status:\*\*/ { if (NR > 1) print prev; exit } { prev = $0 }' "$P/.scratch/demo/issues/$1.md"; }
expect_badge() { # id expected-line msg
  local got
  got="$(badge_of "$1")"
  if [ "$got" = "$2" ]; then ok "$3"; else bad "$3" "期望徽章 [$2] 实际 [$got]"; fi
  if grep -qE '^\*\*Status:\*\*' "$P/.scratch/demo/issues/$1.md" && [ "$(grep -cE '^\*\*Status:\*\*' "$P/.scratch/demo/issues/$1.md")" = "1" ]; then
    ok "$3（Status 锚定行仍唯一）"
  else
    bad "$3（Status 锚定行仍唯一）"
  fi
}

new_case 'badge-status'
reader
ticket 01-a in-progress
run_all status 01-a in-review
expect_rc 0 'bare status in-review 成功'
expect_status 01-a in-review '状态已写入'
expect_badge 01-a '> 🟣' '徽章行随状态同步为 in-review'
run_all status 01-a review-approved
expect_badge 01-a '> ✅' '再次写状态只更新徽章、不叠行'
NBADGE="$(grep -c '^> ' "$P/.scratch/demo/issues/01-a.md")"
[ "$NBADGE" = "1" ] && ok '徽章行恰一行（未叠行）' || bad '徽章行恰一行（未叠行）' "实际 $NBADGE 行"

new_case 'badge-claim-close'
reader
ticket 01-a ready-for-agent
run_all claim 01-a
expect_rc 0 'claim 成功'
expect_badge 01-a '> 🟡' 'claim 同步徽章为 in-progress'
run_all release 01-a
expect_badge 01-a '> 🔵' 'release 同步徽章为 ready-for-agent'
printf '# 01-a\n\n**Status:** in-review\n\n- [x] box\n' > "$P/.scratch/demo/issues/01-a.md"
git -C "$P" add -A && git -C "$P" commit -q -m 'fixture closable'
run_all close 01-a --body 'verified'
expect_rc 0 'close 成功'
expect_badge 01-a '> 🟢' 'close 同步徽章为 done'

new_case 'badge-cmd'
reader
ticket 01-a in-review
run_all badge "$P/.scratch/demo/issues/01-a.md"
expect_rc 0 'badge 修复成功'
expect_badge 01-a '> 🟣' '无徽章票被补上徽章行'
SHA1="$(shasum "$P/.scratch/demo/issues/01-a.md" | awk '{print $1}')"
run_all badge "$P/.scratch/demo/issues/01-a.md"
SHA2="$(shasum "$P/.scratch/demo/issues/01-a.md" | awk '{print $1}')"
[ "$SHA1" = "$SHA2" ] && ok '重复运行 badge 幂等（零 diff）' || bad '重复运行 badge 幂等（零 diff）'
run_all badge --check "$P/.scratch/demo/issues/01-a.md"
expect_rc 0 'badge --check 对一致票面通过'
sed -i '' 's/^> 🟣/> 🔵/' "$P/.scratch/demo/issues/01-a.md"
run_all badge --check "$P/.scratch/demo/issues/01-a.md"
expect_rc 1 'badge --check 对错色票面失败'
expect_out 'BADGE-MISMATCH' '不匹配时报出行'
ticket 02-b frobnicate
run_all badge "$P/.scratch/demo/issues/02-b.md"
expect_badge 02-b '> ⚪' '未知状态徽章为 ⚪（原文仍在 Status 行）'

# 回归：sync_badge 不得吞空行 / 普通引用行（pending 哨兵 bug）
printf '# 03-c\n\n**Status:** done\n\n> 引用的话两词\n\n正文段落。\n\n- [x] box\n' > "$P/.scratch/demo/issues/03-c.md"
git -C "$P" add -A && git -C "$P" commit -q -m 'fixture badge-keep'
run_all badge "$P/.scratch/demo/issues/03-c.md"
expect_rc 0 '含空行与引用行的票面 badge 成功'
expect_badge 03-c '> 🟢' '空行引用票面徽章正确'
BLANKS="$(grep -c '^$' "$P/.scratch/demo/issues/03-c.md")"
[ "$BLANKS" = "4" ] && ok '空行未被吞（4 行空行保留）' || bad '空行未被吞（4 行空行保留）' "实际 $BLANKS"
grep -q '^> 引用的话两词$' "$P/.scratch/demo/issues/03-c.md" && ok '普通引用行保留' || bad '普通引用行保留'

# 回归：头部孤儿徽章（Worktree 行插在徽章与 Status 之间）被清掉，正文引用保留
printf '# 04-d\n\n> 🔵\n**Worktree:** /wt/04\n\n**Status:** ready-for-agent\n\n> 两词引用\n' > "$P/.scratch/demo/issues/04-d.md"
git -C "$P" add -A && git -C "$P" commit -q -m 'fixture badge-orphan'
run_all badge "$P/.scratch/demo/issues/04-d.md"
expect_rc 0 '孤儿徽章票面 badge 成功'
expect_badge 04-d '> 🔵' '徽章回到 Status 正上方'
NB="$(grep -c '^> ' "$P/.scratch/demo/issues/04-d.md")"
[ "$NB" = "2" ] && ok '孤儿徽章已清（只剩 1 徽章 + 1 正文引用）' || bad '孤儿徽章已清（只剩 1 徽章 + 1 正文引用）' "实际 $NB 行"
grep -q '^> 两词引用$' "$P/.scratch/demo/issues/04-d.md" && ok 'Status 后正文引用保留' || bad 'Status 后正文引用保留'
# 紧贴徽章正确但头部另有孤儿徽章时，--check 也应失败、修复应清孤儿
sed -i '' 's/^\*\*Worktree:\*\*/> 🟢\n**Worktree:**/' "$P/.scratch/demo/issues/04-d.md"
run_all badge --check "$P/.scratch/demo/issues/04-d.md"
expect_rc 1 '孤儿徽章存在时 --check 失败'
run_all badge "$P/.scratch/demo/issues/04-d.md"
expect_rc 0 '孤儿徽章修复成功'
NB="$(grep -c '^> ' "$P/.scratch/demo/issues/04-d.md")"
[ "$NB" = "2" ] && ok '孤儿徽章被清（只剩 1 徽章 + 1 正文引用）' || bad '孤儿徽章被清（只剩 1 徽章 + 1 正文引用）' "实际 $NB 行"

# ---------------------------------------------------------------------------
section '8. needs-decision -> ready-for-agent 的 Design 强校验边（item 57）'
design_ticket() { # id design-value
  printf '# %s\n\n**Design:** %s\n\n**Status:** needs-decision\n\n- [ ] box\n' "$1" "$2" > "$P/.scratch/demo/issues/$1.md"
  git -C "$P" add -A && git -C "$P" commit -q -m "fixture $1"
}

new_case 'design-edge-ok'
reader
printf 'design\n' > "$P/design.md"
git -C "$P" add design.md && git -C "$P" commit -q -m design
HEAD_SHA="$(git -C "$P" rev-parse HEAD)"
design_ticket 01-a "design.md @ $HEAD_SHA"
run_all status 01-a ready-for-agent
expect_rc 0 'Design 齐备时 needs-decision -> ready-for-agent 放行'
expect_status 01-a ready-for-agent '状态已置 ready-for-agent'
expect_badge 01-a '> 🔵' '徽章随边同步为 ready-for-agent'

new_case 'design-edge-nofield'
reader
design_ticket 01-a 'n/a'
run_all status 01-a ready-for-agent
expect_rc 1 '无 Design（n/a）时拒绝回程'
expect_out 'Design 字段不是' '拒绝原因写明 Design 形态问题'
expect_status 01-a needs-decision '被拒后状态不变'

new_case 'design-edge-nofile'
reader
printf 'design\n' > "$P/design.md"
git -C "$P" add design.md && git -C "$P" commit -q -m design
HEAD_SHA="$(git -C "$P" rev-parse HEAD)"
design_ticket 01-a "missing.md @ $HEAD_SHA"
run_all status 01-a ready-for-agent
expect_rc 1 'Design 文件不存在时拒绝'
expect_out 'Design 文件不存在' '拒绝原因写明 Design 文件缺失'

new_case 'design-edge-badsha'
reader
printf 'design\n' > "$P/design.md"
git -C "$P" add design.md && git -C "$P" commit -q -m design
design_ticket 01-a 'design.md @ deadbeefdeadbeefdeadbeefdeadbeefdeadbeef'
run_all status 01-a ready-for-agent
expect_rc 1 'Design sha 不可达时拒绝'
expect_out 'sha 在仓内不可达' '拒绝原因写明 sha 不可达'

new_case 'design-edge-port'
reader
printf 'design\n' > "$P/design.md"
git -C "$P" add design.md && git -C "$P" commit -q -m design
HEAD_SHA="$(git -C "$P" rev-parse HEAD)"
design_ticket 01-a "design.md @ $HEAD_SHA"
C="$(date +%s)"
snapshot spec "$C" "$C" '["needs-decision"]' '{"pass":"ready-for-agent"}' ''
run_all status 01-a --node spec --port pass --round "$C"
expect_rc 0 '端口路径同样放行 Design 齐备的票'
expect_status 01-a ready-for-agent '端口写已置 ready-for-agent'
design_ticket 02-b 'n/a'
C="$(date +%s)"
snapshot spec "$C" "$C" '["needs-decision"]' '{"pass":"ready-for-agent"}' ''
run_all status 02-b --node spec --port pass --round "$C"
expect_rc 1 '端口路径同样拒绝无 Design 的票'

new_case 'design-edge-unaffected'
reader
ticket 01-a needs-spec-rework
run_all status 01-a ready-for-agent
expect_rc 0 'needs-spec-rework -> ready-for-agent 不受 Design 门影响'
ticket 02-b hold
run_all status 02-b ready-for-agent
expect_rc 1 'hold -> ready-for-agent 仍被拒（本次只开 needs-decision 边）'
expect_out '非法状态转移' 'hold 出边不放行'

# ---------------------------------------------------------------------------
section '8b. 租约过期但本人 session：--round 写票放行（owner 2026-12-18）'
lease_ticket() { printf '# 05-e\n\n**Status:** in-progress\n\n- [ ] box\n' > "$P/.scratch/demo/issues/05-e.md"; git -C "$P" add -A; git -C "$P" commit -q -m 'fixture 05'; }

export SCAN_CLAIM_TTL_SECONDS=5

new_case 'lease-self'
reader
lease_ticket
C="$(date +%s)"
snapshot dev "$C" "$((C - 100))" '["in-progress"]' '{"pass":"in-review"}' ''
printf 'ses-self-lease\n' > "$LOCKS/$(lockkey)/dev.lock/session"
ORCA_AGENT_SESSION_ID=ses-self-lease run_all status 05-e --node dev --port pass --round "$C"
expect_rc 0 '过期+本人 session：写票成功'
expect_status 05-e in-review '状态已写入 in-review'

new_case 'lease-other'
reader
lease_ticket
C="$(date +%s)"
snapshot dev "$C" "$((C - 100))" '["in-progress"]' '{"pass":"in-review"}' ''
printf 'ses-holder-lease\n' > "$LOCKS/$(lockkey)/dev.lock/session"
ORCA_AGENT_SESSION_ID=ses-intruder run_all status 05-e --node dev --port pass --round "$C"
expect_rc 1 '过期+他人 session：拒绝'
expect_out '快照过期' '拒绝原因写明快照过期'
expect_status 05-e in-progress '被拒后状态不变'

new_case 'lease-no-session'
reader
lease_ticket
C="$(date +%s)"
snapshot dev "$C" "$((C - 100))" '["in-progress"]' '{"pass":"in-review"}' ''
ORCA_AGENT_SESSION_ID=ses-self-lease run_all status 05-e --node dev --port pass --round "$C"
expect_rc 1 '过期+无 session 文件：维持拒绝（兼容旧锁）'

unset SCAN_CLAIM_TTL_SECONDS

# ---------------------------------------------------------------------------
section '9. Worker Report 独立小节跨阶段留存（item 64）'
new_case 'worker-report-persist'
reader
printf '# 01-a\n\n**Status:** in-review\n\n- [x] box\n\n## 交接\n\n- 阶段：dev → review\n\n## Worker Report\n\nstatus: done\nbranch: feat/x\ntdd: n/a\ndesign-delta: n/a\n' > "$P/.scratch/demo/issues/01-a.md"
git -C "$P" add -A && git -C "$P" commit -q -m 'fixture worker report'
run_all status 01-a review-approved
expect_rc 0 'in-review → review-approved 成功'
if grep -q '^## Worker Report$' "$P/.scratch/demo/issues/01-a.md" && grep -q '^tdd: n/a$' "$P/.scratch/demo/issues/01-a.md" && grep -q '^design-delta: n/a$' "$P/.scratch/demo/issues/01-a.md"; then
  ok 'review-approved 后 Worker Report 与两字段仍在'
else
  bad 'review-approved 后 Worker Report 与两字段仍在'
fi
run_all status 01-a ready-to-merge
expect_rc 0 'review-approved → ready-to-merge 成功'
run_all close 01-a --body 'verified'
expect_rc 0 'close 成功'
if grep -q '^## Worker Report$' "$P/.scratch/demo/issues/01-a.md" && grep -q '^tdd: n/a$' "$P/.scratch/demo/issues/01-a.md"; then
  ok 'close 后 Worker Report 与 tdd 字段仍在'
else
  bad 'close 后 Worker Report 与 tdd 字段仍在'
fi
[ "$(grep -c '^## Worker Report$' "$P/.scratch/demo/issues/01-a.md")" = "1" ] && ok 'Worker Report 恰一节不重复' || bad 'Worker Report 恰一节不重复'

# ---------------------------------------------------------------------------
section '9b. Worker Report 收窄到核心字段后仍跨阶段留存（item 128）'
new_case 'worker-report-core-fields'
reader
printf '# 02-a\n\n**Status:** in-review\n\n- [x] box\n\n## 交接\n\n- 阶段：dev → review\n\n## Worker Report\n\ntests: cd dct-acme-lib && node --test content/test/*.test.js → 102/0\ntdd: 红：跨用户回退用例失败；绿：按用户键控后通过\ndesign-delta: n/a\n' > "$P/.scratch/demo/issues/02-a.md"
git -C "$P" add -A && git -C "$P" commit -q -m 'fixture core worker report'
run_all status 02-a review-approved
expect_rc 0 'in-review → review-approved 成功（新格式）'
if grep -q '^## Worker Report$' "$P/.scratch/demo/issues/02-a.md" && grep -q '^tests: ' "$P/.scratch/demo/issues/02-a.md" && grep -q '^tdd: ' "$P/.scratch/demo/issues/02-a.md" && grep -q '^design-delta: ' "$P/.scratch/demo/issues/02-a.md"; then
  ok 'review-approved 后核心字段（tests/tdd/design-delta）仍在'
else
  bad 'review-approved 后核心字段（tests/tdd/design-delta）仍在'
fi
if grep -qE '^(status|branch|mr|acceptance|risks|questions):' "$P/.scratch/demo/issues/02-a.md"; then
  bad '新格式票面不再带非核心九行字段'
else
  ok '新格式票面不再带非核心九行字段'
fi
run_all status 02-a ready-to-merge
expect_rc 0 'review-approved → ready-to-merge 成功（新格式）'
run_all close 02-a --body 'verified'
expect_rc 0 'close 成功（新格式）'
[ "$(grep -c '^## Worker Report$' "$P/.scratch/demo/issues/02-a.md")" = "1" ] && ok '新格式 Worker Report 恰一节不重复' || bad '新格式 Worker Report 恰一节不重复'

# ---------------------------------------------------------------------------
section '10. 共享 predicate 单一源 parity（ticket.sh vs scripts/predicates.sh）'
new_case 'predicates-parity'
[ -f "$ROOT/scripts/predicates.sh" ] && ok 'scripts/predicates.sh 存在' || bad 'scripts/predicates.sh 存在'
if ! grep -q 'predicate_allowed_from' "$ROOT/scripts/ticket.sh" || ! grep -q 'predicate_port_target' "$ROOT/scripts/ticket.sh"; then
  bad 'ticket.sh 引用共享 predicates.sh' '未找到 predicate_allowed_from / predicate_port_target 引用'
else
  ok 'ticket.sh 引用共享 predicates.sh'
fi
if ! grep -q 'dev:pass) printf' "$ROOT/scripts/ticket.sh" && ! grep -q 'needs-spec-rework needs-decision' "$ROOT/scripts/ticket.sh"; then
  ok 'ticket.sh 无内嵌 allowed_from/port_target 字面量'
else
  bad 'ticket.sh 无内嵌 allowed_from/port_target 字面量' '仍含硬编码状态表'
fi
ticket_call() {
  bash --noprofile --norc -c '
    source "$1" help >/dev/null 2>&1 || exit 90
    fn="$2"; shift 2
    command -v "$fn" >/dev/null 2>&1 || exit 91
    "$fn" "$@"
  ' _ "$ROOT/scripts/ticket.sh" "$@"
}
. "$ROOT/scripts/predicates.sh"
parity_ok=1
for node in spec dev review qa merge; do
  for port in pass fail spec; do
    a_out="$(ticket_call hardcoded_port_target "$node" "$port" 2>/dev/null)"; a_rc=$?
    b_out="$(predicate_port_target "$node" "$port" 2>/dev/null)"; b_rc=$?
    if [ "$a_rc" != "$b_rc" ] || [ "$a_out" != "$b_out" ]; then
      bad "port_target parity $node:$port" "ticket(rc=$a_rc,$a_out) vs predicates(rc=$b_rc,$b_out)"
      parity_ok=0
    fi
  done
done
[ "$parity_ok" -eq 1 ] && ok 'hardcoded_port_target == predicate_port_target（5 节点 × 3 端口）' || true
parity_ok=1
for st in ready-for-agent in-progress in-review review-approved ready-to-merge changes-requested needs-spec-rework needs-decision hold done unknown; do
  a_out="$(ticket_call hardcoded_allowed_from "$st" 2>/dev/null)"; a_rc=$?
  b_out="$(predicate_allowed_from "$st" 2>/dev/null)"; b_rc=$?
  if [ "$a_rc" != "$b_rc" ] || [ "$a_out" != "$b_out" ]; then
    bad "allowed_from parity $st" "ticket(rc=$a_rc,$a_out) vs predicates(rc=$b_rc,$b_out)"
    parity_ok=0
  fi
done
[ "$parity_ok" -eq 1 ] && ok 'hardcoded_allowed_from == predicate_allowed_from（全部状态）' || true

# ---------------------------------------------------------------------------
section '11. Blocked by 支持全角顿号/逗号/分号分隔（回归：03-card-and-forms 误判可派）'
new_case 'blocked-by-cjk-separators'
reader
cat > "$P/.scratch/demo/issues/01-a.md" <<'EOF'
# 01

**Status:** done

- [x] box
EOF
cat > "$P/.scratch/demo/issues/02-b.md" <<'EOF'
# 02

**Status:** in-progress

- [ ] box
EOF
cat > "$P/.scratch/demo/issues/03-c.md" <<'EOF'
# 03

**Status:** ready-for-agent

**Blocked by:** 01（override 读写）、02（生效值与来源）

- [ ] box
EOF
cat > "$P/.scratch/demo/issues/04-d.md" <<'EOF'
# 04

**Status:** ready-for-agent

**Blocked by:** 01，02；

- [ ] box
EOF
git -C "$P" add -A
git -C "$P" commit -q -m 'fixture blockers'
run_all next
expect_rc 3 '全角顿号/逗号：02 未 done 时 next 不把 03/04 当可派'
expect_out 'skip 03: blocked by 02-b\.md' '03 报 blocked by 02（全角顿号分隔）'
expect_out 'skip 04: blocked by 02-b\.md' '04 报 blocked by 02（全角逗号/分号分隔）'
run_all claim 03-c
expect_rc 1 '02 未 done 时 claim 03 被拒'
expect_out 'a blocker is still open' 'claim 拒绝写明 blocker 未完成'
cat > "$P/.scratch/demo/issues/02-b.md" <<'EOF'
# 02

**Status:** done

- [x] box
EOF
git -C "$P" add -A
git -C "$P" commit -q -m '02 done'
run_all next
expect_rc 0 '02 done 后 next 放行 03'
expect_out '^ticket: 03$' 'next 返回 03'

# ---------------------------------------------------------------------------
printf '\n\033[1m结果：%d 通过，%d 失败\033[0m\n' "$PASS" "$FAIL"
if [ "$FAIL" -gt 0 ]; then
  printf '%s\n' "$FAILED_NAMES"
  exit 1
fi
