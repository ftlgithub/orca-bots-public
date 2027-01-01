# 0002 合并后回流通知：单点评估器 + 两处薄触发，只通知不执行

| 项 | 值 |
|---|---|
| 状态 | Proposed（2027-01-01） |
| 日期 | 2027-01-01（公开仓移植日期） |
| 适用范围 | 公开仓 `orca-dev-bots` 的 `scripts/post-merge-followup.sh`（新模块）、`merge-butler/scripts/merge-once.sh`、`scripts/ticket-watch.sh`、`handoff.md`（票面契约 2.7→2.8）及新持久化账本 `~/.orca/runtime/<项目>/post-merge-followup.tsv` |

## 背景

票据/PR 生命周期到 `done` 就结束，没有一条边回到「正在等这个结果的人」。典型场景：改动部署面（运行时脚本 / 共享规则 / Bot 定义）的 MR 合入后，无人叫 dev-butler 做 `sync-runtime` 部署与隔离验证；dev-butler 的 Waiting item 在对应 MR 合入后无人叫醒收口。根因：item 的 Waiting 只是自由文本，等待条件不可执行；「合入 / 票 done」事件没有消费者去评估「谁在等这个结果」。因此做一期「通知、不替 dev 执行」的最小闭环。

## 决策

### 1. 单一评估器 + 两处薄触发

新增 `post-merge-followup.sh`，以 `evaluate`（只读）/ `notify` / `retry-pending` 三个子命令为接口，是评估（判据 A/B/C）、去重账本读写、handoff 发送、pending 重试的**唯一实现处**。两个调用方 `merge-once.sh`（CLOSE 成功后的主触发）与 `ticket-watch.sh`（票变 `done` 的兜底）只调用 `notify`，不直接发 handoff、不各自记去重状态、不各自维护部署面清单。两个调用方 = 真 seam，单点记账是「同一事件只发一次」成立的前提。

### 2. 只通知，不执行

评估器命中后只向 dev-butler Home 发一条 handoff（带判据、证据、要执行的命令与回读证据要求），**不替 dev 执行**部署 / 刷新 / 收口。执行与回读证据归 dev-butler。合并结果不因回流失败而失败：merge-once 的回流出错只记 WARN / 输出行，退出码保持成功。

### 3. 判据口径（三条，任一命中才通知，普通 PR 不打扰）

- **A · 部署面变更**：本次合入改动文件命中部署面清单。清单**单一来源派生**——从 `sync-runtime.sh` 的 `RUNTIME_TOOLS`（解析变量，不硬编码）与 `sync-project.sh` 分发/刷新所用源派生，不在评估器维护第二份手抄清单。`sync-runtime --check` 的存量漂移**不作独立触发**，只在通知时作证据/待办附上。
- **B · 票面要求合入后动作**：显式 `**Post-merge:**` 标记，或兜底关键词命中票面验收段 / 头部验收清单 / `Done means:` 行。**白名单扫描**，不扫 `## Outcome` / `## QA Evidence` / `## Worker Report` / `## 交接` / `## Review Digest` 等事后段；否定语境（「不需要先 sync-runtime」）不算。
- **C · dev 的 open Waiting item 在等本票/MR**：按 link / wait note / 标题里的 `project + 票号/MR iid` 启发式匹配。**「没查到」不当「没有」**：`orca bot item list` 读取失败且 A/B 未命中时按 `eval-error` 留 `pending` 重试，不判 noop。

### 4. 去重单点 + pending 由 ticket-watch 驱动

去重键 `<project-slug>|<票号>|<mr-token>`（MR 已知用 `<repo>#<iid>`，未知用 `commit:<sha>`），账本 `state ∈ sending|sent|pending`。merge-butler 侧只发 `notify`、失败留 `pending`，**不做退避重试**；pending 重试的唯一驱动者是 ticket-watch 常驻 `pass()` 每轮调 `retry-pending`（重试时重新完整评估），也可由人手工跑。`sent` 永不重发；`pending` 重评后不再命中则置 `sent`（`resolved-on-retry`）不发。

## 被否方案

| 方案 | 否掉的原因 |
|---|---|
| 纯 dev 定时扫描自愈作为主路径 | 兜底延迟高、且把「谁在等」的判断压在每次扫描上；只留作 ticket-watch 兜底之外不采纳 |
| 声明式等待条件 `wait --on` + radar 映射改造（本期就做） | item schema / CLI / 调度器改动面大，与「最小闭环」冲突；留作后续演进 |
| 自动执行部署 / 刷新 / 收口 | 越权到 dev 的职责，且执行失败会拖累合并结果；只通知 |
| 两个调用方各自记去重状态 | 双账本竞态，无法保证「同一事件只发一次」 |
| 在评估器里手抄一份部署面清单 | 与 ADR 0001 的「单一来源」原则冲突，`sync-runtime` 新增工具会漏 |
| `sync-runtime --check` 有漂移即触发 | 存量漂移与「本次合入是否改部署面」无关，误触发普通 PR |

## 后果

- **新持久化状态**：`~/.orca/runtime/<项目>/post-merge-followup.tsv`（与 effective/notify 同级），格式被两个调用方依赖，改格式需两处同步 + 迁移存量账本。
- **跨 Bot 通知协议**：`orca orchestration send --to bot:dev-butler --type handoff`（C 命中附 `--item`）。ticket-watch 进程已清空 `ORCA_*` 会话环境，发送者身份必须显式给出；默认回落 `--from bot:ticket-watch`，是本期唯一的外部集成风险（见风险）。
- **公共契约升级**：`handoff.md` §2 加可选 `**Post-merge:**` 字段，版本 2.7→2.8，需同步到各已登记项目的 `docs/agents/handoff.md`。
- **`handoff.md` 是判据 B 的隐式输入**：票面结构一旦漂移（如新增段名），B 的白名单扫描可能漏扫——靠夹具测试锁住模板形态。

## 风险

- **watcher 无会话环境的发送身份**：`orca orchestration send --from` 的确切形态需真实 `orca` 实测；不成立则降级为 pending，由下一次 `retry-pending` / merge-butler 补发。建议落地时做真实 orca 冒烟，而非只靠桩测试。
- **判据 C 是启发式**：只认结构化 link 与带项目/票标识的文本；裸票号不唯一、跨 feature 会误匹配，故不认。漏报的缓解是鼓励 dev 用 `orca bot item link` 建结构化 link。
- **判据 A 的文件口径**：merge-butler 必须用合并点第一父 diff（`git diff --name-only "$msha"^1 "$msha"`），复用「票面取 main 版」的 `prev_sha` 会在 merge 间隙他人 PR 先合入时污染 A。
