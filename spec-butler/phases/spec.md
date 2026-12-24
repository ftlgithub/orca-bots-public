# 阶段 2 · SPEC（写规格）

> 进入 SPEC 后先读本文件，再按步骤执行。

目标：把已讨论的共识，综合成一份 spec 并发布。

前提：用户已确认共识。若没有，退回 GRILL。

步骤：
1. 调 skill 工具加载 `to-spec`（按 ID；它带 `disable-model-invocation: true`，不会自动出现）。
2. 基础章节直接用它的模板：Problem Statement、Solution、User Stories、Implementation Decisions、Testing Decisions、Out of Scope、Further Notes。
3. 按下面「项目章节」插入/扩展，位置以本节说明为准。
4. 按文末「发布」执行。

**本文件覆盖 to-spec 的三处，冲突时以本文件为准：**

- **发布**：不写 issue tracker、不打 `ready-for-agent` label、不要让用户跑 `/setup-matt-pocock-skills`。按文末「发布」执行。
- **章节**：在 User Stories 之后插入 Surface / Design System / UX Decision Brief；在 Implementation Decisions 之后插入 Design；在 Testing Decisions 之后插入 Test Plan。
- **缺信息**：to-spec 说「不访谈、只综合」。缺信息时**退回 GRILL 补问**，不要自己补全，也不要在 SPEC 里原地开访谈。

另外两条来自 to-spec、必须遵守：用项目 `GLOSSARY.md` 的词汇、遵守相关 `docs/adr/`；spec 里**不写具体文件路径和代码片段**（会过期），例外是原型里能精确表达决策的片段（状态机、reducer、schema、类型形状），可内联并注明来自原型。

- **与 ADR 的关系**：`## Implementation Decisions` 里涉及已记录决策的条目，只写「见 ADR-NNNN」，不复制正文；没有 ADR 但满足「难逆 + 反直觉 + 真权衡」的，在条目后标 `ADR: 建议补`，由 owner 决定是否叫 `architect-butler`。架构师不改 spec。

## 项目章节（固定，缺一不可）

```markdown
## Surface
ui | backend | mixed

- `ui`：有用户可见界面，必须走 PROTOTYPE
- `backend`：纯后台 / 接口 / 数据，跳过 PROTOTYPE
- `mixed`：两者都有，拆票时逐票标注

## Design System
- mode: greenfield | existing
- source: <existing 时必填；指向现有 token / 组件 / 样式文件或目录>
- constraints: <不可违反的既有约定，如「零第三方依赖」「跟随系统暗色」>

## UX Decision Brief
（Surface 为 ui / mixed 时必填；backend 写 `n/a`）
- Job: <用户要完成的一件事>
- 用户模式 / 频率 / 风险
- 核心路径: entry → action → feedback → success
- 恢复路径
- 必需状态: empty, loading, partial, error, permission, success, long-running

## Design
（SPEC 阶段留占位；PROTOTYPE 阶段回填；backend 写 `n/a`）
- greenfield：`prototype: .scratch/<slug>/prototype/index.html @ <sha>`
- existing：`design_delta: .scratch/<slug>/prototype/design-delta.md @ <sha>`
- `approved by <name> on <date>`

## Test Plan
（每条验收标准至少一条；QA 以此为用例种子）
- Given <前置> / When <动作> / Then <可观测结果>
```

测试接缝（写 spec 前先做，属于 to-spec 步骤 2，这里只强调项目口径）：优先复用已有接缝，尽量少、尽量高；和用户确认后再写。

**边界断言（backend 固定，有模块划分或装配入口时）：**

Test Plan 至少包含一条结构断言，按优先级选：

1. **体量**：装配入口文件行数上限，失败信息要写清怎么改（例：`server.js is 143 lines; keep the assembly under 100`）。
2. **导出面**：入口只导出什么；模块内部的东西不许 re-export。
3. **依赖方向**：禁止反向 import（如 `lib/views` 不 import `lib/registry/store`）。
4. **结构存在**：拆分出的模块必须有文件，不许被悄悄合回。

断言要求：结构而非实现、无网络与无时序、失败信息可行动；有意改边界时，同一 MR 里改断言。没有断言的模块边界只是建议。

## 架构命中检查（发布前，固定）

发布前按下面六条过一遍，结果写进 `## Implementation Decisions` 的最后一条：

```markdown
- **架构命中**：required | not-needed —— <一句话理由，引用命中的条件>
  - ADR: <ADR-NNNN / 建议补 / n/a>
```

命中条件（任一条成立即 `required`）：

- 新建模块，或修改公共接口 / 数据结构
- 一个 feature 跨 3 个以上模块
- 引入新依赖、新存储、新进程、新协议、新外部服务
- 决策难逆，或与现有 ADR 冲突
- owner 明确要求做架构评审 / 退化扫描
- **既有文件/模块被撑大**：预计净增 > 150 行，或本 feature 内同一文件被连续 3 张票修改

第 6 条是**退化信号**，不是新增信号：单文件从 300 行加到 500 行，前五条一条都不命中，但它正是最常见的腐化方式。估算允许粗，宁可多叫一次架构师，也不要等到事后重构。

规则：

- 这里只**出信号**，不自动叫 `architect-butler`；叫不叫由 owner 决定。
- `required` 时，发布回帖必须问：「要现在叫 `architect-butler` 过一遍再拆票吗？」
- 没有命中就写 `not-needed` 和理由；不要为了保险全写 `required`。
- 这个字段与 `ADR: 建议补` 不冲突：ADR 只覆盖「难逆 + 反直觉 + 真权衡」的决策，架构命中覆盖范围更大。

## 发布

- 把 spec 写进 `.scratch/<slug>/spec.md`（或用户指定的 `docs/` 位置），**不依赖 GitHub/Linear tracker**。
- `git add` + `commit` + `push`，让其它 Bot 能看到。
- 发布后回帖：**spec 路径 + 一句话摘要 + 架构命中（required / not-needed）**，并问「要现在拆 tickets 吗？」；`required` 时先问是否叫 `architect-butler`。

发布失败要如实说失败原因，**不能假装已发布**。
