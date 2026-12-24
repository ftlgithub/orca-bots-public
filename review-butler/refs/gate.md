# 合并门禁（写进仓库策略）

一个 MR 可以合并，必须同时满足：

- [ ] CI 绿（无 pipeline 时由 merge-butler 在 head SHA 复测）
- [ ] Review Bot 无 Blocker（或 Blocker 已解决并复评）
- [ ] 无未解决的 review conversation（review 置 `review-approved` 前由 `review-gate.sh` 预闸检查；有未 resolve 须先 resolve 或改 `changes-requested`）
- [ ] PR diff 不含**票面文件**（`git diff --name-only origin/main...HEAD | grep -E '^\.scratch/[^/]+/(issues/.+\.md|spec\.md)$'` 应无输出）；`.scratch` 下的 fixtures / 架构稿 / 原型页是合法内容，不拦。旧分支带入票面改动时只记录（`scratch-ticket`）并取 main 版，不因此退回 Dev；同仓 PR 的票面冲突由 merge-butler 归一（`SCRATCH NORMALIZE` / `chore(scratch):` 普通提交）后合并，review 不标「等 owner」；仅跨仓 PR 或推送被拒时点名等人

> Review Bot 的 APPROVE 是**建议**；最终 merge 由 merge-butler 按门禁执行，人保留 `hold` 叫停权。
