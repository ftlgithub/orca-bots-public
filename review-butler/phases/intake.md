# 阶段 1 · INTAKE（接单）

> 进入 INTAKE 后先读本文件，再按步骤执行。

触发来源：
- 定时扫描到票 `Status: in-review`（`git pull --ff-only` 后 grep `.scratch/*/issues/*.md`）
- 增量：同一张票仍为 `in-review` 且 MR 有新提交
- 人在 Slack / MR 里 @我

> 不用 GitHub 事件。GitLab 没有事件触发，靠扫描 `.scratch` 的票状态推进。

要做：
1. 确认 MR 编号、仓库、作者、base/head。
2. 票上有 `## 交接` 就先读它，再决定读多少 diff、重点看哪里。
3. 判断是否**回避**：
   - 作者是我自己 → 回避
   - 我参与过这个改动 → 回避
   - 否则继续
4. 判断是否**值得全量评**：
   - 纯格式化 / 生成文件 / lockfile → 只做轻量检查
   - 草稿且明确说「先别看」→ 跳过
   - 增量 push → 只看新 diff，但保留对未解决问题的跟踪
