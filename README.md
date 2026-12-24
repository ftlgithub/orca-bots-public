# Orca Bots

五个常驻流程 Bot 的 SOUL（router）+ `phases/`、`refs/` + 三个按需 Bot（架构师 / 项目统筹 / 设计管家）+ 合并/派工脚本 + 运行时工具 + 配套文档。

| 需求分析师 | 架构师管家（按需） | Dev 管家 | Review 管家 | QA 管家 | 合并管家 |
|---|---|---|---|---|---|
| <img src="assets/bots/spec-butler.jpg" width="110" alt="需求分析师（spec-butler）"> | <img src="assets/bots/architect-butler.jpg" width="110" alt="架构师管家（按需）"> | <img src="assets/bots/dev-butler.jpg" width="110" alt="Dev 管家"> | <img src="assets/bots/review-butler.jpg" width="110" alt="Review 管家"> | <img src="assets/bots/qa-butler.jpg" width="110" alt="QA 管家"> | <img src="assets/bots/merge-butler.jpg" width="110" alt="合并管家"> |

> 形象规范见 [`bot-family.md`](./bot-family.md)；`assets/bots/` 也收有 `chief-butler` 等新形象图，校验见该目录 README 与 `scripts/check-bot-icons.sh`。

## 当前状态（2026-12-22）

- **8 个 Bot**：五个常驻流程 Bot（`spec` / `dev` / `review` / `qa` / `merge`）+ 三个按需 Bot（`architect-butler`、`chief-butler`、`design-butler`）。按需 Bot 不参与 `.scratch` 票状态机；当前 `chief` 有每日计划/摘要、每 2 小时停滞观察、停滞告警三条 automation（后两条继承 chief chat），`architect` / `design` 无 automation。
- 交接 SOP 为 `handoff.md` **v2.5**，流程总览为 `workflow.md` v1.5；SOUL 均为「常驻 router + `phases/` + `refs/`」，共享规则来自 `shared/refs/`，共享技能来自 `shared/skills/`。`phases/` 只写项目增量，GRILL / SPEC / TICKETS 方法正文来自仓库 `shared/skills/`（`scripts/install-skills.sh` 安装到 `~/.agents/skills/`）。
- worker 侧已改为内联的 Matt implement/tdd 精简纪律（不再强制加载 `poteto-mode`，保留作回滚），票面新增 `**测试 seam:**` 契约，见 `docs/worker-implement-tdd-proposal-20261221.md` 与 `dev-butler/refs/worker-contract.md`。
- **多项目模型 C**：按 `~/.orca/bot-projects.md` 登记。文档快照见 `bot-model-plan.md` §10.2：6 个项目（`acme-ext`、`acme-mobile`、`acme-lib`、`orca-bots`、`acme-plugin`、`acme-api`）共 35 条 automation（每项目 5 条扫描 = 30，另加 S3 shadow、watcher 守护与 chief 3 条）。
- **模型**：spec / dev / QA / chief 及 worker 走 `open-design`（`deepseek-v4.1-flash`，chief 为 `-1214`），review / merge 走 `opencode-go/hy4-flash`，architect 为 `open-design/deepseek-v4-pro`（effort high）；模型单一源是 `scripts/model-config.env`，完整矩阵与已知漂移见 `bot-model-plan.md` §10。不再把 free 模型接回 automation。
- 事件驱动加速器 `ticket-watch`、停滞巡检 `stall-watch` / `stall-notify`、认领锁 `scan-claim.sh`、通知闸门 `notify.sh`、runtime-effective 读取器 / 健康检查 / 回滚均已入库并有测试；锁机制见 `docs/locks.md`。

工作模型：
- 项目是**私有 GitLab 仓库**；需求经 `grill-me → to-spec → to-tickets` 产出 spec + tickets 到项目 `.scratch/<slug>/`，**提交进 GitLab**。
- 交接契约 = `.scratch/<slug>/issues/*.md` 里的票；推进 = 票的 `Status:` 字段；GitLab MR 只是票里 `**MR:**` 挂的产物。
- 触发 = 定时扫描票状态（GitLab 没有 Orca 事件）+ ticket-watch 事件加速（扫描仍是兜底）；不依赖 GitHub / Linear / Orca Cloud。
- **多项目模型 C**：五个常驻 Bot 与按需 Bot 都是共享角色，不绑定单一项目；项目登记在 `~/.orca/bot-projects.md`，任务带 `project: <slug>`，每个项目单独一套扫描 automation。见 [`multi-project-setup.md`](./multi-project-setup.md)。

| Bot | 定位 | 触发 | 模型（bot-model-plan §10） |
|---|---|---|---|
| `spec-butler` | 需求分析师：接单 → grill → spec / prototype → tickets；扫退回票分诊 | 人对话 / Slack `@`；定时扫 `needs-spec-rework` | `open-design/deepseek-v4.1-flash` |
| `dev-butler` | Dev 管家：扫票 → 规划 / 派 worker → 开 MR → 收口 | 定时扫 `ready-for-agent` + `changes-requested` + `in-progress` 超时对账 | `open-design/deepseek-v4.1-flash`（worker 同） |
| `review-butler` | Review 管家：读 diff、找 Blocker、评 GitLab MR | 定时扫 `in-review` | `opencode-go/hy4-flash` |
| `qa-butler` | QA 管家：验收矩阵、E2E / 回归、证据 | 定时扫 `review-approved`；可选 `夜间回归` | `open-design/deepseek-v4.1-flash`（V1 agent） |
| `merge-butler` | 合并管家：门禁 + 复测 → merge → `done` → 清理 | 定时扫 `ready-to-merge` | `opencode-go/hy4-flash`（V1 agent） |
| `architect-butler` | 按需架构师：定模型、定结构、记 ADR / GLOSSARY；不进状态机 | 人工 / Slack `@`；无 automation | `open-design/deepseek-v4-pro`（effort high） |
| `chief-butler` | 项目统筹：跨项目排优先级、写 plan；值守只读上报、故障点名架构师；不派工不改票 | 每日 9:00 / 18:00（`chief-precheck.sh`）；停滞告警 | `open-design/deepseek-v4.1-flash-1214` |
| `design-butler` | 按需设计管家：UI/UX 方向、状态矩阵、设计系统、独立评审；不改票 | 人工 / Slack `@`；无 automation | `DESIGN_BOT_MODEL`（单一源默认 `open-design/deepseek-v4.1-flash`） |

## 文件

| 文件 / 目录 | 用途 |
|---|---|
| `spec-butler/SOUL.md` | Spec Bot：接单 → grill → `.scratch` spec / prototype / tickets；扫退回票分诊 |
| `architect-butler/SOUL.md` | 架构师 Bot：按需定模型、定结构、记 ADR；不进状态机 |
| `chief-butler/SOUL.md` | 项目统筹：跨项目给方向、定项目、排优先级；只写 plan，不派工；值守告警只读 |
| `design-butler/SOUL.md` | 设计管家：按需定 UI/UX 方向、守设计系统、独立评审；不改票 |
| `dev-butler/SOUL.md` | Dev Bot：扫 `.scratch` 票 → 派 worker → 开 MR → 置 `in-review` |
| `review-butler/SOUL.md` | Review Bot：扫 `in-review` → 评 GitLab MR → 置状态 |
| `qa-butler/SOUL.md` | QA Bot：扫 `review-approved` → 验收 GitLab MR → 置状态 |
| `merge-butler/SOUL.md` | Merge Bot：扫 `ready-to-merge` → 门禁 + 复测 → merge → `done` → 清理 |
| `<bot>/phases/` | 各阶段细则：进入阶段时按 SOUL 路由表读取；只写项目增量，方法正文在全局技能 |
| `<bot>/refs/` | 跨阶段共享参考：按需读取 |
| `dev-butler/scripts/` | Dev 可执行脚本：`dispatch-once.sh`（派工）、`plan-gate.sh`（DAG / plan 闸门）、`report-check.sh`（回报校验） |
| `merge-butler/scripts/` | 合并管家可执行脚本：`merge-once.sh`（一票一条命令）、`merge-gate.sh`、`merge-verify.sh` |
| `shared/refs/execution.md` | 各 Bot 共用执行规范源，同步时镜像到每个 Bot 的 `refs/`（读文件、跑测试、写结论） |
| `shared/skills/bot-runtime-ops/SKILL.md` | 仓库自有共享技能：运行时同步 / 已有项目刷新 / 新项目初始化操作手册；同步时镜像到各 Bot 的 `skills/` |
| `handoff.md` | 交接 SOP v2.5：`.scratch` 票契约 + GitLab MR + 状态机 + 合并门禁 + QA 分级 |
| `workflow.md` | 流程俯瞰图：角色、状态机、端到端、触发、合并门禁、现状、已知边界 |
| `mechanism.md` | 运行机制详细版：驱动层、认领锁、票契约、端到端时间线、并发三道闸、事件监听器、失败模式 |
| `docs/locks.md` | 扫描认领锁实现与运行方式：锁结构、命令、三条触发通道、抢锁/回收判定表 |
| `docs/runtime-notify.md` | manual / 读失败通知 run 的接线：标记、通知闸门 prompt 片段与部署顺序 |
| `docs/design-skills-bridge.md` | 将 Trae CN 设计库与技能桥接到 opencode 的 `~/.agents/skills/` 操作手册 |
| `docs/agents/handoff.md` | 项目内 `docs/agents/handoff.md` 的源副本 |
| `docs/*proposal*.md` | 提案记录：poteto-mode 范围、票状态断点、worker implement/tdd 替换方案 |
| `events.md` | `events.jsonl` v1 契约：字段、枚举、追加写、读取上限；本地文件，不进 git |
| `bot-creation-checklist.md` | 创建清单：八个 Bot 的创建命令、开项目前置设置、冒烟测试 |
| `bot-family.md` | 管家家族形象规范：六个核心角色的配色、道具与 Bot 映射 |
| `assets/bots/` | 管家形象图标与校验说明；命名 = Bot slug，规格见该目录 README |
| `multi-project-setup.md` | 多项目模型 C：注册表格式、每项目 automation、并发隔离、换机器 |
| `token-usage.md` | Token 用量实录：每个 Bot 单次会话量、一张票端到端、复测口径 |
| `bot-model-plan.md` | 模型分配与**现行矩阵**：8 个 Bot、worker、35 条 automation 各用什么模型、做什么用，全部落点与维护规则（§10 / §9）；历史选型见 §0–§8 |
| `acme-plugin.md` | 流水线插件设计草案：需求与功能总览、可观测看板/账本、编排画布、`pipeline.yaml` 显式边、运行时模型、分期计划、已验证事实与风险 |
| `acme-plugin-grill.md` | 流水线插件的 GRILL 提纲：第一个 spec 的范围、不做清单、已定约束、6 项待拍板、UX/数据契约素材、验收草案 |
| `acme-plugin-specs.md` | 流水线插件的 Spec 规划：S1–S6 的范围、依赖、门禁与 21 项决策归属 |
| `acme-plugin-spec-butler-prompts.md` | S3–S6 交给 spec-butler 的提示词总览与发送顺序 |
| `acme-plugin-spec-butler-prompts/` | S3–S6 可直接发送的单 spec 提示词文本（`s3-runtime-effective.txt` 等） |
| `turn-optimization.md` | 轮数优化讨论稿：实测耗时与成本、三个习惯的代价、按收益排序的动作与目标值 |
| `scripts/README.md` | `scripts/` 目录总览、逐脚本用途/调用方/部署状态表、脚本结构关系图与索引防漂移约定（item 96） |
| `scripts/sync-runtime.sh` | 把 SOUL + 各自的 `phases/`、`refs/`、`scripts/`、`shared/`（含 `refs/`、`skills/`）+ `RUNTIME_TOOLS`（23 项）同步到本机运行时；可选 `--project` 同步 handoff.md |
| `scripts/init-project.sh` | 新项目初始化：handoff/.scratch、登记、ticket 脚本、5 条 automation、watcher；`--sync` 刷新已有项目；`--nightly` 加夜间回归 |
| `scripts/sync-project.sh` | 按 slug 刷新已登记项目（等价 `init-project.sh <slug> <path> --sync`）：项目脚本、automation prompt/model/precheck、watcher |
| `scripts/register-project.sh` | 登记 / 校验项目注册表：`add`、`check`、`list`、`remove`；`add` 时自动安装 `scripts/ticket.sh` 与 `scripts/predicates.sh` |
| `scripts/model-config.env` | 模型配置单一源：worker / Bot / automation 期望模型；sync 部署到 `~/.orca/bin/` |
| `scripts/scan-claim.sh` | 扫描认领锁入口：`claim` / `claim-stale` / `round` / `renew` / `release` / `status` / `identify` |
| `scripts/dev-precheck.sh` | Dev Frontier precheck：worker 满员 / DAG / plan 闸门 + `claim` / `claim-stale` |
| `scripts/chief-precheck.sh` | chief-butler precheck：输入变化或 plan 缺失/过期才唤醒 |
| `scripts/ticket-watch.sh` | 事件驱动加速器：监听 `.scratch` 票的 `**Status:**` 变化，立刻触发下游 Bot（扫描仍是兜底） |
| `scripts/ticket.sh` | 票状态机单写者：选票 / claim / status（端口 + round）/ comment / release / close；分发到各项目 `scripts/` |
| `scripts/predicates.sh` | 共享 predicate 单一源：状态转移表、端口→目标、硬编码 scan/write 表 |
| `scripts/effective.sh` / `scripts/pipeline` | runtime-effective 读取器与 pipeline 启动器 |
| `scripts/notify.sh` / `scripts/qa-tier.sh` / `scripts/review-gate.sh` / `scripts/ticket-brief.sh` | 通知闸门 / QA 分档与预算 / review 未 resolve 线程预闸 / review·QA 机械取证 |
| `scripts/stall-watch.sh` / `scripts/stall-notify.sh` / `scripts/zombie-reap.sh` | 停滞巡检、限频告警出口、僵尸 session 清理 |
| `scripts/runtime-health.sh` / `scripts/runtime-rollback.sh` / `scripts/shadow-watch.sh` | 每日健康与模型比对 / 配置回滚 / S3 shadow 采样 |
| `scripts/check-bot-icons.sh` | 校验 `assets/bots/` 的 Bot 图标：命名、格式、正方形、≥512px |
| `scripts/tests/test-ticket-watch.sh` | `ticket-watch.sh` 自检：路由 / 去重 / 抢锁 / 失败释放 / 常驻；不碰真实 Orca |
| `scripts/tests/test-all.sh` | 全量测试入口：串行跑 `scripts/tests/test-*.sh` 与 `acme-plugin/scripts/test.sh`，汇总各套通过 / 失败、任一失败 exit 1；`test-acceptance.sh` 执行结构断言、四份 `ticket.sh`/`predicates.sh` sha256 与文档命令（根 `scripts/test-all.sh` 仅兼容薄入口） |
| 其余 `scripts/*.sh` / `scripts/tests/*.sh` | 逐脚本用途、调用方、部署状态与测试覆盖见 [`scripts/README.md`](./scripts/README.md)（由 `test-scripts-index.sh` 防漂移） |
| `templates/bot-projects.md` | `~/.orca/bot-projects.md` 的模板，首次登记时自动复制 |
| `agent-runbook.md` | Agent 执行手册：同步、登记项目、建 automation、冒烟、锁与通知排障、失败处理、换机器 |

## 同步到运行时

```bash
./scripts/sync-runtime.sh --check                 # 只检查是否一致
./scripts/sync-runtime.sh                         # 同步五个常驻 Bot + 三个按需 Bot（若已创建）
./scripts/sync-runtime.sh --bot dev-butler        # 只同步一个
./scripts/sync-runtime.sh --project /abs/path     # 额外同步 handoff.md 到项目
./scripts/sync-runtime.sh --dry-run               # 只看会改什么
```

SOUL 是常驻路由，阶段细则在 `phases/`，共享规则在 `refs/`（含 `shared/refs/` 镜像），共享技能在 `skills/`；同步会一并部署 `RUNTIME_TOOLS` 到 `~/.orca/bin/`，否则 Bot 读不到阶段文件、锁或 precheck。只改模型时先改 `scripts/model-config.env`，再按 `bot-model-plan.md` §10.5 同步 live 配置。

**改 Bot 行为的入口只有本仓库**：改 `SOUL.md` / `phases/` / `refs/` / `<bot>/scripts/` / `shared/` / `scripts/` → `--check` → 同步 → 开新 chat。`--check` 发现运行时那份更新时会标「运行版较新」，表示有改动没回流仓库，先合并再同步，别直接用运行版覆盖。改了 `ticket-watch.sh` / `stall-watch.sh` 需重启对应常驻进程。

**技能说明**：
- 方法技能 `grilling`、`to-spec`、`to-tickets` 已从上游 `mattpocock/skills`（MIT，见 `NOTICE`）vendor 进 `shared/skills/`；`scripts/install-skills.sh`（`bootstrap.sh` 会自动调用）把它们安装到 `~/.agents/skills/`（OpenCode 的全局兼容源，已存在且内容相同则跳过，内容不同默认不覆盖）。`poteto-mode` 在 `~/.config-v2/opencode/skills/`，**可选/已不再强制 worker 加载**，保留作回滚。Worker 现在按内联 implement/tdd 纪律实现，不依赖外部 tdd skill。这些全局技能由 opencode 发现，`sync-runtime.sh` 不碰，换机器按 [`agent-runbook.md`](./agent-runbook.md) §0.2 确认。
- spec-butler 的 PROTOTYPE 依赖 Trae CN 的 `stark` / `rapid-prototype-craft` / `frontend-design`（缺了不阻塞，质量下降）；design-butler 使用 `~/.agents/skills/` 里可用的设计技能。桥接方法见 [`docs/design-skills-bridge.md`](./docs/design-skills-bridge.md) 与 runbook §0.1。
- 本仓库自有共享技能放在 `shared/skills/<name>/SKILL.md`，随 `shared/` 镜像到每个 Bot 的 `skills/`（当前为 `bot-runtime-ops`、`grilling`、`to-spec`、`to-tickets`）。

同步后，已在运行的 chat 可能仍缓存旧 SOUL；开新 chat 或重启 Bot 后生效。

## 登记与刷新项目

```bash
./scripts/init-project.sh <slug> /abs/path/to/project [默认分支] --dry-run   # 新项目先看计划
./scripts/init-project.sh <slug> /abs/path/to/project [默认分支]             # 登记 + 5 条 automation + watcher
./scripts/sync-project.sh <slug> --dry-run                                  # 已有项目刷新预览
./scripts/sync-project.sh <slug>                                            # 刷新脚本 / automation / watcher
./scripts/register-project.sh add <slug> /abs/path/to/project [默认分支]
./scripts/register-project.sh check            # 校验所有项目
./scripts/register-project.sh check <slug>     # 校验一个
./scripts/register-project.sh list
```

`register-project.sh add` 缺 `.scratch/` 或 `docs/agents/handoff.md` 时默认拒绝写入；项目尚未补齐可加 `--allow-incomplete`，警告会保留在输出里。`init-project.sh` 默认建 5 条扫描 automation（Frontier / 待评审 / 待验收 / 待合并 / 退回票分诊）并写 ticket-watch 配置，`--nightly` 额外建夜间回归，`--watcher zshrc|launchd|none` 可控 watcher 方式。详细现场命令见 [`multi-project-setup.md`](./multi-project-setup.md) 与 [`agent-runbook.md`](./agent-runbook.md) §4–§5。

## 运行现状与已知边界（2026-12-22）

- 文档快照：6 个登记项目、35 条 automation，模型矩阵见 `bot-model-plan.md` §10；live 配置以本机 `~/.orca/bot-projects.md` 与 `orca automations list --json` 为准。
- **没有 GitLab CI runner**：合并门禁靠 merge-butler 在 MR head SHA 本地复测；GitLab 没有 Orca automation 事件，触发靠定时扫描 + 必要时 ticket-watch 加速。
- **precheck 只读本地 checkout**：票状态只在运行扫描的那台机器的 checkout 里改；同一项目同一时间只让一台机器跑扫描（两台机器的本地锁互不可见）。
- **Orca 没有模型 fallback 链**：free 模型额度耗尽会表现为 `dispatch_failed`；automation 不再使用 free，回退必须显式指定付费模型。runtime-health `--check` 只覆盖 automation；bot 模型不可自动核，需按 §10.5 从 profile 核对。
- **已知漂移 / 试点**：`design-butler` 已纳入 `scripts/model-config.env` 的 `DESIGN_BOT_MODEL`（默认 `MODEL_DEEPSEEK_FLASH`），启用前在 Orca 里设置/核对它的会话模型；`chief` 会话固定 `-1214`，其两条 automation 为 `runsIn=chat` 不能单独设模型；S3 shadow 与 watcher 守护用 `deepseek-v4.1-flash-eco` 试点，1–2 天后按漏报 / 格式 / 稳定性决定保留或回退。
- **按需介入靠人**：架构师由 owner 在 SPEC / 原型后决定是否叫；设计管家由人 / spec / review 转交；chief 的 plan 带过期时间，过期或缺失时 dev 回到注册表顺序，`override.md` 永远优先。
- **认领锁只保同机同项目**：跨机或手工 `orca automations run` 绕过 precheck 时仍可能并发；预抢锁无主，session 首个动作自动记身份，活跃 session 不被强制回收。
- 历史现状（2026-12-10）与各阶段背景见 [`workflow.md`](./workflow.md) §11–§12与 [`mechanism.md`](./mechanism.md)。
