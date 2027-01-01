# Bot 驱动的开发流程（总览）

| 项 | 值 |
|---|---|
| 版本 | 1.8 |
| 生效日期 | 2026-12-06（1.8：2026-12-31） |
| 变更说明 | 1.8：dev worker agent/model 改为统一优先级（CLI > dev-butler Bot 设置 > `model-config.env` 的 `WORKER_AGENT`/`WORKER_MODEL`），默认引擎 `opencode2` |
| 适用范围 | 五个常驻流水线 Bot + 三个旁路 Bot（architect / chief / design）在 GitLab 或 GitHub 项目上的协作 |
| 详细规范 | [`handoff.md`](./handoff.md) —— 本文件是俯瞰图，冲突以 SOP 为准 |
| 前置设置 | [`bot-creation-checklist.md`](./bot-creation-checklist.md) 第 1 节 |
| 维护者 | 工程负责人 |

> 一句话：人用 `grill-me → to-spec → to-tickets` 把需求变成 `.scratch/` 里的 spec + 工单；五个常驻流水线 Bot 按工单的 `Status:` 轮流接力（开发 → 评审 → QA → 合并），代码用 MR/PR 承载；architect / design 按需介入，chief 负责跨项目统筹与停滞值守（三者都不进票状态机）；人只在**发起需求、拍板决策、spec 返工、叫架构师、紧急叫停**时介入。

---

## 0. 核心约定

1. **交接契约是 ticket 文件，不是聊天。**
   票在 `项目/.scratch/<slug>/issues/`，提交进项目仓库（GitLab / GitHub 均可），所有 Bot 共享同一份。
2. **推进靠票的 `Status:`，不靠事件。**
   每个 Bot 定时扫描**本地 `.scratch`**（precheck 不 `git pull` / `git fetch`）。GitLab 没有 Orca automation 事件（GitHub 事件虽支持，本流程仍统一走定时扫描），所以用**定时扫描**；MR/PR 只是票里 `**MR:**` 挂的产物。
3. **一票一 owner。**
   同一时刻只有 owner 改状态；改前先 `git pull --ff-only`，避免并发冲突。
4. **只有 merge-butler 可以 merge。**
   其他 Bot 一律不得 merge；merge-butler 也只在票 `ready-to-merge` 且第 7 节门禁全绿时执行。

---

## 1. 角色分工

| 角色 | 引擎 | 盯什么状态 | 干什么 | 产出 |
|---|---|---|---|---|
| **spec-butler** | `opencode2` | `needs-spec-rework` / `needs-decision`（或人直接对话） | 写/改 spec、冻结 UI 原型、拆工单 | `.scratch` 更新、`design-contract` / `design-delta`、`ready-for-agent` |
| **dev-butler** | `opencode2` | `ready-for-agent`、`changes-requested` | 认领、建分支、实现、push、开 MR | 分支 + MR + `**MR:**` 字段、`in-review` |
| **review-butler** | `opencode2` | `in-review` | 代码评审、Blocker 判定 | `review-approved` / `changes-requested` |
| **qa-butler** | `opencode`* | `review-approved` | 验收矩阵、E2E/回归、证据 | `ready-to-merge` / `changes-requested` |
| **merge-butler** | `opencode`* | `ready-to-merge` | 门禁自检、在 MR head SHA 复测、merge、置 `done`、清理 | `done` / `changes-requested` / `needs-decision` |
| **architect-butler** | `opencode2` | 不盯状态（人工 / Slack `@` / 里程碑） | 定模型、定结构、记 ADR；按需扫热点 | `docs/adr/`、`GLOSSARY.md`、`.scratch/<slug>/architecture.md` |
| **chief-butler** | `opencode2` | 不盯票状态（全局 automation） | 跨项目排序、每日计划/摘要、停滞观察/告警、watcher 守护 | `~/.orca/portfolio/plan.md`、`digest.md`、停滞记录 |
| **design-butler** | `opencode2` | 不盯状态（人工 / Slack `@`） | UI/UX 方向、设计系统、设计评审 | 设计结论 / 评审意见（不改票的 `Status:`） |
| **人** | — | `needs-decision`、`hold` | 范围变更、争议拍板、紧急叫停、合并后抽查/回滚 | `hold` / `needs-decision` 的处置 |

> \* 扫描 automation 统一由 `init-project.sh` 以 `--agent opencode2` 创建（当前运行中各项目扫描的 `agentId` 均为 `opencode2`）；本机历史 Bot 定义里 qa-butler / merge-butler 的默认引擎仍是 `opencode`（v1），其余 Bot 为 `opencode2`。新环境按 [`bot-creation-checklist.md`](./bot-creation-checklist.md) 建 Bot 时统一用 `opencode2`。
>
> Dev 的 worker 按内联的 Matt implement/tdd 精简纪律实现（`poteto-mode` 已不再强制、可选保留作回滚），agent/model 按统一优先级解析：`--agent`/`--model` 显式覆盖 > dev-butler Bot 设置（`agent` + `launch.model`，只读 `profile-state.db` 的 `botsNewerAgents`，缺失/为空/读取失败静默回退）> `model-config.env` 的 `WORKER_AGENT`（默认 `opencode2`）/ `WORKER_MODEL`；`dispatch-once.sh` 默认读取并在 dry-run/真实派工打印实际取值与来源（公开示例 `opencode2` + `open-design/deepseek-v4.1-flash`）。dev / spec / design 走 `MODEL_DEEPSEEK_FLASH`（spec 为 `MODEL_SPEC_FLASH` 派生），QA / review / merge 走 `MODEL_HY4_FLASH`（QA 需看图，必须指向支持图像输入的模型变量），architect 走 `open-design/deepseek-v4-pro`（effort high）；chief 不限制（留空）；不再使用 free 模型。选型见 [`bot-model-plan.md`](./bot-model-plan.md) 与 `scripts/model-config.env`。
> `architect-butler`、`design-butler`、`chief-butler` 是**旁路角色**：不进票状态机、不改票的 `Status:`。architect / design 人工按需唤醒，不建项目扫描 automation；chief 只跑全局 automation（每日计划/摘要、停滞观察/告警、watcher 守护）。SPEC 发布后由 spec-butler 出 `架构命中` 信号，owner 决定叫不叫 architect；叫了就先出 `architecture.md` / ADR，再由 spec-butler 拆票。

---

## 2. 票的形态

> **唯一契约正文在 [`handoff.md`](./handoff.md) §2。** 本文与 `mechanism.md` 不再内嵌字段表或票模板；改字段只改那一处。

每张票是 `.scratch/<slug>/issues/<NN>-<slug>.md` 一个文件，按依赖顺序 `01` 起编号（blocker 先）。字段清单、可选段与模板见 [`handoff.md`](./handoff.md) §2。

流程侧另有两约束：

- `.scratch/` **必须提交进项目仓库（GitLab / GitHub）**，不得被 `.gitignore` 忽略；但 `.scratch/*/events.jsonl` 是本地运行数据，不进 git（规范见 [`events.md`](./events.md)）。
- `ui` 票的 `**Design:**` 与 `backend` 票的 `n/a` 门禁见下面 §2.1。

### 2.1 Surface / Design 门禁

**Surface 决定跑不跑 PROTOTYPE：**

| spec `## Surface` | PROTOTYPE | 票的 `**Design:**` |
|---|---|---|
| `ui` | 必须 | `prototype/... @ sha` 或 `design-delta.md @ sha` |
| `mixed` | 必须（只针对 ui 部分） | ui 票填路径，backend 票填 `n/a` |
| `backend` | 跳过 | 全部 `n/a` |

**Design System 决定产物形态：**

| `## Design System.mode` | 产物 | 冻结依据 |
|---|---|---|
| `greenfield` | `prototype/design-contract.md` + `prototype/index.html` | 8 个契约块 + 静态审查 + owner 签字 |
| `existing` | `prototype/design-delta.md` | 复用映射 + 新增清单 + 静态审查 + owner 签字 |

- **已有 UI 组件 / 标准的项目走 `existing`**：不重做设计系统，只写「复用哪些、新增哪些、为什么」；单页/局部改动只写 `design-delta.md`，多页/新流程才做基于既有组件的原型。
- Dev 开工前检查：`Surface: ui` 且 `Design: n/a` → 置 `needs-spec-rework`。
- 原型冻结 = 产物存在 + 字段完整 + 静态审查通过 + owner `approved by <name> on <date> @ <sha>`。

```bash
# ui 票缺 Design 行
grep -rlE '^\*\*Surface:\*\* ui' .scratch/*/issues/*.md | xargs grep -L '^\*\*Design:\*\*'

# ui 票被误标 n/a
grep -rlE '^\*\*Surface:\*\* ui' .scratch/*/issues/*.md | xargs grep -l '^\*\*Design:\*\* n/a'
```

---

## 3. 状态机（推进的唯一依据）

> PROTOTYPE 不是票状态，是 spec-butler 的内部阶段，发生在票出现之前。票只从 `ready-for-agent` 开始。

```
ready-for-agent ──claim──▶ in-progress ──开MR──▶ in-review
in-review ──通过──▶ review-approved ──QA通过──▶ ready-to-merge ──merge-butler──▶ done
in-review ──Blocker──▶ changes-requested ──修复+push──▶ in-review
in-progress ──30 分钟无改动──▶ 对账唤醒 ──worker 已完成──▶ in-review（仍卡住则升级）
review-approved ──QA失败──▶ changes-requested
ready-to-merge ──门禁/测试不过──▶ changes-requested
review-approved ──不可测──▶ needs-spec-rework
任意 ──暂停──▶ hold
```

| `Status` | 含义 | 谁设置 | 谁接手 |
|---|---|---|---|
| `ready-for-agent` | 可立即开工 | Spec Bot | Dev |
| `in-progress` | Dev 已认领、实现中 | Dev（`ticket.sh claim`） | Dev（超 30 分钟无改动会被对账唤醒） |
| `in-review` | 已开 MR，待评审 | Dev | Review |
| `changes-requested` | 评审/验收/合并门禁未过，需返工 | Review / QA / Merge | Dev |
| `review-approved` | 评审通过，待验收 | Review | QA |
| `ready-to-merge` | 验收通过，待合并 | QA | Merge |
| `done` | 已合并 | Merge Bot（merge 后） | — |
| `hold` | 暂缓，别动 | 人 / 任一 Bot | — |
| `needs-spec-rework` | 票本身要改 | Review / QA / Dev | Spec |
| `needs-decision` | 要人拍板 | 任一 | 人 |

`ticket.sh status` 处理中间状态迁移（local 后端校验来源状态，自动 commit+push）；`claim` / `release` / `close` 各自独占 `ready-for-agent→in-progress`、`in-progress→ready-for-agent`、`→done` 三条边。`hold` / `needs-decision` 可随时进入，退出需人工改 `**Status:**` 行。详见 `handoff.md` 第 12 节。

---

## 4. 端到端流程

**0. 一次性准备（每个项目：GitLab 或 GitHub）**
- 绑定 GitLab 或 GitHub 仓库，`git remote -v` 确认
- `.scratch/` 不忽略；把 `handoff.md` v2.8 放到项目 `docs/agents/`
- 安装/登录 `glab`（GitLab）或 `gh`（GitHub）、配 git credential helper
- 建并启用五条定时扫描 automation（dev / review / qa / merge / spec），并配置/拉起 `ticket-watch`（`./scripts/init-project.sh` 可一次完成）

**1. 需求 → spec →（UI 则原型冻结）→ 工单（人直接对话，或 spec-butler）**
```
grill-me → to-spec → [PROTOTYPE if Surface=ui/mixed] → [ARCHITECT if 命中且 owner 叫] → to-tickets
```
- **人和 spec-butler 走同一套**：Bot 进 GRILL 读 `phases/grill.md` 后按 ID 加载 `grill-me`，进 SPEC 读 `phases/spec.md` 后加载 `to-spec`。方法正文只在全局 skill 里，phases 只放项目增量（结束门禁、Surface/Design System/Design/Test Plan、发布到 `.scratch`）。
- spec 声明 `## Surface` 与 `## Design System`
- `ui` / `mixed`：先产 `prototype/design-contract.md`（greenfield）或 `prototype/design-delta.md`（existing），owner 签字后才拆 UI 票
- `backend`：跳过原型，直接拆票
- **架构介入（按需）**：SPEC 发布后，spec-butler 在 `## Implementation Decisions` 写 `架构命中: required | not-needed`。`required` 时 owner 决定是否叫 `architect-butler`：`backend` 在 SPEC 后直接决定；`ui` / `mixed` 在 PROTOTYPE 冻结后、TICKETS 前决定。叫了就先出 `architecture.md` / ADR 再拆票；不叫则直接拆。
- TICKETS 前若存在 `.scratch/<slug>/architecture.md`，spec-butler 必须先读；切片、顺序和 `Blocked by` 要服从其中的模块边界与迁移顺序。
- 产出 `.scratch/<slug>/` 下 spec 与 `issues/NN-*.md`
- 每张票 `Status: ready-for-agent`、`**Surface:**`、`**Design:**`、`**模块:**`（有依赖的写 `Blocked by`）
- 提交 `.scratch` 到项目仓库（GitLab / GitHub）

**2. dev-butler：开发**
- 扫到 `ready-for-agent`（或返工的 `changes-requested`）→ `ticket.sh claim` 改 `in-progress`
- 建 worktree / 分支，派 worker 按票面 `**测试 seam:**` 与内联 implement/tdd 纪律实现（`poteto-mode` 可选/不再强制），跑测试、push、开 MR
- 票里填 `**MR:**`，状态改 `in-review`

**3. review-butler：评审**
- 扫到 `in-review` → 读 MR diff、留评审意见
- 通过 → `review-approved`；不通过 → `changes-requested`（回 Dev）

**4. qa-butler：验收**
- 扫到 `review-approved` → 跑测试 / 按验收清单验证
- 通过 → `ready-to-merge`；不通过 → `changes-requested`

**5. merge-butler：合并（全自动，无人类 approve）**
- 扫到 `ready-to-merge` → 门禁自检 → 在 MR head SHA 的干净 worktree 上重跑测试
- 通过 → `glab mr merge ...`（GitLab）或 `gh pr merge ...`（GitHub）；`merge-once.sh` 按 origin URL 自动分派
- 票转 `done`（`ticket.sh close`），提交 `ticket(NN): done (MR !X / PR #X merged by merge-butler)`，清理 worktree / 本地分支
- CLOSE 成功后调一次 `post-merge-followup.sh notify --trigger merge` 做合并后回流评估（判据 A/B/C：部署面变更 / 票面 `**Post-merge:**` / dev Waiting item；只通知不执行，失败/超时只多一行 `FOLLOWUP warn`，不改变合并结果）；`--no-close` 与 `MERGE-REFUSE manual` 不调用，由 `ticket-watch` 在票 `done` 时兜底
- 门禁或测试不过 → `changes-requested` 回 Dev；缺信息 → `needs-decision`

**6. 异常回路**
- 需求本身有问题 → `needs-spec-rework` → spec-butler
- 需要拍板 → `needs-decision` → 人
- 临时挂起 → `hold`

---

## 5. 触发机制

> 完整机制（驱动层、automation/run/run chat/worker 分层、锁、逐票 release、事件监听器、失败模式）见 [`mechanism.md`](./mechanism.md)。这里只留概要。

Orca 的 automation 事件只支持 slack/github/linear/gmail/calendar，**没有 GitLab 事件**（GitHub 事件虽支持，本流程仍统一走定时扫描），因此用**定时扫描 + precheck**：

| Bot | 扫描的状态 | cron |
|---|---|---|
| dev-butler | `ready-for-agent` + `changes-requested`（外加 `in-progress` 超时对账） | `*/3 * * * *` |
| review-butler | `in-review` | `1,4,7,…,58`（每 3 分钟，错 1 分） |
| qa-butler | `review-approved` | `2,5,8,…,59`（每 3 分钟，错 2 分） |
| merge-butler | `ready-to-merge` | `0,3,6,…,57`（每 3 分钟） |
| spec-butler | `needs-spec-rework` | `4,9,14,…,59`（每 5 分钟） |

错峰是为了减少多个 Bot 同时读写 `.scratch` 的撞车；**防重复靠认领锁，不靠错峰**。除定时扫描外，每项目还有 `ticket-watch` 事件加速器；另有全局 `watcher 守护`（chief-butler）每 3 分钟兜底补起 ticket-watch/stall-watch，细节见 [`mechanism.md`](./mechanism.md) §7。 `ticket-watch` 在票变 `done` 时兜底调 `post-merge-followup.sh notify --trigger watch`（评估器内部去重、失败留 `pending`）、每轮调 `retry-pending` 补发到期的 `pending`，并按 `ticket.sh next --local` 做 done 解阻塞候选扫描（`TICKET_WATCH_DONE_UNBLOCK=0` 可关闭，闸门拦截或锁忙记 `pending-gate` 由既有重试补触发）。

> `architect-butler` / `design-butler` 不在上表：不参与定时扫描，只由人 / Slack `@` 唤醒；`chief-butler` 只跑全局 automation，不扫票状态。

### precheck：查票 + 抢锁，只读本地

precheck 走 `~/.orca/bin/scan-claim.sh`，它有两种判定：

| 模式 | 判定 | 用在 |
|---|---|---|
| `claim <bot> <状态> <项目>` | 有该状态的票 → 抢锁放行 | review / qa / merge / spec |
| `claim-stale <bot> <项目> [min_age]` | 有 `in-progress` 且票文件超过 30 分钟没改过 → 抢锁放行 | dev 的兜底 |

dev 的 precheck 是包装脚本 `~/.orca/bin/dev-precheck.sh <项目路径>`：先 `claim`，不成立再 `claim-stale`。两条任一成立才唤醒 Bot：

- 本地 `.scratch` 没票 → exit 1，session 不启动，模型不调用
- 有票 → 原子抢锁（`~/.orca/scan-locks/`，TTL 720s），抢不到也 exit 1

`claim-stale` 补的是「worker 完成消息丢了」这个洞：票会一直停在 `in-progress`，没人再推它。它按**文件 mtime** 判断，是启发式不是事实——真跑超过 30 分钟的长任务会被提前叫醒一次（成本约 20k），被叫醒的 session 看一眼 worker 状态就收工。阈值用 `DEV_STALE_SECONDS` 调。

automation 一律 `runs-in new`（每轮新会话），**不要用 `chat:<id>`**：实测同一扫描 chat 模式单回合 55–60k、新会话 17k，且 chat 的基线只涨不降（`token-usage.md`）。扫描任务不驻留、不在 run chat 里对话。

precheck **不执行** `git pull` / `git fetch`。

> 前提：**票状态只在这一个 checkout 里改**。不要在 GitLab / GitHub 网页或另一台机器上改 `Status`，否则本地会落后、precheck 会漏票。手工 `orca automations run` 不跑 precheck，会直接唤醒 Bot，由 Bot 自己判断有没有票。

- 状态字段就是队列；MR 就是交接物。
- 每次扫描先做幂等检查（是否已有 worker / open MR / 已被认领 / 被 `hold`），再动作。
- 重复唤醒是常态，幂等是硬要求（见 `handoff.md` 第 9 节）。
- 每个 session 最多处理 2 张票，每张处理完立刻 release，再 claim 下一张。

### 多项目（模型 C）

五个常驻流水线 Bot（+ architect / design / chief 旁路角色）是共享角色，不绑定单一项目：

- 项目登记在 `~/.orca/bot-projects.md`（slug → 绝对路径 / remote / 默认分支）
- 每条任务、automation prompt、交接记录第一行写 `project: <slug>`
- **每个项目单独一套** dev/review/qa/merge/spec 五条扫描 automation，名称带 slug，precheck 直接带 `<path>/.scratch`
- 每项目一份 `~/.orca/ticket-watch/<slug>.conf`，由 `ticket-watch` 常驻按同一套 automation UUID 加速；全局 watcher 守护负责补起
- 一个 chat 只做一个项目；票的状态只写项目仓库的 `.scratch`
- 具体命令见 [`multi-project-setup.md`](./multi-project-setup.md)

---

## 6. 人的介入点（只有这几处）

1. **发起**：`grill-me` / `to-spec` / `to-tickets`
2. **决策**：`needs-decision`
3. **spec 返工**：`needs-spec-rework`（Spec 定时分诊，能补的自动补，要决策的转人）
4. **紧急叫停**：把票改成 `hold`；merge-butler 看到就停
5. **抽查与回滚**：合并后看结果，必要时回滚
6. **架构介入（按需）**：SPEC 后看 `架构命中`（`ui` 在原型冻结后），决定是否叫 `architect-butler` 过一遍再拆票

其余（开发、评审、QA、合并、改状态、填 MR、push、清理）都交给 Bot。

**两条交互边界（2026-12-09 起）：**

- **Bot 找人拍板走 item，不走聊天。** 需要人决定的事，Bot 建 `orca bot item`（Needs you，带选项），人回答后再继续；在 chat 里口头问会触发 Orca 的「未回答问题」提醒，长上下文里一次约 100 万 token。
- **问答在 Home chat，不在 run chat。** 每次 automation 唤醒的 chat 都是一次性工位，派完即止；在那条 chat 里追问会让整段历史重发（实测一条追问 12 万 token）。

---

## 7. 合并门禁（merge-butler 执行）

MR 可合并必须**同时**满足：

- [ ] pipeline 存在则必须 success；没有 pipeline 就记录后继续，由 merge-butler 在 MR head SHA 的干净 worktree 里重跑项目测试
- [ ] Review Bot 无未解决 Blocker（票已到过 `review-approved`）
- [ ] QA 结论 PASS（或 PASS_WITH_RISK 且风险已记录）
- [ ] 验收标准全部勾选
- [ ] 无未解决的 review conversation
- [ ] MR 无冲突，target 是注册表里的默认分支
- [ ] 票 `Status: ready-to-merge`，且没有 `hold` / `needs-decision`
- [ ] 同一个 MR 没有被另一张票引用

**硬规则**：
- 只有 **merge-butler** 可以 merge；其他 Bot 不得 merge。
- merge-butler 不改代码、不 rebase、不 force push；冲突或测试失败退回 Dev。
- 有 P0/P1、Blocker、CI 红、测试红、未解决 discussion——任一存在即不可合并。
- 人保留 `hold` 叫停权；merge-butler 看到 `hold` 立即停手。

### 7.1 QA 分级（T0 smoke / T1 standard）

Review 收口时按 `handoff.md` §4.7 定档，写进交接块 `- QA: smoke|full`；QA 只升不降。

- **T0 smoke**：非测试文件 ≤30 行 / ≤2 文件（测试文件不计入，但须跑绿）/ 无敏感面 / 无新依赖 / 无视觉变化 / CI 绿 / 验收 1–2 条。QA 只做单点检查，≤15 工具调用、≤5 分钟。
- **T1 standard**（默认）：验收矩阵 + 改动区域回归。
- **T2 full**：发布前 / 高风险，加探索性与跨浏览器。

smoke 票的 `## QA Evidence` 写 `PASS (smoke)` 与 `**范围：** smoke`；合并门禁不变——CI 与 head SHA 复测一项不省。

---

## 8. 产物与文件

```
项目/
├── .scratch/<slug>/
│   ├── spec.md                 # 需求/spec（to-spec）
│   ├── architecture.md         # 按需：架构结论（architect-butler）
│   └── issues/
│       ├── 01-*.md             # ticket（唯一交接契约）
│       └── 02-*.md
├── docs/adr/                   # 架构决策记录（architect-butler 起草，人接受）
├── GLOSSARY.md                 # 术语表（architect-butler 维护）
├── docs/agents/handoff.md      # 本流程的制度版（v2.8）
└── …                           # 代码；MR/PR 在 GitLab 或 GitHub
```

| 产物 | 位置 | 作用 |
|---|---|---|
| spec | `.scratch/<slug>/spec.md` | 需求来源 |
| architecture.md | `.scratch/<slug>/architecture.md` | 按需架构结论；TICKETS 前读 |
| ADR / GLOSSARY | `docs/adr/`、`GLOSSARY.md` | 决策与术语；其余 Bot 只读 |
| ticket | `.scratch/<slug>/issues/NN-*.md` | 交接 + 状态机载体 |
| 分支 / MR | GitLab / GitHub | 代码与评审现场 |
| `**MR:**` | 票内字段 | 票 ↔ MR 的链接 |
| 状态变化 | `.scratch` 提交历史 | 审计链 |

**其它文件在哪：**

| 内容 | 位置 |
|---|---|
| 项目制度 | `<repo>/docs/agents/handoff.md` |
| 项目注册表 | `~/.orca/bot-projects.md` |
| Bot SOUL | `~/.orca/bots/<name>/SOUL.md`（常驻路由） |
| Bot 阶段细则 | `~/.orca/bots/<name>/phases/*.md`（进入阶段时读；只写项目增量，不复制方法正文） |
| 旁路 Bot | `~/.orca/bots/{architect,chief,design}-butler/`（SOUL + phases + refs；architect/design 按需无项目 automation，chief 跑全局 automation） |
| 方法与技能 | `~/.agents/skills/`（`grilling` / `to-spec` / `to-tickets`，仓库 `shared/skills/` 自带，`install-skills.sh` 安装）、`~/.config-v2/opencode/skills/`（`poteto-mode` 可选/已不再强制）；全局，`sync-runtime.sh` 不同步 |
| Bot 共享参考 | `~/.orca/bots/<name>/refs/*.md`（按需读） |
| 草稿与手册 | `orca-dev-bots/`（本仓库） |
| 定时扫描 | Orca automation（每项目 5 条扫描 + 全局 chief/告警/watcher 守护） |
| 事件加速 / 停滞观察 | `~/.orca/ticket-watch/<slug>.conf` + `ticket-watch.sh`；`stall-watch.sh` + `stall.conf`（只读，不改票） |
| 合并后回流去重账本 | `~/.orca/runtime/<项目目录名>/post-merge-followup.tsv`（`sent` 永不重发；`pending` 由 `ticket-watch` 每轮 `retry-pending` 按 60s 退避重试） |
| 扫描 precheck | `~/.orca/bin/scan-claim.sh`、`dev-precheck.sh`（仓库 `scripts/` 为源，`sync-runtime.sh` 装入） |

---

## 9. 一个具体例子

```
在 opencode: grill-me → to-spec → to-tickets
  .scratch/login-flow/issues/01-add-login.md   Status: ready-for-agent
  .scratch/login-flow/issues/02-logout.md      Status: ready-for-agent, Blocked by: 01

dev-butler 扫到 01 → in-progress → 分支 feat/01-add-login
  → push → MR !12 → 01.MR = !12, Status: in-review

review-butler 扫到 in-review → 留 2 条意见 → changes-requested
dev-butler 扫到 changes-requested → 修 → 重新 push → in-review
review-butler → review-approved
qa-butler 扫到 review-approved → 跑测试通过 → ready-to-merge
merge-butler 扫到 ready-to-merge → 门禁 + 复测通过 → merge !12 → 01 = done
dev-butler 发现 01 done、02 解除阻塞 → 开始 02
```

---

## 10. 开项目前设置

完整步骤见 [`bot-creation-checklist.md`](./bot-creation-checklist.md) 第 1 节与 [`handoff.md`](./handoff.md) 附录 A。最小集合：

- [ ] 绑定 GitLab 或 GitHub 仓库，Bot 工作区指向它
- [ ] `.scratch/` 不被忽略，且随仓库提交
- [ ] `glab`（GitLab）或 `gh`（GitHub）安装 + 登录；`glab mr list` / `gh pr list` 能跑
- [ ] 配好 git credential helper（HTTPS push 免交互）
- [ ] 把 `handoff.md` v2.8 放到项目 `docs/agents/`
- [ ] 建/启用五条定时扫描 automation（dev/review/qa/merge/spec）并拉起 `ticket-watch`（推荐 `./scripts/init-project.sh` 一键完成）；全局侧跑一次 `./scripts/init-global.sh`
- [ ] 方法技能可加载：`./scripts/install-skills.sh --check` 通过（`~/.agents/skills/` 的 `grilling` / `to-spec` / `to-tickets`，必需）；`~/.config-v2/opencode/skills/poteto-mode` 可选/已不再强制（见 [`agent-runbook.md`](./agent-runbook.md) §0.2）
- [ ] 端到端冒烟：写票 → claim → 开 MR/PR → in-review → review-approved → ready-to-merge → merge-butler merge → done

---

## 11. 现状（2026-12-25）

- ✅ 8 个 Bot 已定义：5 个常驻流水线 Bot（spec / dev / review / qa / merge）+ 3 个旁路 Bot（architect / chief / design）；SOUL 为 `.scratch` 状态驱动版（常驻 router + `phases/` + `refs/` + 共享 `shared/refs/`）。
- ✅ 自动流水线按项目配置 5 条定时扫描（Frontier 扫描 / 待评审 / 待验收 / 待合并 / 退回票分诊），由 `scripts/init-project.sh` 幂等创建并写 `~/.orca/ticket-watch/<slug>.conf`、拉起 `ticket-watch`；precheck 走 `dev-precheck.sh` / `scan-claim.sh`。
- ✅ 全局侧由 `scripts/init-global.sh` 创建 chief 的每日计划/摘要、停滞观察、停滞告警与 watcher 守护 4 条全局 automation，并部署 `stall-watch.sh` + `stall.conf` 只读观察停滞（只记录/告警，不改票）；另有 launchd `local.orca.zombie-reap` 每 10 分钟清理僵尸会话。
- ✅ 托管后端支持 GitLab 与 GitHub：merge-butler 的 `merge-once.sh` 按 origin URL 自动分派 `gh`（PR）或 `glab`（MR）；precheck/`ticket.sh` 仍只依赖本地 `.scratch` checkout。
- ✅ 仓库提供一键安装 `scripts/bootstrap.sh`、模型单一源 `scripts/model-config.env`、运行时同步 `sync-runtime.sh`、健康检查 `runtime-health.sh` 与全量自测 `scripts/tests/test-all.sh`。
- ✅ 事件监听器 / watcher 守护 / 停滞观察均已有夹具自测与真实运行记录；`ticket-watch` 由 `init-project.sh` 按项目路径选 zshrc 网关或 launchd（`local.orca.ticket-watch.<slug>`）。
- ⚠️ 本机 `bot.json` 中 qa-butler / merge-butler 的 Bot 默认引擎仍是 `opencode`（v1）；扫描 automation 全部显式 `--agent opencode2`。新环境按 checklist 统一建 `opencode2`。
- ⚠️ 同一个项目同一时间只让一台机器跑扫描 / watcher；换机前先停旧机的 automation 与 `ticket-watch`（见 [`multi-project-setup.md`](./multi-project-setup.md) §6.6）。
- ⚠️ GitLab 侧若仓库无 CI runner，则没有 `.gitlab-ci.yml`，合并门禁仍靠 merge-butler 本地复测；GitHub 侧同理不依赖强制 checks。

---

## 12. 已知边界

- **不依赖 CI runner / 强制 checks**：门禁靠 merge-butler 在 MR head SHA 本地复测；GitLab 有 pipeline、GitHub 有 checks 时优先看绿，缺省则记录后本地复测。
- **模型不可用时 `dispatch_failed`**：Orca 没有模型 fallback 链，需人工重跑或换模型；不再使用 free 模型。
- **全自动合并**：没有人类 approve 这一步，`hold` 是唯一的人工刹车。
- **手动触发不跑 precheck**：`orca automations run` 会直接唤醒 Bot，由 Bot 自己判断有没有票。
- **precheck 依赖本地 checkout**：票状态只在当前 checkout 里改；跨机器/网页改会漏票。
- **`claim-stale` 是启发式**：按票文件 mtime 判断，真跑超过 30 分钟的长任务会被提前叫醒一次；它只保证有人去看一眼，不保证票真的卡住。
- **扫描 automation 固定 `runs-in new`**：`chat:<id>` 实测单回合约 3.4 倍（55–60k vs 17k）且基线只涨不降，不用于定时扫描。
- **旁路角色不推进票状态**：architect / design 人工按需唤醒；chief 只做全局计划/摘要与只读停滞观察/告警，均不改 `Status:`。
- **架构介入靠人**：spec-butler 只出 `架构命中` 信号，不自动叫架构师；漏叫时 tickets 会照常拆，结构问题要等返工暴露。
- ~~**票契约三处重复**~~：已收敛。`handoff.md` §2 现在是唯一契约正文，`workflow.md` §2 与 `mechanism.md` §3 只保留链接；2026-12-12 随 `Worktree` 字段一起收口，避免再出现「改一份漏两份」的静默口径分裂。

---

## 13. 相关文档

| 文档 | 作用 |
|---|---|
| [`mechanism.md`](./mechanism.md) | **运行机制详细版**：驱动层、认领锁、票契约、端到端时间线、并发三道闸、事件监听器、失败模式 |
| [`handoff.md`](./handoff.md) | 制度版 SOP：票形态、DoR、门禁、幂等、失败模式、最小命令 |
| [`bot-creation-checklist.md`](./bot-creation-checklist.md) | 创建 Bot、开项目前置设置、定时扫描 precheck、冒烟 |
| [`multi-project-setup.md`](./multi-project-setup.md) | 多项目模型 C：注册表、每项目 automation、并发隔离 |
| [`agent-runbook.md`](./agent-runbook.md) | Agent 执行手册：同步、登记、建 automation、冒烟、失败处理 |
| [`README.md`](./README.md) | 仓库索引与当前状态 |
| `spec-butler/SOUL.md` | Spec Bot 运行时角色 |
| `dev-butler/SOUL.md` | Dev Bot 运行时角色 |
| `review-butler/SOUL.md` | Review Bot 运行时角色 |
| `qa-butler/SOUL.md` | QA Bot 运行时角色 |
| `merge-butler/SOUL.md` | Merge Bot：门禁自检 → 复测 → merge → done → 清理 |
| `architect-butler/SOUL.md` | 按需架构师：定模型、定结构、记 ADR；不进状态机 |
| `chief-butler/SOUL.md` | 跨项目统筹与停滞值守：计划/摘要、只读停滞观察/告警；不进状态机 |
| `design-butler/SOUL.md` | 按需设计管家：UI/UX 方向、设计系统、设计评审；不进状态机 |
