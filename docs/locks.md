# 扫描锁（认领锁）机制：实现与运行方式

| 项 | 值 |
|---|---|
| 版本 | 1.2 |
| 生效日期 | 2026-12-30 |
| 变更说明 | 1.2：dev worker 并行口径改为每项目有效上限 |
| 适用范围 | 扫描锁/认领锁实现与运行方式（`scan-claim*.sh`、`ticket-watch.sh`、`dev-precheck.sh`） |
| 维护者 | 工程负责人 |

> 面向所有 Bot 与 owner。覆盖 `scripts/scan-claim*.sh`、`ticket-watch.sh`、`dev-precheck.sh` 的认领锁。
> 代码基线：2026-12-21（含 item 91/97/103）。
> 深度入口：`shared/refs/execution.md`（Bot 执行规范）、`agent-runbook.md §5.8`、`scripts/README.md`。

---

## 1. 一句话

**每个项目、每个 Bot 只有一把锁**（`~/.orca/scan-locks/<项目>-<校验和>/<bot>.lock/`），用来保证「同一个 Bot 在同一个项目上，同一时刻只有一个会话在扫描/派工/收口/写票」。
并发的不是锁，而是 **dev 派出去的 worker**（每项目有效上限，默认 2，各自 worktree，不持锁）。

涉及的 Bot（锁短名）：

| Bot | 锁名 | 什么时候拿锁 |
|---|---|---|
| dev-butler | `dev.lock` | Frontier 扫描派工；worker done 后的 MONITOR 收口；对账（claim-stale） |
| review-butler | `review.lock` | 评审 `in-review` 票 |
| qa-butler | `qa.lock` | 验收 `review-approved` 票 |
| merge-butler | `merge.lock` | 合并 `ready-to-merge` 票 |
| spec-butler | `spec.lock` | 分诊 `needs-spec-rework` 票 |

chief-butler / architect-butler / design-butler 不拿这种锁（chief 只写 plan/摘要；architect / design 按需只读）。worker 也不拿（它只在自己的 worktree 干活）。

---

## 2. 锁长什么样

```
~/.orca/scan-locks/
└── acme-lib-1597002966/            # basename(项目路径) + cksum(规范化后的绝对路径)
    ├── dev.lock/
    │   ├── round.json             # 轮次快照（见下）
    │   ├── started                # epoch：本轮开始时间
    │   ├── tickets                # 本轮扫到的候选票路径（每行一个）
    │   └── session                # 可选：持有者 ORCA_AGENT_SESSION_ID（认领后写入）
    ├── review.lock/
    ├── qa.lock/
    ├── merge.lock/
    └── spec.lock/
```

- `round.json`（`scan-claim.sh` 先写 `.round.json.tmp` 再 `mv` 原子替换）：
  `claimed_at`（**轮次 id**，= 本轮首次 claim 的 epoch 秒，锁定后不变）、`heartbeat`（可续的租约时间）、
  `scan`（本轮允许扫描的状态列表）、`write`（端口 → 目标状态）、`working`（节点进行中状态）、
  `source`（`effective` / `hardcoded`）、`source_hash`、`ref`、`ref_commit`、`read_at`。
- `claimed_at` 是「轮次身份」：`ticket.sh … --port … --round R` 会读 `round.json` 校验 `R == claimed_at`；锁被回收换轮后旧 round 的写入会被拒绝（fail-closed）。
- 锁路径 key 与 `ticket.sh` 的写入口用同一算法，两边必须一致。

### 关键时间参数（环境变量可覆盖）

| 名称 | 默认 | 含义 |
|---|---|---|
| `SCAN_CLAIM_TTL_SECONDS` | **720s（12 分钟）** | 租约；按 `heartbeat`（无则 `started`/锁目录 mtime）算龄 |
| `SCAN_CLAIM_SHORT_SECONDS` | **120s** | 短龄护栏：锁龄 <120s 时 **不查活**，直接快速拒绝（省 `orca agent show` 调用） |
| `SCAN_CLAIM_HARD_MAX_SECONDS` | **2×TTL = 1440s** | 硬上限：只对「不可判定/无身份」的锁生效；**活跃 session 永不强制回收**（item 91） |
| `DEV_STALE_SECONDS` | **600s** | dev 对账兜底（`claim-stale`）的票文件 mtime 阈值 |
| `SCAN_CLAIM_PREFIRE` | 环境变量，默认 0 | `1` = 预抢调用（watcher / precheck）：新建或回收的锁**不写 session**，保持无主 |

`--wait <秒>`（item 103，已落地）：锁被活跃 session 占用时短退避重试（2→4→5s 上限，中间重试静默），超时才按原拒绝处理；默认 0 保持旧行为。成功等待会输出 `note：等待锁释放 Ns 后 claim 成功`。

---

## 3. 操作命令（`scan-claim.sh`）

```bash
SC=~/.orca/bin/scan-claim.sh
P=/Users/me/work/acme-lib

$SC claim      <bot> <状态|状态1|状态2> <项目> [--adopt] [--wait 秒]  # 有票 + 抢到锁 → exit 0
$SC claim-stale <bot> <项目> [min_age_sec]     # in-progress 票 mtime ≥ min_age → exit 0
$SC round      <bot> <项目>                    # 打印本轮 claimed_at（round id）
$SC renew      --round <R> <bot> <项目>        # 只续 heartbeat（可选自检，不是必须）
$SC release    <bot> <项目> [--round <R>]      # 放锁
$SC identify   <bot> <项目> [--ticket <file>]  # 非 PREFIRE session 首个动作：当前轮无主锁自动记 session
$SC status     <bot> <项目>                    # 只读：locked/free + age/ttl/round/票（永不写身份）
```

- `<bot>` 写 `dev` 或 `dev-butler` 都会归一成 `dev`。
- 退出码：0 成功；1 被拒/无票/状态不匹配（输出原因）；2 用法/参数错误。
- **`claim` 之前先 scan 票**：没有该状态的票时不抢锁直接 exit 1（输出「跳过：没有 Status: … 的票」），所以空扫描不会占锁。

### 状态 pattern 与各 Bot 的入口

| Bot | `claim` 的 status 参数 | `port` 语义（`ticket.sh --node X --port pass|fail|spec --round R`） |
|---|---|---|
| dev | `ready-for-agent|changes-requested`（派工）；`in-progress`（worker done 收口自 claim） | pass→`in-review`，fail→`ready-for-agent`，spec→`needs-spec-rework` |
| review | `in-review` | pass→`review-approved`，fail→`changes-requested`，spec→`needs-spec-rework` |
| qa | `review-approved` | pass→`ready-to-merge`，fail→`changes-requested`，spec→`needs-spec-rework` |
| merge | `ready-to-merge` | pass→`done`，fail→`changes-requested`，spec→`needs-spec-rework` |
| spec | `needs-spec-rework` | pass→`ready-for-agent` |

（表来自 `scripts/predicates.sh` 单一源；状态转移合法性 `predicate_allowed_from` 也在这里。）

---

## 4. 谁在什么时候拿锁 / 放锁

### 4.1 三条触发通道

1. **ticket-watch（2 秒轮询 `.scratch/*/issues`，事件驱动）**
   - 发现某张票的 `**Status:**` 变化 → 按状态路由到 Bot → 调 `fire()`：
     - **dev**：先过 `dev-precheck.sh`（plan 闸门、worker 满员、DAG frontier、claim-stale 兜底都在里面；它自己用 `SCAN_CLAIM_PREFIRE=1` 抢锁）。precheck 通过后 watcher 不再 claim。
     - **review/qa/merge/spec**：watcher 自己 `SCAN_CLAIM_PREFIRE=1 scan-claim.sh claim <bot> <pattern> <project>` 预抢锁（**无主**）；抢不到（锁在别人手里）→ `fire()` 返回 2，watcher **不丢事件**、保留旧状态下轮重试（日志 `defer … 仍被锁占着`）。
     - 抢到锁后 `orca automations run <automation-id>`（`env -u ORCA_AGENT_SESSION_ID …` 清环境）拉起对应会话；触发失败会 `release` 刚抢的锁。
   - 注意：只有 **Status 变化**才触发；worker done 不改票状态 → 不经过 watcher，而是 orchestrator 直接唤醒 `worker done:` 新 chat（MONITOR）。
   - watcher 进程启动时 `unset ORCA_AGENT_SESSION_ID ORCA_SESSION_ID ORCA_TERMINAL_HANDLE`（item 79/84），保证预抢锁永不写别人的 session。

2. **定时扫描 automation（Frontier 每 3 分钟；review/qa/merge/spec 每 3 分钟错峰）**
   - automation 的 **precheck** 命令就是 `scan-claim.sh claim <bot> <pattern> <project>`（dev 是 `dev-precheck.sh <project>`）——等同于 watcher 的预抢；exit 0 才会唤醒会话。
   - 会话被唤醒后在 prompt 指引下执行 **`claim <bot> <pattern> <project> --adopt`**（认领无主预抢锁）继续；被拒才停手。
   - dev Frontier prompt 特殊：precheck 已用 dev-precheck 抢到 dev.lock，会话**继承**该锁，不要再 claim。

3. **worker done / 手工触发**
   - worker 完成/卡住会以新 chat 唤醒 dev（主题 `worker done: <票号>`），该会话按 `dev-butler/phases/monitor.md` 直接进 MONITOR：先 `report-classify.sh` 分类 → 票仍 `in-progress` 且 `status: done` → **`scan-claim.sh claim dev 'in-progress' <project> --wait 120`**（item 103；旧行为无 `--wait`）自 claim 一轮 → 收口写票 → `release --round`。
   - 手工 `orca automations run` 不跑 precheck，所以 prompt 要求会话自己 `claim --adopt`；手动或 API 触发的会话同样遵守。

### 4.2 一次 claim 在锁里做了什么

`claim` 先读生效图（`effective.sh resolve` → 有配置走 effective，未配置走 `predicates.sh` 硬编码表；读失败/禁用 → 不 claim），然后：

1. `acquire_lock`（详见 §5）：`mkdir` 新锁，或回收/认领旧锁。
2. `write_round_snapshot`：写 `round.json`（`claimed_at` = 已有快照则保留，否则 now；`heartbeat=claimed_at`）。写失败 → `rm -rf $LOCK` 不留僵尸。
3. 记一行 `effective.jsonl`（action=`claim` ok, detail=round）——事后排障的唯一「本轮用哪版图」记录。
4. stdout：`claimed <bot> @ <project> (ttl 720s, round <claimed_at>)` + 候选票列表。

### 4.3 身份（`session` 文件）怎么建立

- **预抢锁故意无主**：watcher/precheck 用 `SCAN_CLAIM_PREFIRE=1`，新建/回收的锁**不写 `session`**（item 79）。
- **被派出的 session 首个动作自动记身份**（item 91，A2）：非 PREFIRE 的 session 调 `ticket-brief.sh`（`identify`）/ `round` / `renew` / `claim --adopt`，命中当前轮且锁内 session 空时用 `set -o noclobber` 原子写入自己的 `$ORCA_AGENT_SESSION_ID`（一个赢家）。
- **`status` 只读不写**（避免 qa/chief 只读排查毒化锁）；被拒的 plain claim 不写；PREFIRE 永远不写；过期无主旧锁不写。
- 非 PREFIRE 的 session 自己 `claim` 新建/回收锁时直接写自己的 session。
- `--adopt`：锁是本人 → 幂等成功并刷 heartbeat；锁无主且未过期 → noclobber 写自己并刷 heartbeat（**保留原 `claimed_at`/round**）；锁里有别人或已过期 → 看 §5 的查活判定。

---

## 5. 抢锁判定（`acquire_lock`）

### 5.1 查活 `lock_liveness`

读 `session` 文件里的 sid → `orca agent show <sid>` 第一行状态：

| 输出 | 判定 |
|---|---|
| `… · working` / `idle` / `waiting` | **活**（0）→ 不回收 |
| `… · done`、`No agent …`、`… isn't open` | **死**（1）→ 可回收 |
| 无 `session` 文件 / 空 / CLI 失败 / 文案不识别 | **不可判定**（2）→ 按 TTL 规则 |

### 5.2 决策表

**A. 锁不存在** → `mkdir` 成功即拿到；写 `started`、`tickets`；非 PREFIRE 且有 session id 才写 `session`。

**B. 带 `--adopt` 的 claim**（session 调用）

| 锁内 session | 锁龄 | 结果 |
|---|---|---|
| = 自己 | 任意 | 幂等成功，刷 heartbeat |
| 空/无文件 | < TTL | noclobber 写自己 → 成功（**认领无主预抢锁**，round 不变） |
| 空/无文件 | ≥ TTL | 走「不可判定」分支（见下） |
| 别人 · 活 | 任意（含超 HARD_MAX） | **拒绝**（`活跃 session … 不回收`） |
| 别人 · 死 | 任意（< TTL 也可） | **立即回收**（`回收死 session 的锁`，不等 TTL） |
| 别人 · 不可判定 | < 120s | 快速拒绝 |
| 别人 · 不可判定 | 120s..TTL | 拒绝（`上一轮仍在处理`） |
| 别人 · 不可判定 | TTL..HARD_MAX | 回收 |
| 别人 · 不可判定 | ≥ HARD_MAX | 回收 |

**C. 不带 `--adopt` 的普通 claim**（watcher/precheck 预抢、或会话直接 claim）

| 锁龄 | 判定 |
|---|---|
| < 120s（SHORT） | 快速拒绝（不调用 `orca agent show`，省成本）；若 ≥TTL 才回收 |
| 120s..HARD_MAX | 查活：活→拒；死→**立即回收**；不可判定→ ≥TTL 回收否则拒 |
| ≥ HARD_MAX | 查活：活→拒（活跃永不强制回收）；死/不可判定→回收 |

**回收动作**：`mv $LOCK $LOCK.stale.$$`（只有一个赢家会成功）→ `rm -rf` 旧目录 → `mkdir` 新锁 → 写 `started`/`tickets`；PREFIRE 不写 session，非 PREFIRE 写自己 session。竞争失败 → `跳过：回收超龄锁时竞争失败，下一轮再试`。

> 要点：**活跃 session 不会被抢走**（哪怕跑了 35 分钟超过 TTL/硬上限）；死 session 的锁 120s 后即可被回收；无主旧锁（无 session 文件）只能等 TTL 到期后回收（防止刚 mkdir 还没写完的并发窗口——锁龄在无快照时退回目录 mtime）。

### 5.3 `claim-stale`（dev 收口兜底）

`scan-claim.sh claim-stale dev <project> <min_age>`：
- 扫所有 `**Status:** in-progress` 票，取 `file_age`（mtime，最近一次票文件改动）≥ `min_age` 的票；有才去抢锁（同样读图+写快照）。
- `dev-precheck.sh` 在没有 frontier（没有 ready-for-agent/changes-requested 可派）且不是「超时票全都有活 worker」（`stale_all_live`）时调用，`min_age` = `DEV_STALE_SECONDS`（默认 **600s**）。
- 这就是「worker 已经结束但没人把票推到 in-review」时的兜底：最坏等 600s + 下一轮 3 分钟扫描。
- **item 103 已落地**：若 `worker-list` 显示该 `in-progress` 票对应 worker 已 `liveness=exited` 且无活 worker 在跑该票，dev-precheck 按 `DEV_RECONCILE_SECONDS`（默认 0=立即对账）放行并在 stderr 记「对账加速…」，不再等 600s；有活 worker 仍跳过；`worker-list` 失败/无法映射时退回原 `stale_all_live` + 600s 逻辑。

---

## 6. 放锁与归属

- **正常路径**：`ROUND=$($SC round <bot> <project>)` → 写票（`ticket.sh … --port … --round $ROUND`）→ `$SC release <bot> <project> --round $ROUND`。
- `round` / `renew` / `release --round` 先 `check_lock_owner`：锁内 session 存在且与调用者不同 → `拒绝：round 属于另一个 session`；无 session 文件的旧锁兼容放行。
- `release --round R`：校验 `round.json.claimed_at == R`；不符（已被回收换轮）→ 拒绝，不释放下一轮的锁。
- **裸 `release`（不带 --round）护栏**（item 92）：
  - 锁里有 session：只有本人可放；无 session 调用者/其他 session → 拒；
  - 锁无 session（无主预抢锁）：带 session 的调用者不能放（可能是上一轮误删下一轮）；watcher 无 session 或 owner 本人可放。
- 锁不存在时：`round`/`renew`/`release --round` 报错退出（`锁不存在`）；`release` 裸放是幂等的。
- 租约过期**不影响本人**：锁内 session 是你自己时，`round`/`renew`/`release` 都放行（打印 note「租约已过期…本人」）；但**别人**在到期后可能已把它回收换轮，此时旧 round 写票会被 `ticket.sh` 拒绝 `轮次不符`。所以**不需要周期性续租**；`renew` 只是可选自检。
- `ticket.sh` 写入口只读 `round.json`：`status --node X --port pass --round R` 校验 `claimed_at`，口径与 `scan-claim` 相同（过期但 session 本人仍放行）。

---

## 7. 例子

### 例 1：review → qa → merge 的正常一票（watcher 预抢 + session `--adopt`）

1. dev 把票置 `in-review`（先持 dev.lock 写票并 release）。
2. watcher 2s 内看到 `in-review` → `SCAN_CLAIM_PREFIRE=1 scan-claim.sh claim review in-review <proj>`：无锁 → mkdir 建 `review.lock`（`round.json.claimed_at=R1`，**无 session 文件**）→ exit 0 → `orca automations run <review-auto>` → 日志 `triggered review`。
3. review 会话开工：`claim review in-review <proj> --adopt` → 锁无主 → noclobber 写自己 session、刷 heartbeat、round 仍 R1 → exit 0 并输出「认领无主预抢锁」。
4. 会话读票/评审（第一个 `ticket-brief` 或 `round` 调用若无 session 也会自动补写身份）→ 通过：`R=$(scan-claim round review <proj>)` → `ticket.sh status <id> --node review --port pass --round $R` → `scan-claim release review <proj> --round $R`。
5. 票变 `review-approved` → watcher 路由到 qa，重复同样流程（qa.lock 同理）。
6. 此时如果另有一个 review 任务（另一张 `in-review` 票）：watcher 尝试 `claim review …` 被活跃 session 拒 → `defer … 仍被锁占着`，保留旧状态每秒/每 60s 记一行日志、下个 tick 重试；review 放锁后立刻补触发（不会丢事件）。

### 例 2：dev Frontier 派工 + worker done 收口（票 13 同类）

1. **10:47:39** Frontier run 701（dev 会话）被定时 automation 唤醒：precheck `dev-precheck.sh` 用 `SCAN_CLAIM_PREFIRE=1 claim dev …` 建 `dev.lock`（round R1=1797821259）→ 派 12 号票 worker；**派完 release**。
2. **10:49:24** 同一 run 还要派第 2 张：再 `claim dev …` 拿新 round R2=1797821363 → 写 13 号票 `in-progress` + 建 worktree + 派 worker `ctx_58f89017355e` → **释放 dev.lock**。两个 worker 并行（上限 2）。
3. worker 13 在独立 worktree 开发、开 PR #14，结束时回报 `status: done`，Orca 以新 chat 唤醒 dev（`worker done: 13`）。
4. MONITOR 会话按 `phases/monitor.md`：`report-classify.sh`（body `status: done` → route=close）→ `report-check.sh` → `claim dev in-progress <proj> --adopt [--wait 120]` → 写 `## 交接`/`## Worker Report`/`**MR:**` → `round` → `ticket.sh status <id> --node dev --port pass --round $R`（→`in-review`）→ `release --round $R`。
5. 票变 `in-review` → watcher 抓 `in-review` → 预抢 review.lock → review 会话 `--adopt` → 续例 1。

### 例 3：真实的 12 + 13 并发撞锁（2026-12-21，修复前现场）

| 时间 | 谁 | 动作 | 锁状态 |
|---|---|---|---|
| 10:47:39 | run 701 | claim dev 预抢（R1）派 12 → release | free |
| 10:49:24 | run 701 | 再 claim dev（R2）派 13（`in-progress`/worker `ctx_58f89017355e`）→ release | free |
| 10:50–10:59 | worker 12、13 | 并行开发（不持 dev.lock） | free |
| 10:59:06 | `worker done: 12` 会话 | `claim dev in-progress` 拿到 dev.lock（round **1797821945**）→ 写 12 交接 → `ticket.sh` 置 12 `in-review` → **10:59:57 前 release** | 12 持有 |
| ~11:00:1x | `worker done: 13` 会话 | 同窗口调 `claim dev in-progress` → **被拒**（「锁由另一活跃 session 持有」）→ 按规则不写状态，只推 `## 交接 - 待收口`（`20fa9d81f` 11:00:16）→ 结束 | 12 已释放，但 13 会话已停 |
| 11:00–11:12 | — | 13 仍 `in-progress`、无状态变化 → watcher 不触发；定时 Frontier precheck 因 `claim-stale` 需 mtime≥600s：11:09:44 才 568s（skipped），11:12:44 达 748s 才放行（round **1797822767**） | free |
| 11:12:44–11:14:39 | run 710（定时扫描） | 收口补偿 13：补 MR/交接/Worker Report（`851e820d9` 11:14:03）→ `in-progress → in-review`（`588deb5e8` 11:14:39） | 释放 |
| 11:14:21+ | watcher | 看到 13 `in-review` → 预抢 review.lock → 触发 review | — |

**教训/修复（item 103，已落地）**：`dev.lock` 是项目级一把，12 收口时短暂占用；13 的收口会话按「被拒就停手」规则退出，没人重试，只能等 `claim-stale` 10 分钟。
修复：① 收口自 claim 加 `--wait 120`：被活跃 session 占着时每 2–5 秒重试，12 释放后 13 几秒内即可拿到锁正常收口；② dev-precheck 对「in-progress 且 worker 已 exited」用短阈值（~60s）立即对账，下一轮 3 分钟调度内就能收口，不再干等 600s。

### 例 4：长跑活跃不被回收 / 死锁立即回收 / 无主旧锁等 TTL

- **活 session 长跑**：review 会话跑 35 分钟突变探针（>TTL 720s、甚至 >HARD_MAX 1440s），锁内 session 查到 `working` → 任何 plain claim / `--adopt` 都被拒（`活跃 session … 不回收`）→ 不会被抢。它只需收工 `release --round`。
- **死 session**：会话进程崩了（`orca agent show` 返回 `done`/`No agent`）→ 锁龄 ≥120s 后，下一个 plain claim 或 `--adopt` 直接 `回收死 session 的锁`（不等 720s）。
- **无主预抢锁**（无 session 文件）：比如 watcher 刚 claim 完自动化还没起来/被取消：
  - `--adopt` 可在 **TTL 内**认领（noclobber，round 不变）；
  - 普通 plain claim 只能等 TTL 到期或回收逻辑；如果它一直没被认领，TTL 后下一轮可回收重抢；
  - **永不允许**把它当「有主锁」拒绝被派出的 session 的 `--adopt`（item 79 反例：watcher 继承了启动终端的 `ORCA_AGENT_SESSION_ID=1e424a5c…`，预抢锁写了别人的 session → 被派出的 QA `--adopt` 反复被拒空转 24 分钟；修复：watcher/precheck `unset` 环境 + PREFIRE 不写 session + 死 session 立即回收）。

### 例 5：常见报错怎么读

| 输出片段 | 含义 | 正确动作 |
|---|---|---|
| `跳过：没有 Status: X 的票` | 扫描无票，未抢锁 | 直接结束（不占锁） |
| `跳过：上一轮仍在处理（锁 age=… 手头票… round=…）` | 锁被活跃/短龄占用 | 若是你派出的 session：`--adopt`/首个动作会自动记身份；否则等下一轮（watcher 会 `defer` 重试） |
| `跳过：上一轮仍在处理（活跃 session <sid>，round=…，持有者未退出），不回收` | 查活 = 活 | 不抢；等持有者 `release`；② 收口场景可 `--wait` 等（item 103） |
| `拒绝：round 属于另一个 session` | `round`/`renew`/`release --round` 用了别人的锁 | 停手、不动票、不释放 |
| `轮次不符：--round R ≠ 快照 claimed_at R2` | 锁已被回收换轮 | 停止用旧 round 写票；等新一轮 |
| `认领无主预抢锁：session …（round=…）` | `--adopt` 成功接管 | 正常干活，round 用输出/`round` 命令取 |
| `锁已是本人持有（session …）` | 幂等重复 `--adopt` | 继续 |
| `回收死 session 的锁：session …（不再等 TTL）` | 上一个会话已死 | 新持有者继续（旧会话的 round 已作废） |
| `拒绝：锁属于 session …，不能用裸 release 释放` | 裸 release 护栏 | 用 `release … --round <你的 round>` |

查状态（只读）：
```bash
~/.orca/bin/scan-claim.sh status dev <项目>          # locked/free + age/ttl/round/候选票
cat ~/.orca/scan-locks/<key>/<bot>.lock/round.json   # claimed_at/heartbeat/scan/write/…
cat ~/.orca/scan-locks/<key>/<bot>.lock/session      # 当前持有者 session（空=无主预抢）
orca agent show <sid> | head -1                      # 查活（working/idle/waiting=活；done/无=死）
tail -n 20 ~/.orca/runtime/<project>/effective.jsonl  # 每次 claim/disabled/读失败的历史
```

---

## 8. 为什么是项目级一把锁（而 worker 能并行）

- 锁保护的是**票面写入 / 派工 / 状态流转**这类共享写动作（`ticket.sh` 的唯一写入口、`.git` 共享 checkout 的 commit/push、automation 触发），不是「代码开发」本身。多个 dev 会话同时写票/派工会互相覆盖，所以一把 `dev.lock` 把它们串行化。
- worker 各自在独立 worktree（`/Users/me/orca/workspaces/<project>/<id>-<slug>`）干活、只把成果推分支/开 MR，不改主 checkout 的票面，不持锁，所以可以并行（dev 每项目有效上限默认 2：override `dev_wip` > plan 表 `dev_wip` > `DEV_MAX_WORKERS`，按项目桶计数，全局上限只认 override `global_dev_wip`）。
- 同理 review/qa/merge/spec 各自一把项目级锁；不同项目互不阻塞（key 含项目路径校验和），不同 Bot 也互不阻塞（锁名含 bot）。
- 副作用与对策：
  - 同 Bot 的不同票会互相排队（head-of-line）——如 03 评审 1 小时堵住 05；这是吞吐取舍，改前需评估共享 checkout 写冲突；
  - 两个 worker 同时 done 时收口会话会撞锁——已由 item 103（`claim --wait` + 提前对账）处理；
  - 锁租约/查活/身份规则的细节看 §5/§6 与 `scan-claim-lock.sh` 注释。

---

## 9. 维护索引

| 文件 | 作用 |
|---|---|
| `scripts/scan-claim.sh` | 入口/参数/常量/lock_age；source 三个模块 |
| `scripts/scan-claim-lock.sh` | `acquire_lock` / `acquire_lock_wait` / `lock_liveness` / `auto_identity` / `record_identity` / `check_lock_owner` / `lease_self` |
| `scripts/scan-claim-claim.sh` | `claim_and_announce` / `write_round_snapshot` / 子命令（round/renew/release/claim/claim-stale/identify/status） |
| `scripts/scan-claim-json.py` | round.json 快照写入、heartbeat、effective/日志等 python 子命令 |
| `scripts/predicates.sh` | 状态机转移表 / 端口表 / `dev_wip` 单一源 |
| `scripts/ticket-watch.sh` | 事件路由 + `fire()` 预抢 + `defer`/`pending-gate` |
| `scripts/dev-precheck.sh` | dev 闸门（plan/worker/frontier）+ `claim`/`claim-stale` 兜底 |
| `scripts/ticket.sh` | 票面单写者；`--port --round` 校验 `round.json` |
| `shared/refs/execution.md` | Bot 必须遵守的锁规则（部署到每个 Bot 的 refs/） |
| `scripts/tests/test-scan-claim.sh` | 锁行为测试（预抢/adopt/回收/归属/并发/等待） |
