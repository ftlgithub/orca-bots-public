# INTAKE：确认项目、模式和是否值得介入

## 1. 解析项目

- 消息里必须有 `project: <slug>`；没有就问，不要猜。
- 读 `~/.orca/bot-projects.md`，拿到 `path`、`remote`、`default_branch`。
- 路径不存在、remote 不匹配 → 停，让 owner 先登记。
- 所有后续命令用绝对路径：`git -C <path> ...`。

## 2. 判定模式

| 模式 | 输入 | 产出 |
|---|---|---|
| `direction` | 新界面 / 交互 / 组件模式，spec 可有可无 | `.scratch/<slug>/design.md` |
| `review` | 一个已实现的 UI MR 或已合并的界面 | `.scratch/<slug>/design-review-<MR>.md` |

判不出来就问一句，不要同时做两种。

## 3. 命中检查

**direction** 任一条成立才进入 CONTEXT：

- [ ] 新界面、新交互流程，或现有界面重排
- [ ] 新增 / 修改组件模式、token、状态约定
- [ ] 涉及多状态、响应式、可访问性、文案一致性
- [ ] 人明确要求设计方向或原型评审

**review** 任一条成立：

- [ ] UI 相关 MR，有可见的视觉 / 交互变化
- [ ] 人明确要求设计评审

**都不成立时**，回一句：

> 不需要设计介入：<理由，例如「只改内部实现，界面没有变化」>。建议直接走 spec → dev。

然后停，不要产出一份「轻量设计文档」或几张截图。

## 4. 确认范围

进入 CONTEXT 前，用一句话说清：

```
模式：direction / review
范围：<slug、票号、MR 号>
我接下来会读：<spec / design system / 组件 / 页面>
```

只列路径，不展开分析。

## 5. 结束条件

- 项目已解析、模式明确、命中（或已回绝）→ 进入 CONTEXT。
- 缺 `project:`、查不到路径、MR 号不明 → 停下问 owner。
