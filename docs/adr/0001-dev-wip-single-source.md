# 0001 dev 并发配置唯一来源：override.md + 按项目桶计数

| 项 | 值 |
|---|---|
| 状态 | Accepted（2026-12-29） |
| 日期 | 2026-12-29（公开仓移植日期） |
| 适用范围 | 公开仓 `orca-bots-public` 的 dev 并发闸门（`scripts/predicates.sh`、`scripts/dev-precheck.sh`、`dev-butler/scripts/plan-gate.sh`、`dev-butler/scripts/dispatch-once.sh`）与 `chief-butler/refs/plan-contract.md`；外部编辑面是同一契约的可选适配器（只读展示 + 只写两类行） |

## 背景

dev 并发原本由三处共同决定，谁都不是唯一来源：

1. `~/.orca/portfolio/plan.md` 表里的 `dev_wip`（chief 每轮重写，带过期时间）；
2. `plan.md` 头部的 `global_dev_wip`（缺省 3，读不到也当 3）；
3. `~/.orca/portfolio/override.md` 只能覆盖 `global_dev_wip`，没有“单独调某个项目”的指令。

由此产生三个实际问题：

- **全局上限隐式存在（缺省 3）**：任何项目凑够 3 个活跃 worker，全库都不再派新工，A 项目忙会把空着的 B 项目一起拖住。
- **计数口径混用**：全局 busy 拿去对比每项目上限，两个概念混在一个比较里；plan 过期后又回退到同一套口径。
- **同一条规则分散在四个消费方**（precheck、只读闸门、派工脚本、共享 predicate），改一处漏一处；已出现过 `dev_wip=0` 自锁——plan 与 plan-gate 对 `0` 的解释相反。

现已拍板：`override.md` 为单一来源，全局默认不设上限，每项目优先级 override > plan > 默认 `DEV_MAX_WORKERS`（缺省 2）；值域与多行规则、回落规则按契约定稿。本 ADR 记录这条难逆且反直觉的取舍。

## 决策

### 1. override.md 是 dev 并发配置的唯一来源

每项目指令 `dev_wip <slug> <n>`，全局指令 `global_dev_wip <n>`。`plan.md` 头部的 `global_dev_wip` 退场：chief 不再写、读取方不再读，老 plan 里残留不生效（不需要一次性清洗）。

`override.md` 由 owner 手写；外部编辑面 / 下游工具只是同一契约的可选适配器，只写 `dev_wip` / `global_dev_wip` 两类行，其余行（注释、`hold` / `first` / `slack:` / 未知指令、空行）逐字节保留；其解析照 `chief-butler/refs/plan-contract.md` 的指令表与解析细则，不另造语义。

### 2. 优先级：override > plan > 默认

某项目的有效上限取下面第一个有效的：

1. override `dev_wip <slug> <n>` → 上限 `n`，来源 `override`；
2. plan 有效且本项目有一行合法 `dev_wip` → 上限取该值，来源 `plan`；
3. 其余 → `DEV_MAX_WORKERS`（缺省 2），来源 `default`。

只有 override 写了对该项目/全局的指令才覆盖；没写就落到 plan 或默认。

### 3. 全局默认不封顶

只有 override 写了 `global_dev_wip <n>` 才封顶；没写就不设全局上限（闸门输出 `global=unlimited`）。`global_dev_wip 0` = 全局暂停派新工（与每项目 `0` 同义），不改变任何项目的 rank 与收口。

**反直觉点：全局默认从“缺省 3 封顶”变成“不封顶”。** 缓解：闸门输出始终打印 `global=` 与实际 worker 数（dev-precheck 的 `放行/跳过` 行与 plan-gate 的一行结论都带 `global=`），文档明确提示“没写 = 不封顶，要封顶写一行 `global_dev_wip <n>`”。

### 4. 计数单位：每项目按活跃 worker 分桶，不再按 in-progress 票

活跃 worker 按 workspace 路径的父目录名分桶（该名字即项目 slug），已 `exited` 不计。`override dev_wip <slug> 0` = **硬暂停**（不看跑着几个，永远不放新工）；plan 表 `dev_wip: 0` = **软满员**（本项目活跃 worker = 0 时按默认容量 2 放行，> 0 时拦）。这消除了“全局 busy 对比每项目上限”的概念混用。

与 `hold` 的分工（与 `chief-butler/refs/plan-contract.md`「三个 `0` 与 hold 的区别」一致）：

| 写法 | 停派新工 | 参与收口 | 参与 rank / 进 plan 表 | 语义 |
|---|---|---|---|---|
| override `hold <slug>` | 是 | 是 | **否** | 项目整体冻结：不排进 plan，也不给新工；优先于 `dev_wip` |
| override `dev_wip <slug> 0` | 是（无条件） | 是 | **是** | 只停派新工（硬暂停）；项目仍在排序、仍收口 |
| plan 表 `dev_wip: 0` | 仅当本项目已有活跃 worker | 是 | 是 | 软满员（chief 说“此刻满”）；活跃 worker = 0 时按默认容量放行 |
| override `global_dev_wip 0` | 是（全局） | 是 | 是（不改 rank） | 全局暂停派新工，不改变任何项目的 rank 与收口 |

### 5. 回落规则（四态一视同仁）

plan 缺失、plan 过期、plan 有效但没排到本项目、项目未登记——四种情况一律落到：

- 每项目默认 `DEV_MAX_WORKERS`（缺省 2），来源 `default`；
- 全局不封顶（override 的 `global_dev_wip <n>` 仍照常生效）；
- 不参与 rank 让路；
- override 的 `hold <slug>` 与 `dev_wip <slug> 0` 仍生效（暂停优先于回落）。

删除旧的“全局 busy ≥ 2 就整库停”隐式闸门。plan 有效时才有 rank 让路：更高 rank 且真有可派票的项目挡在前面 → 本轮跳过；比较对方项目时用对方的**有效上限**（同一套 override > plan > 默认），不是 plan 表原值。

### 6. 降级保守回落（宁可少派）

`worker-list` 失败、输出坏 JSON，或分桶出现 `unknown`（workspace 为空或解析不出父目录）时：

- **每项目上限比较改用该项目 `in-progress` 票数近似**（方向是“宁可少派”，不承诺严格不超派：worker 先起、票后 claim 的窗口会少算 1）；
- **`unknown > 0` 时全局数仍精确**（快照可用，未知项目只计入全局并记一个 `unknown`）；`worker-list` 不可用或坏 JSON 时全局数显示 `unknown`，非 0 的 `global_dev_wip` 等 CLI 恢复再判，只有 `global_dev_wip 0` 仍按规则拦；
- **诊断带 `degraded`**（软满员、降级原因、`unknown=<n>` 等走 stderr / 闸门诊断），不把“读不到”当“零 worker”直接放行。

### 7. 契约与分发锁步

指令语法（字段数、空白、行尾多 token）、值域 0–999、同 slug 多行取最后一条合法行，以 `chief-butler/refs/plan-contract.md` 的指令表为唯一权威；该文件的「契约用例表」是公开仓测试的共同镜像（`test-predicates.sh`、`test-dev-precheck.sh`、`test-dispatch-once.sh`）。`scripts/predicates.sh` 是唯一实现，`dev-precheck.sh`、`plan-gate.sh`、`dispatch-once.sh` 共用它的解析与分桶。

公开仓的分发机制：`predicates.sh`（与 `ticket.sh` 成对）由公开脚本 `register-project.sh` / `init-project.sh` / `sync-project.sh` 复制到各项目仓的 `scripts/`；**公开兄弟仓检出是可选的**，`test-acceptance.sh` 在兄弟仓已检出时校验副本 `sha256` 一致性（缺副本/漂移报失败并给 `cp` 命令），未检出时跳过；不要求推送到私有兄弟仓。改并发语义必须同批更新契约、`predicates.sh` 与测试；项目仓副本用同步命令刷新。外部编辑面的解析是同一契约的适配器，不新造第三套语义源。

## 被否方案

| 方案 | 否掉的原因 |
|---|---|
| 保留 plan 头部 `global_dev_wip` 缺省 3 | 隐式全局上限让一个项目忙拖住其它项目；改为“只有写了才封顶” |
| 每项目上限继续按 in-progress 票数计数 | 票数含已退出 worker 的残留，且与实际并发不是一回事；改为活跃 worker 分桶 |
| 注册表新增 `dev_wip` 列 | 改表结构要多个 Bot 同步改；走 `override.md` 文件契约不碰注册表格式 |
| 外部编辑面自行定义 override 语义 | 会造成第二套语义源；只做适配器，语义以 `plan-contract.md` 与 `predicates.sh` 为准 |
| 保留“全局 busy 达到固定阈值就整库停”的隐式闸门 | 一个项目满员会拦另一个项目；要全局限制就写 `global_dev_wip`，没写即不封顶 |

## 后果

- **迁移成本几乎为零**：override 不存在 = 全部走 plan/默认；老 plan 头部的 `global_dev_wip` 只是不再生效，不需要清洗。
- **全局从“3 封顶”变“不封顶”**：最坏情况是 owner 没注意时机器上同时起多个 worker。缓解：闸门输出始终打印 `global=` 与本项目/全局 worker 数，文档（`agent-runbook.md` §5.15、`chief-butler/refs/plan-contract.md`）提示“没写 = 不封顶”；要封顶就写一行 `global_dev_wip <n>`。
- **共享实现与副本一致性**：`predicates.sh` 是共享单一源，公开脚本把它复制到各项目仓；已检出的公开兄弟仓副本漂移会被 `test-acceptance.sh` 的 sha256 校验发现。改并发语义要在同一批里同步契约、实现与测试，再按需用公开同步命令刷新项目仓副本。
- **外部编辑面是适配器不是来源**：其写队列只串行同一实例的请求；人同时手改 override 或另一进程写同一文件仍可能被 `rename` 覆盖。实现可用 `.bak` + 内容 sha256 版本校验兜底，这属于本地单用户工具的已知边界（若实现外部编辑面，按此说明）。
- **跨仓默认值重复一次**：外部编辑面的展示若写死“默认 2”与运行时 `DEV_MAX_WORKERS` 无法共享常量；只在展示层出现，改口径时同名改动，文档注明以运行时为准。

## 风险

- **workspace 布局漂移**：项目桶靠 workspace 路径的父目录名。若 Orca 改了布局，桶会全部落到 `unknown`；缓解：`unknown > 0` 即走 in-progress 近似降级，且诊断 `unknown=<n>` 是报警灯。
- **降级近似不是严格上限**：in-progress 票数在 worker 起、票 claim 之间会少算 1，在已退出 worker 的残留票上会多算。方向是“宁可少派”，够用但不承诺精确。
- **快照完全不可用时全局上限暂判**：`worker-list` 失败/坏 JSON 时全局数显示 `unknown`，只有 `global_dev_wip 0` 仍拦；非 0 全局上限要等 CLI 恢复。这是保守取舍，避免把“读不到”当“零 worker”放行。
- **外部编辑面展示失真**：运行时若设了 `DEV_MAX_WORKERS` 环境变量，静态页面或文档若写死“默认 2”会与运行时不一致；以运行时为准，文档注明。
- **owner 忘写封顶**：默认不封顶靠 `global=` 输出与文档提示兜底，不靠机制强制。
