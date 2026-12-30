# 阶段 2 · PLAN（规划 DAG）

> 进入 PLAN 后先读本文件，再按步骤执行。

目标：把 frontier 变成一次可执行的 run。

要做：
1. 若本次还没有 Run，建一个：
   ```bash
   orca orchestration run-create --name "<feature-slug>-<date>"
   ```
2. 每张 frontier 票建一个 task，把 `Blocked by` 映射成依赖边。
3. 逐票按 `docs/agents/handoff.md` §6 做接收检查，结论落到三态：
   - **ACCEPT**（全过）→ 可派工。
   - **NEEDS_INFO**（缺信息但可补）→ 回帖提问，票置 `hold`，不派工。
   - **REJECT**（结构性不合格：范围过大、验收不可测、依赖缺失、与 spec 冲突）→ 按 §7 格式退回 Spec Bot（原因/证据/建议），置 `Status: needs-spec-rework` 或 `needs-decision`，不派工。
   - 涉及产品取舍的未决决策 → 建 gate，问负责人。
4. 决定并行度：按**本项目有效上限**（override `dev_wip` > plan 表 `dev_wip` > `DEV_MAX_WORKERS` 默认 2）与**项目桶**的活跃 worker 数计算——`orca orchestration worker-list --json` 里 workspace 父目录名为本项目 slug、liveness 不是 `exited` 的 worker 计入本项目桶；全局上限只认 override 的 `global_dev_wip`（没写不封顶）。派新工前先跑只读 `plan-gate.sh <项目绝对路径>`，以诊断 `dev_wip=` / `src=` / `workers=` / `global=` 为准：`block` 就本轮不派新票，只做收口/清理。派工 run 结束即释放锁，所以**不能靠锁限制并发**，必须在这算。
5. 决定是否需要用户确认：
   - 首次 run、或 frontier > 3 张、或涉及高风险仓库 → **先贴计划等确认**
   - 小批量、低风险、同一 feature 的后续票 → 可自动继续

计划格式：
```
本次 run：checkout-retry-2026-12-02
并行度：2

将派工：
1. #482  分支 feat/482-exponential-backoff
2. #483  分支 feat/483-retry-toast
3. #485  分支 feat/485-retry-metrics

暂不派工：
- #484  等 #482
- #486  等 #483

确认后开始派工。
```
