# 多项目配置手册（模型 C）

> 本文是**操作手册**，不是运行时数据。真实项目清单在 `~/.orca/bot-projects.md`；Bot 只读那份，不读本文。
> 给 agent 执行的版本见 [`agent-runbook.md`](./agent-runbook.md)。

五个常驻角色 Bot（+ 按需架构师）共用，不为每个项目复制一套 Bot。

| 组件 | 位置 | 说明 |
|---|---|---|
| 角色定义 | `~/.orca/bots/<name>/SOUL.md` | 五个常驻 Bot 各一份（架构师同结构），SOUL 里含「项目解析」段 |
| 项目注册表 | `~/.orca/bot-projects.md` | **本机唯一一份**，slug → 绝对路径 / remote / 分支 |
| 项目状态 | `<project>/.scratch/<slug>/issues/*.md` | 票和 `Status:` 只存在项目仓库里 |
| 触发 | 每项目一套 automation | precheck 带项目绝对路径，prompt 带 `project: <slug>`；架构师无 automation，人工唤醒 |

## 1. 登记一个项目

新项目推荐用一键初始化（登记 + handoff + `.scratch` + 五条 automation + ticket-watch 配置/常驻）：

```bash
./scripts/init-project.sh <slug> /abs/path/to/project [默认分支] --dry-run   # 先看计划
./scripts/init-project.sh <slug> /abs/path/to/project [默认分支]
```

只做登记与校验也可以单独用脚本：

```bash
./scripts/register-project.sh add <slug> /abs/path/to/project [默认分支]
```

首次运行会按 [`templates/bot-projects.md`](./templates/bot-projects.md) 创建 `~/.orca/bot-projects.md`。
缺 `.scratch/` 或 `docs/agents/handoff.md` 会拒绝写入；项目还没补齐时加 `--allow-incomplete`，只警告并写入。
项目缺 `scripts/ticket.sh` 时，`add` 会自动从本仓库内置的 `scripts/ticket.sh` 复制并 `chmod +x`（找不到时退回 `../pstack-opencode/scripts/ticket.sh`）；可用 `ORCA_TICKET_SH=<path>` 指定别的源。`check` 会校验可执行位。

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

五条扫描的创建命令统一在 [`agent-runbook.md`](./agent-runbook.md) §5（含 3 分钟错峰、认领锁 precheck、`--model`），这里不再维护副本。上面那张表只说明每个 Bot 负责哪个状态。

Review / QA / Merge 同理，只换 precheck 的状态和 prompt：

| Bot | precheck 扫的状态 | prompt 首行 |
|---|---|---|
| dev | `ready-for-agent` / `changes-requested` | `project: <slug>` |
| review | `in-review` | `project: <slug>` |
| qa | `review-approved` | `project: <slug>` |
| merge | `ready-to-merge` | `project: <slug>` |

> automation 名称带项目 slug，`orca automations list` 才能一眼分清是哪个项目。
>
> precheck 只读本地 `.scratch`，不执行 `git pull`：票状态由 Bot 先在本地改、commit、push，本地即源头。前提是**状态只在本 checkout 改**，不要在 GitLab 网页或另一台机器上直接改 `**Status:**`。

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
- [ ] 新项目有自己的一套 dev/review/qa/merge/spec automation（名称带 slug）
- [ ] 老项目的 automation 没被覆盖
- [ ] 两个项目的 `slug` 不冲突

## 6. 换机器 / 第二台电脑

仓库（SOUL、流程文档、脚本）是源；`~/.orca/` 是那台机器的运行时副本。**不要整目录拷贝 `~/.orca`。**

### 6.1 前置

- Orca 已装、已登录，`orca bot list` 能跑
- `git`；`node` / `npm`（跑项目测试）
- `glab`（走 GitLab MR 时才需要）：`glab auth status` 通过
- Trae CN 及设计插件 `stark` / `rapid-prototype-craft` / `frontend-design`（只有 UI 票的 PROTOTYPE 需要；缺了不阻塞，见 `agent-runbook.md` §0.1）
- 能 clone GitLab / GitHub 上那两个仓库

### 6.2 拉源 + 装运行时

```bash
git clone https://github.com/your-org/orca-bots.git orca-bot-drafts
cd orca-bot-drafts
./scripts/sync-runtime.sh --check    # 会报五个常驻 Bot 缺失，正常；architect-butler 只提示
```

先按 [`bot-creation-checklist.md`](./bot-creation-checklist.md) 在这台机器的 Orca UI 里建好五个常驻 Bot（`bot.json`、`MEMORY.md` 不跨机器复制）；`architect-butler` 按需建，不建不影响流水线。然后：

```bash
./scripts/sync-runtime.sh            # 五份 SOUL + ~/.orca/bin/scan-claim.sh（+ 架构师目录存在时一并同步）
./scripts/sync-runtime.sh --check    # 应「缺失 0，不一致 0」
```

### 6.3 项目侧

```bash
./scripts/register-project.sh add <slug> /abs/path/to/project [默认分支]
./scripts/register-project.sh check
```

`add` 写 `~/.orca/bot-projects.md`（这台机器的绝对路径）、装 `scripts/ticket.sh`、检查 `.scratch/` 和 `docs/agents/handoff.md`。

> precheck 读的是**本地** `.scratch`。新机器上的 checkout 要先 `git pull --ff-only`，否则票状态是旧的，扫描会漏票或重复。

### 6.4 按机器重建 4 条 automation

automation ID、运行历史、认领锁都属于某台机器，**必须重建，不能复制**。按 §5 建，只把路径换成本机的：

```bash
SC="$HOME/.orca/bin/scan-claim.sh"
PROJECT_PATH=/这台机器的/项目路径
BOT_MODEL=open-design/deepseek-v4.1-flash   # 显式钉住，别依赖 Bot 默认；spec 同用 open-design/deepseek-v4.1-flash（不用 free）
```

建完核一遍：

```bash
orca automations list
orca automations show <id> --json | jq -r '.result.automation.precheck.command'
```

precheck 里应是 `$HOME/.orca/bin/scan-claim.sh ...` 加本机项目绝对路径。`$HOME` 由 shell 展开，换机器不用改命令；**项目绝对路径必须改**。

### 6.5 不要复制的东西

| 项 | 为什么 |
|---|---|
| `~/.orca/bots/*/bot.json` | 含本机 Bot ID 与成员关系 |
| `~/.orca/bots/*/MEMORY.md` | 那台机器自己的记忆 |
| `~/.orca/bot-projects.md` | 绝对路径按机器重建 |
| automation ID / 运行历史 | 机器本地 |
| `~/.orca/scan-locks/` | 机器本地锁，拷过去会让新机器以为有 session 在跑 |

### 6.6 一个项目同一时间只让一台机器跑扫描

precheck 读本地 `.scratch`，认领锁也是机器本地的——**两台机器都开扫描，同一张票会被两边各派一个 session，锁拦不住**。

换机器：先在旧机器停掉（`orca automations edit <id> --disabled`，或 `orca automations remove <id>`），再在新机器建。票状态只在正在跑扫描的那台机器的 checkout 里改。

