# Spec → Dev → Review → QA 交接规范（SOP）

| 项 | 值 |
|---|---|
| 版本 | 2.8 |
| 生效日期 | 2027-01-01 |
| 适用范围 | 五个常驻流水线 Bot + 三个旁路 Bot（architect / chief / design）在 GitLab 或 GitHub 项目上的协作（`.scratch` 本地票） |
| 维护者 | 工程负责人 |
| 变更方式 | 走 PR 修改本文件；流程变更或出现新失败模式时更新 |

> 本文件是**制度**，不是运行时产物。写一次、长期复用。
> 每次交接生成的是「票的状态变化」和「MR 链接」，都落在 `.scratch` 票里。

---

## 0. 目的

让「需求 → spec → tickets → 实现 → 评审 → 验收 → 合并」这条链在 Bot 之间**无损、可审计、可回退**地传递。

核心约定两条：

1. **交接契约是 ticket 文件，不是 chat。** 票存在 `项目/.scratch/<feature-slug>/issues/`，并提交进项目仓库（GitLab / GitHub 均可），所有 Bot 共享同一份。
2. **推进靠票的 `Status:`，不靠事件。** 每个 Bot 定时扫描自己负责的状态；MR/PR 只是票里挂的产物，不承担触发（precheck 只读本地 `.scratch`，不 `git pull`）。

全链路：

```
Spec ──写票(ready-for-agent)──> Dev ──开MR(in-review)──> Review ──(review-approved)──> QA ──(ready-to-merge)──> Merge ──合并(done)
                                   ▲                          │                            │
                                   └────── changes-requested ─┴────── changes-requested ───┘
```

---

## 1. 角色与边界

| 角色 | 拥有 | 不拥有 |
|---|---|---|
| **Spec Bot** | 需求、spec、票的内容与拆分、`Status: ready-for-agent` 初值 | 执行状态、MR、merge |
| **Dev Bot** | 派工、DAG、执行状态、开 MR、把票推进到 `in-review` | 票的验收标准、范围变更 |
| **Review Bot** | 代码评审、Blocker 判定、`review-approved` / `changes-requested` | 改代码、merge、自评 |
| **QA Bot** | 验收矩阵、E2E / 回归、证据、`ready-to-merge` / `changes-requested` | 改产品代码、merge、发布批准 |
| **Merge Bot** | 合并门禁自检、在 MR head SHA 复测、merge、`done`、清理 worktree/分支 | 改代码、改验收标准、rebase、force push、跳过门禁 |
| **Architect Bot**（按需） | `docs/adr/`、`GLOSSARY.md`、`.scratch/<slug>/architecture.md`；方案与取舍 | 票内容、`Status:`、业务代码、MR、merge |
| **Chief Bot**（全局旁路） | 跨项目优先级、`~/.orca/portfolio/plan.md` / `digest.md`、只读停滞观察/告警、watcher 守护 | 票内容、`Status:`、业务代码、MR、merge |
| **Design Bot**（按需） | UI/UX 方向、设计系统、设计评审意见 | 业务代码、merge、票的 `Status:`（设计结论由 Spec/Dev 落票） |
| **人** | 范围变更、争议拍板、`hold` 叫停、合并后抽查/回滚 | 具体实现细节 |

**必须遵守：**
- 交接后 Spec Bot **不得**修改票内容，只回答澄清。
- Dev Bot **不得**猜、不得改验收标准、不得扩大范围；不合格就退回。
- 任何变更**必须**走「改票状态 / 退回」或「新票」，禁止静默修改。
- **只有 Merge Bot 可以 merge**；其他 Bot 不得 merge，Merge Bot 也只在门禁全绿时执行。
- **Architect Bot、Design Bot、Chief Bot 是旁路角色**：都不参与上面的状态链、不写票的 `Status:`。Architect / Design 人工按需触发；Chief 只做全局计划/摘要与只读停滞观察/告警。Architect 的结论要变成任务时，由 Spec Bot 开票或 Dev Bot 建重构票；SPEC 的 `架构命中` 信号与 `architecture.md` 只作为拆票输入，不改变票的状态。

---

## 2. 票的形态（唯一契约）

每张票是 `.scratch/<feature-slug>/issues/<NN>-<slug>.md` 一个文件，按依赖顺序 `01` 起编号（blocker 先）：

```markdown
# 01: <标题>

**What to build:** 端到端行为，从用户视角描述，不写文件路径/代码片段。

**Blocked by:** <依赖的票号>（只写票号，多个用半角逗号：01, 02），或 None (can start immediately)；标题 / 原因 / 括注写正文

**Surface:** ui | backend

**Design:** <prototype/design-delta 路径> @ <sha>，或 n/a

**模块:** <repo 内路径>，或 n/a

**测试 seam:** <1–2 个公共行为边界，或 n/a>

**Worktree:** <worktree 绝对路径>

**Status:** ready-for-agent

**MR:** <GitLab MR 或 GitHub PR 链接，Dev 开 MR/PR 后填；未开时留空>

**Post-merge:** <合入后要做的动作，没有写 n/a>

- [ ] 验收标准 1（可观测、可测试）
- [ ] 验收标准 2
```

- 只允许**一个票一个文件**，不要合并。
- `Blocked by` **只写票号**（多个用半角逗号，如 `01, 02`；无依赖写 `None (can start immediately)`）；依赖的标题 / 原因 / 括注一律写正文。**存量票**票号后跟说明的仍按首个票号解析，不报错、不因此退票；但解析不到票号（或指向不存在的票）仍按 `unresolved blocker` / 依赖缺失处理。
- `**Surface:**` 每票必写；`**Design:**` 每票必有（`ui` 填路径，`backend` 填 `n/a`）。
- `**模块:**` 每票必写：职责改动落在哪个模块；不改模块结构的票（纯文案、纯配置、纯装配）填 `n/a`。dev 按它派工，review 按 diff 反查。
- `**测试 seam:**` 每票必写：写 1–2 个**公共可观察行为边界**（脚本/CLI/HTTP/页面交互/导出产物），不写私有函数；纯文档/配置/无代码改动的票写 `n/a`。新票由 Spec Bot 在 TICKETS 阶段按 spec 的 `## Test Plan` 填写；已在队列的存量 ready/changes-requested 票不回填，由 `dispatch-once.sh` 按 fallback 预置 1–2 个公共 seam 并在回报 `tdd:` 列出。代码票缺 `**测试 seam:**` → `needs-spec-rework`。
  示例：**测试 seam:** `packaging/tests/delivery.test.sh --check`（退出码/stdout 计数）；`packaging/webui` HTTP `/api/validate`（状态码/JSON）
- `**Worktree:**` 可选：dev 派工时写 worktree 的**绝对路径**；缺失或留空即「未归因」，看板不按项目名或 worker 名猜。存量票不回填。
- `**Post-merge:**` 可选：票面有合入后动作（部署 / 重启 / `sync-runtime` / `sync-project` / 真机或运行版验证 / 观察窗口）时必须写这一行，写明合入后要做的动作；没有则写 `n/a`。评估器 `post-merge-followup.sh` 以该行为显式判据（值非空且非 `n/a` / `none` / `无` / `-` 即命中），缺失时才退回扫验收清单关键词。该字段不阻塞 Dev 接收检查（缺失合法）。
- 验收标准用 `- [ ]` 勾选框，最终验收由 QA 勾选。

**交接块**（追加在票末尾，接手人先读这一段，≤10 行）：

```markdown
## 交接
- 阶段：dev → review
- 改动面：src/retry.ts、src/ui/toast.tsx（+180 −20）
- 验证：npm test 全绿；手动走查 3 条
- 风险：超时路径无测试
- 需要对方：只看重试上限与提示时序
- 链接：MR !123 / spec .scratch/retry/spec.md
```

每个阶段收尾时覆盖这一段，不累积历史；原始细节留在 MR 评论和 `## QA Evidence` 里。

票尾另有三个可选段，用来跨阶段传话：

| 段 | 谁写 | 谁读 | 约束 |
|---|---|---|---|
| `## 交接` | 每个阶段的收尾方 | 下一阶段的接手人 | ≤10 行，覆盖不累积 |
| `## Review Digest` | review | qa | ≤8 行：改动面、风险点、建议先测 |
| `## QA Evidence` | qa | merge 门禁 | 标题必须逐字一致；含矩阵、结论、遗留风险 |
| `## Worker Report` | dev（收口时只落核心字段：可选一行 `tests:` 摘要 + `tdd:` + `design-delta:`，紧跟 `## 交接` 之后） | review / qa / merge / 审计 | 后续阶段**不得删除或改写**该节；只可整节替换为更新的一份核心字段。`status:` / `branch:` / `mr:` / `acceptance:` / `risks:` / `questions:` 留在交接、MR 描述与回报消息里，不落票；`tdd:` / `design-delta:` 靠这节跨阶段留存 |

**Review 收口时**，在交接块固定加一行 `- QA: smoke` 或 `- QA: full`（判定见 §4.7）；QA 只升不降，Merge 不改分级。

---

## 3. 状态机（推进的唯一依据）

| `Status` | 含义 | 谁把它设成这个状态 | 谁会来接手 |
|---|---|---|---|
| `ready-for-agent` | 可立即开工 | Spec Bot（写票时）/ Dev（`ticket.sh release`） | Dev |
| `in-progress` | Dev 已认领、正在实现 | Dev（`ticket.sh claim`） | Dev |
| `in-review` | 已开 MR，待评审 | Dev（开 MR 后改） | Review |
| `changes-requested` | 评审/验收/合并门禁未过，需返工 | Review / QA / Merge | Dev |
| `review-approved` | 评审通过，待验收 | Review | QA |
| `ready-to-merge` | 验收通过，待合并 | QA | Merge |
| `done` | 已合并 | Merge Bot（merge 后） | — |
| `hold` | 暂缓，别动 | 人 / 任一 Bot 被要求停 | — |
| `needs-spec-rework` | 票本身要改 | Review / QA / Dev | Spec（定时扫描分诊） |
| `needs-decision` | 要人拍板 | 任一 | 人 |

### 状态徽章（图例）

票面 `**Status:**` 上一行由 `ticket.sh` 同步维护一条徽章行 `> <emoji>`，让人打开票第一眼辨认状态。徽章行不参与解析（解析只认 `**Status:**` 行），映射的权威源是 `ticket.sh` 的 `badge_for`（四副本同步一致），改映射须代码与本表同步改：

| 徽章 | `Status` |
|---|---|
| 🔵 | `ready-for-agent` |
| 🟡 | `in-progress` |
| 🟣 | `in-review` |
| 🔴 | `changes-requested` |
| ✅ | `review-approved` |
| 🚀 | `ready-to-merge` |
| 🟢 | `done` |
| ⏸️ | `hold` |
| 🟠 | `needs-spec-rework` |
| ❓ | `needs-decision` |
| ⚪ | 其它/未知状态（原文在下一行，fail-visible，不得静默错色） |

**合法转移：**

```
ready-for-agent ──claim──▶ in-progress ──开MR──▶ in-review
in-review ──通过──▶ review-approved ──QA通过──▶ ready-to-merge ──merge-butler──▶ done
in-review ──Blocker──▶ changes-requested ──修复+push──▶ in-review
review-approved ──QA失败──▶ changes-requested
ready-to-merge ──门禁/测试不过──▶ changes-requested
review-approved ──不可测──▶ needs-spec-rework
needs-decision ──裁定+Design齐备──▶ ready-for-agent
任意 ──暂停──▶ hold
```

**规则：**
- `ticket.sh next` 只挑 `ready-for-agent`；Dev 另外还要扫 `changes-requested` 做返工。
- **`needs-decision → ready-for-agent` 是唯一带内容校验的回程边**（item 57）：`ticket.sh` 要求票面 `**Design:**` 为 `<path> @ <sha>` 形态、文件在仓内（相对仓根）存在、sha 在仓内可达（`git cat-file -e <sha>^{commit}`），三项全过才放行，本地裸写与端口写同一规则；不设 `needs-decision → needs-spec-rework` 回退边（已裁定待补产物的票靠分诊规则保持 `needs-spec-rework` 可见，不靠状态回退）。
- 除 `claim`（→in-progress）、`release`（→ready-for-agent）、`close`（→done）之外的中间状态，用 `scripts/ticket.sh status <id> <state>` 完成（local 后端校验转移并自动 commit+push，见第 12 节命令）。`hold` / `needs-decision` 可从任意状态进入；退出 `hold` 仍需人工改 `**Status:**` 行，退出 `needs-decision` 只能走下条回程边。
- 一张票同一时刻只有一个 owner，且只由 owner 改状态，避免并发冲突。
- **票状态只写在默认分支上。** `.scratch/` 是五个常驻流水线 Bot 唯一的交接通道，而 `ticket-watch` 读的是默认分支 checkout 的工作树。状态提交在功能分支上时，其它 Bot 的 checkout 看不到它（2026-12-08 的 05 票因此卡在 dev→review 近 9 小时），合并时还会在票文件上撞冲突。功能分支**不得**携带 `.scratch` 改动。
- **中间状态用 `scripts/ticket.sh status` 写。** 它校验当前 checkout、校验状态转移、先 `pull --ff-only`、只提交这张票的 `**Status:**` 行并推送；在功能分支/worktree 里调用会改写默认分支那份。`claim` / `release` / `close` 负责 `ready-for-agent→in-progress`、`in-progress→ready-for-agent`、`→done`，这三条边不许用 `status` 走。
- **看 diff 不要切共享 checkout。** Review / QA 用 `git fetch origin merge-requests/<iid>/head`（GitLab）或 `git fetch origin pull/<iid>/head`（GitHub）后 `git diff main...FETCH_HEAD`，或 `git worktree add --detach`；共享 checkout 保持在默认分支。
- **不要在 GitLab / GitHub 网页或另一台机器上直接改 `**Status:**`。** automation 的 precheck 直接读本地 `.scratch`、不做 `git pull`，远端改了本地就会落后、漏票。
- `done` 由 Merge Bot 在 merge 后置。若人明确授权某个 agent 代为 merge，merge 后的 done 提交信息里写 `(owner-authorized)`，作为授权留痕。

---

## 4. Definition of Ready（Spec Bot 交前检查）

对**每一张**要交接的票逐项检查，任一不满足**不得**置为 `ready-for-agent`。

### 4.1 内容完整性
- [ ] 标题能独立说明「做什么」
- [ ] 有 **What to build**：端到端行为，用户视角
- [ ] 验收标准 ≥ 1 条，每条可观测、可测试
- [ ] 不写具体文件路径 / 代码片段（例外：`**模块:**` 的落点、状态机 / schema / 类型形状可内联并注明来源）
- [ ] 用项目 `GLOSSARY.md` 词汇，遵守 `docs/adr/`

### 4.2 依赖与顺序
- [ ] `Blocked by` 指向真实存在的票（新票只写票号，说明放正文；存量带说明的票宽容解析）
- [ ] 无循环依赖
- [ ] 无阻塞的票明确写「None (can start immediately)」
- [ ] 宽重构按 expand → migrate（分批）→ contract 拆好

### 4.3 元数据
- [ ] `**Status:** ready-for-agent`
- [ ] `**MR:**` 留空
- [ ] `**模块:**` 是仓库内可解析路径，或 `n/a`（不改模块结构的票）
- [ ] `**测试 seam:**` 存在：1–2 个公共行为边界或 `n/a`（代码票缺 → `needs-spec-rework`）
- [ ] 关联父 spec（写链接或 `Part of #`）
- [ ] 有统一的 feature-slug（`.scratch/<slug>/`）

### 4.4 边界与风险
- [ ] **Out of Scope** 明确
- [ ] 没有未决的产品 / 架构决策（有就 `needs-decision` 或问人）
- [ ] 风险点已写（DB 迁移、破坏性 API、配置变更）

### 4.5 30 秒自检
一个没见过背景的工程师只看票本身，能否回答：要做什么？怎么算做完？什么时候能开始？不该做什么？四项全「能」才交接。

### 4.6 设计门禁（UI 票）
- [ ] spec 有 `## Surface`（`ui` / `backend` / `mixed`）
- [ ] `ui` / `mixed` 的 spec 有 `## Design System`（`greenfield` / `existing` + source）
- [ ] `ui` 票有 `**Design:** <path> @ <sha>`，指向已冻结的 `design-contract.md` / `design-delta.md`
- [ ] 冻结证据齐全：产物存在、字段完整、静态审查通过、owner `approved by <name> on <date> @ <sha>`
- [ ] `backend` 票 `**Design:** n/a`，且没有把 UI 工作混进后台票

> **已有组件 / 标准的项目走 `existing`**：只写「复用映射 + 新增清单 + 理由」，不重做设计系统，不引入第二套视觉语言。

### 4.7 QA 分级（T0 smoke / T1 standard）

Review 看到真实 diff 后定档，写进交接块的 `- QA:` 行；QA 只升不降；Merge 不改分级。

**T0（smoke）必须同时满足：**

- [ ] `git diff --numstat <base>...<head>` 的**非测试文件**合计 ≤ **30 行**，且 ≤ **2 个文件**；测试文件（`test/`、`tests/`、`__tests__/`、`spec/` 目录，或 `*.test.*` / `*.spec.*` / `test_*` / `*_test.*`）不计入行数与文件数，但必须随票更新并跑绿
- [ ] 不涉及：auth / 权限、支付、迁移 / schema、infra / CI 配置、依赖清单 / lockfile、加解密、数据删除 / 回填、公共 API 签名、feature flag 默认值
- [ ] 无新增依赖
- [ ] 无 UI 布局 / 视觉变化（纯文案或 token 替换可以，但需 1 张截图）
- [ ] CI 绿、无未解决 discussion、无 Blocker
- [ ] 验收标准 1–2 条，且能单点验证

任一条不满足，或 Review 拿不准 → `- QA: full`。

**QA 只升不降：** 看到 `- QA: smoke` 后发现条件不成立（例如实际**非测试文件** diff 超限），直接按 T1 执行，并在 `## QA Evidence` 写明升级原因。没有 `- QA: smoke` 一律 T1。

**抽样防漂移：** MR iid `% 10 == 0` 的 smoke 票仍按 T1 执行。

**回退：** 某张 smoke 票合并后 14 天内被 revert 或热修，该项目后续 14 天全部 T1，并在项目 `docs/agents/qa-policy.md` 记一行（日期、票号、原因）。

**三档：**

| 档 | 内容 | 预算 |
|---|---|---|
| **T0 smoke** | checkout MR head → build/lint → 受影响文件测试 → 每条验收 1 个单点检查（curl / 截图） | ≤15 工具调用、≤5 分钟，不做探索性 |
| **T1 standard** | 验收矩阵 + 改动区域回归（默认） | 常规 |
| **T2 full** | T1 + 探索性 + 跨浏览器 | 发布前 / 高风险 |

---

## 5. 交接动作（Spec Bot 执行）

1. 按依赖顺序写票：`.scratch/<slug>/issues/01-...md`、`02-...md` …
2. 每张票 `Status: ready-for-agent`、`MR:` 空、验收用勾选框；`**Surface:**`、`**Design:**`、`**模块:**` 与 `**测试 seam:**` 必填。代码票缺 `**测试 seam:**`（1–2 个公共行为边界或 `n/a`）不得交接，补写后再交（否则接收方置 `needs-spec-rework`）。
3. `ui` 票交接前，PROTOTYPE 必须已冻结（`design-contract.md` / `design-delta.md` + owner 签字）。
4. `git pull --ff-only` → 提交 `.scratch/` → `git push`。**票提交进项目仓库（GitLab / GitHub）才共享。**
5. 在父 spec 写一段交接记录（就绪 / 阻塞清单 + spec 链接 + feature-slug）。
6. 通知 Dev（可选提醒；主通道是它自己的定时扫描）：
   ```bash
   orca orchestration send --to bot:dev-butler --type handoff \
     --subject "<slug> 已就绪：<就绪票号>" --body "见 .scratch/<slug>/issues"
   ```
7. 交接后不再改票，只回答澄清。

---

## 6. Definition of Handoff Accepted（Dev Bot 接收检查）

`git pull` 后，扫 `Status: ready-for-agent`（新票）和 `Status: changes-requested`（返工票），先检查再派工：

- [ ] 票可读、`Status` 正确
- [ ] 验收标准可验证（否则 → `needs-spec-rework` 退回）
- [ ] `**Surface:**` 存在；`ui` 票的 `**Design:**` 是路径而不是 `n/a`（否则 → `needs-spec-rework`）
- [ ] `**模块:**` 存在，且是仓库内可解析路径或 `n/a`（否则 → `needs-spec-rework`）
- [ ] `**测试 seam:**` 存在：1–2 个公共行为边界或 `n/a`；代码票缺 → `needs-spec-rework`
- [ ] 若 spec 要求了边界断言，票的验收里有对应测试项（否则 → `needs-spec-rework`）
- [ ] `Blocked by` 可解析，DAG 无环（新票只写票号，说明放正文；存量带说明的票宽容解析）
- [ ] `MR:` 为空或指向本票分支（幂等）
- [ ] 没有已存在的 active worker / 已开 MR
- [ ] 目标 repo、base 分支正确
- [ ] 有权限：worktree、分支、push、开 MR、CI

**接收结论（三态）：**

| 结论 | 条件 | 动作 |
|---|---|---|
| **ACCEPT** | 全过 | 进入 PLAN / DISPATCH |
| **NEEDS_INFO** | 缺信息但可补 | 回帖提问，保持 `hold`，不派工 |
| **REJECT** | 结构性不合格 | 置 `needs-spec-rework` / `needs-decision`，退回，不派工 |

---

## 7. 回退路径（Dev / Review / QA / Merge → Spec 或人）

| 症状 | 退回状态 | 处理 |
|---|---|---|
| 验收标准不可测 | `needs-spec-rework` | Spec 补可观测指标（如 P95 > 99%） |
| 范围过大 | `needs-spec-rework` | 再拆成垂直切片 |
| 依赖缺失 | `needs-spec-rework` | 补 `Blocked by`（只写票号，说明写正文）或补票 |
| 与 spec 冲突 | `needs-spec-rework` | Spec 裁决 |
| 决策未定 | `needs-decision` | 转人 |
| 票互相矛盾 | `needs-spec-rework` | 合并或重排 |

退回格式（写进票的评论区或 MR 评论）：
```markdown
REJECT: <票号>
原因：验收标准不可验证
证据：「重试要顺滑」无判定条件
建议：改为「P95 重试成功率 > 99%，且失败提示 1 次内出现」
需要：Spec 更新票后重新置 ready-for-agent
```

---

## 8. 所有权（按状态排队）

| 状态 | 归属 | 说明 |
|---|---|---|
| `ready-for-agent` | Dev 队列 | 可认领 |
| `in-progress` / `in-review` | Dev | 进行中 |
| `changes-requested` | Dev 队列 | 返工 |
| `review-approved` | QA 队列 | 待验收 |
| `ready-to-merge` | Merge 队列 | 待合并 |
| `needs-spec-rework` | Spec 队列 | 待改票 |
| `needs-decision` / `hold` | 人 | 待拍板 / 已叫停 |
| `done` | — | 结束 |

### 8.1 合并门禁（Merge Bot 执行）

一个 MR / PR 可以合并，**必须同时满足**：

- [ ] CI 绿（有 pipeline 时）；没有 runner 时，由 Merge Bot 在 MR head SHA 的干净 worktree 里重跑项目测试
- [ ] Review Bot 无未解决 Blocker（票已到过 `review-approved`）
- [ ] QA 结论为 **PASS**（或 **PASS_WITH_RISK** 且风险已记录）
- [ ] 若 `## QA Evidence` 写 `PASS (smoke)`：交接块必须有 `- QA: smoke`；smoke **不豁免** CI 与 head SHA 复测
- [ ] 验收标准全部勾选
- [ ] `ui` 票有 `## QA Evidence`，且含视觉证据（截图 / 录屏）或明确的人工检查记录
- [ ] `ui` 票的 `**Design:**` 引用存在且 sha 可解析（不代表视觉验收，视觉由 owner / QA 负责）
- [ ] 无未解决的 review conversation
- [ ] MR 无冲突，target 是注册表里的默认分支
- [ ] 票 `Status: ready-to-merge`，且没有 `hold` / `needs-decision`

**硬规则：**
- **只有 Merge Bot 可以 merge**；其他 Bot 不得 merge。
- Merge Bot 不改代码、不 rebase、不 force push；冲突或测试失败退回 Dev。
- 人保留 `hold` 叫停权；Merge Bot 看到 `hold` 立即停手。
- 有 P0/P1 缺陷、有 Blocker、CI 红、测试红、未解决 discussion——任一存在即不可合并。

---

## 9. 幂等与去重

每次扫描（定时 / 被叫）**必须**先查，满足任一即跳过：

- [ ] 这张票是否已有 active worker？
- [ ] 是否已有 open MR（`MR:` 非空）？
- [ ] 是否已被别的 Bot 认领 / 状态已被别人推进？
- [ ] 是否被 `hold` 挡住？

重复唤醒是常态，幂等是硬要求。

---

## 10. 审计与可追溯

每张票最终应能回答：
- [ ] 父 spec 链接
- [ ] 交接时间与交接人（Spec Bot）
- [ ] Dev run / worker ID
- [ ] worktree 路径、分支名
- [ ] MR 链接（票内 `**MR:**`）
- [ ] CI 结果
- [ ] 谁 merge 的、什么时候（`done` + MR 记录，Merge Bot 留 SHA）

状态每次变化都随 `.scratch` 一起提交，git history 就是审计链。

---

## 11. 失败模式对照表

| 症状 | 大概率原因 | 谁处理 | 动作 |
|---|---|---|---|
| Dev 不接新票 | 没提交/推送 `.scratch`；Status 不是 ready-for-agent | Spec | 提交推送、核对状态 |
| 重复派工 | 幂等没做 / 状态没先改 | Dev | 先查再派，先改 in-progress |
| worker 跑飞 | 票范围太大 | Spec | 退回再拆 |
| CI 一直红 | 票缺测试约定 | 双方 | 补测试命令 / 退回 |
| Review 收不到 | 状态没置 in-review，或 MR 字段空 | Dev | 开 MR 后同时改状态+填 MR |
| 状态冲突 | 两人同改一张票 | 双方 | pull→改→push；一票一 owner |
| 卡在等决策 | 没清 gate | Spec | 置 needs-decision，找人 |
| 长期无进展 | 超时没设 | Dev | 单票时限，超时升级 |
| 带着 Blocker 合并 | 门禁没跑 | Merge | 只按 §8.1 全绿才 merge；失败退回 |
| 待合并票不动 | MR 冲突、测试红、缺证据 | Merge | 评论 + `changes-requested` 或 `needs-decision` |
| merge 后票没 done | 崩在收口 | Merge | 下一轮只补 CLOSE，不重复 merge |
| 合到错分支 | target 没校验 | Merge | 只允许注册表默认分支 |
| QA 收不到 | 评审通过后没把状态置 `review-approved` | Review | 评审通过即置 `review-approved`，交给 QA |
| Review/QA 收不到触发 | 状态提交在功能分支上，或共享 checkout 不在默认分支 | Dev / Review / QA | 用 `scripts/ticket.sh status` 重写；共享 checkout 切回默认分支 |

---

## 12. 一页速查 + 最小命令

### 状态速查
```
ready-for-agent → in-progress → in-review → review-approved → ready-to-merge → done
                       ▲              │              │
                       └ changes-requested ◀────────┘
```

### 最小命令（在项目仓库根目录）
```bash
# 0. 每次唤醒先同步（.scratch 是共享写）
git pull --ff-only

# 1. 选票 / 读票（local 后端）
scripts/ticket.sh next  --local .scratch/<slug>/issues
scripts/ticket.sh show  <id> --local .scratch/<slug>/issues

# 2. 认领（ready-for-agent → in-progress + 加 assignee）
scripts/ticket.sh claim <id> --local .scratch/<slug>/issues

# 3. 中间状态：status 子命令会校验分支与转移，并自己 commit + push
scripts/ticket.sh status <id> in-review     --note "MR !<n>" --local .scratch/<slug>/issues
scripts/ticket.sh status <id> review-approved --local .scratch/<slug>/issues
scripts/ticket.sh status <id> ready-to-merge  --local .scratch/<slug>/issues
# 默认分支检测顺序：$TICKET_DEFAULT_BRANCH → origin/HEAD → main
# 需要看 MR/PR 的 diff 而不切共享 checkout：
#   GitLab: git fetch origin merge-requests/<iid>/head && git diff main...FETCH_HEAD
#   GitHub: git fetch origin pull/<iid>/head && git diff main...FETCH_HEAD

# 4. 合并（Merge Bot 自动执行；merge-once.sh 按 origin URL 自动分派 gh / glab）
# GitLab：
glab mr note  <mr> -m "..."                        # 门禁失败时留证据
glab mr merge <mr> --remove-source-branch --auto-merge=false --yes
# GitHub（PR）：
gh pr view   <pr> --comments
gh pr merge  <pr> --merge --delete-branch
git pull --ff-only && git log -1 --oneline        # 核对合并结果

# 5. 验收全勾后关票（done）
scripts/ticket.sh close <id> --local .scratch/<slug>/issues --body "MR !<mr> / PR #<pr> merged; tests: <cmd> PASS"

# 6. 退回 ready（返工后重来）
scripts/ticket.sh release <id> --local .scratch/<slug>/issues

# 7. 提交状态变化
#    status 已自己提交推送；只有 claim / release / close / comment 需要手动提交
git add .scratch/ && git commit -m "ticket(<NN>): <state>" && git push

# MR/PR 读取/评论（GitLab 用 glab，GitHub 用 gh；也可用对应 API）
glab mr view  <mr>
glab mr diff  <mr>
glab mr note  <mr> -m "..."
gh pr view    <pr>
gh pr diff    <pr>
gh pr comment <pr> --body "..."
```

> `status`（local 后端）按状态机校验来源状态，拒绝非法转移，并自动 `git pull --ff-only` → commit → push：
> `ready-for-agent→in-progress` 用 `claim`，`in-progress→ready-for-agent` 用 `release`，`→done` 用 `close`，其余迁移用 `status`。
> `hold` / `needs-decision` 可从任意状态进入；退出这两个状态仍需人工改 `**Status:**` 行。
> 当前 checkout 不在默认分支时会拒绝写入；有默认分支的 worktree 时会自动切过去写（或加 `--allow-branch`）。

---

## 附录 A：开工前设置（每个项目一次，GitLab 或 GitHub）

1. 建/指定 GitLab 或 GitHub 仓库，Bot 工作区指向它，`git remote -v` 确认 origin 地址（merge 脚本据此分派 `glab` / `gh`）。
2. `.scratch/` **不要**被 `.gitignore` 忽略；票要随仓库提交。
3. 安装并登录 `glab`（GitLab）或 `gh`（GitHub），`glab mr list` / `gh pr list` 能跑。
4. 把本文件放到项目 `docs/agents/handoff.md`（或加引用），bot 才有依据。
5. 在 `.scratch` 里跑一次 to-spec → to-tickets，验证 `ticket.sh next/claim/close --local`。
6. 用 `./scripts/init-project.sh <slug> <项目路径> [默认分支]` 登记项目、建 5 条定时扫描 automation（Frontier/Review/QA/Merge/Spec 分诊）、写 `ticket-watch` 配置并拉起监听器；全局侧首次跑 `./scripts/init-global.sh`。
7. 冒烟：写票 → claim → 开 MR/PR → in-review → review-approved → ready-to-merge → merge-butler merge → done。

## 附录 B：与技能 / 角色的关系

| 技能或角色 | 产出 | 在本 SOP 中的位置 |
|---|---|---|
| `grill-me` / `grilling` | 需求共识 | 第 2 节之前 |
| `to-spec` | spec（写 `.scratch/<slug>/` 或 docs） | 第 2 节前置 |
| `to-tickets` | `.scratch/<slug>/issues/*.md` | 第 2 节契约 |
| `poteto-mode` | 可选实现风格技能（worker 可按需显式加载；已不再强制，默认用内联 implement/tdd 精简纪律） | 保留可回滚，不再由 Dev 派工强制 |
| `ticket-runner` / `ticket.sh` | 单 agent 全流程：claim → 实现 → close | 不用于五 Bot 编排（票状态归 dev-butler） |
| Review Bot | 评审结论 + Blocker | 第 8.1 合并门禁 |
| QA Bot | 验收矩阵 + PASS/FAIL | 第 8.1 合并门禁 |
