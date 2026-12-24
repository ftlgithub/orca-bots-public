# RECORD：把确认过的结论写进仓库

只写四个位置，别的一律不碰：

- `docs/design/system.md`
- `docs/design/decisions.md`
- `.scratch/<slug>/design.md`
- `.scratch/<slug>/design-review-<MR>.md`（+ 同名的证据目录）

## 1. 什么进哪个文件

| 结论 | 写哪里 |
|---|---|
| 本 feature 的方向、状态矩阵、推荐 | `.scratch/<slug>/design.md` |
| 一次 UI 评审的检查表与结论 | `.scratch/<slug>/design-review-<MR>.md` |
| 设计系统：token、组件、模式、状态规范 | `docs/design/system.md` |
| 可逆、局部的设计取舍 | `docs/design/decisions.md` |
| 跨 feature、难逆、影响架构的取舍 | **不写**，交给 architect 走 ADR |

**ADR 门槛**：撤销它要不要改一个以上的 feature 或一个以上的 owner？要 → 提议 ADR；不要 → 写 decisions.md。

## 2. design.md 模板

```markdown
# Design：<feature>

- 状态：proposed / confirmed（YYYY-MM-DD）
- 关联 spec：<路径>
- 关联票：<票号，可空>

## 结论（推荐）

<一句话 + 三条以内理由>

## 方案对比

| 方案 | 布局与层级 | 状态覆盖 | 代价 | 风险 |
|---|---|---|---|---|

## 状态矩阵

| 状态 | 画面 | 主操作 | 文案 |
|---|---|---|---|

## 组件与 token

- 复用：
- 新增（理由）：
- token 变更：

## 未决

- <还需要 owner 拍板的>
```

## 3. design-review-<MR>.md 模板

```markdown
# Design review：<MR 标题>

- 结论：PASS / PASS_WITH_RISK / CHANGES / BLOCKED
- 范围：<MR> @ <commit>
- 环境：<宽度、数据、启动方式>
- 截图：`.scratch/<slug>/design-review-<MR>/`

## 检查表

| 检查项 | 结果 | 证据 |
|---|---|---|

## 阻断项

- <❌ 每条：在哪、为什么、建议怎么改>

## 建议（不阻断）

- <⚠️ 每条一行>

## 转交

- review-butler：<代码层面的问题，如有>
- owner：<需要拍板的，如有>
```

## 4. system.md 结构

```markdown
# 设计系统

## 原则
## Token
## 组件清单
| 组件 | 状态 | 用在哪 | 备注 |
## 模式
| 模式 | 什么时候用 | 例子 |
## 状态规范
| 状态 | 必须包含 |
```

## 5. decisions.md 格式

一条一个 `###`，最新在上：

```markdown
### YYYY-MM-DD <一句话决策>

- 背景：
- 决策：
- 被否：
- 影响：
- 可逆性：易 / 一般 / 难（难 → 应走 ADR）
```

## 6. 写入规则

- 新建文件前先看是否已存在；存在就追加，不覆盖别人的内容。
- 编号 / 命名按项目现有习惯；没有习惯就用日期。
- 证据截图放 `.scratch/<slug>/design-review-<MR>/`，文件名用画面名。
- 写前核对项目路径，避免写错仓库。

## 7. 结束条件

- 该写的文件写完、链接可打开 → 进入 HANDOFF。
- 写失败（目录不存在、权限）→ 停下报告，不写半份。
