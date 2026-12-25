# 提案：派工交接断点与状态机补边（票 19 复盘 derived，2026-12-16）

| 项 | 值 |
|---|---|
| 版本 | 1.0 |
| 生效日期 | 2026-12-16 |
| 适用范围 | 历史提案（派工交接断点与状态机补边，待 owner 审） |
| 维护者 | 工程负责人 |

> 状态：**提案待 owner 审**（chief-butler 起草，未派工）。审定后交 dev-butler 落地，spec 侧规则同步由 dev 一并改或经 chief 转 spec。
> 证据：cost-ledger/19 全周期 2026-12-15 07:44 建票 → 12-16 12:07 合并，其中 **26.8 小时停滞**（94%），执行本身 <1 小时。

## 背景：断点链条（三环叠加）

1. **裁定落票无人投递**：owner 裁定（item 40）由 dev 记入票面后，没有向 spec 发出正式交接；dev 在自己的 item 40 里被动 Waiting，spec 无任何唤醒来源。
2. **分诊转人即丢单**：退回票分诊把「已裁定、只缺 spec 产物（Design）」的票转入 `needs-decision`，而分诊 automation 只扫 `needs-spec-rework`——转人动作本身把票移出了唯一会捡它的扫描范围。
3. **状态机无合法回程**：`ticket.sh` 的 `hardcoded_allowed_from` 里 `ready-for-agent` 只能来自 `needs-spec-rework`，`needs-decision → ready-for-agent` 不存在；spec 只能手写 `**Status:**` 行绕过校验（本次靠 `sync_badge` 兜底才没错位）。

任一环修好都能解本次个案；三环一起修是为了防同型复发。

## 改动 1：分诊不丢单 + 裁定即投递

### 1a. 分诊规则（spec-butler/phases/scan.md「分诊」节 + 退回票分诊 automation prompt 同步）

转 `needs-decision` 前加一道检查：

- 票面已有 `## Owner 裁定` 段（grep 锚定行首），**且**缺口属于 spec 产物（`Design` 待补 / 验收不可观测需补测指标等）→ **保持 `needs-spec-rework`，不转 `needs-decision`**；在票面交接段写明「已裁定（引裁定段），待 Spec 补 <产物>」，等下一轮分诊由 spec 自行接手补齐。
- 仅当 owner 未决（取舍/优先级/需求本身未定）才转 `needs-decision`（现状不变）。

### 1b. 裁定落票即投递（dev-butler/phases/monitor.md 处置规则）

dev 在票面写入 Owner 裁定段的同一轮，必须向 spec 发出正式投递并点名回执要求，二选一（见「待定」）：

- intake 文件（`.scratch/<slug>/intake/<id>.md`，契约正本，spec 回 `.ack`）；**或**
- 给 spec-butler 的 item（`--for bot:spec-butler`，有唤醒作用）。

推荐 **intake + item 双投**（本次解堵实证：intake 是契约正本、item 是唤醒载体，单投 intake 无人唤醒 spec，单投 item 无契约正本）。投递动作与裁定落票在同一轮完成，不得只记裁定就等。

### 不采用的方案

- 给 ticket-watch 增加「`needs-decision` 且票面含 Owner 裁定 → 触发 spec automation」的路由：watcher 现在只看 Status 行，内容嗅探会让加速器变规则引擎，复杂度和误触发面都更大。1a+1b 用现有扫描范围即可达同效。

## 改动 2：状态机补边 `needs-decision → ready-for-agent`（带 Design 条件校验）

落点：`scripts/ticket.sh` 的 `hardcoded_allowed_from` + `local_status_apply` 校验段（四副本同步，sha 一致）。

- 转移表改动：`ready-for-agent` 的合法来源由 `needs-spec-rework` 扩为 `needs-spec-rework needs-decision`，**仅当当前状态为 `needs-decision` 时**附加 Design 校验（其余来源维持原样，不收紧）：
  - 票面 `**Design:**` 字段匹配 `<path> @ <sha>` 形态；
  - `<sha>` 在当前仓库可达（`git cat-file -e <sha>^{commit}` 成功）；
  - `<path>` 文件在仓内存在（相对仓根路径）。
  - 三项全过才放行；任一不过拒绝并报清缺哪项（沿用现有 die 口径）。
- 写路径覆盖：本地后端（`status` 命令）与端口化写路径（`--node/--port`，spec 补完产物后主要走这条）都要覆盖；实现时先确认端口写路径的转移校验表位置，同一规则两处生效，不能留下「本地拦、端口放」的缝。
- 徽章：`sync_badge` 照常同步（既有不变）。
- 不扩其它边：`needs-decision → needs-spec-rework` 不开（spec 自领靠 1a 保持可见性，不靠状态回退）；`hold` 的出边不变（仍人工改）。

### 校验强度备选（待定，见下）

- 推荐档（上）：path 存在 + sha 可达即可，不限定文件名——Design 增量可能放在任何 spec 约定路径。
- 宽松档：只校验字段非空且不含「待补」字样——10 分钟改动，但形同虚设，不推荐。

## 落点清单

| 文件 | 改动 |
|---|---|
| `spec-butler/phases/scan.md` | 分诊规则加 1a 检查（转人前先看 Owner 裁定段） |
| 退回票分诊 automation prompt（×3，automation 定义） | 同步 1a 口径（c分诊 prompt 原文「其余置 needs-decision」须加例外） |
| `dev-butler/phases/monitor.md` | 处置规则加 1b：裁定落票同轮双投递 |
| `scripts/ticket.sh`（orca-bots 源头 → 四副本同步） | `hardcoded_allowed_from` 扩边 + Design 条件校验（本地 + 端口两路径） |
| `scripts/tests/test-ticket.sh` | 新增用例：无 Design 拒绝 / Design 齐放行 / sha 不可达拒绝 / 徽章同步 |
| `handoff.md` §3 | 状态机转移图补 `needs-decision —(裁定+Design齐备)→ ready-for-agent` 边 + 一句规则注 |

## 测试与验收

1. `test-ticket.sh` 新增用例全绿；四副本 sha 一致（或列明例外并说明，沿用 item 51 惯例）。
2. fixture 票演练：造一张 `needs-decision` + Owner 裁定段 + Design 齐备的票，走 `ticket.sh status` 置 `ready-for-agent` 成功且徽章正确；同票删 Design 后同操作被拒。
3. 分诊规则改动属 prompt 层：以 diff 人工核对 + 下一张真实 `needs-spec-rework` 票的分诊结果作回归观察（验收时点名观察项，不强制等待）。
4. 相关回归：`test-ticket-watch.sh`、`test-dev-precheck.sh`、`test-dispatch-once.sh` 不回归。

## 风险与回滚

- 风险 1：1a 让已裁定票留在 `needs-spec-rework`，spec 分诊每 5 分钟扫到它但本轮暂未补产物时可能重复进队列——由 spec 轮次 claim 锁与「本轮已接手写交接」节流，ai 风险可控；最坏是一张票多被扫几轮（precheck 零 token 拦截，不烧会话）。
- 风险 2：转移放宽被误用（没补 Design 就置 ready）——由 Design 校验硬拦，sha 可达性在共享 checkout 实测。
- 回滚：三处改动互相独立，可分别回退（分诊规则段、monitor 规则段、ticket.sh 提交 revert + 四副本同步回滚）；无数据迁移（不改任何现存票面，回填仅在验收 fixture 上演练）。

## 待 owner 定的两个点

1. **改动 1b 投递载体**：推荐 intake + item 双投（本次解堵实证组合）；备选仅 intake（契约最纯，但无人唤醒的风险靠 spec 分诊顺带扫 intake——需先确认 spec 有扫 intake 的轮次）。
2. **改动 2 的 Design 校验强度**：推荐「path 存在 + sha 可达」（上）；备选宽松档（仅字段非空）不推荐。

## 不做

- 不给 ticket-watch 加内容嗅探路由（见 1 的不采用方案）。
- 不开 `needs-decision → needs-spec-rework` 回退边，不动 `hold` 出边。
- 不借本次改动调整分诊的三类自动修复范围、不改状态机其它边。
