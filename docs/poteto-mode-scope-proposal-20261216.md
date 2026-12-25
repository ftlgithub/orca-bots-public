# 提案：worker 侧 poteto-mode 加载范围收窄 + 可观测性（2026-12-16）

| 项 | 值 |
|---|---|
| 版本 | 1.0 |
| 生效日期 | 2026-12-16 |
| 适用范围 | 历史提案（已被 `docs/worker-implement-tdd-proposal-20261221.md` 取代） |
| 维护者 | 工程负责人 |

> 已被 `docs/worker-implement-tdd-proposal-20261221.md` 取代（worker 已改为内联 implement/tdd 精简纪律，不再强制加载 poteto-mode；正文保留作历史记录）。

> 状态：**提案待 owner 审**（chief-butler 起草，未派工）。审定后交 dev-butler 落地。
> 背景：owner 问「poteto-mode 对 dev-butler 有什么帮助，现在这个情况用好还是不用好」。结论：dev 自身不用；worker 保留但收窄，并用两周观测决定去留。

## 0. 结论摘要

1. **dev-butler 自身会话不加载 poteto-mode**：它的工作流由 SOUL phases 定义，poteto-mode 是「亲自实现」的风格指南，二者重叠且会互相干扰（前者不派子 agent，后者默认要派）。
2. **worker 保留 poteto-mode，但收窄到承重面**：单一 playbook + 六条实现纪律原则；砍掉子 agent/模型规则、与流水线重叠的 PR/合并类 playbook。
3. **可观测性补齐**：worker 交接必须回报「读过的 skill 清单」与「design-delta 逐项对照结果」。
4. **两周 A/B 观测后再决定**：保持收窄 / 恢复全量 / 完全移除。

## 1. 现状（已核实的部署事实）

- `dev-butler/phases/dispatch.md`「实现引擎：poteto-mode 技能」段要求每张 worker 提示词包含：用 skill 工具按 ID 显式加载 poteto-mode；技能拒绝时直接读 `~/.config-v2/opencode/skills/poteto-mode/SKILL.md` 照做；两个收窄条件——只做这一张票、不派生 poteto-agent；模型与权限以 worker 配置为准、跳过 pstack 的 Cursor 模型 slug 规则。
- poteto-mode 结构（`SKILL.md`）：触发路由（triggers）、原则库（principles，分组为 Core / Architecture / Verification / Delegation / Meta，每条是 `principle-<title>` 叶子技能）、流程手册（playbooks，约 22 种：Feature、Bug fix、Refactoring、Prototype、Investigation、Visual parity、Eval、Babysit、Shipping、Opening a PR 等）、子 agent 与模型规则（poteto-agent、pstack 角色模型）、自主性规则、回复写作规范；另有 `worker.md`（操作员 worker 的硬规则：kickoff 即全部标准、PR 格式、不得调起向人提问的工具等）。
- 模型现状：worker 实际启动模型 = `opencode-go/muse-ember-1.1-free`（item 46/47，免费档）。

## 2. 证据（可复核）

| 数据 | 值 | 来源 |
|---|---|---|
| 19 号 worker | 单会话 10 分钟；9.31M token（新增 0.22M / 缓存 9.06M / 输出 0.02M）；1 次派工 | 会话库 + cost CLI |
| 19 号评审结果 | 抓到控件形态与 design-delta 偏差、空日期回退 P2 | 票面交接 |
| 11 号 | 21.4M token；design-delta 偏差记 P3（抽屉为页内卡片、stale 双提示） | 票面 QA Evidence |
| 07 / 08 大票 | 26.5M / 38.1M（含返工轮） | 会话库 |
| 12-15 下午批 | 12 票 13 次派工，全部 succeeded | worker-list |
| 运行记录 | 所有 worker 会话明细为空（`session_part` 0 行）；终端历史无有效内容 | 会话库 / terminal-history |

**可得的结论**：产出大体可用（派工成功率、一次过比例高），但「poteto-mode 的哪些部分是承重的」**不可归因**——没有实际 skill 调用记录。设计契约对照那一步**未生效**，偏差靠评审事后抓。

## 3. 帮助与成本分析

| 部分 | 对 dev 自身 | 对 worker |
|---|---|---|
| 原则库（实现纪律：定数据形状、修根因、测行为、小步验证） | 低（不亲自写码） | **高**（成本账本这类纯逻辑模块正是它的用例） |
| 单一 playbook 的步骤结构（Feature 等） | 低（phases 已覆盖） | 中（与 dev 派工 prompt 部分重叠，取其一即可） |
| 子 agent 与模型规则、pstack 规则 | 无（不适用） | **负**（已被派工 prompt 禁用/跳过，文本仍在上下文里） |
| PR / Babysit / Shipping 类 playbook | 无 | 低（流水线自有的 review/qa/merge 已覆盖） |
| 大段原则全文读取 | 无 | 成本：每轮缓存重放线性放大（19 号 97% 是重放） |
| 对弱模型（Ember free） | — | 风险：原则文本可能变成仪式而非判断 |

## 4. 提案

### 4.1 dev-butler 自身会话：不加载（明确写为约定）

不需要改动文件（现状本来就不加载），只在 `dispatch.md` 的说明里写一句「poteto-mode 只用于 worker，dev 自身按 phases 工作」，防止以后有人给它加上。

### 4.2 worker：收窄加载面

`dispatch.md`「实现引擎」段改写为：

- **必读（硬性）**：
  1. 任务类型对应的**单一** playbook（Feature / Bug fix / Refactoring / Prototype 之一，按票的性质选）。
  2. 六条实现纪律原则叶子：`principle-prove-it-works`、`principle-test-behavior-not-implementation`、`principle-model-the-domain`、`principle-fix-root-causes`、`principle-laziness-protocol`、`principle-sequence-verifiable-units`。
  3. `deslop`（提交前，保留，一条命令的事）。
- **按需（可选，不强制）**：其余 `principle-*` 叶子，触发条件写在 prompt 里，worker 自行决定。
- **不再加载**：Subagents 与模型默认值节、pstack 规则、Babysit/Shipping/Opening a PR 等与流水线重叠的 playbook、`show-me-your-work`（长任务由 dev 的 MONITOR 追踪）。
- **不变**：`disable-model-invocation` 的显式加载要求、两个收窄条件（只做一票、不派 poteto-agent）。

### 4.3 交接强制回报（可观测性）

`refs/worker-contract.md` 的完成回报增加两项（缺失视为交接不合格，由 dev 收口时退回补）：

```text
poteto: <读过的 skill id 逗号列表，没有写 none>
design-delta: <逐项 通过/偏差/未覆盖，引用票面 Design 指向的清单条目>
```

配套建议（属 review-butler 规则，另行处理）：设计契约类偏差由评审判 **Blocker**，不再降级 P3。

### 4.4 观测口径与 A/B 判定

- 记录字段（均可从 cost CLI + 票面自动收集）：每票 token、派工次数、返工次数、评审「设计偏差」类问题数、交接中的 poteto 清单。
- 基线：12-14 以来已 done 的 21 张票（约 11.5M/票；worker 一次过的票占多数；设计偏差 2 例：11、19）。
- 收窄后攒满 ≥10 张票再比较：
  - 设计偏差类问题不升、token 不升、一次过率不降 → **保持收窄**；
  - 质量明显下降 → 恢复全量（回滚只需改 dispatch.md 一段）；
  - 完全无差异 → 进入「是否完全移除」的第二轮决策。

## 5. 落点清单

| 文件 | 改动 |
|---|---|
| `dev-butler/phases/dispatch.md` | 「实现引擎」段：收窄清单 + 只用于 worker 的说明 |
| `dev-butler/refs/worker-contract.md` | 完成回报新增 `poteto:`、`design-delta:` 两字段 |
| `scripts/tests/test-dispatch-once.sh` | 若测试断言 prompt 内容，同步更新断言 |

## 6. 验收

1. prompt 改动 diff 与部署副本一致（备份 `.bak-<YYYYMMDD>`）。
2. `dispatch-once.sh --dry-run` 输出可见收窄后的加载清单与两个交接字段模板。
3. `test-dispatch-once` 全绿。
4. 下一张真实票跑完后，交接里两字段齐全（观察项，不阻塞本次落地）。

## 7. 风险与回滚

- 风险 1：加载面收窄后弱模型质量下滑。判定见 §4.4，回滚 = dispatch.md 一段改回。
- 风险 2：design-delta 逐项对照拖长 worker 时间。该项只核对不改码，以 19 号为参照估计 ≤ 5 分钟量级；若超时，改为只对 UI 票强制。
- 无数据迁移，不改票面状态，不碰状态机。

## 8. 不做

- 不在同一窗口里又换模型又换 skill 面（模型已于 12-15 切换，本提案只动加载面）。
- 不直接移除 poteto-mode（先收窄再判定）。
- 不改 poteto-mode 技能本体（属 pstack 安装内容，不是本仓资产）。
