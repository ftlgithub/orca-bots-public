# Orca Bots

| 项 | 值 |
|---|---|
| 版本 | 1.3 |
| 生效日期 | 2026-12-30 |
| 适用范围 | 公开仓库总览：8 个 Bot、运行时脚本、全局 automation 与安装方式 |
| 维护者 | 工程负责人 |
| 流程总览 | [`workflow.md`](./workflow.md) |

一套跑在 [Orca](https://orca.ai) 上的 **多 Bot 软件交付流水线**：8 个管家 Bot（spec / dev / review / qa / merge + architect / chief / design）+ 配套运行时脚本 + 全局 automation + 方法技能。

> **平台要求**：Orca 是 **macOS 桌面端**，本项目依赖它的 `orca` CLI 来建 Bot、建 automation、发通知。脚本自测和 demo 可在非 macOS 上跑，但真实 Bot/automation 需要在 macOS 上运行。

## 这套东西是什么

- **5 个常驻流水线 Bot** 围着项目里的 `.scratch/<slug>/issues/*.md` 票文件转：`spec-butler`（需求 → spec / tickets）→ `dev-butler`（派工实现 → MR/PR）→ `review-butler`（评审）→ `qa-butler`（验收）→ `merge-butler`（门禁 + 合并 → done）。
- **3 个旁路 Bot**：`architect-butler`（架构 / ADR）、`chief-butler`（跨项目统筹 + 停滞值守）、`design-butler`（UI/UX 方向与评审）。它们不进票状态机；`architect-butler` / `design-butler` 按需唤醒、不建项目扫描 automation，`chief-butler` 另跑全局 4 条 automation。
- **运行时工具**：认领锁 `scan-claim*`、事件加速 `ticket-watch.sh`、停滞巡检 `stall-watch.sh`、review 风险定级 `review-tier.sh`、健康检查 `runtime-health.sh`、僵尸清理 `zombie-reap.sh` 等，由 `scripts/sync-runtime.sh` 部署到 `~/.orca/bin`。
- **一条命令安装**：`scripts/bootstrap.sh` 串起体检 → 引导创建 Bot → 同步运行时 → 安装方法技能 → 全局初始化 → 收尾自检；每一步都可单独重跑（幂等）。

### 架构一屏

```mermaid
flowchart LR
    H["人 / Slack @"] -->|需求| S["spec-butler<br/>spec / tickets"]
    S -->|"票 ready-for-agent"| D["dev-butler<br/>实现 + 开 MR/PR"]
    D -->|"票 in-review"| R["review-butler<br/>评审"]
    R -->|"changes-requested"| D
    R -->|"review-approved"| Q["qa-butler<br/>验收"]
    Q -->|"changes-requested"| D
    Q -->|"ready-to-merge"| M["merge-butler<br/>门禁 + 合并"]
    M -->|"changes-requested"| D
    M -->|"merge → done"| Done(["done"])
```

> 旁路 Bot（不进票状态机）：`architect-butler`（架构 / ADR）、`design-butler`（UI/UX）、`chief-butler`（跨项目统筹 + 停滞值守）。

- 交接契约是**项目里的票文件**（`.scratch/<slug>/issues/*.md`，随项目仓库提交）；推进靠票的 `**Status:**` 字段。
- 触发 = 定时扫描票状态（每个项目 5 条扫描 automation）+ `ticket-watch` 事件加速；扫描仍由各项目 automation 兜底。
- 全局侧：`chief-butler` 每日计划/摘要 + 每 2 小时停滞观察 + 停滞告警 + watcher 守护（4 条全局 automation，由 `scripts/init-global.sh` 创建）。
- 详细流程：[`workflow.md`](./workflow.md) · 票契约与状态机：[`handoff.md`](./handoff.md) · 运行机制：[`mechanism.md`](./mechanism.md) · 多项目模型：[`multi-project-setup.md`](./multi-project-setup.md)。

### 8 个 Bot

| Bot | 定位 | 触发 |
|---|---|---|
| `spec-butler` | 需求分析师：访谈 → spec / 原型 → 拆票 | 人对话 / Slack `@`；定时扫退回票分诊 |
| `dev-butler` | Dev 管家：扫票 → 规划 / 派 worker → 开 MR/PR → 收口 | 定时扫 `ready-for-agent` / `changes-requested` / `in-progress` |
| `review-butler` | Review 管家：读 diff、找 Blocker、给结论 | 定时扫 `in-review` |
| `qa-butler` | QA 管家：验收矩阵、执行、留证 | 定时扫 `review-approved`；可选夜间回归 |
| `merge-butler` | 合并管家：门禁 + 复测 → merge → `done` → 清理 | 定时扫 `ready-to-merge` |
| `architect-butler` | 按需架构师：模型 / 结构 / ADR | 人工 / Slack `@` |
| `chief-butler` | 项目统筹：排优先级、写 plan、停滞值守 | 每日 9:00 / 18:00 + 停滞观察 / 告警 |
| `design-butler` | 按需设计管家：UI/UX 方向、设计系统、评审 | 人工 / Slack `@` |

Bot 图标与形象规范见 [`bot-family.md`](./bot-family.md) 与 `assets/bots/`。

## 推荐阅读顺序（按阶段）

按项目生命周期从前往后读：**到哪个阶段读哪个阶段**，遇到问题再跳到对应阶段查。首次接触只看「阶段 0」；装完能跑就可以停，其余等用到再读。

| 阶段 | 什么时候读 | 核心文档 |
|---|---|---|
| 阶段 0 · 认识项目 | 刚拿到仓库 | `README.md` → `workflow.md` → `handoff.md` → `mechanism.md` → `multi-project-setup.md` |
| 阶段 1 · 安装初始化 | 准备装、换机器 | `docs/sharing.md` → 人手动：本页 Quickstart → `bot-creation-checklist.md`；交给 agent：`agent-runbook.md` → `bot-creation-checklist.md`（按需查 `scripts/README.md`） |
| 阶段 2 · 使用 | 项目开始跑、日常交付 | `workflow.md` §4/§6 → `handoff.md` §2 → `multi-project-setup.md` → `docs/runtime-notify.md` → `events.md` |
| 阶段 3 · 运维排障 | 卡票、卡锁、失败、换机 | `agent-runbook.md` §6/§8 → `docs/locks.md` → `docs/runtime-notify.md` → `events.md` → `docs/onboarding-verification.md` |
| 阶段 4 · 定制调优 | 改模型 / 改形象 / 优化成本 | `bot-model-plan.md` §10 → `bot-family.md` → `token-usage.md` / `turn-optimization.md` → `docs/design-skills-bridge.md` |
| 阶段 5 · 背景与提案 | 想了解选型过程或未来方向 | 3 份提案、`bot-model-plan.md` §0–§9、历史实测文档（不分先后） |

### 阶段 0 · 认识项目（首次接触）

| 顺序 | 文档 | 读完能回答 |
|---|---|---|
| 1 | [`README.md`](./README.md)（本页） | 这套东西是什么、8 个 Bot 各管什么 |
| 2 | [`workflow.md`](./workflow.md) | 一张票从需求到合并怎么流转、谁触发谁 |
| 3 | [`handoff.md`](./handoff.md) | 票的字段、状态机与各角色交接契约（唯一正文） |
| 4 | [`mechanism.md`](./mechanism.md) | automation、扫描、认领锁、watcher 如何驱动流程 |
| 5 | [`multi-project-setup.md`](./multi-project-setup.md) | 多项目注册表、每项目 5 条扫描 + 全局 4 条 automation |

> 只想先搞懂主流程，读 1–4 即可；第 5 篇等要接项目时再看。

### 阶段 1 · 安装初始化（把 Bot 跑起来）

先读 [`docs/sharing.md`](./docs/sharing.md)：确认需要自备的账号、凭据和模型 provider。然后按**执行者**选一条路径：

**路径 A · 人手动安装**（自己跑脚本、自己在 Orca UI 点）

| 顺序 | 文档 | 读完能回答 |
|---|---|---|
| 1 | 本页 [Quickstart](#quickstart) | `preflight.sh` → `bootstrap.sh` 怎么跑（含最小 demo 项目） |
| 2 | [`bot-creation-checklist.md`](./bot-creation-checklist.md) | Bot 创建与检查清单（含旁路 Bot） |
| 3 | [`scripts/README.md`](./scripts/README.md) | 每个脚本干什么（按需查） |
| 4 | [`agent-runbook.md`](./agent-runbook.md) | 需要分步命令或排障时当参考 |

**路径 B · 交给配置 agent 智能体安装**（把手册交给 agent 执行，人负责提供账号 / 凭据并在 Orca UI 确认）

| 顺序 | 文档 | 读完能回答 |
|---|---|---|
| 1 | [`agent-runbook.md`](./agent-runbook.md) | 配置 agent 的完整操作手册：§0 环境确认 → §2 同步运行时 → §3 同步 handoff / `ticket.sh` → §4 登记项目 → §5 建 automation → §6 冒烟 → §10 汇报 |
| 2 | [`bot-creation-checklist.md`](./bot-creation-checklist.md) | owner 在 Orca UI 点「Create bot」、核对 Bot 字段时对照 |
| 3 | [`scripts/README.md`](./scripts/README.md) | agent 查脚本用途 / 是否部署到 `~/.orca/bin`（按需） |

> 两条路径最终落点相同；agent 能跑脚本和同步运行时，但 **Orca UI 里点 Create bot、provider 登录、Slack / 飞书授权仍需 owner 自己确认**。

### 阶段 2 · 使用（日常交付）

| 顺序 | 文档 | 读完能回答 |
|---|---|---|
| 1 | [`workflow.md`](./workflow.md) §4 / §6 | 一张票的端到端流程、人只在哪几处介入 |
| 2 | [`handoff.md`](./handoff.md) §2 | 票的字段与 `**Status:**` 状态机（看懂票、改票） |
| 3 | [`multi-project-setup.md`](./multi-project-setup.md) | 新接一个项目、多项目注册表与 automation |
| 4 | [`docs/runtime-notify.md`](./docs/runtime-notify.md) | 通知 run 怎么读、怎么接线（manual / 读失败） |
| 5 | [`events.md`](./events.md) | `events.jsonl` 事件契约（看板 / 归因，可选） |

### 阶段 3 · 运维与排障

| 顺序 | 文档 | 读完能回答 |
|---|---|---|
| 1 | [`agent-runbook.md`](./agent-runbook.md) §6 / §8 | 冒烟测试、常见失败模式与处理 |
| 2 | [`docs/locks.md`](./docs/locks.md) | 认领锁怎么工作、卡锁/抢锁怎么查 |
| 3 | [`docs/runtime-notify.md`](./docs/runtime-notify.md) | 通知 run 怎么接线（manual / 读失败） |
| 4 | [`events.md`](./events.md) | `events.jsonl` 事件契约（看板 / 归因） |
| 5 | [`docs/onboarding-verification.md`](./docs/onboarding-verification.md) | 干净环境验收步骤（换机后复核时读） |

### 阶段 4 · 定制与调优（按需，不分先后）

- **模型配置**：[`bot-model-plan.md`](./bot-model-plan.md) §10（现行矩阵与维护规则）→ [`scripts/model-config.env`](./scripts/model-config.env)（单一源）
- **Bot 形象与图标**：[`bot-family.md`](./bot-family.md) → [`assets/bots/README.md`](./assets/bots/README.md)
- **成本 / 轮数优化**：[`token-usage.md`](./token-usage.md)、[`turn-optimization.md`](./turn-optimization.md)（历史实测快照，文首有口径说明）
- **设计技能桥接**：[`docs/design-skills-bridge.md`](./docs/design-skills-bridge.md)
- **项目内 handoff 源副本**：[`docs/agents/handoff.md`](./docs/agents/handoff.md)

### 阶段 5 · 提案与历史背景（不需要按顺序读）

- 提案：[`docs/poteto-mode-scope-proposal-20261216.md`](./docs/poteto-mode-scope-proposal-20261216.md)、[`docs/ticket-state-handoff-proposal-20261216.md`](./docs/ticket-state-handoff-proposal-20261216.md)、[`docs/worker-implement-tdd-proposal-20261221.md`](./docs/worker-implement-tdd-proposal-20261221.md)
- 历史选型与实测：[`bot-model-plan.md`](./bot-model-plan.md) §0–§9、[`token-usage.md`](./token-usage.md)、[`turn-optimization.md`](./turn-optimization.md)

## 前置条件

1. **macOS + Orca 桌面端**已安装并登录（`orca status` 显示 `runtimeState: ready`）。`orca` CLI 通常随桌面端提供，确保在 `PATH` 里（`command -v orca`）。
2. 基础工具：`git`、`python3`、`jq`。按你的托管后端可选安装 `gh`（GitHub 登录）或 `glab`（GitLab 登录）。
3. **模型 provider**：本仓库的 `scripts/model-config.env` 是模型单一源，里面是**作者示例 provider id**（如 `open-design/...`、`opencode-go/...`）。首次安装前改成你自己 Orca 账号下真实可用的 provider/model id；否则 Bot/automation 启动时会找不到模型。
4. 方法技能 `grilling` / `to-spec` / `to-tickets` 已随仓库 vendor 在 `shared/skills/`，`bootstrap.sh` 会安装到 `~/.agents/skills/`，不需要额外下载。
5. （可选）Slack / 飞书连接、通知通道：由使用者在自己的 Orca 里配置，**不要**复用别人的 credentials。见 [`docs/sharing.md`](./docs/sharing.md)。

### 模型与 provider

`scripts/model-config.env` 是所有 Bot 与 automation 的模型单一源（`WORKER_MODEL`、`*_BOT_MODEL`、`CHIEF_PLAN_MODEL`、`WATCHER_GUARD_MODEL` 等）。仓库里的默认值只是作者示例（`open-design/...`、`opencode-go/...`）：

```bash
$EDITOR scripts/model-config.env   # 改成你 Orca 账号下真实可用的 provider/model id
./scripts/preflight.sh             # 不再是作者示例 provider 时 WARN 消失
```

改完模型只走同步命令（`sync-runtime.sh` / `init-global.sh --sync` / `sync-project.sh <slug>`），不要直接改 live automation 或 Bot 配置；Orca 没有模型 fallback 链。语义提示：QA 需看图，`QA_BOT_MODEL` 必须指向支持图像输入的模型变量（示例 `MODEL_HY4_FLASH`）；`MODEL_SPEC_FLASH` 派生自 `MODEL_DEEPSEEK_FLASH`，改基础 flash 会自动联动 spec。

先跑一次体检：

```bash
./scripts/preflight.sh                # 逐项 PASS / WARN / FAIL + 修复命令
./scripts/bootstrap.sh --dry-run      # 只看安装计划，不做任何改动
```

## Quickstart

```bash
# <仓库地址> 替换成你拿到仓库链接（例如 https://github.com/<your-org>/orca-dev-bots.git）
git clone <仓库地址> orca-dev-bots
cd orca-dev-bots

# 1) 体检（有任何 FAIL 先按提示修复）
./scripts/preflight.sh

# 2) 一键安装（幂等，可中断后重跑）
./scripts/bootstrap.sh
```

`bootstrap.sh` 会依次做 6 件事：

1. **preflight 体检**（有 FAIL 会停下）；
2. **引导创建 8 个 Bot**：对缺失的 Bot 调用 `orca bot create --offer` 在 Orca 里发「提议卡片」。**创建需要 owner 在 Orca UI 里逐个点 Create bot**，脚本会轮询 `orca bot list --json` 等待（默认最多 600 秒）；终端里发不出卡片时，按脚本打印的手动命令在 Orca UI 创建同名 Bot 后重跑本脚本即可（已建的会跳过）；
3. **同步运行时**：`scripts/sync-runtime.sh` 把 Bot 的 SOUL / phases / refs / scripts / shared 与工具部署到 `~/.orca/bin`，随后 `--check` 校验一致；
4. **安装方法技能**：`scripts/install-skills.sh` 安装到 `~/.agents/skills/` 并 `--check`；
5. **全局初始化**：`scripts/init-global.sh` 创建 4 条全局 automation（chief 每日计划/摘要、停滞观察、停滞告警、watcher 守护），写 `~/.orca/ticket-watch/stall.conf` 与 zombie-reap 的 launchd plist，并拉起 `stall-watch`；
6. **收尾自检**：再次 `sync-runtime --check`、`runtime-health --check`（模型比对）、统计 automation 数量。

常用变体：

```bash
./scripts/bootstrap.sh --skip-preflight      # 已知环境就绪
./scripts/bootstrap.sh --skip-bots           # 已在 Orca UI 手动建好 8 个 Bot
./scripts/bootstrap.sh --skip-runtime        # 不同步运行时/技能
./scripts/bootstrap.sh --skip-skills         # 只跳过方法技能
./scripts/bootstrap.sh --skip-global         # 不建全局 automation
./scripts/bootstrap.sh --no-wait             # 发完 Bot 提议卡片不等待（仍有缺失会以 1 退出；确认后重跑）
./scripts/bootstrap.sh --wait 900            # 自定义等待秒数
./scripts/bootstrap.sh --with-tests          # 收尾跑全量自测（约 5–6 分钟）
```

### 最小 demo 项目（可选，快速冒烟）

不想先接真实项目时，先跑一个本地 demo（不依赖 GitLab / GitHub）：

```bash
./scripts/bootstrap.sh --demo ~/orca-demo
# 等价于：
# ./scripts/create-demo-project.sh ~/orca-demo
# ./scripts/init-project.sh demo ~/orca-demo --watcher none

# 本地验证票状态机（在 demo 仓库根目录执行）
cd ~/orca-demo
./scripts/ticket.sh next --local .scratch/demo/issues
./scripts/ticket.sh claim 1 --local .scratch/demo/issues
./scripts/ticket.sh status 1 in-review --local .scratch/demo/issues
./scripts/ticket.sh status 1 review-approved --local .scratch/demo/issues
./scripts/ticket.sh status 1 ready-to-merge --local .scratch/demo/issues
# 本地 demo：勾上验收框再带证据 close（真实流程由 QA 执行后勾选）
sed -i '' 's/^- \[ \]/- [x]/' .scratch/demo/issues/01-demo-ticket.md
./scripts/ticket.sh close 1 --local .scratch/demo/issues --body "demo: 本地闭环验证"
git add -A && git commit -m "demo: close 01" && git push origin main
./scripts/ticket.sh next --local .scratch/demo/issues   # 01 已 done，现在轮到 02
```

`--demo` 会建一个本地 git 仓库、两张 `ready-for-agent` 示例票（01 可开始、02 被 01 阻塞；票面 `**MR:**` 预填 `n/a`）、`docs/agents/handoff.md` 和 `scripts/ticket.sh` + `predicates.sh`，再登记为项目 `demo`（`--watcher none` 表示不拉起 watcher，并写 `autostart=0`）。demo 不依赖 GitLab / GitHub，也不创建真实 MR；`ticket.sh` 的 local 后端在 demo 仓库根目录运行。`--demo <目录>` 需要新目录或空目录（若目录已是本脚本生成的 demo 会跳过生成、不覆盖）。

本地 demo 的自动闭环口径：

- 票面 `**MR:**` 写 `n/a` 或 `local` 且 `origin` 是本机路径时，`review-gate.sh` 严格判定为本地 demo，输出 `result=ok reason=local-no-mr`（rc=0），review/qa 的标准 `ticket.sh status --node <n> --port pass --round <R>` 正常放行；真实项目（托管 remote）即使 `MR: n/a` 仍 rc=2 不放行。
- merge-butler 走本地闭环：在默认分支 checkout 复核验收框全勾 + 本地复测通过后 `scripts/ticket.sh close <id> --local .scratch/<slug>/issues --body "<证据>"`，跳过 GATE/TEST/MERGE 且不 push MR。
- `--watcher none` / `--no-watcher` / `--no-start` 在 `~/.orca/ticket-watch/<slug>.conf` 写 `autostart=0`，zshrc 网关与全局 watcher 守护按行精确匹配 `^autostart=0$` 跳过该 conf，不会被自动补起；launchd 模式下 plist 写为禁用自启（`RunAtLoad=false`/`KeepAlive=false`），`--watcher none` 还会移除已有 launchd plist。`--watcher auto` 不带 none/no-start 仍自动补起。`sync-project.sh` 保留该键。

### 接一个真实项目

在项目自己的仓库（有默认分支的 git 仓库）上运行：

```bash
./scripts/init-project.sh myslug /abs/path/to/my-project main --dry-run   # 先看计划
./scripts/init-project.sh myslug /abs/path/to/my-project main             # 登记 + 5 条扫描 automation + ticket-watch
```

`init-project.sh` 会同步运行工具、把 `docs/agents/handoff.md` 复制进项目、登记到 `~/.orca/bot-projects.md`（成功后同步 `orca repo add --path <项目绝对路径>` 登记 Orca repo registry，已存在按 path 跳过，失败只 WARN）、安装项目内 `scripts/ticket.sh` + `scripts/predicates.sh`、建 5 条扫描 automation（Frontier / 待评审 / 待验收 / 待合并 / 退回票分诊），并写 watcher 配置。默认分支参数可省略（会从项目 git 推断）。细节见 [`multi-project-setup.md`](./multi-project-setup.md) 与 [`agent-runbook.md`](./agent-runbook.md)。

## 日常操作

- **升级仓库后同步**：
  ```bash
  git pull
  ./scripts/sync-runtime.sh --check     # 只检查
  ./scripts/sync-runtime.sh             # 部署 SOUL / phases / refs / 工具到 ~/.orca/bots 与 ~/.orca/bin
  ```
  同步后在运行中的 Bot chat 可能仍缓存旧 SOUL；开新 chat 或重启 Bot 后生效。
- **刷新已登记项目**（更新项目脚本、automation prompt/model/precheck、重启 watcher）：
  ```bash
  ./scripts/sync-project.sh <slug> --dry-run
  ./scripts/sync-project.sh <slug>
  ```
- **刷新全局 automation / 守护**（改了 `scripts/model-config.env` 的全局模型或 `init-global.sh` 后）：
  ```bash
  ./scripts/init-global.sh --sync
  ```
  可选 S3 shadow（非默认安装）：`./scripts/init-global.sh --shadow <slug>`。
- **体检 / 健康检查**：
  ```bash
  ./scripts/runtime-health.sh --check        # 只读比对 live 模型与 model-config.env
  ./scripts/runtime-health.sh <slug>         # 项目四类健康检查（不接手/卡票/读失败/超龄锁）
  ```
- **跑全量自测**（约 5–6 分钟，不碰真实 Orca / 生产 `~/.orca`）：
  ```bash
  ./scripts/tests/test-all.sh
  ```
- **改了模型**：只改 `scripts/model-config.env`，再按 [`bot-model-plan.md`](./bot-model-plan.md) §10.5 / 上面命令同步；不要直接改 live automation 或 Bot 配置。

## 目录导航

> 不知道先读哪篇，先看上面的 [推荐阅读顺序（按阶段）](#推荐阅读顺序按阶段)。下表按路径列用途，供查目录用。

| 路径 | 用途 |
|---|---|
| `spec-butler/` `dev-butler/` `review-butler/` `qa-butler/` `merge-butler/` `architect-butler/` `chief-butler/` `design-butler/` | 8 个 Bot 的 `SOUL.md` + `phases/` + `refs/`（+ 各自 scripts/skills） |
| `shared/` | 共享 refs（执行规范）与技能（`bot-runtime-ops`、vendor 的 `grilling` / `to-spec` / `to-tickets`） |
| `handoff.md` · `workflow.md` · `mechanism.md` | 交接 SOP（票契约/状态机）、流程俯瞰、运行机制详解 |
| `docs/agents/handoff.md` | 复制进项目的 handoff 源副本 |
| `docs/sharing.md` | 分享 / 新机器安装边界：credentials 清单、不要复制什么 |
| `docs/locks.md` · `docs/runtime-notify.md` · `docs/design-skills-bridge.md` | 认领锁、通知接线、设计技能桥接 |
| `docs/onboarding-verification.md` | 干净环境按 README 验收的记录与步骤 |
| `multi-project-setup.md` · `agent-runbook.md` · `bot-creation-checklist.md` | 多项目注册表与 automation、现场 runbook、8 个 Bot 创建清单 |
| `bot-model-plan.md` | 模型矩阵与单一源维护规则 |
| `scripts/README.md` | **逐脚本用途 / 调用方 / 是否部署到 `~/.orca/bin` / 测试覆盖**（新增脚本必须登记） |
| `scripts/bootstrap.sh` · `scripts/preflight.sh` · `scripts/init-global.sh` · `scripts/init-project.sh` | 安装与初始化入口 |
| `scripts/review-tier.sh` | review 风险定级 R0/R1/R2（只读，不确定即 R2，已登记于 `scripts/README.md`） |
| `scripts/sync-runtime.sh` · `scripts/sync-project.sh` · `scripts/install-skills.sh` | 同步运行时 / 刷新项目 / 安装方法技能 |
| `scripts/tests/test-all.sh` | 全量测试入口（串行跑 `scripts/tests/test-*.sh`，汇总各套通过/失败） |
| `scripts/create-demo-project.sh` | 生成最小本地 demo 项目（`--demo` 使用） |
| `templates/bot-projects.md` | `~/.orca/bot-projects.md` 模板（首次登记自动复制） |
| `LICENSE` · `NOTICE` | MIT 许可与第三方技能署名（`mattpocock/skills`，MIT） |

> 旧版「本机当前状态 / 6 项目 35 automation / 内部试点」等作者环境快照不随公开包维护；live 配置以你本机 `~/.orca/bot-projects.md` 与 `orca automations list --json` 为准。

## 已知边界与注意

- **同一项目仓库同一时间只能一台机器跑扫描**：认领锁、watcher、automation ID 都是机器本地的。两台机器同时扫同一个项目会各自派 session / 改票，互相不可见。多台机器请只在一台上启用 automation。
- **credentials 不共享**：Slack workspace、飞书 app（`~/.orca/lark/apps.enc`）、`~/.orca/bot-tool-credentials/*.json`、`gh` / `glab` / git 登录都换成使用者自己的。外部通知通道是可选的；Bot 之间的通知走 Orca。
- **不要跨机器复制**：Bot 的 `bot.json`、`MEMORY.md`、`memory/`、automation ID、`~/.orca/bot-projects.md`、`~/.orca/scan-locks/`。每台机器各自 `bootstrap.sh` 创建各自的对象。
- **模型 provider**：`scripts/model-config.env` 默认值只是示例；请先替换成你账号下真实可用的 provider/model id，再跑 `sync-runtime.sh` / `init-global.sh` / `init-project.sh`。Orca 没有模型 fallback 链。
- **票状态只在默认分支 checkout 上改**：precheck 只读本地 `.scratch`，不做 `git pull`；不要在多台机器或 GitLab / GitHub 网页上并行改同一个票的 `**Status:**`。
- **macOS 限制**：Orca 桌面端仅 macOS；非 macOS 只能跑脚本自测 / demo 生成，不能真实建 Bot 或 automation。
- **demo 范围**：本地 demo 只验证票状态机与初始化链路，不创建真实 MR/PR / 不调外部后端；真实项目需配置 GitHub 或 GitLab 登录与项目仓库权限。
- **QA 证据目录**：QA 本地原始证据固定写到 `~/.orca/qa-evidence/<slug>/<ticket-id>/run-<n>/`（机器本地、不入库、不随仓库提交），票面写绝对路径；禁止 `/tmp`、`/private/var/folders`。
- **可选 / 非默认**：S3 shadow（`init-global.sh --shadow <slug>`）、夜间 QA 回归（`init-project.sh --nightly`）、Slack / 飞书 / 设计技能桥接均为可选；不装也能跑主流程。
- **已知限制**：`orca bot create --offer` 需要 owner 在 Orca UI 确认；`orca bot list --json` 不回显 Bot 的 model/effort，因此 `runtime-health --check` 对 Bot 模型只能标为不可核（automation 可核）。
- **共享给别人之前**：先读 [`docs/sharing.md`](./docs/sharing.md)，并在干净用户账号或另一台 Mac 按本 Quickstart 走一遍（记录见 [`docs/onboarding-verification.md`](./docs/onboarding-verification.md)）。

## License

MIT，见 [`LICENSE`](./LICENSE)。第三方方法技能署名与许可见 [`NOTICE`](./NOTICE)。
