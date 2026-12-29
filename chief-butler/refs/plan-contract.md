# plan 与 override 契约

`~/.orca/portfolio/` 下两个文件：

| 文件 | 谁写 | 谁读 |
|---|---|---|
| `plan.md` | chief-butler | dev-precheck.sh、dev-butler/scripts/plan-gate.sh、chief、owner |
| `override.md` | owner（外部编辑面 / 下游工具是同一契约的编辑面） | chief、dev-precheck.sh、plan-gate.sh |

**dev 并发配置的单一来源是 `override.md`**：每项目 `dev_wip <slug> <n>`、全局 `global_dev_wip <n>`。plan 只提供“排序 + 每项目建议并发”，头部不再有全局上限。取舍与理由见 [ADR 0001](../../docs/adr/0001-dev-wip-single-source.md)。

本文件的「指令表 / 解析细则」与「契约用例表」是公开仓解析器的唯一权威：语法口径改这里，测试跟着改，不要在实现或其它文档里另立一套。外部编辑面或下游工具若解析同一份 `override.md`，也照这里（不是公开仓测试镜像要求）。

## plan.md

纯文本 Markdown，头部是 `# key: value`，之后一张表。

```markdown
# chief plan v1
# generated: 2026-12-14T09:00+08:00
# expires: 2026-12-15T00:00+08:00
# expires_epoch: 1797163200
# reason: acme-edge 有阻塞 3 张下游票的合并
# starved: none
# hold: none

| rank | slug | dev_wip | note |
|---|---|---|---|
| 1 | acme-edge | 2 | blocked=3 oldest=26h |
| 2 | acme-api | 1 | blocked=0 oldest=4h |
```

### 字段

| 字段 | 必填 | 含义 |
|---|---|---|
| `expires_epoch` | 是 | 过期时间（epoch 秒）。**过期 = 计划作废**，判据见「plan 回落（四态）」 |
| `rank` | 是 | 1 起，越小越先 |
| `slug` | 是 | 必须与注册表里的 slug 完全一致 |
| `dev_wip` | 是 | 该项目建议的 dev 并发上限，0–999 的纯数字；`0` = 软满员（不是暂停），含义见「三个 0 与 hold 的区别」 |
| `note` | 否 | 一行理由，引用数字 |

`global_dev_wip` **已退场**：不再出现在 plan 头部。chief 不再写，读取方不再读，老 plan 里残留的那一行不生效（不需要一次性清洗）。全局上限只来自 `override.md`。

### 读取方规则

- 只读 `expires_epoch`、`rank`、`slug`、`dev_wip`；头部其它行与表外内容一律忽略（含残留的 `global_dev_wip`）。
- 表内 `dev_wip` 必须是 0–999 的纯数字；值非法的那一行按“没有这一行”处理（落回默认上限）。
- plan 只给上限与顺序，不负责安全：DAG 门禁、认领锁、票面检查仍然先过，**永远不因为 plan 而放行**。
- plan 缺失 / 过期 / 没排到 / 项目未登记 → 见「plan 回落（四态）」。

## override.md

owner 手写，永远优先于 plan；chief 只读不写。

```markdown
# 每行一条；# 开头是注释
hold acme-edge
first acme-edge
dev_wip acme-api 3
dev_wip acme-edge 0
global_dev_wip 2
slack: #eng-updates
```

### 指令表

| 指令 | 字段数 | 值域 / 多行 | 效果 |
|---|---|---|---|
| `dev_wip <slug> <n>` | 3（指令 / slug / n） | `n` 为 0–999 整数；同 slug 多行取最后一条合法行 | 该项目的 dev 并发上限；`0` = 暂停该项目派新工 |
| `global_dev_wip <n>` | 2（指令 / n） | `n` 为 0–999 整数；多行取最后一条合法行 | 全局 dev 并发上限；`0` = 全局暂停派新工；没写 = 不封顶 |
| `hold <slug>` | 2 | — | 该项目停收新派工，且不参与 rank、不进 plan 表 |
| `first <slug>` | 2 | — | 强制排最前；多行按出现顺序 |
| `slack: <#channel>` | 2 | — | 摘要发到这个频道；没有就不发 Slack |

### 解析细则（解析器的唯一权威）

下面是字段数、空白与行尾多 token 的处理，解析器与测试都照这里。实现参考 `scripts/predicates.sh` 的 `predicate_override_dev_wip` / `predicate_global_dev_cap`。

1. **一行一条指令。** 行首、行尾的空白（空格 / 制表符）忽略；token 之间的空白可以是任意个空格或制表符（按空白切字段，不按固定列位）。
2. **只看整行第一个 token 是否等于指令名**（大小写敏感）。`#` 开头的整行是注释；空行与不认识的指令整行忽略。
3. **`dev_wip` 要求前三个字段齐全**：`dev_wip`、`<slug>`、`<n>`。缺 `<n>`（只有两个字段）→ 整行忽略。
4. **行尾多 token 一律忽略，不使该行非法**：`dev_wip acme-api 3 备注` 与 `dev_wip acme-api 3` 等价。**写死这一种**（不要实现成“多 token 整行非法”）。
5. **`<n>` 必须是 0–999 的纯数字**（不超过 3 位）。`abc`、`+2`、`2.0`、`-1`、`1000` 都让整行忽略。
6. **同一条指令、同一个 slug 出现多行：取最后一条合法行生效。** 中间或末尾的非法行只被跳过，不会清空之前取到的合法值（`dev_wip acme-api 4` 后面跟 `dev_wip acme-api abc`，生效值仍是 4）。
7. **`global_dev_wip` 只需要两个字段**；同样 0–999、同样取最后一条合法行、同样忽略多余 token；未写或全是非法行 → 不封顶（`unlimited`），**不是 3**。
8. **slug 大小写敏感，必须与注册表一致。** 写了未登记的 slug 不报错、不生效，其它行不受影响；核对用 `scripts/register-project.sh list`。
9. **非法值 / 未知 slug 都是静默忽略**，不会让闸门报错或退出。要确认实际生效了什么，看闸门输出里的 `dev_wip=` / `src=`（见「闸门输出」）。

- override 不存在 = 没有覆盖。
- 修改后下一轮 chief 或下一次 dev-precheck / plan-gate 立即生效，不需要重启。
- `hold` / `first` / `slack:` 的语义不变（本契约只改 dev 并发）。

## 有效并发上限（优先级只在这里写一遍）

某个项目的 dev 并发上限，取下面第一个有效的：

1. override `dev_wip <slug> <n>` → 上限 `n`，来源 `override`；`n = 0` → **硬暂停**（不看跑着几个，永远不放新工）。
2. plan 有效、且本项目在表里有一行合法 `dev_wip` → 上限取该值，来源 `plan`；`0` 是**软满员**（见下）。
3. 其余 → `DEV_MAX_WORKERS`（缺省 2），来源 `default`。

其它文档（`phases/rank.md`、`phases/plan.md`、`agent-runbook.md`、`scripts/README.md`）只引用这一节，不复制。

### 三个 `0` 与 hold 的区别

| 写法 | 停派新工 | 参与收口 | 参与 rank / 进 plan 表 | 语义 |
|---|---|---|---|---|
| override `hold <slug>` | 是 | 是（收口不受影响） | **否** | 项目整体冻结：不排进 plan，也不给新工 |
| override `dev_wip <slug> 0` | 是（无条件） | 是 | **是** | 只停派新工；项目仍在排序、仍收口 |
| plan 表 `dev_wip: 0` | 仅当本项目已有活跃 worker | 是 | 是 | 软满员（chief 说“此刻满”）：本项目活跃 worker = 0 时按默认容量 2 放行，> 0 时拦 |

- `hold` 优先于 `dev_wip`：两者都写时按 `hold` 处理。
- `global_dev_wip 0` = 全局暂停派新工，不改变任何项目的 rank 与收口。

## plan 回落（四种情况同一口径）

下面四种情况**完全等价**：plan 缺失、plan 过期、plan 有效但没排到本项目、项目未登记。一律落到：

- 每项目上限 = `DEV_MAX_WORKERS`（缺省 2），来源 `default`；
- 全局**不封顶**；但 override 写了 `global_dev_wip <n>` 仍照常生效；
- **不参与 rank 让路**（不会因为 plan 里更高 rank 的项目而停派）；
- override 的 `hold <slug>` 与 `dev_wip <slug> 0` 仍然生效（暂停优先于回落）。

plan 有效时才有 rank 让路：更高 rank 且真有可派票的项目挡在前面 → 本轮跳过。比较对方项目时用对方的**有效上限**（同一套 override > plan > 默认），不是 plan 表原值——否则给高 rank 项目写了 override 3，它仍会按 plan 的 0 让路。

## 计数口径：按项目桶

- **活跃 worker** = `worker-list` 里 `liveness` 不是 `exited` 的 worker。
- **项目桶**：从 worker 的 workspace 路径取父目录名——现网路径形如 `…/workspaces/<slug>/<票号>-<slug>`，父目录名就是项目 slug。本项目闸门比较「本项目桶活跃 worker 数 vs 本项目有效上限」。
- **全局数** = 所有活跃 worker 数；只在 override 写了 `global_dev_wip <n>` 时才拿来比较，没写就不比较（输出 `global=unlimited`）。
- **不再有“全局 busy 对比每项目上限”**：一个项目满员不拦另一个项目。
- **`unknown`**：workspace 为空或解析不出父目录的 worker 只计入全局，并计一个 `unknown`。只要 `unknown > 0`，**每个项目的桶都降级**：上限比较改用本项目 `in-progress` 票数近似（宁可少派），全局数仍用精确值，诊断带 `degraded`。
- **快照不可用**：`worker-list` 失败或输出不是合法 JSON 时，所有项目桶都用 `in-progress` 近似，全局数显示 `unknown`；此时只有 `global_dev_wip 0`（全局暂停）仍按规则拦，其它全局上限等 CLI 恢复再判。不把“读不到”当“零 worker”直接放行。

## 闸门输出

两个消费方共用同一份解析（`scripts/predicates.sh`），字段一致：

```text
# dev-precheck.sh（dev automation precheck；放行 / 跳过各一行到 stdout）
放行：acme-api 活跃 worker 1 < dev_wip=3（src=override，workers=1，global=unlimited）
跳过：acme-api 活跃 worker 3 ≥ dev_wip=3（src=override，workers=3，global=unlimited）
跳过：acme-api 在 override.md 里 dev_wip=0（暂停派新工，src=override，workers=0，global=unlimited）
跳过：全局活跃 worker 2 ≥ global_dev_wip=2（dev_wip=3，src=override，workers=1，global=2）
跳过：acme-api 在 override.md 里被 hold（dev_wip=2，src=plan，workers=0，global=unlimited）

# dev-butler/scripts/plan-gate.sh（派新工前的只读自检；
# stdout 一行，rc 0 = proceed / 1 = block / 2 = 用法错误或缺脚本）
plan-gate: acme-api dev_wip=3 src=override (hold=no, workers=1, global=unlimited) → proceed
plan-gate: acme-api dev_wip=0 src=override (hold=no, workers=0, global=unlimited) → block
```

`src` 是上限来源（`override` / `plan` / `default`），`workers` 是本项目桶，`global` 是全局上限（数字或 `unlimited`）。软满员、降级、暂停原因等诊断走 stderr，不混进这一行。

## 契约用例表（公开仓测试的共同镜像）

公开仓测试照抄这张表：`scripts/tests/test-predicates.sh`（表 B + 有效上限三元组/分桶/降级）、`scripts/tests/test-dev-precheck.sh`（表 A 的 dev-precheck 侧）、`scripts/tests/test-dispatch-once.sh`（表 A 的 plan-gate 侧）。**改这张表就同步改测试；不要在任一仓另造第三套解析器。** 外部编辑面或下游工具若解析同一份 `override.md`，也以本表为准（不是公开仓测试镜像要求）。

表 A：闸门结论（proceed / block）。“本项目”指该项目桶里的活跃 worker；“全局”指所有活跃 worker。

| # | override.md | plan.md | 本项目 / 全局 | 期望生效值 | 来源 | 闸门 |
|---|---|---|---|---|---|---|
| A1 | `dev_wip acme-api 3` | 有效，acme-api `dev_wip` 1 | 本项目 2 / 全局 2 | 3 | override | proceed |
| A2 | — | 有效，acme-api `dev_wip` 2 | 本项目 2 / 全局 2 | 2 | plan | block |
| A3 | — | 不存在 | 本项目 2 | 2 | default | block |
| A4 | — | 过期（`expires_epoch` 在过去） | 本项目 2 | 2 | default | block |
| A5 | — | 有效，只有 `acme-edge` 一行（acme-api 没排到） | 本项目 2 | 2 | default | block（不参与 rank） |
| A6 | — | 有效或缺失，acme-api 未登记 | 本项目 2（按目录名分桶） | 2 | default | block |
| A7 | — | 有效，acme-api `dev_wip` 0 | 本项目 0 | 0 → 按 2 放行 | plan | proceed（软满员） |
| A8 | — | 有效，acme-api `dev_wip` 0 | 本项目 1 | 0 | plan | block |
| A9 | `dev_wip acme-api 0` | 任意 | 本项目 0 | 0 | override | block（硬暂停） |
| A10 | `dev_wip acme-api 100` | 任意 | 本项目 3 / 全局 6 | 100 | override | proceed（契约域 0–999） |
| A11 | 没有 `global_dev_wip` | 有效，acme-api `dev_wip` 100 | 本项目 0 / 全局 6 | 100 | plan | proceed（`global=unlimited`） |
| A12 | `global_dev_wip 1` + `dev_wip acme-api 100` | 任意 | 全局 1 | 100 | override | block（`global=1`） |
| A13 | `global_dev_wip 0` | 任意 | 全局 0 | 项目的值 | 任意 | block（全局暂停） |
| A14 | `global_dev_wip 5` | 缺失 | 本项目降级为 in-progress 2 / 全局 2（`unknown=1`） | 2 | default | block（`degraded`） |
| A15 | `hold acme-api` | 任意 | 本项目 0 | — | — | block（hold） |
| A16 | `hold acme-api` + `dev_wip acme-api 3` | 任意 | 本项目 0 | 3 | override | block（hold 优先） |
| A17 | — | 有效，`acme-edge` rank 1 有可派票、acme-api rank 2 | 本项目有空位 | acme-api 的值 | plan | block（先轮到 acme-edge） |
| A18 | `global_dev_wip 5` | 缺失 | 本项目按 in-progress 2 / 全局 `unknown`（worker-list 坏 JSON） | 2 | default | block（`degraded`；非 0 全局上限等 CLI 恢复再判） |

表 B：解析层（只看 override 文件，不看闸门）。

| # | override.md 内容 | 期望 |
|---|---|---|
| B1 | `dev_wip acme-api 2` 后跟 `dev_wip acme-api 5` | 5（多行取最后一条合法行） |
| B2 | `dev_wip acme-api 4` 后跟 `dev_wip acme-api abc` | 4（非法行不清空已取到的值） |
| B3 | `dev_wip acme-api 1000` | 忽略（超出 0–999）→ 落回 plan / 默认 |
| B4 | `dev_wip acme-api` | 忽略（缺 `<n>`） |
| B5 | `dev_wip acme-api 3 备注` | 3（行尾多 token 忽略） |
| B6 | 行首空格 + `dev_wip` + 制表符 + `acme-api` + 两个制表符 + `3` + 行尾空格 | 3（行首/行尾空白与多个分隔符忽略） |
| B7 | `dev_wip nosuch 3` | 无效果（未知 slug 静默忽略） |
| B8 | `global_dev_wip 2` 后跟 `global_dev_wip 4` | 4（多行取最后一条） |
| B9 | `global_dev_wip abc` 或未写该指令 | `unlimited`（不封顶，不是 3） |
| B10 | plan 头部 `# global_dev_wip: 3` | 不生效（plan 头部该字段已退场） |

## 相关

- [ADR 0001 · dev 并发配置唯一来源](../../docs/adr/0001-dev-wip-single-source.md)
- 单一实现：`scripts/predicates.sh`（`predicate_override_dev_wip` / `predicate_plan_dev_wip` / `predicate_resolve_dev_cap` / `predicate_global_dev_cap` / `predicate_worker_buckets`）
- 消费方：`scripts/dev-precheck.sh`（automation precheck）、`dev-butler/scripts/plan-gate.sh`（派新工前的只读自检）、`dev-butler/scripts/dispatch-once.sh`（派工前复用 plan-gate）
