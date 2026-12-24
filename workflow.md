# Bot 驱动的开发流程（总览）

| 项 | 值 |
|---|---|
| 版本 | 1.5 |
| 生效日期 | 2026-12-06（1.5：2026-12-12） |
| 适用范围 | 五个常驻 Orca Bot + 按需架构师在私有 GitLab 项目上的协作 |
| 详细规范 | [`handoff.md`](./handoff.md) —— 本文件是俯瞰图，冲突以 SOP 为准 |
| 前置设置 | [`bot-creation-checklist.md`](./bot-creation-checklist.md) 第 1 节 |
| 维护者 | 工程负责人 |

> 一句话：人用 `grill-me → to-spec → to-tickets` 把需求变成 `.scratch/` 里的 spec + 工单；五个常驻 Bot 按工单的 `Status:` 轮流接力（开发 → 评审 → QA → 合并），代码用 GitLab MR 承载；架构师按需在 SPEC 后、拆票前介入；人只在**发起需求、拍板决策、spec 返工、叫架构师、紧急叫停**时介入。

---

## 0. 核心约定

1. **交接契约是 ticket 文件，不是聊天。**
   票在 `项目/.scratch/<slug>/issues/`，提交进 GitLab，所有 Bot 共享同一份。
2. **推进靠票的 `Status:`，不靠事件。**
   每个 Bot 定时扫描**本地 `.scratch`**（precheck 不 `git pull` / `git fetch`）。GitLab 没有 Orca automation 事件，所以用**定时扫描**；GitLab MR 只是票里 `**MR:**` 挂的产物。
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
| **qa-butler** | `opencode2` | `review-approved` | 验收矩阵、E2E/回归、证据 | `ready-to-merge` / `changes-requested` |
| **merge-butler** | `opencode2` | `ready-to-merge` | 门禁自检、在 MR head SHA 复测、merge、置 `done`、清理 | `done` / `changes-requested` / `needs-decision` |
| **architect-butler** | `opencode2` | 不盯状态（人工 / Slack `@` / 里程碑） | 定模型、定结构、记 ADR；按需扫热点 | `docs/adr/`、`GLOSSARY.md`、`.scratch/<slug>/architecture.md` |
| **人** | — | `needs-decision`、`hold` | 范围变更、争议拍板、紧急叫停、合并后抽查/回滚 | `hold` / `needs-decision` 的处置 |

> 五个常驻 Bot 统一跑 OpenCode 2（`opencode2`，Orca 里的默认 OpenCode 引擎）。Dev 的 worker 按内联的 Matt implement/tdd 精简纪律实现（`poteto-mode` 已不再强制、可选保留作回滚），模型在派工时显式钉住（`--model open-design/deepseek-v4.1-flash`）。dev / qa / spec / architect 走 OpenDesign Go（`open-design/deepseek-v4.1-flash` / `deepseek-v4-pro`），review / merge 仍走 OpenCode Go 的 `hy4-flash`；不再使用 free 模型（避免 free limit）。选型见 [`bot-model-plan.md`](./bot-model-plan.md) 与 `scripts/model-config.env`。
> `architect-butler` 是**旁路角色**：不进状态机、不建 automation、不改票的 `Status:`。SPEC 发布后由 spec-butler 出 `架构命中` 信号，owner 决定叫不叫；叫了就先出 `architecture.md` / ADR，再由 spec-butler 拆票。

---

## 2. 票的形态

> **唯一契约正文在 [`handoff.md`](./handoff.md) §2。** 本文与 `mechanism.md` 不再内嵌字段表或票模板；改字段只改那一处。

每张票是 `.scratch/<slug>/issues/<NN>-<slug>.md` 一个文件，按依赖顺序 `01` 起编号（blocker 先）。字段清单、可选段与模板见 [`handoff.md`](./handoff.md) §2。

流程侧另有两约束：

- `.scratch/` **必须提交进 GitLab**，不得被 `.gitignore` 忽略；但 `.scratch/*/events.jsonl` 是本地运行数据，不进 git（规范见 [`events.md`](./events.md)）。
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

**0. 一次性准备（每个 GitLab 项目）**
- 绑定私有 GitLab 仓库，`git remote -v` 确认
- `.scratch/` 不忽略；把 `handoff.md` v2.0 放到项目 `docs/agents/`
- 安装/登录 `glab`、配 git credential helper
- 建并启用五条定时扫描 automation（dev / review / qa / merge / spec）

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
- 提交 `.scratch` 到 GitLab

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
- 通过 → `glab mr merge <iid> --remove-source-branch --auto-merge=false --yes`
- 票转 `done`（`ticket.sh close`），提交 `ticket(NN): done (MR !X merged by merge-butler)`，清理 worktree / 本地分支
- 门禁或测试不过 → `changes-requested` 回 Dev；缺信息 → `needs-decision`

**6. 异常回路**
- 需求本身有问题 → `needs-spec-rework` → spec-butler
- 需要拍板 → `needs-decision` → 人
- 临时挂起 → `hold`

---

## 5. 触发机制

> 完整机制（驱动层、automation/run/run chat/worker 分层、锁、逐票 release、事件监听器、失败模式）见 [`mechanism.md`](./mechanism.md)。这里只留概要。

Orca 的 automation 事件只支持 slack/github/linear/gmail/calendar，**没有 GitLab 事件**，因此用**定时扫描 + precheck**：

| Bot | 扫描的状态 | cron |
|---|---|---|
| dev-butler | `ready-for-agent` + `changes-requested`（外加 `in-progress` 超时对账） | `*/3 * * * *` |
| review-butler | `in-review` | `1,4,7,…,58`（每 3 分钟，错 1 分） |
| qa-butler | `review-approved` | `2,5,8,…,59`（每 3 分钟，错 2 分） |
| merge-butler | `ready-to-merge` | `0,3,6,…,57`（每 3 分钟） |
| spec-butler | `needs-spec-rework` | `4,9,14,…,59`（每 5 分钟） |

错峰是为了减少多个 Bot 同时读写 `.scratch` 的撞车；**防重复靠认领锁，不靠错峰**。

> `architect-butler` 不在上表：它不参与定时扫描，只由人 / Slack `@` 唤醒。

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

> 前提：**票状态只在这一个 checkout 里改**。不要在 GitLab 网页或另一台机器上改 `Status`，否则本地会落后、precheck 会漏票。手工 `orca automations run` 不跑 precheck，会直接唤醒 Bot，由 Bot 自己判断有没有票。

- 状态字段就是队列；MR 就是交接物。
- 每次扫描先做幂等检查（是否已有 worker / open MR / 已被认领 / 被 `hold`），再动作。
- 重复唤醒是常态，幂等是硬要求（见 `handoff.md` 第 9 节）。
- 每个 session 最多处理 2 张票，每张处理完立刻 release，再 claim 下一张。

### 多项目（模型 C）

五个常驻 Bot（+ 按需架构师）是共享角色，不绑定单一项目：

- 项目登记在 `~/.orca/bot-projects.md`（slug → 绝对路径 / remote / 默认分支）
- 每条任务、automation prompt、交接记录第一行写 `project: <slug>`
- **每个项目单独一套** dev/review/qa/merge 扫描 automation，名称带 slug，precheck 直接 grep `<path>/.scratch`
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
├── docs/agents/handoff.md      # 本流程的制度版（v2.0）
└── …                           # 代码；MR 在 GitLab
```

| 产物 | 位置 | 作用 |
|---|---|---|
| spec | `.scratch/<slug>/spec.md` | 需求来源 |
| architecture.md | `.scratch/<slug>/architecture.md` | 按需架构结论；TICKETS 前读 |
| ADR / GLOSSARY | `docs/adr/`、`GLOSSARY.md` | 决策与术语；其余 Bot 只读 |
| ticket | `.scratch/<slug>/issues/NN-*.md` | 交接 + 状态机载体 |
| 分支 / MR | GitLab | 代码与评审现场 |
| `**MR:**` | 票内字段 | 票 ↔ MR 的链接 |
| 状态变化 | `.scratch` 提交历史 | 审计链 |

**其它文件在哪：**

| 内容 | 位置 |
|---|---|
| 项目制度 | `<repo>/docs/agents/handoff.md` |
| 项目注册表 | `~/.orca/bot-projects.md` |
| Bot SOUL | `~/.orca/bots/<name>/SOUL.md`（常驻路由） |
| Bot 阶段细则 | `~/.orca/bots/<name>/phases/*.md`（进入阶段时读；只写项目增量，不复制方法正文） |
| 架构师 | `~/.orca/bots/architect-butler/`（SOUL + phases + refs；按需，无 automation） |
| 方法与技能 | `~/.agents/skills/`（`grilling` / `to-spec` / `to-tickets`，仓库 `shared/skills/` 自带，`install-skills.sh` 安装）、`~/.config-v2/opencode/skills/`（`poteto-mode` 可选/已不再强制）；全局，`sync-runtime.sh` 不同步 |
| Bot 共享参考 | `~/.orca/bots/<name>/refs/*.md`（按需读） |
| 草稿与手册 | `orca-bot-drafts/`（本仓库） |
| 定时扫描 | Orca automation（按项目、按角色） |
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

- [ ] 绑定私有 GitLab 仓库，Bot 工作区指向它
- [ ] `.scratch/` 不被忽略，且随仓库提交
- [ ] `glab` 安装 + 登录；`glab mr list` 能跑
- [ ] `glab` 配为 git credential helper（HTTPS push 免交互）
- [ ] 把 `handoff.md` v2.0 放到项目 `docs/agents/`
- [ ] 建/启用五条定时扫描 automation（dev/review/qa/merge/spec）
- [ ] 方法技能可加载：`./scripts/install-skills.sh --check` 通过（`~/.agents/skills/` 的 `grilling` / `to-spec` / `to-tickets`，必需）；`~/.config-v2/opencode/skills/poteto-mode` 可选/已不再强制（见 [`agent-runbook.md`](./agent-runbook.md) §0.2）
- [ ] 端到端冒烟：写票 → claim → 开 MR → in-review → review-approved → ready-to-merge → merge-butler merge → done

---

## 11. 现状（2026-12-10）

- ✅ 五个常驻 Bot 已创建；SOUL 为 v2.0 `.scratch` 状态驱动版 + 项目解析段，已拆成「常驻 router + `phases/` + `refs/` + 共享 `shared/refs/`」。2026-12-09 收盘把运行版与仓库的 18 处不一致逐个合并（方向不一，含上游提交与本机直接改动），`sync-runtime.sh --check` 现为 59 个文件全部一致（含按需架构师）；merge 专属的省上下文规则从共享 `refs/execution.md` 挪到 `merge-butler/refs/merge-loop.md`。
- ✅ merge-butler 已同步并冒烟；`acme-api` 的 `待合并扫描` 已启用。
- ✅ 2026-12-10 spec-butler 的 GRILL/SPEC 薄壳化：`phases/grill.md` 只留「不产出文档 + 结束门禁」，`phases/spec.md` 只留项目章节（Surface / Design System / UX Brief / Design / Test Plan）与 `.scratch` 发布规则，方法正文交给全局 `grilling` / `to-spec`；同时修正了 SOUL 里指向 `~/.claude`、`~/.config/opencode` 的失效技能路径。
- ✅ 多项目模型 C 已定义并落地：`~/.orca/bot-projects.md` 注册表 + 每项目 automation + `project: <slug>`。
- ✅ 2026-12-10 新增 `architect-butler/`（SOUL + 5 phases + ownership ref）：按需人工触发，写 `docs/adr/`、`GLOSSARY.md`、`.scratch/<slug>/architecture.md`，不进状态机、无 automation；已在 Orca 创建并同步，`sync-runtime.sh --check` 为 59 个文件全部一致。自动流水线仍是五个常驻 Bot。
- ✅ 2026-12-10 SPEC 发布前增加 `架构命中` 信号（required / not-needed），TICKETS 前读 `architecture.md`；架构师仍由 owner 人工叫，不自动触发。
- ✅ `handoff.md` v2.0、`bot-creation-checklist.md`、`multi-project-setup.md`、`agent-runbook.md`、`README.md`、`mechanism.md` 已按五 Bot 模型更新。
- ✅ 已登记 `acme-api` 与 `acme-edge`；`acme-api` 的 dev/review/qa/merge/spec 五条扫描全部 enabled，spec 的 `退回票分诊` 已补上 `needs-spec-rework` 闭环。
- ✅ 轮数优化 P0–P2 已落地：automation 每轮最多 2 张、逐票 release、worker 测试节奏、证据 ≤30 行、`## 交接` 与 `## Review Digest`。
- ✅ 2026-12-09 成本与唤醒收敛：dev 扫描改 `dev-precheck.sh`（`claim` + `claim-stale`）；Automation 统一 `runs-in new`（`chat:<id>` 实测贵 3.4 倍，不采用）；dev-butler SOUL 加三条规则（拍板走 item、派工 chat 一行结论、追问在 Home）。
- ✅ 事件监听器 `scripts/ticket-watch.sh` 已实现、夹具自检 47 项、并用真实票 `delete-btn-danger` 跑通全链（MR !15，四个交接点全部 `trigger=manual`，单跳 ≤2.5 秒，全链 14m51s）；已装 launchd `local.orca.ticket-watch` 常驻。
- ✅ `acme-api` 的 7 张票全部 `done`（原有 3 张 + `list-ui` 4 张，MR !4–!7），当前无 open MR。
- ⚠️ `acme-edge` 还缺 `.scratch/` 与 `docs/agents/handoff.md`，且有未提交改动，尚未接入流程。
- ⚠️ 目标 GitLab 为 **14.0.11**（较老），Bot 脚本避免使用过新的 glab/API 特性；`glab` 用 `--insecure-storage` 存 token（无头 Bot 无法走 Keychain）。
- ⚠️ GitLab 未配置 runner（`shared_runners_enabled=false`、`runners=[]`），因此没有 `.gitlab-ci.yml`，合并门禁靠本地复测。
- ⚠️ `--effort low` 只在 merge 上试；轮数优化的目标值尚未用一天数据核对。

---

## 12. 已知边界

- **没有 CI runner**：门禁靠 merge-butler 在 MR head SHA 本地复测，不是 GitLab pipeline。
- **免费模型偶发地域限制**：失败会显示 `dispatch_failed`，Orca 没有模型 fallback 链，需人工重跑。
- **全自动合并**：没有人类 approve 这一步，`hold` 是唯一的人工刹车。
- **手动触发不跑 precheck**：`orca automations run` 会直接唤醒 Bot，由 Bot 自己判断有没有票。
- **precheck 依赖本地 checkout**：票状态只在当前 checkout 里改；跨机器/网页改会漏票。
- **`claim-stale` 是启发式**：按票文件 mtime 判断，真跑超过 30 分钟的长任务会被提前叫醒一次；它只保证有人去看一眼，不保证票真的卡住。
- **扫描 automation 固定 `runs-in new`**：`chat:<id>` 实测单回合约 3.4 倍（55–60k vs 17k）且基线只涨不降，不用于定时扫描。
- **merge-butler 尚缺实战**：`list-ui` 在它创建前已合并，首次真实合并待下一张 `ready-to-merge` 票验证。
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
