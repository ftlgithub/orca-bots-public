# 运行机制（详细版）

| 项 | 值 |
|---|---|
| 版本 | 1.1 |
| 生效日期 | 2026-12-30 |
| 变更说明 | 1.1：并发闸改按每项目有效上限与项目桶；停滞摘要补分状态阈值/票级冷却/四态/单实例锁并链 runbook |
| 适用范围 | 单票从 `ready-for-agent` 到 `done` 的运行机制：驱动层、锁、事件加速、停滞观察 |
| 维护者 | 工程负责人 |
| 相关文档 | [`workflow.md`](./workflow.md)、[`handoff.md`](./handoff.md)、[`agent-runbook.md`](./agent-runbook.md) |

> 这份文档回答一个问题：**一张票从 `ready-for-agent` 到 `done`，中间到底发生了什么。**
> 流程俯瞰见 [`workflow.md`](./workflow.md)；制度和字段定义见 [`handoff.md`](./handoff.md)；建/改 automation 的命令见 [`agent-runbook.md`](./agent-runbook.md) §5。

## 一句话

**票的 `**Status:**` 是唯一契约，5 条定时扫描是驱动，认领锁防重复，事件监听器只是加速器。** Bot 之间不传话，只改票；唯一的跨 agent 消息是 worker 完成时用 `--chat new` 把结果报给 dev（新 chat 直接进 MONITOR）。**

```mermaid
flowchart TB
    subgraph TRIGGER["触发"]
        direction LR
        cron["automation<br/>dev / review / qa / merge 每 3 分钟<br/>spec 每 5 分钟"]
        watch["ticket-watch.sh<br/>可选加速器 · 2 秒"]
    end

    subgraph BOTS["5 个常驻 Bot · precheck 有票 + 抢锁后启动"]
        direction LR
        dev["dev"]
        review["review"]
        qa["qa"]
        merge["merge"]
        spec["spec"]
    end

    subgraph TICKET[".scratch 票（git 里的文件）"]
        direction LR
        ready["ready-for-agent"] --> inprogress["in-progress"] --> inreview["in-review"] --> approved["review-approved"] --> tomerge["ready-to-merge"] --> done(["done"])
        inreview -->|changes-requested| changes["changes-requested"]
        approved -->|changes-requested| changes
        tomerge -->|changes-requested| changes
        changes -->|dev 返工| inprogress
        needspec["needs-spec-rework"] -->|spec 分诊| ready
    end

    cron --> dev & review & qa & merge
    cron --> spec
    watch -.-> BOTS

    dev -.->|扫描| ready
    dev -.->|扫描| changes
    review -.->|扫描| inreview
    qa -.->|扫描| approved
    merge -.->|扫描| tomerge
    spec -.->|扫描| needspec
```

---

## 1. 驱动层：5 条项目级 automation（+ 全局 4 条）

| Bot | 扫描状态 | 节奏 | precheck |
|---|---|---|---|
| dev | `ready-for-agent` / `changes-requested`（含 `in-progress` 超时对账） | 每 3 分钟（:00） | `dev-precheck.sh`（`claim` + `claim-stale`） |
| review | `in-review` | 每 3 分钟（:01） | `claim review` |
| qa | `review-approved` | 每 3 分钟（:02） | `claim qa` |
| merge | `ready-to-merge` | 每 3 分钟（:00） | `claim merge` |
| spec | `needs-spec-rework` | 每 5 分钟（:04,:09,…） | `claim spec` |

> 以上 5 条由 `scripts/init-project.sh` 为每个项目创建（统一 `--agent opencode2`），并配 `~/.orca/ticket-watch/<slug>.conf`。全局侧由 `scripts/init-global.sh` 另外创建 4 条 chief-butler automation：每日计划与摘要、每 2 小时停滞观察、停滞告警、每 3 分钟 watcher 守护；它们不扫票状态，也不改票。`stall-watch.sh` 只读 ticket-watch 日志/告警表做停滞观察。

每次触发先跑 precheck（60 秒超时）。precheck 做两件事：

1. 本地 `.scratch` 里有没有这个状态的票？**没有 → exit 1，session 根本不启动**，所以空转几乎零成本。
2. 有票 → 原子地抢锁（`mkdir`），抢不到也 exit 1。

错峰只减少多个 Bot 同时读写 `.scratch` 的撞车，**防重复靠的是锁，不是错峰**。

> `architect-butler` 不在这 5 条里：它没有 automation，只由人 / Slack `@` 唤醒，也不参与下面的 `Status` 链。

### 1.1 一次唤醒里有哪些东西：automation / run / run chat / worker

precheck 放行后，Orca 才建 `run`；`run` 的载体是一条 chat，也就是 Bot 这一轮的**工位**（run chat）。这三层经常被混成一件事，分开看：

| 层 | 是什么 | 怎么认 | 生命周期 | 成本 |
|---|---|---|---|---|
| **automation** | 定时规则 | `orca automations list`；名称 + cron | 长期 | 0（只是钟） |
| **run** | 一次执行记录 | `orca automations runs --id <uuid>`；标题 `… run 487` | 一次 | 0 |
| **run chat** | 这次执行的会话 = 工位 | 标题与 run 同名；`runs --json` 里的 `chatSessionId` | 跑完留在列表里，不再续用 | **主要成本在这里** |
| **worker** | Bot 派出去的执行体 | `orca orchestration worker-list`；`structworker_…` | 到它汇报为止 | 独立计费 |
| **Home chat** | Bot 常驻对话 | `orca bot chats` 里那几条固定标题 | 长期 | 只在有人说话时花 |

```
precheck exit 0
  └─ run（#487）
       └─ run chat（工位）
            ├─ Bot 读票、判断、派 worker、改状态
            ├─ worker_done 投回这里（run-create 的 --from 绑的就是它）
            └─ --results-to chat 把最终结论也贴这里
```

四条容易混的：

1. **run chat 不是 worker 的 chat。** worker 没有 chat，只有自己的会话和 worktree；它完成时是往 Bot 的工位**寄一封回执**。
2. **run chat 不是 Home chat。** Home 是你和 Bot 常驻对话的地方；run chat 是一次性工位，派完即止。在 run chat 里追问，每条都要重发整段历史（2026-12-09 实测 4 条追问占单会话 50%）。
3. **run chat 跑完不会自动删**，所以一天会攒几十条。**不要复用**：`--runs-in chat` 每次续用都要重发历史，实测单回合 55–60k，新会话 17k，而且只涨不降。
4. **`skipped_precheck` 的 run 没有 chat**（`chatSessionId: None`）——这是唯一真正零成本的形态，也是大多数触发的结局。

`--runs-in` 的三档：

| 值 | 行为 | 用在哪 |
|---|---|---|
| `new`（默认） | 每轮开新工位，跑完留着但不续用 | 所有定时扫描 |
| `chat` | 续 Bot 的 Home chat | 只有「必须在原对话里接着答」的场景 |
| `chat:<id>` | 续指定 chat；那条 chat 关了 run 直接失败 | 同上，且要确保它不被关 |

`--results-to` 只决定**结果投到哪**（`chat` / `thread` / `none` / `channel:<x>` / `linear:<issue>`），不决定要不要起会话；设 `none` 只是不贴结果，模型照样跑、照样计费。

排查时看两处：

```bash
orca automations runs --id <uuid> --json   # 每轮：status / chatSessionId / precheckResult / usage
orca bot chats                              # run chat 与 Home chat 都在这里，靠标题区分
```

## 2. 互斥层：认领锁

- 脚本：`scripts/scan-claim.sh` → 安装到 `~/.orca/bin/scan-claim.sh`
- 位置：`~/.orca/scan-locks/<项目名>-<路径校验和>/<bot>.lock`
- **一个 bot 一把锁**，五个常驻流水线 bot 互不阻塞；不同项目也互不影响
- 锁内容带 `started` 时间戳和票清单，TTL **720 秒**
- 超龄的锁在下一次 claim 时被原子回收（`mv` 只允许一个赢家）
- **不跨机器**：同一项目只让一台机器跑扫描，另一台机器手工 `run` 仍可绕过。所以「一套 Bot 只能有一台执行机」，迁移步骤见 [`agent-runbook.md`](./agent-runbook.md) §9

锁的意义不是「只准一个 session」，而是「同一时间只有一个 session 在动这个 bot 的票」。没有它，一轮工作超过 3 分钟，下一班就会再起一个 session 干同一张票。

## 3. 票：唯一契约

> 字段清单、可选段与票模板以 [`handoff.md`](./handoff.md) §2 为准；本文不再维护副本。

票是 `.scratch/<feature-slug>/issues/<NN>-<slug>.md` 一个文件。跨阶段传话用票尾的 `## 交接` / `## Review Digest` / `## QA Evidence` 三个可选段，约束见 `handoff.md` §2。

票状态只在**本地 checkout** 改、commit、push。precheck 不 `git pull` —— 前提就是这条不变量。谁在别的机器或 GitLab / GitHub 网页上改 `Status`，本地就会落后、扫描会漏票。

本地运行数据与票分开：票从 git ref 读，`events.jsonl` 从工作树读且不进 git，规范见 [`events.md`](./events.md)。

## 4. 一次完整流转

| 步 | 谁 | 动作 | 延迟 |
|---|---|---|---|
| 1 | automation | precheck 有票 + 抢锁 → 起 session | ≤3 分钟（有监听器 ≤2 秒） |
| 2 | dev | SCAN 算 frontier（含 Design 门禁、DAG、幂等检查） | 会话内 |
| 3 | dev | PLAN → 建 run/task → 决定并行度（按本项目有效上限，默认 2） | — |
| 4 | dev | DISPATCH → 建 worktree → 派 worker → 票置 `in-progress` | — |
| 5 | worker | 写代码、跑测试、开 MR，按契约回报 | 6–9 分钟 |
| 6 | dev（新 chat） | 填 `**MR:**`、置 `in-review`、写 `## 交接` | 由 worker 消息唤醒 |
| 7 | automation | review 扫到 `in-review` | ≤3 分钟 |
| 8 | review | 读 diff/票/CI → 评 → 写 `## Review Digest` → `review-approved` 或 `changes-requested` | — |
| 9 | automation | qa 扫到 `review-approved` | ≤3 分钟 |
| 10 | qa | 拆矩阵 → 执行 → 留证 → 写 `## QA Evidence` → `ready-to-merge` 或 `changes-requested` | — |
| 11 | automation | merge 扫到 `ready-to-merge` | ≤3 分钟 |
| 12 | merge | GATE → TEST（MR head SHA 干净 worktree 重跑）→ merge → 票 `done` → 清理 worktree | — |
| 13 | — | 结束 | — |

失败走回头路：任一环节不合格 → `changes-requested` → dev 返工 → 回到 `in-review`。
票本身有问题 → `needs-spec-rework` → spec 分诊 → 改回 `ready-for-agent` 或 `needs-decision`。

**单跳最坏延迟**：3 分钟（扫描）+ session 启动。五跳加起来，理论最坏约 15–20 分钟纯等待；有监听器时降到秒级。

## 5. 每个 Bot 的硬规则

**dev**（只调度，不写代码）

- 不自己改文件、不自己开 MR；代码由 worker 在独立 worktree 写
- 派工前幂等检查：已有 running worker 或 `MR:` 非空就跳过
- 不 merge，不碰别人的分支

**review**（只提问题）

- 作者是自己 / 自己参与过的 MR → 回避
- Blocker 必须有证据（文件:行、命令输出、验收编号）
- CI 红、有 Blocker、验收没逐条核对 → 一律不给 APPROVE

**qa**（独立验收）

- 不碰产品代码，只写测试；不信任 worker 自测和 CI 绿
- 每条结论必须有证据（截图/录屏/HAR/日志），失败必须「预期 vs 实际」
- 有 P0/P1 → 只能 FAIL；环境不可用 → BLOCKED，不算通过

**merge**（唯一的合并者）

- 不信任工作树，按 MR head SHA 在干净 worktree 重跑测试
- 找不到测试命令 → 不合并，票置 `needs-decision`
- 复测失败 → 贴最后 40 行，置 `changes-requested`

**spec**（只分诊退回票）

- 只自动修三类：验收可测性、`Blocked by`、范围拆分
- 其余一律 `needs-decision`；**不自动开 GRILL**，需求要改的转人

**architect / design / chief**（旁路，不推进票状态）

- architect / design 只由人 / Slack `@` 按需唤醒，不建项目扫描 automation
- chief 只跑全局 automation（计划/摘要、停滞观察/告警、watcher 守护）；停滞观察只读、只记录/告警，不改票、不抢锁、不通知其它 Bot

## 6. 并发控制的三道闸

1. **锁**：同一 bot 同一项目同时只有一个 session 在动票
2. **派工 run 即放锁**：dev 派完就进 DONE、立即 release；锁只覆盖「扫描 + 派工」，不再覆盖 worker 运行的那 6–9 分钟
3. **每项目有效上限**：锁放早了，锁本身不再限制并发；改由 PLAN 按每项目有效上限判断，并在派新工前跑只读 `plan-gate`。有效上限 = override `dev_wip` > plan 表 `dev_wip` > `DEV_MAX_WORKERS` 默认 2；worker 按项目桶计数（workspace 父目录名 = slug），全局上限只认 override 的 `global_dev_wip`（没写不封顶）；诊断看 `dev_wip=` / `src=` / `workers=` / `global=`。契约见 [`chief-butler/refs/plan-contract.md`](./chief-butler/refs/plan-contract.md) 与 [`docs/adr/0001-dev-wip-single-source.md`](./docs/adr/0001-dev-wip-single-source.md)。

dev 的 1–3 是配套的：不早放锁，下一班扫描会被堵满 12 分钟；早放锁但不在 PLAN 按有效上限数项目桶，3 分钟一班就会超过本项目上限。Review / QA / Merge / Spec 仍按「逐票 release + 重新 claim」。

## 7. 事件监听器（可选加速器）

`scripts/ticket-watch.sh`。脚本由 `init-project.sh` 为每个项目写 `~/.orca/ticket-watch/<slug>.conf` 并拉起常驻（按项目路径选 zshrc 网关或 launchd `local.orca.ticket-watch.<slug>`，机器重启后自动拉起）。全局 `watcher 守护`（chief-butler，每 3 分钟）会检查各项目 ticket-watch 与 stall-watch 进程，缺失则补起。

原理：五个常驻流水线 bot 共用一个本地 checkout，票状态由这台机器上的进程改，所以**文件变更就是事件**。

- 每 2 秒比对一次 `**Status:**` 的值，只在新状态「变成」六个触发状态之一时动作
- 首次运行只 seed 现状，不会把历史票全部重触发
- 触发前先 claim；抢不到**不吞这次变化**：保留该票旧状态、下一轮重试（首次与每 60s 记一行，超过 900s 记 ALERT），避免监听器和兜底扫描被同一把锁一起堵住
- `orca automations run` 会触发一次，失败就 release，不留死锁
- 映射：`ready-for-agent|changes-requested→dev`、`in-review→review`、`review-approved→qa`、`ready-to-merge→merge`、`needs-spec-rework→spec`
- 边界：**只覆盖本机这个 checkout**。别的机器推上来的变化仍由扫描接住

自检脚本 `scripts/tests/test-ticket-watch.sh` 用夹具 + 桩覆盖路由、去重、抢锁、失败释放和常驻循环，不触发任何真 automation。配置：`~/.orca/ticket-watch/<slug>.conf`（项目路径 + 每个 bot 的 automation UUID + 轮询间隔），`SCAN_CLAIM_BIN` / `TICKET_WATCH_STATE` 两个环境变量可覆盖桩路径和状态目录（自检脚本就靠它们隔离）。

停滞侧另有 `scripts/stall-watch.sh` + `~/.orca/ticket-watch/stall.conf`（只读 watchdog，不写票、不抢锁、不派 worker）：按状态分阈值（progress / review / qa / dev / merge，`stall.conf` 可覆盖），票级冷却账本 `stall-cooldown.tsv`，四态 `STALL` / `DEFER` / `PAUSED` / `RECOVERED`，并以 state 目录级单实例锁防多实例静默漏报；只有真正写出的 `STALL` 才经 `stall-notify.sh` 触发 chief 告警。细节与配置见 [`agent-runbook.md`](./agent-runbook.md) §5.9.1。`scripts/shadow-watch.sh` / `gate-a-shadow.sh` 为可选 S3 shadow 检查，不属于主流程。

## 8. 失败模式与兜底

| 现象 | 原因 | 兜底 |
|---|---|---|
| 票不动 | 没人扫这个状态 | 五个状态都有 owner，跑 `orca automations list` 核对 |
| 12 分钟没动静 | session 崩了、锁没释放 | TTL 超龄自动回收 |
| 重复处理同一张票 | 锁被绕过、或 `run` 绕过 precheck | 每个 bot 起手有幂等检查（`MR:` 非空、worker 在跑） |
| 票卡在 `hold` / `needs-decision` | 故意停 | **只有人能推**，扫描不碰 |
| 跨机器不同步 | precheck 不 pull | 不变量：状态只在本 checkout 改 |
| 事件丢了 | 监听器没跑 / 服务挂 | 扫描是兜底，最多慢 3 分钟 |

## 9. 仍然是人工的

- **spec 的 INTAKE / GRILL**：需求访谈必须人参与，没有 automation
- **`needs-decision`、`hold`**：设计上就是人的
- **监听器的常驻**：由 `init-project.sh` 按项目写好 `~/.orca/ticket-watch/<slug>.conf` 并拉起（zshrc 网关或 launchd），全局 watcher 守护每 3 分钟兜底补起；没有它时只剩定时扫描
- **首次 / 大改动 run 的确认**：dev 在 frontier > 2 张或高风险仓库时先贴计划等人确认

## 10. 已知边界与待核对

- **托管后端双栈**：merge-butler 的 `merge-once.sh` 按 origin URL 自动分派 `gh`（GitHub PR）或 `glab`（GitLab MR）；门禁不依赖远端 CI，按 MR/PR head SHA 在干净 worktree 本地复测。
- **worker 超时**：`scripts/zombie-reap.sh` 由 launchd `local.orca.zombie-reap` 每 10 分钟检查（`claimStatus=live` + `lastTurn=settled` 超 30 分钟 + 连续两次命中才终止）；人工排查仍看 `orca orchestration worker-list --json` 的 `liveness`。
- **事件监听器 / watcher 守护 / 停滞观察**：已用夹具自测覆盖；停滞后只读告警，不自动热修（owner 口径）。
- **全自动合并**：无人类 approve，`hold` 是唯一人工刹车；`needs-decision`、`hold` 只能由人解除。
- **同一项目只让一台机器跑扫描 / watcher**：precheck 读本地 `.scratch`、锁也是机器本地的；两台机器同时开会重复派工。
- **未覆盖的故障注入**：`run` 失败、>2 张票积压、监听器停机期间事件丢失，仍靠定时扫描兜底。
- **QA 三档**：T0 smoke 的 `≤15 工具调用、≤5 分钟` 是预算不是保证；分级由 `qa-tier.sh` 只升不降。
