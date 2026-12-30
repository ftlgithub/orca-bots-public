# 阶段 5 · DONE（收口）

> 进入 DONE 后先读本文件，再按步骤执行。

- 在 MR 上留下结论。
- **改票状态**（这是交给下游的信号）：
  - 无 Blocker → 票 `Status: review-approved`，交给 QA。
  - 有 Blocker → 票 `Status: changes-requested`，交回 Dev 返工。
  - 票不可测 → `needs-spec-rework`；需人决策 → `needs-decision`。
- **approve 前预闸（item 88）**：给自己开的未 resolve review thread 先处理/回复并 resolve（说明类也要 resolve），再置 `review-approved`；否则会被预闸拦下。预闸可由 `review-gate.sh` 只读预检（`bash "$HOME/.orca/bin/review-gate.sh" --ticket <票文件> --repo "<项目绝对路径>"`：0 unresolved → rc=0 放行；有未 resolve → rc=1 列出 thread id/路径/摘要；查询失败/无凭据 → rc=3 明确错误码，不静默放行也不假装有线程）。`ticket.sh status --node review --port pass` 写状态前已强制调用同一预闸：有未 resolve 或查询失败都会拒绝置 `review-approved`，此时先 resolve 后重试，或改 `--port fail` → `changes-requested`。
- 改状态（只在默认分支的共享 checkout 上，不要在 MR 分支上改票）：
  1. 取本轮轮次 id（precheck claim 写的快照；取不到就停，本轮已被回收，让下一轮接手）：
     `ROUND="$("$HOME/.orca/bin/scan-claim.sh" round review "<项目绝对路径>")"`
  2. 在票里写 `## Review Digest`（R2 ≤8 行 / R0·R1 ≤4 行，格式见 `phases/report.md`）、覆盖 `## 交接`（阶段 review → qa）、补 `- Review: R0|R1|R2`（中途升档写 `R1→R2（原因）`）与 `- QA: smoke|full`；**不要动 `**Status:**` 行，也不要删除或改写 `## Worker Report`**（收窄后的核心字段：可选 `tests:` 摘要 + `tdd:` + `design-delta:`，跨阶段留存）。
  3. 用端口写状态：`scripts/ticket.sh status <id> --node review --port pass --round "$ROUND" --note "MR !<iid> head <sha>" --local .scratch/<slug>/issues`
     - 有 Blocker → `--port fail`；不可测 → `--port spec`；要人拍板 → `needs-decision` 仍用旧裸状态形式（`scripts/ticket.sh status <id> needs-decision --local .scratch/<slug>/issues`）。
  脚本校验当前 checkout、轮次与状态转移、pull、只提交这张票并推送。看 diff 不要切共享 checkout，见 `phases/context.md`。
- 交接块必须含 `- Review: R0|R1|R2`（读法见 `agent-runbook.md` §5.2.1；升级写 `R1→R2（原因）`）与 `- QA: smoke` 或 `- QA: full`（定档见 `phases/report.md` 与 `handoff.md` §4.7）；状态仍是 `review-approved`，不新增状态。
- **释放扫描锁**（每张票收尾都做，不是整轮只做一次）：
  ```bash
  ROUND="$("$HOME/.orca/bin/scan-claim.sh" round review "<项目绝对路径>")"
  "$HOME/.orca/bin/scan-claim.sh" release review "<项目绝对路径>" --round "$ROUND"
  ```
  锁由 automation 的 precheck 抢下，防同一张票被并行的 session 重复评审。不放也能靠 12 分钟 TTL 回收，但这张票会白等一轮。
- 还要评下一张就立刻重新抢锁；抢不到就收工，把机会让给下一班：
  ```bash
  "$HOME/.orca/bin/scan-claim.sh" claim review in-review "<项目绝对路径>" || exit 0
  ```
  本 session 最多评 2 张；满了就 release 完直接结束。
- 通知 Dev（可选提醒）：
  ```bash
  orca orchestration send --to bot:dev-butler --type question \
    --text "MR !501 有 2 个 Blocker，票已置 changes-requested"
  ```
- 不自己修、不自己 merge。
- 增量 push 后重新评审时，先核对上一轮 Blocker 是否已解决，再评新改动。
