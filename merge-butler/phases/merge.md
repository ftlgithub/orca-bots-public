# 阶段 4 · MERGE

> 正常路径由 `scripts/merge-once.sh <iid> <repo>` 代跑（含本阶段与后续核对）；`--dry-run` 只解析代码仓、不打合并请求。本文件是失败处理与手动执行的依据。
>
> **本地 demo 闭环不 push MR**：票面 `**MR:**` 为 `n/a` / `local` 且 `origin` 是本机路径时，不执行下面的 MR merge / push，按 `phases/scan.md` 第 4 步在默认分支复核 + 本地复测后 `ticket.sh close --local`（本地闭环不 push MR，只提交推送本地默认分支）。


```bash
# GitLab
# glab 只用 ~/Library/Application Support/glab-cli 里的自建 host 配置
export GLAB_CONFIG_DIR="${GLAB_CONFIG_DIR:-$HOME/Library/Application Support/glab-cli}"
glab mr merge "$IID" --remove-source-branch --auto-merge=false --yes

# GitHub（gh 未登录也行：token 从 git credential 现取）
export GH_TOKEN="${GH_TOKEN:-$(printf 'protocol=https\nhost=github.com\n\n' | git credential fill | sed -n 's/^password=//p')}"
gh pr merge "$IID" -R <owner>/<repo> --merge      # 仓只允许 squash/rebase 时换 --squash / --rebase 并记一笔
```

> 不 export 会报 `none of the git remotes ... point to a known GitLab host`——那份 `~/.config-v2` 只有 gitlab.com。

GitHub 侧三条注意：
- **不要带 `--delete-branch`**。合并已成功但本地分支删不掉时命令会非 0 退出，容易被误判成合并失败。源分支等合并确认后用 `gh api -X DELETE repos/<owner>/<repo>/git/refs/heads/<branch>` 单独删，失败只记 warning。
- **跨仓 PR 不删源分支**：`head.repo.full_name != base.repo.full_name` 时 head 在别人仓里（如 `orca-bots#1` 的 `ca17fc2`），删分支会命中错仓或报 404。
- **跨仓票（票仓与代码仓不同）按 `**MR:**` 链接实际所在的仓合并**（口径见 `phases/scan.md` 第 3 条；owner 2026-12-14 裁定 A）。票仓只负责 `.scratch` 与票面状态；门禁、MR head 复测、合并请求、合并后 main 复测、worktree 清理与分支删除都在代码仓。代码仓由注册表 `remote` 列反查 `path`，查不到就停（`unregistered-remote`），不猜路径、不改票。
  - 门禁要读票面的验收框，所以 `merge-once` 会把票仓作为第三个参数透传给 `merge-gate.sh <iid> <代码仓> <票仓>`；判定项不变。
  - 票面归一（分支票面取 main 版）只在同仓成立。跨仓时代码仓没有票面可归一，脚本打 `SCRATCH SKIP cross-repo` 跳过，不是失败。
  - 复测命令取注册表代码仓那行的 `test_cmd`；没有能跑的测试就写进报告（「代码仓无测试入口，按 QA 证据合并」），不要假装复测过。
- 合并方式优先真 merge commit；仓里只开了 squash/rebase 时脚本会 warn 改用它们，报告里照抄这个 warning。

- **失败先看 stderr，不要连着重试。** 合并命令报错先读错误原文：环境类（`GLAB_CONFIG_DIR` / host / auth）按报错修一次再跑；真失败就停，留 MR 原状，按 REPORT 的失败映射表处理。同一条 `glab mr merge`（或 `gh pr merge`）连跑多次只会烧 token，不会改变结果。
- 不 squash、不 rebase，除非项目 `docs/agents/handoff.md` 明确要求。
- 合并后核对：
  ```bash
  git -C "$REPO" pull --ff-only
  git -C "$REPO" log -1 --oneline
  ```
- 再读一次 MR，确认 `state == merged`。没成功就停，不猜、不重复 merge。
- **票面取 main 版（策略 2026-12-12，owner 批准可代改分支）**：PR 分支原则上不带 `.scratch/<slug>/issues/*.md`、`spec.md`。旧分支带了票面 diff 时，`merge-once` 在**门禁之前**先把这些文件换成 main 版，推一个 `chore(scratch): 票面取 main 版…` 提交到 PR 分支（普通提交，非 force），输出 `SCRATCH NORMALIZE n ...`、`did=` 里带 `scratch-normalize`，然后再过门禁。所以票面冲突在合并前就消失了，不退回 Dev。
  - 跨仓 PR（`head.repo != base.repo`）推不上去：只 warn，走合并后的兜底 `SCRATCH STRIP n`（把票面还原成合并前 main 的内容再推 main）。
  - 推送被拒（分支正在动）→ `MERGE-FAIL scan: 票面归一提交推送被拒`，不合并。
  - `.scratch/*/fixtures/**` 是测试数据，**一律不动**。
