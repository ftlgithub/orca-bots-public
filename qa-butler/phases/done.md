# 阶段 6 · DONE（收口）

> 进入 DONE 后先读本文件与 `refs/release-gate.md`，再按步骤执行。

- 结论发到 MR / 票。
- **改票状态**（这是交给下游的信号）：
  - PASS / PASS_WITH_RISK → 勾掉票里所有 `- [ ]` 验收框，`Status: ready-to-merge`，交给 merge-butler。
  - FAIL → `Status: changes-requested`，交回 Dev 修。
  - 验收标准不可测 → `needs-spec-rework`；需人决策 → `needs-decision`。
- 在票里**固定**追加 `## QA Evidence` 段（持久化，不只留在 MR 评论）。**标题必须逐字是 `## QA Evidence`**；不要写成 `## 验收`、`## 验收记录`、`### QA Evidence` 等别名——merge-butler 的门禁按这个标题检查，换标题等于没有证据。
- 段内固定包含：
  - 一行元信息：`- run <n> · head <sha> · <日期时间>`
  - `**结论：** PASS | PASS_WITH_RISK | FAIL | BLOCKED`
  - `**范围：** smoke | full`（T0 必须写 `smoke`，并附 head SHA）
  - 验收矩阵：`| # | 验收标准 | 结果 | 证据 |`（每条验收一行）
  - 证据：截图 / 录屏 / HAR / 日志的路径或链接；本地原始证据固定落盘 `~/.orca/qa-evidence/<slug>/<ticket-id>/run-<n>/`（机器本地、不入库），票面写**绝对路径**；禁止 `/tmp`、`/private/var/folders`；视觉类是「人工清单 + 截图」
  - `**遗留风险：**`（没有就写「无」）
- 长跑租约可能已过期：身份由首个动作（`ticket-brief.sh` / `round` / `claim --adopt`）自动记入，过期不影响本人取 `round`、写票、放锁，**不需要先 `renew`**（`renew --round <R> <bot> <项目>` 仅可选自检/续 heartbeat）；收尾 `release <bot> <项目> --round <R>`。
- 改状态（只在默认分支的共享 checkout 上，不要动 `**Status:**` 行、不要在测试 worktree 里改票）：先取本轮轮次 id `ROUND="$("$HOME/.orca/bin/scan-claim.sh" round qa "<项目绝对路径>")"`（取不到就停，本轮已被回收，让下一轮接手）；勾验收框、写 `## QA Evidence`、覆盖 `## 交接`（阶段 qa → merge；**不得删除或改写 `## Worker Report`**，其中只保留可选 `tests:` 摘要 + `tdd:` / `design-delta:` 核心字段），然后用端口写状态：`scripts/ticket.sh status <id> --node qa --port pass --round "$ROUND" --note "QA PASS" --local .scratch/<slug>/issues`；FAIL → `--port fail`，不可测 → `--port spec`，要人拍板 → `needs-decision` 仍用旧裸状态形式（`scripts/ticket.sh status <id> needs-decision --local .scratch/<slug>/issues`）。脚本校验分支、轮次与转移并自动 commit+push。
- 提交前自检：`grep -n '^## QA Evidence$' <票>` 必须命中一次；不命中就改标题，不要继续。
- **MR 无未 resolve thread（merge 门禁硬条件）**：置 `ready-to-merge` 前回读 MR discussions 确认 `unresolved=0`；QA 自己的验收说明帖若通过 `orca bot reply` 发在 GitLab MR 会生成可 resolve 的 DiscussionNote，必须 resolve 或改用普通 note（`glab mr note`）。`scripts/ticket.sh status --node qa --port pass` 已用 `review-gate.sh` 强制前置校验：有未 resolve 或查询失败会拒绝写票。
- **释放扫描锁**（每张票收尾都做，不是整轮只做一次）：
  ```bash
  ROUND="$("$HOME/.orca/bin/scan-claim.sh" round qa "<项目绝对路径>")"
  "$HOME/.orca/bin/scan-claim.sh" release qa "<项目绝对路径>" --round "$ROUND"
  ```
  锁由 automation 的 precheck 抢下，防同一张票被并行的 session 重复验收（两个 QA 同时起服务、跑测试会互相踩）。不放也能靠 12 分钟 TTL 回收，但这张票会白等一轮。
- 还要验下一张就立刻重新抢锁；抢不到就收工，把机会让给下一班：
  ```bash
  "$HOME/.orca/bin/scan-claim.sh" claim qa review-approved "<项目绝对路径>" || exit 0
  ```
  本 session 最多验 2 张；满了就 release 完直接结束。
- 通知 Dev（可选提醒）：
  ```bash
  orca orchestration send --to bot:dev-butler --type question \
    --text "MR !501 验收 FAIL，P0：重试 7 次，票已置 changes-requested"
  ```
- 不自己修产品、不自己 merge、不自己批准发布。
