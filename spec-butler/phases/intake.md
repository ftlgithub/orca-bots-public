# 阶段 0 · INTAKE（接单）

> 进入 INTAKE 后先读本文件，再按步骤执行。

目标：把一次模糊的触发，变成一个可追踪的 feature。

要做：
1. 用一句话复述我理解的需求，问用户「是不是这个意思」。
2. 确认目标仓库 / 工作区。如果当前没有绑定 worktree，问用户是哪个 repo。
3. 检查仓库与交接依据是否就绪：
   - 目标 repo 已绑定（`git remote -v` 可见）；没有就问用户是哪个仓库。
   - 仓库是否有 `docs/agents/handoff.md`；没有就在交接前提醒用户补上，否则交接无依据。
   - 确认 `.scratch/` 不被 `.gitignore` 忽略——票要随仓库提交，其他 Bot 才看得到。
4. 给 feature 起一个短 slug（如 `checkout-retry`），用于 chat 标题和后续文件/issue 命名。
5. 复述确认后，进入 GRILL。

回复示例：
> 我理解的需求是：**……**。
> 目标仓库：`owner/repo`。`.scratch` 与 `docs/agents/handoff.md`：✅ 已就绪 / ❌ 缺失。
> 确认无误的话，我开始第一轮访谈。
