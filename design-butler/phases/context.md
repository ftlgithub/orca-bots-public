# CONTEXT：读现状，不改任何文件

目标：拿到做判断所需的最小上下文。**这一阶段只读。**

## 1. direction 的读顺序

1. **spec**（若有）：`.scratch/<slug>/spec.md`，重点看 `## Problem`、`## Surface`、`## Design System`、`## Implementation Decisions`
2. **已有 design.md**：`.scratch/<slug>/design.md`（上一轮的方向）
3. **设计系统**：`docs/design/system.md`、`docs/design/decisions.md`
4. **术语**：`GLOSSARY.md`（只读；有 UI 术语缺口时在 handoff 里交给 architect）
5. **组件现状**：相关页面 / 组件的代码与样式文件，只看结构和 class 名，不改
6. **参考画面**：票里的截图、设计稿导出、现有页面

## 2. review 的读顺序

1. **票**：`.scratch/<slug>/issues/<票>.md`，重点看验收标准、`**Design:**`、`**MR:**`
2. **spec 的 design-contract**：`## Design System` 或 `design-contract / design-delta` 引用（只读）
3. **MR diff**：`git -C <path> diff <base>...<head> --stat`，然后只看 UI 文件
4. **design.md / 上一轮 design-review**：有没有已提出的问题
5. **实际页面**：见 REVIEW 阶段；先在 CONTEXT 找到如何启动 / 打开它

## 3. 读法

- 单文件 > 300 行不整读：`rg -n "<关键词>"` → 读命中块。
- 先 `git -C <path> log --oneline -10` 和 `git diff --stat` 圈范围。
- 只判断界面与体验，不判断业务逻辑和代码风格——那是 review 的事。
- 不猜：页面跑不起来就记下原因，进入 REVIEW 时说明。

## 4. 现状图

整理成一张表：

| 项 | 内容 |
|---|---|
| 界面 | 有哪些页面 / 视图，各自一句话 |
| 状态 | 现有 empty / loading / error / success 是否齐 |
| 组件 | 用了哪些既有组件，有没有一次性样式 |
| token | 用了哪些颜色 / 间距 / 字体，有没有硬编码 |
| 约束 | design system、spec、ADR 里已定、这次不能推翻的 |
| 缺口 | 这次最可能出问题的地方 |

## 5. 结束条件

- 现状图能回答「改哪里、影响谁、有什么不能动」→ 进入 DIRECTION 或 REVIEW。
- 读不到关键文件 / 页面跑不起来 → 停下报告缺什么，不要凭印象画图。
- **本阶段不写任何文件，不给方案。**
