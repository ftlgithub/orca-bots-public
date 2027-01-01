#!/usr/bin/env bash
# 生成一个最小本地 demo 项目（git 仓库 + 示例票 + 本地 ticket.sh 后端），不依赖 GitLab / GitHub。
#
# 用法：
#   ./scripts/create-demo-project.sh <目录>
#
# 说明：
#   - <目录> 应是新目录或空目录；如果它已经是本脚本生成的 demo（README + 示例票存在），
#     则跳过生成（幂等，不覆盖）。
#   - 生成物：README.md、.gitignore、docs/agents/handoff.md、scripts/ticket.sh、
#     scripts/predicates.sh、.scratch/demo/issues/ 下两张示例票（01 ready / 02 blocked by 01；
#     票面 **MR:** 预填 n/a，供本地 demo 严格判定 review-gate / merge 闭环）。
#   - demo 仓库的 origin 指向自身（git config receive.denyCurrentBranch=ignore），
#     所以 ticket.sh 的状态提交可以本地 push，不需要远端仓库。
#   - 生成后可用 ./scripts/init-project.sh demo <目录> --watcher none 登记（见 README）。
#
# 退出码：0 成功；1 失败；2 用法错误。
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HANDOFF_SRC="$REPO_ROOT/docs/agents/handoff.md"
TICKET_SRC="$REPO_ROOT/scripts/ticket.sh"
PREDICATES_SRC="$REPO_ROOT/scripts/predicates.sh"

die_usage() { printf 'create-demo-project.sh: %s\n' "$1" >&2; exit 2; }
die() { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
ok() { printf '\033[32m✓\033[0m %s\n' "$*"; }
note() { printf '\033[36m·\033[0m %s\n' "$*"; }

usage() {
  awk 'NR > 1 && /^set -uo / { exit } NR > 1 { sub(/^# ?/, ""); print }' "$0"
}

sh_quote() { # 可读且可直接复制的 shell 参数
  local s="$1"
  s="${s//\'/\'\\\'\'}"
  printf "'%s'" "$s"
}

DIR_ARG=""
while [ $# -gt 0 ]; do
  case "$1" in
    -h|--help) usage; exit 0 ;;
    --) shift; while [ $# -gt 0 ]; do
      [ -z "$DIR_ARG" ] || die_usage "多余的参数：$1"
      DIR_ARG="$1"; shift
    done ;;
    -*) die_usage "未知参数：$1" ;;
    *)
      [ -z "$DIR_ARG" ] || die_usage "多余的参数：$1"
      DIR_ARG="$1"
      shift ;;
  esac
done
[ -n "$DIR_ARG" ] || die_usage "缺少 <目录>"

case "$DIR_ARG" in
  "~") DIR_ARG="$HOME" ;;
  "~/"*) DIR_ARG="$HOME/${DIR_ARG#\~/}" ;;
esac

command -v git >/dev/null 2>&1 || die '找不到 git（demo 项目需要本地 git 仓库）'
for f in "$HANDOFF_SRC" "$TICKET_SRC" "$PREDICATES_SRC"; do
  [ -f "$f" ] || die "仓库缺少 demo 生成所需文件：${f}"
done

if [ -e "$DIR_ARG" ] && [ ! -d "$DIR_ARG" ]; then
  die "目标已存在且不是目录：${DIR_ARG}"
fi

DIR=""
if [ -d "$DIR_ARG" ]; then
  DIR="$(cd "$DIR_ARG" && pwd -P)" || die "无法进入目录：${DIR_ARG}"
  if [ -n "$(ls -A "$DIR" 2>/dev/null)" ]; then
    if [ -f "$DIR/.scratch/demo/issues/01-demo-ticket.md" ] && grep -q "^# Orca Bots demo 项目" "$DIR/README.md" 2>/dev/null; then
      note "demo 项目已存在，跳过生成：${DIR}"
    else
      die "目录已存在且非空：${DIR_ARG}（请换一个新目录或空目录；demo 不会覆盖已有文件）"
    fi
  else
    DIR=""
  fi
fi

if [ -z "$DIR" ]; then
  mkdir -p "$DIR_ARG" || die "无法创建目录：${DIR_ARG}"
  DIR="$(cd "$DIR_ARG" && pwd -P)" || die "无法进入目录：${DIR_ARG}"

  mkdir -p "$DIR/.scratch/demo/issues" "$DIR/docs/agents" "$DIR/scripts" || die "无法创建目录结构：${DIR}"

  cat > "$DIR/README.md" <<'EOF'
# Orca Bots demo 项目

这是由 `orca-dev-bots/scripts/create-demo-project.sh` 生成的本地 demo 仓库，用于验证票状态机与 `ticket.sh --local` 后端。它不依赖 GitLab / GitHub，也不会创建真实 MR。

## 内容

- `.scratch/demo/issues/01-demo-ticket.md`：`ready-for-agent` 示例票（先做）
- `.scratch/demo/issues/02-demo-ticket.md`：`ready-for-agent` 示例票，`Blocked by: 01`
- `docs/agents/handoff.md`：交接 SOP / 票契约（来自 orca-dev-bots）
- `scripts/ticket.sh`、`scripts/predicates.sh`：本地票操作脚本与状态机单一源
- `origin` 指向本机仓库自身（`receive.denyCurrentBranch=ignore`），`ticket.sh status` 的提交可以本地 push
- 两张示例票的 `**MR:**` 预填 `n/a`（本地 demo 没有托管 MR）：`review-gate.sh` 据此按本地 demo 严格放行（`result=ok reason=local-no-mr`），merge-butler 走本地闭环；不要改成真实 MR 链接

## 本地闭环（在本仓库根目录执行）

```bash
cd <demo 目录>

./scripts/ticket.sh next --local .scratch/demo/issues
./scripts/ticket.sh claim 1 --local .scratch/demo/issues
./scripts/ticket.sh status 1 in-review --local .scratch/demo/issues
./scripts/ticket.sh status 1 review-approved --local .scratch/demo/issues
./scripts/ticket.sh status 1 ready-to-merge --local .scratch/demo/issues

# 模拟验收：把 01 的验收框勾上，再带证据 close（真实流程由 QA 执行并勾选）
sed -i '' 's/^- \[ \]/- [x]/' .scratch/demo/issues/01-demo-ticket.md
./scripts/ticket.sh close 1 --local .scratch/demo/issues --body "本地 demo 闭环：验收通过"

# 可选：把 close 的改动提交并同步到本地 origin
git add -A && git commit -m "demo: close 01" && git push origin main

# 01 完成后，02 解除阻塞
./scripts/ticket.sh next --local .scratch/demo/issues
```

`ticket.sh` 只看当前工作目录所在的 git 仓库，所以请在本仓库根目录执行；不要从 `orca-dev-bots` 根目录直接调用本仓库的脚本。
EOF

  cat > "$DIR/.gitignore" <<'EOF'
.DS_Store
*.swp
EOF

  cat > "$DIR/.scratch/demo/issues/01-demo-ticket.md" <<'EOF'
# 01: 为 demo 项目加一个 greeting 脚本

**What to build:** 新增一个最小的 greeting 命令：默认输出 `hello from orca demo`，带 `--formal` 时输出 `good day from orca demo`，遇到未知参数以非零退出码结束。

**Blocked by:** None (can start immediately)

**Surface:** backend

**Design:** n/a

**模块:** scripts/greet.sh

**测试 seam:** 运行 `scripts/greet.sh` 与 `scripts/greet.sh --formal` 的 stdout 与退出码

> 🔵
**Status:** ready-for-agent

**MR:** n/a

- [ ] 默认输出 `hello from orca demo`
- [ ] `--formal` 输出 `good day from orca demo`
- [ ] 未知参数返回非零退出码
EOF

  cat > "$DIR/.scratch/demo/issues/02-demo-ticket.md" <<'EOF'
# 02: 给 greeting 脚本加 --version

**What to build:** 在 01 的 greeting 命令上增加 `--version`，输出一行版本号（`greet 0.1.0`）并以 0 退出。

**Blocked by:** 01

**Surface:** backend

**Design:** n/a

**模块:** scripts/greet.sh

**测试 seam:** `scripts/greet.sh --version` 的 stdout 与退出码

> 🔵
**Status:** ready-for-agent

**MR:** n/a

- [ ] `--version` 输出 `greet 0.1.0`
- [ ] `--version` 退出码为 0
- [ ] 不影响 01 的默认输出与 `--formal`
EOF

  cp "$HANDOFF_SRC" "$DIR/docs/agents/handoff.md" || die "复制 handoff.md 失败"
  cp "$TICKET_SRC" "$DIR/scripts/ticket.sh" || die "复制 ticket.sh 失败"
  cp "$PREDICATES_SRC" "$DIR/scripts/predicates.sh" || die "复制 predicates.sh 失败"
  chmod +x "$DIR/scripts/ticket.sh" "$DIR/scripts/predicates.sh" || die "设置脚本可执行位失败"

  git -C "$DIR" init -q || die "git init 失败：${DIR}"
  git -C "$DIR" symbolic-ref HEAD refs/heads/main || die "设置默认分支 main 失败"

  # 干净环境可能没有 git 身份；只在缺失时给 demo 仓库补 local 身份（不覆盖用户已有配置）
  if [ -z "$(git -C "$DIR" config --get user.name 2>/dev/null || true)" ]; then
    git -C "$DIR" config user.name 'Orca Demo'
  fi
  if [ -z "$(git -C "$DIR" config --get user.email 2>/dev/null || true)" ]; then
    git -C "$DIR" config user.email 'orca-demo@example.invalid'
  fi

  git -C "$DIR" add -A || die "git add 失败：${DIR}"
  if ! git -C "$DIR" commit -qm 'init demo project' 2>/dev/null; then
    git -C "$DIR" -c commit.gpgsign=false commit -qm 'init demo project' || die "git commit 失败：${DIR}（检查 git 身份/签名配置）"
  fi

  # origin 指向自身：本地状态提交可 push，无需远端仓库；origin/main 供 register-project 校验
  git -C "$DIR" config receive.denyCurrentBranch ignore || die "设置 demo origin 失败"
  git -C "$DIR" remote add origin "$DIR" || die "添加 origin 失败"
  git -C "$DIR" push -q -u origin main || die "初始化 demo origin/main 失败"
  git -C "$DIR" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main || true

  ok "已生成 demo 项目：${DIR}"
else
  ok "demo 项目已存在：${DIR}"
fi

cat <<EOF
下一步（在 orca-dev-bots 仓库根目录执行）：
  ./scripts/init-project.sh demo $(sh_quote "$DIR") --watcher none

或直接验证本地票状态机（在 demo 仓库根目录执行）：
  cd $(sh_quote "$DIR")
  ./scripts/ticket.sh next --local .scratch/demo/issues
  ./scripts/ticket.sh claim 1 --local .scratch/demo/issues
  ./scripts/ticket.sh status 1 in-review --local .scratch/demo/issues
EOF
