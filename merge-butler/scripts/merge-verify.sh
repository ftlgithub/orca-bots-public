#!/usr/bin/env bash
# merge-verify.sh <mr-iid> [repo-path]
# merge-verify.sh --sha <commit> [repo-path]
#
# 在干净 detached worktree 里按项目测试命令复测，只回一行结论。
# 只读：不合并、不改票、不动现有工作树；临时 worktree 用完即删。
# 退出码：0 PASS / 1 测试失败或无测试命令 / 2 环境或 SHA 问题
#
# MR 模式会先 fetch 源分支并核对 head SHA；SHA 对不上说明 MR 已移动，直接退出 2。
# --sha 模式用于合并后复验或没有 MR 的场景（要求该 commit 已在本地）。
#
# 兄弟仓 env 透传：跑 test_cmd 前按主检出位置探测可选兄弟仓目录并注入
# PIPELINE_PLUGIN_DIR / PROJECTS_VIEWER_DIR / NANOBOT_DIR；调用方已设的同名 env
# 不覆盖，探测不到则跳过。可用 MERGE_VERIFY_SIBLING_ENVS="NAME=路径 NAME2=路径"
# 显式覆盖映射（相对路径按主检出解析）。

set -uo pipefail

SHA_OVERRIDE=""
IID=""
if [ "${1:-}" = "--sha" ]; then
  SHA_OVERRIDE="${2:-}"
  REPO="${3:-}"
  [ -n "$SHA_OVERRIDE" ] || {
    echo "usage: merge-verify.sh --sha <commit> [repo-path]" >&2
    exit 2
  }
else
  IID="${1:-}"
  REPO="${2:-}"
  if [ -z "$IID" ] || ! [[ "$IID" =~ ^[0-9]+$ ]]; then
    echo "usage: merge-verify.sh <mr-iid> [repo-path] | --sha <commit> [repo-path]" >&2
    exit 2
  fi
fi

[ -n "$REPO" ] || REPO="$(git rev-parse --show-toplevel 2>/dev/null || true)"
if [ -z "$REPO" ] || [ ! -d "$REPO" ]; then
  echo "ERROR: repo not found: ${REPO:-<empty>}" >&2
  exit 2
fi

tmpd="$(mktemp -d)"
WT=""
cleanup() {
  if [ -n "$WT" ]; then
    git -C "$REPO" worktree remove --force "$WT" >/dev/null 2>&1 || rm -rf "$WT"
  fi
  rm -rf "$tmpd"
}
trap cleanup EXIT

if [ -n "$SHA_OVERRIDE" ]; then
  SHA="$(git -C "$REPO" rev-parse --verify "$SHA_OVERRIDE^{commit}" 2>/dev/null)" || {
    echo "VERIFY FAIL bad-sha: $SHA_OVERRIDE not found in $REPO"
    exit 2
  }
  SRC="(direct)"
else
  url="$(git -C "$REPO" remote get-url origin 2>/dev/null)" || {
    echo "ERROR: no origin remote in $REPO" >&2
    exit 2
  }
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

  if [ "$PROVIDER" = github ]; then
    if ! gh api "repos/$slug/pulls/$IID" >"$tmpd/mr.json" 2>"$tmpd/mr.err"; then
      echo "VERIFY FAIL pr-fetch: $(tr '\n' ' ' <"$tmpd/mr.err" | cut -c1-160)"
      exit 2
    fi
    SHA="$(python3 -c 'import json,sys;print((json.load(open(sys.argv[1])).get("head") or {})["sha"])' "$tmpd/mr.json")"
    SRC="$(python3 -c 'import json,sys;print((json.load(open(sys.argv[1])).get("head") or {})["ref"])' "$tmpd/mr.json")"
    # refs/pull/<n>/head：跨仓 PR 的 head 分支不在本仓，只有这个 ref 一定可取
    if ! git -C "$REPO" fetch --quiet "$GIT_REMOTE" "refs/pull/$IID/head" 2>"$tmpd/fetch.err"; then
      echo "VERIFY FAIL fetch: $GIT_REMOTE refs/pull/$IID/head $(tr '\n' ' ' <"$tmpd/fetch.err" | cut -c1-120)"
      exit 2
    fi
  else
    if ! glab api "projects/$enc/merge_requests/$IID" >"$tmpd/mr.json" 2>"$tmpd/mr.err"; then
      echo "VERIFY FAIL mr-fetch: $(tr '\n' ' ' <"$tmpd/mr.err" | cut -c1-160)"
      exit 2
    fi
    SHA="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["sha"])' "$tmpd/mr.json")"
    SRC="$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["source_branch"])' "$tmpd/mr.json")"

    if ! git -C "$REPO" fetch --quiet "$GIT_REMOTE" "$SRC" 2>"$tmpd/fetch.err"; then
      echo "VERIFY FAIL fetch: origin/$SRC $(tr '\n' ' ' <"$tmpd/fetch.err" | cut -c1-120)"
      exit 2
    fi
  fi
  fetched="$(git -C "$REPO" rev-parse FETCH_HEAD)"
  if [ "$fetched" != "$SHA" ]; then
    echo "VERIFY FAIL sha-mismatch: MR=$SHA fetched=$fetched (MR moved; re-read and retry)"
    exit 2
  fi
fi

WT="$(mktemp -d)"
if ! git -C "$REPO" worktree add --detach "$WT" "$SHA" >/dev/null 2>"$tmpd/wt.err"; then
  echo "VERIFY FAIL worktree-add: $(tr '\n' ' ' <"$tmpd/wt.err" | cut -c1-160)"
  WT=""
  exit 2
fi

cd "$WT" || {
  echo "VERIFY FAIL chdir"
  exit 2
}

if [ -f package.json ]; then
  if [ -f package-lock.json ]; then
    npm ci --silent >/dev/null 2>&1 || npm install --silent >/dev/null 2>&1 || true
  else
    npm install --silent >/dev/null 2>&1 || true
  fi
fi

# 项目注册表的 test_cmd（最后一列）显式指定时优先：命令在仓库根跑。
# 先按绝对路径匹配；路径没登记（临时 clone、迁移过目录）再按 remote 的 owner/repo 匹配。
reg_test_cmd() {
  local slug
  slug="$(git -C "$REPO" remote get-url origin 2>/dev/null |
    sed -E 's#^[a-z+]+://[^/]+/##; s#^[^@]+@[^:]+:##; s#\.git$##; s#/+$##')"
  awk -F'|' -v p="$REPO" -v s="$slug" '
    {
      path=$3; rem=$4; cmd=$6
      gsub(/^[ \t]+|[ \t]+$/, "", path)
      gsub(/^[ \t]+|[ \t]+$/, "", rem)
      gsub(/^[ \t]+|[ \t]+$/, "", cmd)
      r = rem
      sub(/^[a-z+]+:\/\/[^\/]+\//, "", r)
      sub(/^[^@]+@[^:]+:/, "", r)
      sub(/\.git$/, "", r)
      sub(/\/+$/, "", r)
      if (path == p) { found = cmd; exit }
      if (r == s && byslug == "") byslug = cmd
    }
    END {
      if (found != "") print found
      else if (byslug != "") print byslug
    }' "$HOME/.orca/bot-projects.md" 2>/dev/null
}
reg_cmd="$(reg_test_cmd)"
[ "$reg_cmd" = "-" ] && reg_cmd=""

if [ -n "$reg_cmd" ]; then
  CMD="$reg_cmd"
elif python3 -c 'import json,sys;sys.exit(0 if json.load(open("package.json")).get("scripts",{}).get("test") else 1)' 2>/dev/null; then
  CMD="npm test"
elif [ -f Makefile ] && grep -qE '^test:' Makefile; then
  CMD="make test"
elif [ -f scripts/test.sh ]; then
  CMD="bash scripts/test.sh"
else
  echo "VERIFY FAIL no-test-command: 注册表无 test_cmd，且无 package.json scripts.test / Makefile test: / scripts/test.sh"
  exit 1
fi

# 把兄弟仓检出位置透传给 test_cmd：临时 worktree 的 $PWD 不是主检出，兄弟仓
# 按它推一律缺失。主检出用 git-common-dir 反推（--show-toplevel 是临时 worktree
# 自己）；common-dir 不可用时回退到仓库 toplevel。调用方已设的同名 env 不动；
# 探测不到的跳过该 env，不改判定与退出码。
main_root=""
common_dir="$(git -C "$REPO" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)" || common_dir=""
case "$common_dir" in
  */.git) main_root="${common_dir%/.git}" ;;
esac
if [ -z "$main_root" ]; then
  main_root="$(git -C "$REPO" rev-parse --show-toplevel 2>/dev/null)" || main_root=""
fi

injected_env=""
inject_sibling_dir() { # <env 名> <候选目录>
  local name="$1" cand="$2" real
  case "$name" in ''|*[!A-Za-z0-9_]*) return 0 ;; esac
  [ -z "${!name:-}" ] || return 0
  case "$cand" in
    /*) ;;
    *) [ -n "$main_root" ] && cand="$main_root/$cand" || return 0 ;;
  esac
  [ -d "$cand" ] || return 0
  real="$(cd "$cand" 2>/dev/null && pwd -P)" || return 0
  export "$name=$real"
  injected_env="$injected_env $name=$real"
}

if [ -n "${MERGE_VERIFY_SIBLING_ENVS:-}" ]; then
  set -f
  for pair in $MERGE_VERIFY_SIBLING_ENVS; do
    case "$pair" in *=*) ;; *) continue ;; esac
    inject_sibling_dir "${pair%%=*}" "${pair#*=}"
  done
  set +f
elif [ -n "$main_root" ]; then
  inject_sibling_dir PIPELINE_PLUGIN_DIR "$main_root/../acme-plugin"
  inject_sibling_dir PROJECTS_VIEWER_DIR "$main_root/../../gitlab/acme-api"
  inject_sibling_dir NANOBOT_DIR "$main_root/../../ai-model/acme-lib"
fi
if [ -n "$injected_env" ]; then
  echo "VERIFY ENV$injected_env"
fi

perl -e 'alarm shift; exec @ARGV' 900 bash -c "$CMD" >"$tmpd/test.log" 2>&1
rc=$?

pass="$(grep -E '^# pass [0-9]+' "$tmpd/test.log" | tail -1 | awk '{print $3}')"
fail="$(grep -E '^# fail [0-9]+' "$tmpd/test.log" | tail -1 | awk '{print $3}')"
short="${SHA:0:8}"

if [ "$rc" -eq 0 ]; then
  echo "VERIFY PASS sha=$short cmd=\"$CMD\" tests=${pass:-?}/${pass:-?}"
  exit 0
fi

if [ "$rc" -eq 142 ]; then
  echo "VERIFY FAIL sha=$short timeout=900s cmd=\"$CMD\""
else
  echo "VERIFY FAIL sha=$short rc=$rc cmd=\"$CMD\" pass=${pass:-?} fail=${fail:-?}"
fi
echo "---- last 20 lines of $CMD ----"
tail -20 "$tmpd/test.log"
exit 1
