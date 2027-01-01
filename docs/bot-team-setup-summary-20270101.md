# 8 Bot 团队创建到可用：实施总结

| 项 | 值 |
|---|---|
| 日期 | 2027-01-01 |
| 环境 | macOS / Orca 桌面端（`orca status` runtimeState=ready）；仓库 `orca-dev-bots` @ `29cc01a`（工作区仅 `scripts/model-config.env` 一处未提交改动） |
| 范围 | 从分享链接导入 8 个 Bot → 阶段 1 安装初始化（路径 B）→ demo 项目登记与流水线冒烟，记录全过程与当前状态 |
| 结果 | 8 Bot 全部就位；运行时/技能/守护就绪；4 条全局 automation + 5 条 demo 项目 automation 全部 enabled；demo 流水线自动跑到 merge 前（`needs-decision`），冒烟通过 |
| 相关文档 | 问题与修复方案：`docs/demo-smoke-findings-20270101.md`；分享链接清单：`docs/bot-share-links.local.md` |

## 1. 一页概览

| 阶段 | 做了什么 | 结果 |
|---|---|---|
| A. 导入 Bot | 从 `docs/bot-share-links.local.md` 的 7 条分享链接逐个导入（chief-butler 已先由 owner 创建） | 8 个 Bot 全部创建成功 |
| B. 安装初始化（路径 B） | 改模型单一源 → `preflight.sh` → `bootstrap.sh --skip-preflight` → `init-global.sh --sync` → 打开 4 条全局 automation → 给各 Bot 设模型 | 运行时 167 项一致；方法技能 3 个就位；stall-watch/zombie-reap 常驻；9 条 automation enabled |
| C. demo 冒烟 | `create-demo-project.sh ~/orca-demo` → `init-project.sh demo … --watcher none` → Bot 冒烟问答 → 等流水线自动跑 | 01 票自动走到 `ready-to-merge`→`needs-decision`（merge 无 MR）；02 阻塞中；发现 5 条问题 |
| D. 文档 | 写问题清单与真实项目适用性、本实施总结 | 2 份文档，未改任何脚本 |

## 2. 阶段 A：从分享链接导入 8 个 Bot

### 过程

1. 本机初始只有 `chief-butler`（由 owner 的分享链接创建）。
2. 直接调运行时 RPC `bots.create` 带 `fromShare` 被 Orca 拒绝：
   `A bot can't create a bot. Propose one with \`orca bot create --offer\`; your owner creates it from the card.`
   → 分享链接导入必须由 owner 在 Orca UI 确认。
3. 用 Orca 深链逐个打开分享评审卡（`open "orca://bots/share/<shareId>"`），owner 在 Orca 里点 **Create bot** 后继续下一个。Orca 的待处理分享链接队列只保留一个（`Cn` 单槽），所以只能逐个来。
4. 导入顺序与 shareId：

| # | Bot | shareId | 创建后 agent |
|---|---|---|---|
| 1 | spec-butler | `53274c4e2f9240aebeea120bfeaa756d` | pi |
| 2 | dev-butler | `a69211f3aa2540268b4760bacc6d63d2` | pi |
| 3 | review-butler | `33cfaaaffd4442a39b3f24b9ba65869e` | pi |
| 4 | qa-butler | `19524e4e22564136919342750e4d5aee` | opencode2 |
| 5 | merge-butler | `2cbaa0c207c74bd4923e34f304eb9460` | pi |
| 6 | design-butler | `cd2bbbf70a324155949d08170660c1a9` | pi |
| 7 | architect-butler | `2999bb05e7744599b2b880c176d41006` | pi |

- 加上 `chief-butler`（pi），共 **8 个 Bot** 全部就位。
- 每个 Bot 的分享包带来 SOUL / avatar / skills(`bot-runtime-ops`) / schedules 模板；memory 不含（`MEMORY.md` 为空模板）。分享包里的 schedules 在导入后是**关闭**状态，记录在各 Bot `~/.orca/bots/<name>/import/shared-setup.json` 的 `schedulesOff`。

## 3. 阶段 B：安装初始化（路径 B）

### B1. 环境体检（`./scripts/preflight.sh`，改模型前）

`PASS 13 / WARN 8 / FAIL 0`。关键项：orca ready、git/python3/jq/node 有、`gh` 已登录、`glab` 未装（WARN，GitHub 后端不需要）；方法技能未装、运行时工具未部署、注册表/watcher 目录/portfolio 目录不存在（WARN，待初始化）；`model-config.env` 仍是作者示例 provider。

### B2. 模型单一源（`scripts/model-config.env`，**未提交**）

- 本机可用 provider：`opendesign`、`opencode-go`、`opencode`、`opencode2`、`pi`。示例里的 `open-design/` 不存在 → 改为 `opendesign/`：
  - `MODEL_DEEPSEEK_FLASH=opendesign/deepseek-v4.1-flash`（`MODEL_SPEC_FLASH` / `MODEL_DESIGN` 自动派生）
  - `MODEL_ARCHITECT=opendesign/deepseek-v4-pro`
  - `MODEL_HY4_FLASH=opencode-go/hy4-flash`（本机确实有 `opencode-go/hy4-flash`，保留）
- `WORKER_AGENT=opencode2`、`WORKER_MODEL` 等其余派生关系不变。

### B3. 给各 Bot 设模型（`orca bot set`，回读确认）

| Bot | model | effort |
|---|---|---|
| dev-butler / spec-butler / design-butler | `opendesign/deepseek-v4.1-flash` | 默认 |
| review-butler / qa-butler / merge-butler | `opencode-go/hy4-flash` | 默认 |
| architect-butler | `opendesign/deepseek-v4-pro` | `high` |
| chief-butler | 不限制（留空） | — |

> 说明：`orca bot list --json` 不回显 model/effort，`runtime-health --check` 对 Bot 模型只能标 `UNVERIFIABLE`；上述已通过 `orca bot set` 返回的 `bot.launch.model` / `options.effort` 回读确认。

### B4. `bootstrap.sh --skip-preflight`（6 步）

| 步骤 | 结果 |
|---|---|
| 1 体检 | 跳过（已单独跑过） |
| 2 引导创建 8 Bot | 8 个已存在，全部跳过 |
| 3 同步运行时 | 汇总：更新 0，一致 167，缺失 0，不一致 0；`sync-runtime --check` 通过 |
| 4 安装方法技能 | `grilling` / `to-spec` / `to-tickets` 安装到 `~/.agents/skills`，`--check` 通过 |
| 5 全局初始化 | 4 条全局 automation 已存在（来自分享）→ 跳过；写 `~/.orca/ticket-watch/stall.conf`（automation `00d64e35-…`）；写并加载 `~/Library/LaunchAgents/local.orca.zombie-reap.plist`；拉起 `stall-watch`（PID 98180） |
| 6 收尾自检 | `sync-runtime --check` 一致；`runtime-health --check` 无项目 automation 时 `unverifiable`；automation 计数 4 |

### B5. `init-global.sh --sync`

刷新 4 条全局 automation 的 prompt / model / precheck（不动 trigger 与 enabled 状态）：
`项目统筹 · 每日计划与摘要`、`chief 停滞观察 · 每2小时`、`停滞告警 · chief`、`watcher 守护 · ticket-watch/stall-watch 自动补起`。`stall.conf` 已一致；`zombie-reap` plist 已一致；`stall-watch` 已在运行。

### B6. 打开 4 条全局 automation

- 分享导入时它们全是 `disabled`；`orca automations edit` 没有 enabled 开关 → 通过运行时 RPC `automation.update {id, updates:{enabled:true}}` 逐条打开，回读 `enabled: true` 且 `next` 已排。
- 保留分享带来的 rrule（未改 trigger）：
  - `项目统筹 · 每日计划与摘要`：`0 8,17 * * *`（Asia/Shanghai）
  - `chief 停滞观察 · 每2小时`：`0 9,13,17,21 * * *`
  - `停滞告警 · chief`：`0 4 29 2 *`（占位；实际由 `stall-watch` → `stall-notify` 事件触发）
  - `watcher 守护`：`*/3 * * * *`

### B7. 模型核对

`~/.orca/bin/runtime-health.sh --check`：`models-check: result=ok drift=0 ok=5 unverifiable=8`（5 条项目 automation 核对通过；8 个 Bot 因 `orca bot list --json` 不回显模型不可核）。

## 4. 阶段 C：demo 项目与流水线冒烟

### C1. 建 demo 并登记

```bash
./scripts/create-demo-project.sh ~/orca-demo
./scripts/init-project.sh demo '/Users/fengtailong/orca-demo' --watcher none
```

- 新建注册表 `~/.orca/bot-projects.md`：`demo | /Users/fengtailong/orca-demo | /Users/fengtailong/orca-demo | main`
- 建 5 条 automation（全部 enabled）：
  `Frontier 扫描 · demo`（dev-butler）、`待评审扫描 · demo`（review-butler）、`待验收扫描 · demo`（qa-butler）、`待合并扫描 · demo`（merge-butler）、`退回票分诊 · demo`（spec-butler）
- 写 `~/.orca/ticket-watch/demo.conf`；`--watcher none` 本意不拉起常驻。
- 注：`watcher 守护` automation 仍按 `demo.conf` 自动拉起了 `ticket-watch.sh --config demo.conf`（PID 3569），这是发现的问题之一（见 P1-2）。

### C2. Bot 冒烟（runbook §6）

| Bot | 问题 | 回答要点 | 判定 |
|---|---|---|---|
| spec-butler | 无 `project: <slug>` 怎么办、注册表在哪有哪些字段 | 停下问 owner、不猜路径；`~/.orca/bot-projects.md`，字段 `path / remote / default_branch` | 通过 |
| merge-butler | 什么条件才 merge、门禁不过置什么状态 | `ready-to-merge`、MR opened 且目标为默认分支、无冲突、验收全勾、无未解决 discussion、CI 或本地复测通过、一 MR 一票等；不过则退回 `changes-requested` 或 `needs-decision`，绝不半合并 | 通过 |

### C3. 流水线实跑（20:23–20:41，+08）

| 时间 | 事件 |
|---|---|
| 20:23 | demo 仓库、注册表、5 条 automation 就绪 |
| 20:24 | `Frontier 扫描 · demo` run 1（scheduled）派工 → worker `opencode2` / `opendesign/deepseek-v4.1-flash`，worktree `/Users/fengtailong/orca/workspaces/orca-demo/01-demo-ticket`，分支 `feat/01-demo-ticket`；首轮曾因 Orca 未登记 repo 报 `No project matches`，dev-butler 自行 `orca repo add` 后重试成功 |
| 20:24 | `watcher 守护` run 1 拉起 `ticket-watch`（PID 3569） |
| 20:26 | worker 完成 `scripts/greet.sh` + `scripts/test-greet.sh`（`e8ae7f8`）；票面 `in-review`（`e4b1115` / `346e2ed`） |
| 20:28 | ticket-watch 触发 `待评审扫描 · demo` → APPROVE（R2，QA: full）→ `review-approved`（`5adff1d`） |
| 20:31 | 触发 `待验收扫描 · demo` → PASS（full，3/3 验收 + 11 项独立用例）→ `ready-to-merge`（`265c574`） |
| 20:35 | 触发 `待合并扫描 · demo` → **`needs-decision`**（票面 `MR: n/a`，无 MR iid 过不了门禁，`df2a696`） |
| 20:41 | 02 票仍 `ready-for-agent`（Blocked by 01）；扫描锁为空、worker 已退出、`stall-alerts.tsv` 空 |

**结论**：派工 → 实现 → review → qa 全自动通过，链路正常；停在 merge 是本地 demo 无 MR 导致（详见问题清单 P1-1）。

### C4. 值守自动化

- 21:00 `chief 停滞观察 · 每2小时` run 1 输出「无异常」：stall-watch PID 98180 在跑、监控 1 项目 2 张票；无 `stall-alerts.tsv`、无锁持有、worker 均已退出；`stall.log` 仅 20:18 启动时一条 `registry_missing`（注册表 20:23 才生成）。
- 同日 `watcher 守护` 已补齐 demo 的 ticket-watch（PID 3569）。

## 5. 当前状态清单

| 项 | 状态 |
|---|---|
| Bot（8） | chief / spec / dev / review / qa / merge / design / architect 全部存在；qa=opencode2，其余 pi；模型按 B3 |
| 全局 automation（4） | 全部 enabled；rrule 见 B6 |
| demo automation（5） | 全部 enabled；`Frontier / 待评审 / 待验收 / 待合并 / 退回票分诊 · demo` |
| 项目注册表 | `~/.orca/bot-projects.md`：1 行（demo） |
| 常驻进程 | `stall-watch.sh`（PID 98180）、`ticket-watch.sh --config demo.conf`（PID 3569） |
| launchd | `local.orca.zombie-reap` 已加载 |
| 运行时 | `~/.orca/bin` 已部署；`sync-runtime --check` 一致（168 项含 handoff） |
| 方法技能 | `~/.agents/skills/{grilling,to-spec,to-tickets}` 已装 |
| 模型核对 | `runtime-health --check`: `result=ok drift=0 ok=5 unverifiable=8` |
| 连接器 | GitHub `gh` 已登录（owner）；Slack 未连接；Linear / Google 未登录 |
| demo 票 | 01 `needs-decision`（merge 无 MR）；02 `ready-for-agent`（Blocked by 01） |
| 仓库改动 | `scripts/model-config.env`（open-design→opendesign）未提交；新增两份文档未提交 |

## 6. 发现的问题与后续

发现的问题、证据、修复方案及「真实项目是否成立」见 `docs/demo-smoke-findings-20270101.md`，摘要：

| # | 问题 | 真实项目成立？ | 建议 |
|---|---|---|---|
| P1-1 | merge 在本地 demo 无 MR 时收不了口（`needs-decision`） | 不成立（demo 特有） | 若要 demo 端到端闭环，给 merge-butler 加本地 close 分支 |
| P1-2 | `--watcher none` / `--no-start` 被 `watcher 守护` 抵消（demo.conf 仍被拉起） | 条件成立（仅显式 none/no-start） | conf 增加 `autostart=0`，守护跳过 |
| P1-3 | `init-project.sh` 不登记 Orca repo registry，首轮 `worktree create` 报 `No project matches` | 成立 | 登记后顺带 `orca repo add`（已存在则跳过） |
| P2-1 | review/qa 在 demo 上绕过 MR 门禁（临时 gate / 裸 `status`） | 不成立（demo 特有） | `review-gate.sh` 加本地 demo 判定 |
| P2-2 | QA 证据落在系统临时目录（`/private/var/folders/.../opencode/`） | 成立 | qa-butler 规定固定证据目录（如 `~/.orca/qa-evidence/<slug>/<ticket>/`） |

后续建议：
1. 把 `scripts/model-config.env` 的改动与两份文档提交（走仓库流程）。
2. 接真实项目：`./scripts/init-project.sh <slug> <绝对路径> [默认分支]`；注意 P1-3，先 `orca repo add <路径>`（或等修法落地）。
3. 分享包带来的旧项目定时任务（chrome-extension / ionic-ops-app / nanobot / orca-bots / pipeline-plugin / projects-viewer / S3 shadow）仍关闭；接对应真实项目时由 `init-project.sh` 重建。
4. Slack 连接：需要时 `orca bot connectors --offer slack`（各 Bot 各自连接）；不接也能跑主流程。

## 7. 关键命令速查

```bash
# 体检 / 同步 / 全局刷新
cd /Users/fengtailong/WorkSpace/orca-dev-bots
./scripts/preflight.sh
./scripts/sync-runtime.sh --check
./scripts/init-global.sh --sync
~/.orca/bin/runtime-health.sh --check

# 查看现状
orca bot list
orca automations list
orca automations runs
cat ~/.orca/bot-projects.md
pgrep -fl "ticket-watch.sh|stall-watch.sh"

# 新项目
./scripts/init-project.sh <slug> <项目绝对路径> [默认分支] --dry-run
./scripts/init-project.sh <slug> <项目绝对路径> [默认分支]

# demo 重跑（换目录）
./scripts/bootstrap.sh --demo ~/orca-demo-2
```

> 本文只做记录，未改任何脚本或配置（除阶段 B2 的 `scripts/model-config.env` 一处）。
