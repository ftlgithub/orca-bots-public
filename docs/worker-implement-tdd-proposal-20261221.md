# 提案：worker 侧用 Matt implement/tdd 精简纪律替换 poteto-mode（含测试 seam 与试点）

| 项 | 值 |
|---|---|
| 版本 | 1.0 |
| 生效日期 | 2026-12-21 |
| 适用范围 | worker 侧 Matt implement/tdd 精简纪律替换 poteto-mode 的提案与试点 |
| 维护者 | 工程负责人 |

> 状态：**owner 2026-12-21 已批准**（chief-butler 起草，2026-12-21；待开 dev item 落地；§4 试点在落地核验后开始）。
> 背景：owner 问「dev worker 实施时 pstack 的 poteto-mode 是否有实质帮助 / 是否需要」，以及「mattpocock 的 implement 技能是否适用」。
> 结论（建议）：**移除 poteto-mode 必读，把 Matt implement/tdd 的承重纪律内联到 pipeline 自有契约；票面增加 `**测试 seam:**`；用一个 dev item 落地，随后拿 3 张真实票做对照。**

## 0. 摘要

1. **不再强制 worker 加载 poteto-mode**：去掉 poteto-mode（11KB）+ 单 playbook + 六条原则叶子 + `deslop` 强制的提示词段；不恢复全量，也不删除全局 poteto 技能文件（保留可随时回滚）。
2. **改用 Matt implement/tdd 的精简纪律**（内联进 `worker-contract.md`，不依赖外部 skill 加载）：
   - 只做票面既定工作、不重新讨论方案；
   - 测试只落在票面预置的公共 seam，红→绿垂直切片，测行为不测实现；
   - 迭代跑受影响测试，收尾全量一次，3 次失败停手报 blocked；
   - worker 内**不跑** Matt 的 `code-review`（交给独立 review-butler + QA）；`deslop` 改为可选。
3. **可观测性替换**：Worker Report 九行第 8 栏 `poteto:` → `tdd:`（按 seam 的「红→绿」证据/跳过原因）；`design-delta:` 不变；`report-check.sh` 硬校验改为 `tdd` + `design-delta`。
4. **票模板新增 `**测试 seam:**`**：spec-butler 拆票时写（1–2 个公共行为边界或 `n/a`）；dev-butler 接收检查/派工 prompt 读取；存量票缺字段由 dispatcher 按模块+项目测试约定在 prompt 里预置（不阻塞现有队列）。
5. **试点**：落地后拿接下来 3 张真实 ready-for-agent 票对照周末基线；指标不劣于基线则保持无 poteto；明显退化则 5 分钟内 `git revert` 回 poteto 版本。

## 1. 依据（为什么不是 poteto、为什么选 implement/tdd）

- **poteto 实测**（周末 12-19~12-20）：15 个 worker 会话中 14 个加载 poteto-mode、10 个调 deslop，13 张票都填了 `poteto:`；但仍有 7 轮 `changes-requested`（03×3、08×2、05/06 各 1），QA 抓到 05/06/08 真实缺陷。poteto 的子 agent、模型路由、swarm/arena、PR/Shipping 已被禁用；剩下六条原则与 worker-contract + review/QA 大量重叠。15 会话合计 130.5M token（约 $1.37 名义；每票含返工 16.3M），与 12-14 基线 11.5M/票同量级，无收益证据。
- **Matt implement**（`~/.agents/skills/implement/SKILL.md` 仅 622B）做的事：读票复述标题 → 在**预约定 seam** 调 `tdd`（红-绿垂直切片）→ 迭代 typecheck/单测、收尾全量一次 → 调 `code-review` → commit。其官方文档强调「不重新讨论方案、只把既定票变成 commit」，角色与 dev worker 高度契合。
- **Matt tdd**（`~/.agents/skills/tdd/SKILL.md`，3.6KB）：测试只打公共 seam；禁止实现耦合（mock 内部/测私有方法）、同义反复断言、水平切片（先批量写想象测试）；每个新行为先红后绿。
- **原样照搬不可行的 4 点**：
  1. 票在本地 `.scratch/<slug>/issues/*.md`（prompt 已给全文），不是 issue tracker；
  2. `tdd` 要求向用户确认 seam，worker 无人可问；
  3. `implement` 在 commit 前调 `code-review`，但 `code-review` 看 `fixed...HEAD` 看不到未提交改动（Matt 文档自认已知坑），且 worker 自评有偏置、与我们的 review-butler 重复；
  4. `implement`/`tdd`/`code-review` 在 `~/.agents/skills/`，worker（OpenCode V1）的 `~/.config/opencode/skills/tdd` 是 pstack 的「TDD Bug Fix」版本，不是 Matt 的 tdd。

因此本方案：**不引入外部 skill 调用依赖**，只把 implement/tdd 的有效文本内联进 pipeline 契约，并解决 4 个不匹配点。

## 2. 目标 / 非目标

**目标**
- 降低 worker 上下文负担：移除 11KB poteto SKILL + 六原则 + playbook 的强制加载，换成 ~15 行实现纪律；
- 前置测试质量：票面预置 seam，worker 按红-绿垂直切片写行为测试，并用 `tdd:` 留证；
- 让试点可量化：`tdd:` 字段替代 `poteto:`，披露测试先失败/反证/跳过原因；
- 可回滚：不改票状态机/锁/合并路径；不改 worker 模型；不删全局技能文件。

**非目标（本次不做）**
- 不在 worker 内引入 `code-review` 子 agent 或任何新子 agent；
- 不给 review-butler 增加 Matt 双轴 Standards/Spec 或 12 条 Fowler smell（可另开 item）；
- 不改模型配置（worker 仍 `opencode-go/deepseek-v4.1-flash`）；
- 不重写历史已关闭票的 `poteto:` 字段（仅新回报用 `tdd:`）；
- 不改 `ticket.sh` 状态机/权限（`**测试 seam:**` 作为文档契约 + dev 接收检查，不写新的 ticket.sh 校验门）。

## 3. 详细改动

### 3.1 `dev-butler/refs/worker-contract.md`

**输出九行模板**（第 8 行替换；其余不变）：

```text
status: done | blocked | failed | question
branch: <branch>
mr: <链接 或 none>
tests: <命令 + 结果>
acceptance: <逐条自检>
risks: <风险 / 未覆盖>
questions: <需要人决策的点>
tdd: <按票面 **测试 seam:** 的红→绿证据：测试入口 + 先失败点 + 修复后通过；跳过写原因与最接近验证；纯 n/a 票写 n/a>
design-delta: <逐项 通过/偏差/未覆盖，引用票面 Design 清单条目；Design 为 n/a 时写 n/a>
```

- `tdd:` 与 `design-delta:` 为必填项，缺失/为空/占位（`<...>`）由 `report-check.sh` 拒绝收口；异常收口写 `tdd: skipped — <原因>`。旧的 `poteto:` 不再校验。
- 删除 `poteto:` 相关说明；`deslop` 改为「可选工具，不强制、不写入回报」。

**新增「实现纪律（Matt implement/tdd 精简版）」章节（worker 读不到本文件，dispatch prompt 必须抄入同样要点）：**

1. **只实现票面既定内容**：先读票面 + `**测试 seam:**`，用一两句复述目标与范围；不重新讨论方案、不改验收标准、不越 `**模块:**`、不新增职责。
2. **测试只打公共 seam**：优先复用/扩展票面 seam 指向的现有测试入口或公共接口（CLI/HTTP/脚本行为）；不 mock 内部协作者、不测私有函数、不同义反复断言。
3. **先红后绿、一次一片**：每个新行为先写最小失败测试并确认失败原因正确，再做最小实现使其通过；不先批量写「想象中」的水平测试；重构不在红绿循环里做。
4. **测试不可行时**：写明原因（如真机/外部服务/厂商镜像不可用），用票面允许的最近似可执行验证（脚本/命令/探针/日志断言）代替；不造假测试、不删/弱化既有断言迁就错误实现。
5. **测试节奏沿用现有 worker-contract**：迭代只跑受影响测试；收尾跑一次全量（tail -25）；同一命令连跑 3 次仍失败 → 停手报 `blocked`。
6. **自查不等于评审**：结束前自查 diff 只含本票、无越界/新依赖/密钥；不调 `code-review`/不派子 agent——review 由 review-butler + review-gate 独立完成，QA 由 QA bot 独立做。

### 3.2 票模板：新增 `**测试 seam:**`

在 `handoff.md` §2 票模板的 `**模块:**` 之后、`**Worktree:**` 之前插入：

```markdown
**测试 seam:** <1–2 个公共行为边界，或 n/a>
```

示例：

```markdown
**测试 seam:** `packaging/tests/delivery.test.sh --check`（退出码/stdout 计数）；`packaging/webui` HTTP `/api/validate`（状态码/JSON）
```

规则：
- 写**可观察行为边界**（脚本/CLI/HTTP/页面交互/导出产物），不写私有函数；1–2 个即可；
- 纯文档/配置/无代码改动的票写 `n/a`；
- 谁写：
  - **新票**：spec-butler 在 TICKETS 阶段按 spec 的 `## Test Plan` 填写；`docs/agents/handoff.md` §5 发布清单与 §6 Dev 接收检查加一条：代码票缺 `**测试 seam:**` → `needs-spec-rework`；
  - **存量 ready/changes-requested 票**（本方案落地时已在队列里的）：不回填票面，由 `dispatch-once.sh` 在 prompt 中给 fallback：「票面未声明 seam：按 `**模块:**` 与项目测试命令先定 1–2 个公共 seam，并在回报 `tdd:` 列出」；
  - `spec-butler/phases/tickets.md` 必填字段列表加入 `测试 seam`（字段模板仍以 `docs/agents/handoff.md` §2 为准）。

### 3.3 `dev-butler/phases/dispatch.md` 与 `dev-butler/scripts/dispatch-once.sh`

**dispatch.md**
- 删除「实现引擎：poteto-mode」整段及「worker 提示词必须包含：poteto-mode 的加载方式」条目；
- 「worker 提示词必须包含」新增：
  - 票面 `**测试 seam:**` 原文（缺失时用 fallback 规则）；
  - 实现纪律 6 条（从 worker-contract 抄入 prompt；worker cwd 是 worktree 读不到 `refs/`）；
- 保留现有测试命令/测试节奏/边界/收口/完成回报要求；九行模板 `poteto` → `tdd`。

**dispatch-once.sh**
- 新增 `TEST_SEAM="$(grep -m1 '^\*\*测试 seam:\*\*' "$FILE" | sed ...)"`（与 MODULE/DESIGN 同处解析）；
- 移除 `## 实现引擎（poteto-mode…）` 段（L171–178）及 `poteto` 回报行；
- 加入 `## 实现纪律（照做）` 精简版 + `## 测试 seam\n<TEST_SEAM 或 fallback>`；
- 完成回报段：`body 九行：... / tdd / design-delta`，`tdd: <...>` 示例；
- 不改变 worktree/branch/claim/worker-start 逻辑。

### 3.4 收口校验与监控

- `dev-butler/scripts/report-check.sh`：`check_field poteto` → `check_field tdd`；注释/输出同步（missing/empty 点名 `tdd`）。
- `dev-butler/phases/monitor.md`：
  - rc=1 固定记 `- tdd: 未回报` / `- design-delta: 未回报`（按输出行），触发一次最小补报；
  - 异常收口必须写 `- tdd: skipped — <原因>`（原 poteto 清单要求删除）。
- `phases/report.md` / `done.md` 等如出现「poteto/九行」描述一并同步（落地前 grep 全仓）。

### 3.5 文档 / 目录 / 技能清单清理

- `handoff.md`（根，规范副本）与 `docs/agents/handoff.md`（仓库副本）：票模板、§5 发布清单、§6 Dev 接收检查、§11 术语表（poteto-mode 条目改为「可选/已不再强制」）；用 `sync-project.sh` 同步各项目 `docs/agents/handoff.md`；
- `spec-butler/phases/tickets.md`：必填字段列表加 `测试 seam`；
- 清理过期描述：`workflow.md`（L41/144/309/347）、`README.md`（L92）、`agent-runbook.md`（L63/74/629/782）、`bot-creation-checklist.md`（L35）、`shared/skills/bot-runtime-ops/SKILL.md`（L77）——poteto-mode 从「必需」改为「可选/不再强制」；历史提案 `docs/poteto-mode-scope-proposal-20261216.md` 不改正文，可加一行「已被 worker-implement-tdd-proposal-20261221 取代」；
- 全局技能文件 `~/.config-v2/opencode/skills/poteto-mode` 与 `~/.config/opencode/skills/poteto-mode` **保留不动**（回滚用）。

### 3.6 测试与验收（dev item 内）

- `scripts/tests/test-report-check.sh`：`poteto` 用例改 `tdd`；缺 `tdd`/空/占位被拒、`tdd: n/a` + `design-delta: n/a` 通过；
- `scripts/tests/test-dispatch-once.sh`：prompt 含 `**测试 seam:**` 解析结果、含 `tdd:` 回报字段、含实现纪律；**断言不再出现 `poteto-mode` / `poteto:`**；缺 seam 票走 fallback 文案；
- `scripts/tests/test-ticket.sh`：Worker Report 持久化 fixture 的 `poteto:` 改 `tdd:`（对应断言同步）；
- `bash scripts/tests/test-all.sh` 全绿；`report-check.sh` 手工矩阵（缺/空/占位/n-a/正常）通过；
- 部署：按 `bot-runtime-ops` 流程把 `dev-butler` 改动同步到 `~/.orca/bots/dev-butler/`（先备份 `.bak-20261221`），`diff` 部署副本与仓库一致；`sync-runtime --check` 0 不一致；`dispatch-once.sh --dry-run` 在现有票上验证 prompt 内容；不立即起 worker。

## 4. 试点与判定

- **对象**：改动部署后的接下来 **3 张真实 `ready-for-agent` 票**（优先覆盖 1 张 backend/脚本 + 1 张 UI/前端；若 12-23 前不足 3 张，按实际完成张数结算，不造票）。
- **基线（12-19~12-20 poteto 收窄版，8 票 / 15 worker 会话）**：
  - `changes-requested` 轮次：7 轮（0.88 轮/票）；有返工票 4/8 = 50%；
  - 中途 QA FAIL 2 张（05/06）；最终 PASS 5/8、PASS_WITH_RISK 3/8；
  - token：130.5M（16.3M/票，含返工）；session 均 8.7M；名义 cost $1.37；
  - UI 票 design-delta 完整 4/4。
- **试点的通过标准（全部满足才建议长期保留无 poteto）**：
  1. 实现/部署验收全绿；`report-check` 硬校验 `tdd`+`design-delta` 生效；新票 `**测试 seam:**` 3/3 存在（或合理 `n/a`）；
  2. 试点票回报 `tdd:` 3/3 完整，含红→绿证据或正当跳过原因；
  3. 无「因 seam 不明确 / 缺 skill」导致的 blocked 或补报；
  4. 不劣于基线：`changes-requested` 总轮次 ≤3（3 票基线折算 ≤2.6）；无因漏明显回归测试导致的 QA FAIL/Blocker；token/票 ≤18M（基线 +10% 内）；design-delta 完整率 100%；
  5. 不劣化交付节奏：单票端到端时长仍在同量级（基线 1.0–5.8h）。
- **立即回滚触发**：≥2 张票因 seam/规则不清返工或卡住；QA 新 FAIL/Blocker 且归因缺测试；`report-check` 误伤正常回报；token 超基线 20%。回滚= `git revert` 该 commit + 恢复备份部署副本（poteto 全局技能未删，5 分钟内可恢复）。
- **试点期间记录**：dev-butler 在 item 评论里逐票记 `seam / tdd 证据 / 返工轮次 / QA 结论 / token`；试点结束由 chief 出 1 页对照给小 owner 拍板：保持无 poteto / 恢复 poteto / 换成真正加载 Matt tdd skill。

## 5. 风险与缓解

| 风险 | 缓解 |
|---|---|
| 弱模型（deepseek-v4.1-flash）不遵守红绿/行为测试纪律 | 规则抄进 prompt（不靠外部 skill）；`tdd:` 硬校验留证；review/QA 仍独立兜底；试点测数据 |
| spec-butler 写 seam 增加拆票负担/写不好 | 只要求 1–2 个公共边界或 `n/a`，handoff 给示例；存量队列由 dispatcher fallback，不阻塞派工 |
| `tdd:` 字段迁移破坏收口 | 只改新回报校验；旧已关闭票不改；`report-check` 测试覆盖缺/空/占位/n-a；先 dry-run 验证 |
| 去掉 poteto 后质量下降 | 试点 3 票有量化对照 + 明确回滚触发；全局技能文件保留；改动集中在一个 commit |
| 文档/部署漂移 | dev 同步部署副本并 `diff`；`sync-runtime --check`；`sync-project.sh` 同步项目 `handoff.md` |

## 6. 需要 owner 拍板

1. 是否同意**移除 poteto-mode 必读**、改用内联的 implement/tdd 精简纪律（`deslop` 降为可选）？
2. 是否同意**票模板新增 `**测试 seam:**`**（新票由 spec-butler 必填，存量票 fallback）？
3. 是否同意**试点 3 张真实票对照**（不达标回滚）？
4. 若要改范围（如：保留 deslop 必跑 / 不合并 `tdd` 字段 / 希望直接上 Matt tdd skill 而非内联），请指出后我调整再开 dev item。

> 批准后：chief 开一个 dev-butler item（含上述文件清单/测试/验收/试点记录），dev 落地并 push；chief 核验部署与 dry-run 后再开始试点计时。
