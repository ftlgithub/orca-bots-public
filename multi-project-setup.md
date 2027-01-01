# 多项目配置手册（模型 C）

| 项 | 值 |
|---|---|
| 版本 | 1.0 |
| 生效日期 | 2026-12-25 |
| 适用范围 | 多项目（模型 C）：项目注册、每项目 5 条扫描 automation + ticket-watch、全局 chief automation 与换机 |
| 维护者 | 工程负责人 |
| 相关文档 | [`workflow.md`](./workflow.md)、[`handoff.md`](./handoff.md)、[`agent-runbook.md`](./agent-runbook.md) |

> 本文是**操作手册**，不是运行时数据。真实项目清单在 `~/.orca/bot-projects.md`；Bot 只读那份，不读本文。
> 给 agent 执行的版本见 [`agent-runbook.md`](./agent-runbook.md)。

五个常驻流水线 Bot + 三个旁路 Bot（architect / chief / design）共用，不为每个项目复制一套 Bot。

| 组件 | 位置 | 说明 |
|---|---|---|
| 角色定义 | `~/.orca/bots/<name>/SOUL.md` | 5 个常驻流水线 Bot + architect / chief / design 各一份，SOUL 里含「项目解析」段 |
| 项目注册表 | `~/.orca/bot-projects.md` | **本机唯一一份**，slug → 绝对路径 / remote / 默认分支 |
| 项目状态 | `<project>/.scratch/<slug>/issues/*.md` | 票和 `Status:` 只存在项目仓库里 |
| 触发 | 每项目 5 条扫描 automation + `ticket-watch` | precheck 带项目绝对路径，prompt 带 `project: <slug>`；全局侧另有 `init-global.sh` 创建的 chief 计划/摘要、停滞观察/告警、watcher 守护；architect / design 无 automation，人工唤醒 |

## 1. 登记一个项目

新项目推荐用一键初始化（登记 + handoff + `.scratch` + 五条 automation + ticket-watch 配置/常驻）：

```bash
./scripts/init-project.sh <slug> /abs/path/to/project [默认分支] --dry-run   # 先看计划
./scripts/init-project.sh <slug> /abs/path/to/project [默认分支]
```

全局侧首次在机器上跑一次（幂等，创建 chief 的 4 条全局 automation、`stall.conf` 与 `zombie-reap` launchd）：

```bash
./scripts/init-global.sh
```

只做登记与校验也可以单独用脚本：

```bash
./scripts/register-project.sh add <slug> /abs/path/to/project [默认分支]
```

首次运行会按 [`templates/bot-projects.md`](./templates/bot-projects.md) 创建 `~/.orca/bot-projects.md`。
缺 `.scratch/` 或 `docs/agents/handoff.md` 会拒绝写入；项目还没补齐时加 `--allow-incomplete`，只警告并写入。
项目缺 `scripts/ticket.sh` 时，`add` 会自动从本仓库内置的 `scripts/ticket.sh` 复制并 `chmod +x`（找不到时退回 `../pstack-opencode/scripts/ticket.sh`）；可用 `ORCA_TICKET_SH=<path>` 指定别的源。`check` 会校验可执行位。

写入 `~/.orca/bot-projects.md` 成功后，`init-project.sh` / `register-project.sh add` 还会调用 `orca repo add --path <项目绝对路径>` 登记 Orca repo registry（`orca repo list --json` 按 path 匹配，已存在则跳过；`--dry-run` 打印「会执行 orca repo add --path ...」；orca 不可用或命令失败只给 WARN 与手动命令，不破坏已有注册表步骤）。验收时可用 `orca repo list --json` 确认项目已登记（避免首轮派工报 `No project matches`）。

`init-project.sh` 的 `--watcher none` / `--no-watcher` / `--no-start` 会在 `~/.orca/ticket-watch/<slug>.conf` 写 `autostart=0`：zshrc 网关与全局 `watcher 守护` 都会跳过该 conf，不会自动补起 watcher；`--watcher auto`（未带 none/no-start）仍按默认自动补起；`sync-project.sh` 刷新项目时保留该键，不丢 `autostart=0`。

只校验，不写：

```bash
./scripts/register-project.sh check          # 全部项目
./scripts/register-project.sh check <slug>   # 单个项目
```

也可以手写一行：

```markdown
| acme-api | /abs/path/acme-api | git@gitlab.example.com/team/acme-api.git | main |
```

自检：

```bash
REPO=/abs/path/acme-api
git -C "$REPO" remote get-url origin
test -d "$REPO/.scratch" && echo "scratch ok" || echo "缺 .scratch"
```

要求：

- `path` 是 git 仓库根目录的绝对路径
- `.scratch/` 不被 `.gitignore` 忽略
- 项目里有 `docs/agents/handoff.md`（可从本仓库复制）

## 2. 每项目一套 automation

五条扫描的创建命令统一在 [`agent-runbook.md`](./agent-runbook.md) §5，或直接用 `scripts/init-project.sh` 一键创建（含 3 分钟错峰、认领锁 precheck、`scripts/model-config.env` 中的角色模型、`--agent opencode2`），这里不再维护副本。上面那张表只说明每个 Bot 负责哪个状态。

| Bot | automation 名称 | precheck 扫的状态 | prompt 首行 |
|---|---|---|---|
| dev | `Frontier 扫描 · <slug>` | `ready-for-agent` / `changes-requested`（另含 `in-progress` 超时对账） | `project: <slug>` |
| review | `待评审扫描 · <slug>` | `in-review` | `project: <slug>` |
| qa | `待验收扫描 · <slug>` | `review-approved` | `project: <slug>` |
| merge | `待合并扫描 · <slug>` | `ready-to-merge` | `project: <slug>` |
| spec | `退回票分诊 · <slug>` | `needs-spec-rework` | `project: <slug>` |

> automation 名称带项目 slug，`orca automations list` 才能一眼分清是哪个项目；另有可选的 `夜间回归 · <slug>`（`init-project.sh --nightly`）。
>
> precheck 只读本地 `.scratch`，不执行 `git pull`：票状态由 Bot 先在本地改、commit、push，本地即源头。前提是**状态只在本 checkout 改**，不要在 GitLab / GitHub 网页或另一台机器上直接改 `**Status:**`。

## 3. 消息与交接约定

所有跨 Bot 消息、automation prompt、交接记录，第一行写：

```
project: <slug>
```

Bot 收到没有 `project:` 的任务时，必须停下来问 owner，不能猜项目。

## 4. 并发与隔离

- **一个 chat 只做一个项目。** 切换项目开新 chat。
- **同一项目串行写。** 多个 automation 可能同时改 `.scratch`，用 `flock` 或让扫描串行。
- **MEMORY 只放长期事实。** 项目清单放注册表，票的进度放项目仓库；不要把某个项目的当前状态写进 Bot MEMORY。
- **Bot 之间不共享内存。** 共享的是注册表和项目仓库里的 `.scratch`。

## 5. 加第二个项目时检查

- [ ] 新项目已登记进 `~/.orca/bot-projects.md`
- [ ] 新项目有 `.scratch/` 和 `docs/agents/handoff.md`
- [ ] 新项目有自己的一套 dev/review/qa/merge/spec 五条 automation（名称带 slug）和 `~/.orca/ticket-watch/<slug>.conf`
- [ ] `ticket-watch` 已拉起；全局 `watcher 守护` / `stall-watch` 在跑（`init-global.sh` 已跑过）
- [ ] 老项目的 automation 没被覆盖
- [ ] 两个项目的 `slug` 不冲突

## 6. 换机器 / 第二台电脑

仓库（SOUL、流程文档、脚本）是源；`~/.orca/` 是那台机器的运行时副本。**不要整目录拷贝 `~/.orca`。**

### 6.1 前置

- Orca 已装、已登录，`orca bot list` 能跑
- `git`、`python3`、`jq`；`node` / `npm`（跑项目测试）
- `glab`（走 GitLab MR）或 `gh`（走 GitHub PR）：按项目 remote 选装，`glab auth status` / `gh auth status` 通过
- Trae CN 及设计插件 `stark` / `rapid-prototype-craft` / `frontend-design`（只有 UI 票的 PROTOTYPE 需要；缺了不阻塞，见 `agent-runbook.md` §0.1）
- 能 clone 本仓库与项目所在的 GitLab / GitHub 仓库

### 6.2 拉源 + 装运行时

```bash
git clone https://github.com/your-org/orca-dev-bots.git orca-dev-bots
cd orca-dev-bots
./scripts/sync-runtime.sh --check    # 会报 Bot / 运行时缺失，正常；先按 checklist 建 Bot
```

先按 [`bot-creation-checklist.md`](./bot-creation-checklist.md) 在这台机器的 Orca UI 里建好五个常驻流水线 Bot（`bot.json`、`MEMORY.md` 不跨机器复制）；`architect-butler`、`design-butler` 按需建，`chief-butler` 建了才能跑全局计划/停滞值守，不建不影响项目流水线。然后：

```bash
./scripts/sync-runtime.sh            # 各 Bot 目录（SOUL/phases/refs）+ RUNTIME_TOOLS（~/.orca/bin/*）
./scripts/sync-runtime.sh --check    # 应「缺失 0，不一致 0」（或按需用 bootstrap.sh 串起来）
```

### 6.3 项目侧

```bash
./scripts/init-project.sh <slug> /abs/path/to/project [默认分支] --dry-run
./scripts/init-project.sh <slug> /abs/path/to/project [默认分支]
./scripts/register-project.sh check
```

`init-project.sh` 会：跑 `sync-runtime.sh --project` → 登记 `~/.orca/bot-projects.md`（这台机器的绝对路径）→ 装 `scripts/ticket.sh` → 检查 `.scratch/` 和 `docs/agents/handoff.md` → 建 5 条扫描 automation → 写 `ticket-watch` conf 并拉起。只想单独登记/校验时用 `./scripts/register-project.sh add/check`。

> precheck 读的是**本地** `.scratch`。新机器上的 checkout 要先 `git pull --ff-only`，否则票状态是旧的，扫描会漏票或重复。

### 6.4 按机器重建每项目 5 条 automation + watcher（+ 全局 4 条）

automation ID、运行历史、认领锁、`ticket-watch` 配置都属于某台机器，**必须重建，不能复制**。模型统一取 `scripts/model-config.env`，automation 创建命令显式带 `--agent opencode2 --model <角色模型>`。

```bash
# 1) 每项目：5 条扫描 automation + ticket-watch conf/常驻（已登记项目用 sync-project.sh）
./scripts/init-project.sh <slug> /这台机器的/项目路径 [默认分支]
./scripts/sync-project.sh <slug>          # 已登记项目刷新 prompt/模型/precheck/ticket-watch

# 2) 全局一次：chief 的每日计划/摘要、停滞观察、停滞告警、watcher 守护
#    + stall.conf + zombie-reap launchd（需已建 chief-butler）
./scripts/init-global.sh
```

建完核一遍：

```bash
orca automations list
orca automations list --json | jq -r '.result.automations[] | [.name,.agentId,.precheck.command] | @tsv'
orca automations show <id> --json | jq -r '.result.automation.precheck.command'
```

每个项目的 5 条扫描 precheck 里应是 `$HOME/.orca/bin/scan-claim.sh ...`（dev 是 `dev-precheck.sh`）加本机项目绝对路径；`$HOME` 由 shell 展开，**项目绝对路径必须换成本机的**。

### 6.5 不要复制的东西

| 项 | 为什么 |
|---|---|
| `~/.orca/bots/*/bot.json` | 含本机 Bot ID 与成员关系 |
| `~/.orca/bots/*/MEMORY.md` | 那台机器自己的记忆 |
| `~/.orca/bot-projects.md` | 绝对路径按机器重建 |
| automation ID / 运行历史 | 机器本地 |
| `~/.orca/ticket-watch/*.conf`、`stall.conf` | 绑定本机 automation UUID 与项目绝对路径 |
| `~/.orca/bin/` | 由 `sync-runtime.sh` 重建，不整目录拷贝 |
| `~/.orca/scan-locks/`、`~/.orca/portfolio/` | 机器本地锁 / chief 运行状态，拷过去会串台 |
| `~/.orca/qa-evidence/` | QA 原始证据（`~/.orca/qa-evidence/<slug>/<ticket-id>/run-<n>/`），机器本地，不入库（票面引用绝对路径） |

### 6.6 一个项目同一时间只让一台机器跑扫描 / watcher

precheck 读本地 `.scratch`，认领锁也是机器本地的——**两台机器都开扫描 / ticket-watch，同一张票会被两边各派一个 session，锁拦不住**。

换机器：先在旧机器停掉（`orca automations edit <id> --disabled`，或 `orca automations remove <id>`，并停旧机对应 `ticket-watch` / `stall-watch` 进程），再在新机器建。票状态只在正在跑扫描的那台机器的 checkout 里改。

