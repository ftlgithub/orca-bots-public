# 8 Bot 创建清单：5 个常驻流水线 + 3 个旁路（`.scratch` 状态驱动版）

| 项 | 值 |
|---|---|
| 版本 | 1.1 |
| 生效日期 | 2026-12-25 |
| 适用范围 | 在 Orca UI 创建 5 个常驻流水线 Bot + architect / chief / design 3 个旁路 Bot 的步骤与字段 |
| 维护者 | 工程负责人 |
| 相关文档 | [`workflow.md`](./workflow.md)、[`handoff.md`](./handoff.md) |

> 顺序：Spec → Dev → Review → QA → Merge。后者依赖前者产出，别倒着建。
> `architect-butler` / `design-butler` 是**按需**旁路角色，可随时建，不参与这个顺序，也不需要项目扫描 automation；`chief-butler` 跑全局 4 条 automation（每日计划/摘要、停滞观察、停滞告警、watcher 守护），多项目或需要停滞值守时建。
> 所有 `orca bot create` 只是**提议卡片**，需要 owner 点「Create bot」才真正创建。
> 交接模型见 `handoff.md`：票是 `.scratch` 里的本地 markdown，推进靠票的 `Status:`，不依赖托管平台事件。
> 如果不想逐个手工建，优先跑 `./scripts/bootstrap.sh` 或按 [`agent-runbook.md`](./agent-runbook.md) 交给配置 agent；本清单用于逐项核对与手动补建。

---

## 0. 总览

| Bot | slug | 主要触发 | 产出 | 硬门禁 |
|---|---|---|---|---|
| **Spec** | `spec-butler` | 人对话 / Slack `@` / 定时分诊 `needs-spec-rework` | `.scratch/<slug>/` 的 spec + tickets | 交接前过 Definition of Ready |
| **Dev** | `dev-butler` | 定时扫 `ready-for-agent` + `changes-requested` | worktree + MR/PR，票置 `in-review` | 永不 merge |
| **Review** | `review-butler` | 定时扫 `in-review` | 评审 + 票置 `review-approved`/`changes-requested` | 有 Blocker 不放行 |
| **QA** | `qa-butler` | 定时扫 `review-approved` | 验收矩阵/证据 + 票置 `ready-to-merge` | 无 PASS 不放行 |
| **Merge** | `merge-butler` | 定时扫 `ready-to-merge` | 门禁自检 + 复测 + merge + 票置 `done` | 门禁不全不 merge |
| **Architect** | `architect-butler` | 人工 / Slack `@`（无 automation） | ADR、`GLOSSARY.md`、`.scratch/<slug>/architecture.md` | 不改代码、不改票、不 merge |
| **Chief** | `chief-butler` | 全局 4 条 automation（每日计划/摘要、停滞观察、停滞告警、watcher 守护） | `~/.orca/portfolio/plan.md`、摘要与告警 | 只写 plan/摘要，不改票、不抢锁 |
| **Design** | `design-butler` | 人工 / Slack `@`（无 automation） | `docs/design/`、`.scratch/<slug>/design*.md`、设计评审结论 | 不改代码、不改票、不 merge |

> 形象与配色（头像、插图）见 [`bot-family.md`](./bot-family.md)。architect / design 是**按需**旁路角色：先建 Bot 再同步 SOUL，**不要**给它们建项目扫描 automation；chief 的全局 automation 由 `init-global.sh` 统一创建。

---

## 1. 开项目待办（每个项目一次，完成一个勾一个；GitLab / GitHub 均可）

> 这些是「还没做、开项目时才做」的事。做完一项把 `[ ]` 改 `[x]`，随仓库提交。

- [ ] 项目仓库（GitLab 或 GitHub）就绪，Bot 工作区指向它，`git remote -v` 确认。
- [ ] `.scratch/` **不被 `.gitignore` 忽略**（票必须随仓库提交，五个流水线 Bot 才能共享）。
- [ ] 按托管后端安装并登录 `glab`（GitLab）或 `gh`（GitHub），`glab auth status` / `gh auth status` 通过；HTTPS push 需要 credential helper（GitLab：`git config --global credential."https://<你的 GitLab 主机>".helper '!glab auth git-credential'`）。
- [ ] 把本目录 `handoff.md` **v2.6** 覆盖到项目 `docs/agents/handoff.md`。
- [ ] 技能可加载：先跑 `./scripts/install-skills.sh --check`（从仓库 `shared/skills/` 安装到 `~/.agents/skills/`）；`grilling`（可自动加载，显式入口 `grill-me`）；`to-spec`、`to-tickets`（带 `disable-model-invocation: true`，不出现在技能列表，需按 ID 显式加载）；`poteto-mode`（可选/已不再强制 worker 加载，本机 v2 路径 `~/.config-v2/opencode/skills/`，保留作回滚）；`ticket-runner`（单 agent 全流程，五流水线 Bot 编排里不用）。
- [ ] Orca 运行中：`orca status` → `runtimeState: ready`。
- [ ] 记下目标 worktree：`orca worktree ps` 里的 `name:<displayName>`。
- [ ] 项目里 `scripts/ticket.sh` 可执行（`register-project.sh add` 会自动复制；也可按 `agent-runbook.md` 3.1 手动装）。
- [ ] 在 `.scratch` 跑一次 `ticket.sh next / claim / status / close --local`，确认 local 后端可用。
- [ ] 建/启用五条流水线定时扫描 automation：Dev 扫 `ready-for-agent`+`changes-requested`、Review 扫 `in-review`、QA 扫 `review-approved`、Merge 扫 `ready-to-merge`、Spec 扫 `needs-spec-rework`（推荐 `./scripts/init-project.sh <slug> <项目路径>` 一键创建；命令见 agent-runbook.md §5）。
- [ ] 项目里的 `ticket.sh` 支持 `status`：`scripts/ticket.sh status <票> <新状态> --local .scratch/<slug>/issues`（校验转移并自动提交推送）。
- [ ] 跑一次端到端冒烟：写票 → claim → 开 MR → `in-review` → `review-approved` → `ready-to-merge` → merge-butler merge → `done`。

> 没有现成项目仓库也行：以上步骤等真正开工时再做，bot 先建好、SOUL 先就位即可。

---

## 2. 通用约定

| 项 | 约定 |
|---|---|
| 名称 | ASCII slug：`spec-butler` / `dev-butler` / `review-butler` / `qa-butler` / `merge-butler` / `architect-butler` / `chief-butler` / `design-butler` |
| agent | `opencode2`（新建 Bot 默认用它；项目扫描 automation 统一显式 `--agent opencode2`） |
| 项目 | 不绑定单一 repo；读 `~/.orca/bot-projects.md`，任务带 `project: <slug>`，命令用绝对路径（模型 C） |
| worktree | 可选。绑定只影响默认 cwd；多项目时建议不绑定，靠注册表 + 绝对路径 |
| SOUL | 创建后替换成对应草稿 |
| 触发 | **定时扫描**（不依赖托管平台事件）；Spec 用对话 / Slack `@`；Architect / Design 只用人工，不建 automation；Chief 跑全局 4 条 automation；每项目一套 5 条扫描 automation |
| 结果 | 状态回写票；通知走 `orca orchestration send` |
| 提交 | 改票状态一律 `git pull --ff-only` → 改 → `git add/commit/push` |

---

## 3. 逐个创建

### 3.0 多项目模型（C）

五个常驻流水线 Bot 是**角色**，不是项目实例；`architect-butler` / `chief-butler` / `design-butler` 是旁路角色，同样不绑定项目，且不在状态机里（chief 读注册表做跨项目统筹）。项目通过注册表关联：

1. 在 `~/.orca/bot-projects.md` 登记 `slug → 绝对路径 / remote / 默认分支`
2. 所有消息、automation prompt、交接记录第一行写 `project: <slug>`
3. 每项目单独建一套 dev/review/qa/merge/spec 扫描 automation，名称带 slug，precheck 走 `$HOME/.orca/bin/scan-claim.sh`（dev 走 `dev-precheck.sh <项目路径>`，多一条卡票对账），只读本地 `.scratch`
4. 一个 chat 只做一个项目；票的状态只写项目仓库的 `.scratch`

详细步骤见 [`multi-project-setup.md`](./multi-project-setup.md)。

> 下面的创建命令里 `--worktree` 可省略；保留时用 `path:<项目绝对路径>`，不要用相对名。

### 3.1 Spec Bot

```bash
orca bot create --offer \
  --name spec-butler \
  --purpose "把模糊需求变成 .scratch 里的 spec 和 tickets。" \
  --template spec-drafts \
  --agent opencode2 \
  --watches "Slack @、人直接对话" \
  --does "分轮 grill → 写 spec → 拆 tickets（local .scratch）→ 提交推送" \
  --reports "每阶段结束回帖：spec 路径 / ticket 清单 / 阻塞关系" \
  --worktree path:<repo-dir>
```

**触发**：不需要 automation。人对话或 Slack `@` 直接唤醒；不依赖 `issue_created` 事件。

**创建后替换 SOUL：**
```bash
cp <draft-dir>/spec-butler/SOUL.md ~/.orca/bots/spec-butler/SOUL.md
```

---

### 3.2 Dev Bot

```bash
orca bot create --offer \
  --name dev-butler \
  --purpose "把 .scratch 里 ready-for-agent 的 tickets 变成可评审的 MR/PR。" \
  --agent opencode2 \
  --watches "定时扫 ready-for-agent / changes-requested、worker 完成" \
  --does "SCAN → PLAN → DISPATCH → MONITOR → REPORT" \
  --reports "run 汇总 + MR 链接 + 卡点 + 下一步" \
  --worktree path:<repo-dir>
```

**触发（定时扫描，事件不适用）：**
创建命令不在这里重复——统一见 [`agent-runbook.md`](./agent-runbook.md) §5.1（含 3 分钟节奏、认领锁 precheck、`--model`）。

**创建后替换 SOUL：**
```bash
cp <draft-dir>/dev-butler/SOUL.md ~/.orca/bots/dev-butler/SOUL.md
```

> precheck 只读本地 `.scratch`，不执行 `git pull`：票状态由 Bot 先在本地改、commit、push，本地即源头。前提是状态只在本 checkout 改，不要在 GitLab / GitHub 网页或另一台机器上直接改 `**Status:**`。

---

### 3.3 Review Bot

```bash
orca bot create --offer \
  --name review-butler \
  --purpose "独立评审每个 MR/PR：找问题、留证据、给建议；不改代码、不合并、不自评。" \
  --template pr-review \
  --agent opencode2 \
  --watches "定时扫 in-review、人 @、Dev 通知" \
  --does "读上下文 → 按维度评审 → inline note → 票置 review-approved/changes-requested" \
  --reports "review 正文 + Blocker 清单 + 风险" \
  --worktree path:<repo-dir>
```

**触发（定时扫 `in-review`）：**
见 [`agent-runbook.md`](./agent-runbook.md) §5.2。

**创建后替换 SOUL：**
```bash
cp <draft-dir>/review-butler/SOUL.md ~/.orca/bots/review-butler/SOUL.md
```

---

### 3.4 QA Bot

```bash
orca bot create --offer \
  --name qa-butler \
  --purpose "独立验证验收标准：给证据、给结论、给可复现缺陷；不改产品代码、不放行。" \
  --agent opencode2 \
  --watches "定时扫 review-approved、发布候选、定时回归" \
  --does "拆用例 → 隔离环境执行 → 留证 → 票置 ready-to-merge / changes-requested" \
  --reports "验收矩阵 + 缺陷 + 未覆盖风险" \
  --worktree path:<repo-dir>
```

**触发：**
见 [`agent-runbook.md`](./agent-runbook.md) §5.3（待验收扫描）和 §5.6（夜间回归，可选）。

**创建后替换 SOUL：**
```bash
cp <draft-dir>/qa-butler/SOUL.md ~/.orca/bots/qa-butler/SOUL.md
```

---

### 3.5 Merge Bot

```bash
orca bot create --offer \
  --name merge-butler \
  --purpose "把 ready-to-merge 的 MR/PR 按门禁合进默认分支：复测、merge、置 done、清理；不改代码。" \
  --agent opencode2 \
  --watches "定时扫 ready-to-merge、合并失败、卡在收口的票" \
  --does "门禁自检 → 在 MR/PR head SHA 复测 → merge → 票置 done → 清理 worktree/分支" \
  --reports "合并了什么、测试结果、失败卡在哪"
```

**触发（错开在 QA 之后）：**
见 [`agent-runbook.md`](./agent-runbook.md) §5.4。

**创建后替换 SOUL：**
```bash
cp <draft-dir>/merge-butler/SOUL.md ~/.orca/bots/merge-butler/SOUL.md
```

> 这是**全自动合并**：没有人类 approve 这一步。门禁靠状态链（Review 的 `review-approved` + QA 的 `ready-to-merge`）、验收框全勾、无未解决 discussion、以及 merge-butler 在 MR/PR head SHA 上重跑测试。人随时可以把票改成 `hold` 叫停。

---

### 3.6 Architect Bot（按需，可不建）

```bash
orca bot create --offer \
  --name architect-butler \
  --purpose "按需做系统设计：定模型、定结构、记 ADR；不改代码、不改票、不 merge。" \
  --agent opencode2 \
  --watches "人工对话、Slack @、里程碑点名" \
  --does "INTAKE → SURVEY → DESIGN → RECORD → HANDOFF；写 ADR / GLOSSARY / architecture.md" \
  --reports "结论 + 产出路径 + 待办 + 未决" \
  --worktree path:<repo-dir>
```

**触发**：**不建 automation**。人直接对话或 Slack `@`；不响应票的 `Status:` 变化。

**创建后替换 SOUL：**
```bash
cp <draft-dir>/architect-butler/SOUL.md ~/.orca/bots/architect-butler/SOUL.md
```

> 不进状态机：不改 `spec.md`、不改 tickets、不改 `Status:`。`docs/adr/` 与 `GLOSSARY.md` 由它独占写入；已有 `Accepted` 的 ADR 只能新开条目 supersede，不能重写。

---

### 3.7 Chief Bot（项目统筹，全局 automation）

> 多项目或需要停滞值守时建；单项目也可以建，但每日排序的意义有限。契约见 `chief-butler/refs/`。全局 4 条 automation 依赖它，没建 chief 前 `init-global.sh` 会失败或跳过。

```bash
orca bot create --offer \
  --name chief-butler \
  --purpose "跨项目的项目统筹：给方向、定项目、排优先级；只写 plan，不派工。" \
  --agent opencode2 \
  --watches "每日计划/摘要、每 2 小时停滞观察、停滞告警、watcher 守护" \
  --does "汇总各项目状态与待拍板 item → 排序 → 写 ~/.orca/portfolio/plan.md → 增量摘要" \
  --reports "一屏摘要：先看三件、标红、项目变化"
```

**创建后替换 SOUL 并同步：**
```bash
cp <draft-dir>/chief-butler/SOUL.md ~/.orca/bots/chief-butler/SOUL.md
<draft-dir>/scripts/sync-runtime.sh --bot chief-butler
```

**触发（全局 4 条 automation，由 `init-global.sh` 创建）：**

```bash
./scripts/init-global.sh          # 每日计划/摘要、停滞观察、停滞告警、watcher 守护
./scripts/init-global.sh --sync   # 模型/prompt 有更新时重跑
```

> 模型来自 [`scripts/model-config.env`](./scripts/model-config.env)（`CHIEF_PLAN_MODEL`、`WATCHER_GUARD_MODEL`；chief 会话模型 `CHIEF_BOT_MODEL` 当前留空不限制）。两条 `runsIn=chat` 的停滞 automation 继承 chief chat 模型，不能单独设 `--model`。唯一的写权限是 `~/.orca/portfolio/plan.md` 和它自己的 item。`override.md` 由人写，永远优先于 plan。

---

### 3.8 Design Bot（设计管家，按需，可不建）

> 只在有 UI 工作、且需要一个独立的设计判断时才有意义。契约见 `design-butler/refs/`。

```bash
orca bot create --offer \
  --name design-butler \
  --purpose "按需做 UI/UX：定方向、守设计系统、独立评审实际页面；不改代码、不改票、不 merge。" \
  --agent opencode2 \
  --watches "人工对话、Slack @、spec/review 转交" \
  --does "INTAKE → CONTEXT → DIRECTION / REVIEW → RECORD → HANDOFF；写 docs/design/ 与 .scratch/<slug>/design*.md" \
  --reports "结论 + 产出路径 + 待办 + 未决"
```

**模型**：需要看图（截图、设计稿导出），使用 `scripts/model-config.env` 的 `DESIGN_BOT_MODEL`（默认 `open-design/deepseek-v4.1-flash`）；不能换成纯文本模型。建 bot 时同步更新 `bot-model-plan.md` §10 的对应行。

**触发**：**不建 automation**。人直接对话 / Slack `@`；spec 在 PROTOTYPE 后转交；review/owner 在 MR/PR 进入 `in-review` 后转交。

**创建后替换 SOUL 并同步：**
```bash
cp <draft-dir>/design-butler/SOUL.md ~/.orca/bots/design-butler/SOUL.md
<draft-dir>/scripts/sync-runtime.sh --bot design-butler
```

> 不进状态机：不改票的 `Status:`。UI 评审结论是建议，状态由 review-butler 或 owner 改。design-contract 仍归 spec；`GLOSSARY.md` / `docs/adr/` 仍归 architect。

---

## 4. 为什么用状态扫描，不用事件

- 不依赖托管平台事件：票的 `Status:` 存在 `.scratch`，提交进项目仓库，五个流水线 Bot 共享——**它就是编排总线**。
- 每个 Bot 定时扫描自己负责的状态；`--precheck` 直接 grep 本地 `.scratch`，没票就不跑，连模型都不调用。
- 票状态由 Bot 先在本地改、commit、再 push，所以本地就是源头；Bot 真正开跑时才 `git pull`，并以 pull 后的状态为准做幂等判断。
- MR/PR 只是票里 `**MR:**` 挂的产物；GitLab / GitHub 只承担读 MR/PR / 回评论，不承担触发。

---

## 5. 创建后验收（每个 Bot 的 smoke test）

| Bot | 测试动作 | 期望 |
|---|---|---|
| **Spec** | 对话给它一个需求 | 复述需求 + 确认 repo + 写 `.scratch/<slug>/` 下的 spec/tickets |
| **Dev** | 一张票 `Status: ready-for-agent` | 认领（→`in-progress`）、派 worker、开 MR/PR 后置 `in-review` |
| **Review** | 一张票 `Status: in-review` + MR/PR 链接 | 留 note、给结论、票置 `review-approved`/`changes-requested` |
| **QA** | 一张票 `Status: review-approved` | 产出验收矩阵+证据、勾验收框、置 `ready-to-merge` 或 FAIL |
| **Merge** | 一张票 `Status: ready-to-merge` + 可合并 MR/PR | 门禁报告、复测结果、merge 后票置 `done`；门禁不过则退回 |
| **Architect** | 对话「这个模块该怎么拆？」 | 先判命中；命中则给 2–3 个方案 + 推荐，确认后写 ADR / architecture.md；不命中则明确回绝 |
| **Chief** | 手动跑一轮每日计划/摘要，或在 override 里 `hold` 一个项目 | plan 表里没有该项目；删掉 plan.md 后 dev 回到老行为 |
| **Design** | 给一个 UI MR/PR，要求设计评审 | 打开实际页面、截图、给检查表与结论；不改票、不改代码 |

**通用检查：**
```bash
orca bot list                 # 五个常驻流水线都在；architect-butler / chief-butler / design-butler 为旁路（chief 跑全局 automation）
orca bot chats --bot <name>   # 有 Home Chat
orca automations list         # 扫描任务在（可 disabled）
orca automations runs         # 跑过没有、结果如何
```

---

## 6. 一键脚本（替换变量后执行）

```bash
#!/usr/bin/env bash
set -euo pipefail
REPO_WT="name:<repo-worktree>"
DRAFT_DIR="<draft-dir>"

for spec in "spec-butler|spec-drafts|把模糊需求变成 .scratch 里的 spec 和 tickets。" \
            "dev-butler||把 .scratch 里 ready-for-agent 的 tickets 变成可评审的 MR/PR。" \
            "review-butler|pr-review|独立评审每个 MR/PR。" \
            "qa-butler||独立验证验收标准：给证据、给结论。" \
            "merge-butler||把 ready-to-merge 的 MR/PR 按门禁合并、置 done、清理。" ; do
  IFS='|' read -r name tpl purpose <<<"$spec"
  args=(--name "$name" --purpose "$purpose" --agent opencode2 --worktree "$REPO_WT")
  [ -n "$tpl" ] && args+=(--template "$tpl")
  orca bot create --offer "${args[@]}"
done

# 接受后替换 SOUL
for b in spec-butler dev-butler review-butler qa-butler merge-butler; do
  cp "$DRAFT_DIR/$b/SOUL.md" "$HOME/.orca/bots/$b/SOUL.md"
done

# 旁路 Bot 按需单独建；建了再执行：
# architect-butler / design-butler：复制 SOUL 并 sync-runtime.sh --bot <name>
# chief-butler：复制 SOUL 后跑 ./scripts/init-global.sh 创建全局 4 条 automation
```

---

## 7. 常见坑

| 坑 | 说明 | 对策 |
|---|---|---|
| 还在等平台事件 | 不依赖托管平台事件 | 用定时扫描 `Status:` |
| 扫描永远为空 | 票没提交/推送，或 `.scratch` 被 gitignore | `git add .scratch && push`，检查 `.gitignore` |
| 状态改了别人没看到 | 只在本地改，没 push | pull→改→push，一票一 owner |
| 两人同改一张票 | 并发写 | 各状态单一 owner；冲突就重扫 |
| `glab` / `gh` 没装 | review/qa 读不到 MR/PR | 按后端 `glab auth login` 或 `gh auth login` |
| 自己 push 不触发 | 这里已不依赖触发 | 定时扫描兜底 |
| 中间状态改不了 | 项目里的 `ticket.sh` 是旧副本（无 `status`），或转移不合法 | 用 `status`（合法转移见 `handoff.md` 第 12 节）；`hold`/`needs-decision` 退出时手改 `**Status:**` |
| SOUL 不生效 | 创建后是默认 SOUL | 覆盖 `~/.orca/bots/<name>/SOUL.md` 后重启该 bot |

---

## 8. 创建顺序总结

```
1. spec-butler   ← 先有票
2. dev-butler    ← 才能派工
3. review-butler ← 才有 MR/PR 可评
4. qa-butler     ← 才有 MR/PR 可验
5. merge-butler  ← 才有 MR/PR 可合

chief-butler     ← 全局 4 条 automation 依赖；init-global.sh 之前建好
architect-butler ← 按需，任何时刻；不参与上面的顺序
design-butler    ← 按需，任何时刻；不参与上面的顺序
```

**每建一个，先跑 smoke test，再建下一个。** 不要五个流水线 Bot 一起建完再调，出问题很难定位。
