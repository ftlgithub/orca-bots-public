#!/usr/bin/env bash
# report-check.sh + report-classify.sh 自检（item 63/87）：
#   - report-check：九行回报两字段缺失/空值/占位不得静默通过；分类非 done 拒绝收口
#   - report-classify：按 body status: 行全枚举分类 / route / 禁止 reply / 缺失与沙行拒绝
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
CHECK="$ROOT/dev-butler/scripts/report-check.sh"
CLASSIFY="$ROOT/scripts/report-classify.sh"
[ -x "$CHECK" ] || { echo "找不到可执行的 $CHECK" >&2; exit 2; }
[ -x "$CLASSIFY" ] || { echo "找不到可执行的 $CLASSIFY" >&2; exit 2; }

PASS=0
FAIL=0
ok() { PASS=$((PASS + 1)); printf '  \033[32m✓\033[0m %s\n' "$1"; }
bad() { FAIL=$((FAIL + 1)); printf '  \033[31m✗\033[0m %s\n' "$1"; }

LAST_OUT=""
expect() { # <期望 rc> <说明> <body>：当前 shell 里断言，输出留给 LAST_OUT
  local want="$1" name="$2" got
  LAST_OUT="$(printf '%s\n' "$3" | "$CHECK" - 2>&1)"
  got=$?
  if [ "$got" = "$want" ]; then
    ok "${name}（rc=${got}）"
  else
    bad "${name}（期望 ${want}，实际 ${got}：$(printf '%s' "$LAST_OUT" | tr '\n' ' ')）"
  fi
}
CLS_OUT=""
expect_class() { # <期望 rc> <期望 class> <期望 route> <期望 reply> <说明> <body>
  local want_rc="$1" want_class="$2" want_route="$3" want_reply="$4" name="$5" body="$6" got got_class got_route got_reply
  CLS_OUT="$(printf '%s\n' "$body" | "$CLASSIFY" - 2>&1)"
  got=$?
  got_class="$(printf '%s\n' "$CLS_OUT" | sed -n 's/^class=//p' | head -n1)"
  got_route="$(printf '%s\n' "$CLS_OUT" | sed -n 's/^route=//p' | head -n1)"
  got_reply="$(printf '%s\n' "$CLS_OUT" | sed -n 's/^reply=//p' | head -n1)"
  if [ "$got" = "$want_rc" ] && [ "$got_class" = "$want_class" ] && [ "$got_route" = "$want_route" ] && [ "$got_reply" = "$want_reply" ]; then
    ok "${name}：class=${got_class} route=${got_route} reply=${got_reply}（rc=${got}）"
  else
    bad "${name}：期望 class=${want_class} route=${want_route} reply=${want_reply} rc=${want_rc}；实际 class=${got_class:-?} route=${got_route:-?} reply=${got_reply:-?} rc=${got}：$(printf '%s' "$CLS_OUT" | tr '\n' ' ')"
  fi
}

BODY_OK='status: done
branch: feat/x
mr: https://example/pr/1
tests: npm test 12/0
acceptance: 1/1
risks: none
questions: none
tdd: 红：新增测试失败；绿：实现后通过
design-delta: 通过：结构；偏差：无；未覆盖：无'

BODY_NO_TDD='status: done
branch: feat/x
mr: none
tests: ok
acceptance: ok
risks: none
questions: none
design-delta: 通过：全部'

BODY_NO_DESIGN='status: done
branch: feat/x
mr: none
tests: ok
acceptance: ok
risks: none
questions: none
tdd: n/a'

BODY_EMPTY='status: done
tdd:
design-delta:   '

BODY_PLACEHOLDER='status: done
tdd: <按票面 **测试 seam:** 的红→绿证据>
design-delta: <逐项 通过/偏差/未覆盖>'

BODY_LEGAL_MIN='status: done
tdd: n/a
design-delta: n/a'

BODY_NEW_FORMAT='status: done
tests: cd dct-acme-lib && node --test content/test/*.test.js → 102/0
tdd: 红：新增跨用户回退用例失败；绿：按 userId 键控后通过
design-delta: 通过：无 Design 条目；偏差：无；未覆盖：无'

BODY_OLD_POTETO='status: done
branch: feat/x
mr: none
tests: ok
acceptance: ok
risks: none
questions: none
poteto: none
design-delta: n/a'

BODY_FIELDS_OK='branch: feat/x
mr: https://example/pr/1
tests: ok
acceptance: ok
risks: none
questions: none
tdd: n/a
design-delta: n/a'

printf 'report-check.sh + report-classify.sh 自检\n'

# --- report-check 既有两字段校验 -------------------------------------------
expect 0 '两字段齐全通过' "$BODY_OK"
expect 1 '缺 tdd 不通过' "$BODY_NO_TDD"
case "$LAST_OUT" in *'missing: tdd'*) ok '输出点名缺 tdd' ;; *) bad "输出点名缺 tdd（${LAST_OUT}）" ;; esac
expect 1 '旧 poteto 字段不再被接受（仍缺 tdd）' "$BODY_OLD_POTETO"
case "$LAST_OUT" in *'missing: tdd'*) ok '旧 poteto 只报缺 tdd' ;; *) bad "旧 poteto 只报缺 tdd（${LAST_OUT}）" ;; esac
expect 1 '缺 design-delta 不通过' "$BODY_NO_DESIGN"
case "$LAST_OUT" in *'missing: design-delta'*) ok '输出点名缺 design-delta' ;; *) bad "输出点名缺 design-delta（${LAST_OUT}）" ;; esac
expect 1 '空值不通过' "$BODY_EMPTY"
case "$LAST_OUT" in *'empty: tdd'*) ok '空值点名 tdd' ;; *) bad "空值点名 tdd（${LAST_OUT}）" ;; esac
case "$LAST_OUT" in *'empty: design-delta'*) ok '空值点名 design-delta' ;; *) bad "空值点名 design-delta（${LAST_OUT}）" ;; esac
expect 1 '占位模板不通过' "$BODY_PLACEHOLDER"
case "$LAST_OUT" in *'empty: tdd'*) ok '占位值当空处理' ;; *) bad "占位值当空处理（${LAST_OUT}）" ;; esac
expect 0 'tdd n/a 与 design-delta n/a 合法' "$BODY_LEGAL_MIN"
expect 0 '新格式（可选 tests + tdd + design-delta）通过' "$BODY_NEW_FORMAT"
expect 0 '旧九行格式仍可收口（兼容）' "$BODY_OK"
"$CHECK" /nonexistent >/dev/null 2>&1 && bad '不存在的文件应 rc=2' || ok '不存在的文件 rc=2'

# --- report-classify 全枚举 + route ---------------------------------------
expect_class 0 done close forbidden 'status: done → 收口且禁止 reply' 'status: done
branch: feat/x'
expect_class 0 done close forbidden 'status: succeeded → 同 done' 'status: succeeded'
expect_class 0 done close forbidden 'status: done — 带说明 → done（忽略破折号后文字）' 'status: done — QA 修复并推送'
expect_class 0 done close forbidden 'status: DONE 大写 → done' 'status: DONE'
expect_class 0 question question allowed 'status: question → 查/问人' 'status: question
questions: 需要 owner 定 A/B'
expect_class 0 blocked escalate allowed 'status: blocked → 升级' 'status: blocked'
expect_class 0 failed escalate allowed 'status: failed → 升级' 'status: failed'
expect_class 1 unknown reject forbidden 'status: 沙行 → 未知拒绝并提示' 'status: 沙行'
expect_class 1 unknown reject forbidden 'status: 空值 → 未知拒绝' 'status:   '
expect_class 1 unknown reject forbidden 'status 行缺失 → 未知拒绝' 'branch: feat/x
tdd: n/a'
expect_class 1 unknown reject forbidden 'status 沙行缺冒号（status done）→ 未知拒绝' 'status done'
expect_class 1 unknown reject forbidden '拼错 statuss: done → 未知拒绝' 'statuss: done'
case "$CLS_OUT" in *'拒绝收口'*) ok '未知分类在 stderr 拒绝并提示' ;; *) bad "未知分类在 stderr 拒绝并提示（${CLS_OUT}）" ;; esac
printf 'status: done\n' > "$ROOT/.report-test-body.tmp" && "$CLASSIFY" "$ROOT/.report-test-body.tmp" >/dev/null 2>&1 && ok 'report-classify 支持文件参数' || bad 'report-classify 支持文件参数'; rm -f "$ROOT/.report-test-body.tmp"
"$CLASSIFY" /nonexistent >/dev/null 2>&1 && bad 'report-classify 不存在文件应 rc=2' || ok 'report-classify 不存在文件 rc=2'

# --- 接线：report-check 收口前调用分类，只有 done 可过 ---------------------
expect 0 'question 信封里的 body status: done 仍归 done → report-check 通过' "status: done
$BODY_FIELDS_OK"
expect 1 'report-check：缺 status 行拒绝收口' "$BODY_FIELDS_OK"
case "$LAST_OUT" in *'reject:'*|*'class=unknown'*) ok 'report-check：缺 status 行拒绝收口' ;; *) bad "report-check：缺 status 行拒绝收口（${LAST_OUT}）" ;; esac
expect 1 'report-check：status: question 拒绝收口并给出 route=question' "status: question
$BODY_FIELDS_OK"
case "$LAST_OUT" in *'classify: route=question'*) ok 'report-check 输出 question route' ;; *) bad "report-check 输出 question route（${LAST_OUT}）" ;; esac
expect 1 'report-check：status: blocked 拒绝收口并给出 route=escalate' "status: blocked
$BODY_FIELDS_OK"
case "$LAST_OUT" in *'classify: route=escalate'*) ok 'report-check 输出 escalate route' ;; *) bad "report-check 输出 escalate route（${LAST_OUT}）" ;; esac
expect 1 'report-check：status: failed 拒绝收口并给出 route=escalate' "status: failed
$BODY_FIELDS_OK"
expect 1 'report-check：status: 沙行 拒绝收口' "status: 沙行
$BODY_FIELDS_OK"
case "$LAST_OUT" in *'classify: route=reject'*) ok 'report-check 输出 reject route' ;; *) bad "report-check 输出 reject route（${LAST_OUT}）" ;; esac

# --- monitor 文案约束（静态） ----------------------------------------------
if grep -q '禁止 reply' "$ROOT/dev-butler/phases/monitor.md"; then ok 'monitor 文案仍写 done 禁止 reply'; else bad 'monitor 文案仍写 done 禁止 reply'; fi
if grep -q 'report-classify.sh' "$ROOT/dev-butler/phases/monitor.md"; then ok 'monitor 文案引用 report-classify.sh'; else bad 'monitor 文案引用 report-classify.sh'; fi

printf '\n\033[1m结果：%d 通过，%d 失败\033[0m\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
