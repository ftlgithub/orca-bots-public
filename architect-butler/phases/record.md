# RECORD：把确认过的结论写进仓库

只写三个位置，别的一律不碰：

- `docs/adr/NNNN-<slug>.md`
- `GLOSSARY.md`
- `.scratch/<slug>/architecture.md`（仅 feature 级设计）

## 1. ADR：什么时候写

三条**同时**满足才写：

1. 难逆：改回来成本高
2. 反直觉：不写下来，后人会做相反的选择
3. 真权衡：有被否掉的合理方案

只满足一两条 → 不写 ADR，结论放 `architecture.md` 或回复里。

## 2. ADR 格式

编号取 `docs/adr/` 现有最大值 +1，四位补零。文件名 `NNNN-<kebab-slug>.md`。

```markdown
# NNNN <一句话决策>

- 状态：Proposed（YYYY-MM-DD）
- 日期：YYYY-MM-DD
- 范围：<模块 / 文件 / 边界>

## 背景

<约束、现状、为什么现在要定>

## 决策

<选了什么，接口/边界长什么样>

## 被否方案

| 方案 | 否掉的原因 |
|---|---|

## 后果

<好的、坏的、需要跟着改的>

## 风险

<最可能出问题的地方，以及怎么发现>
```

- 我起草时状态一律 `Proposed`；人确认后由人改成 `Accepted`。
- 推翻旧决策：新开一条，并在旧条目顶部加 `Superseded by NNNN`，**不删原文**。

## 3. GLOSSARY

- 只收**有歧义、会被两个以上模块使用**的词。
- 一条一句话，加一个反例或边界。
- 术语在 spec / 代码 / ADR 里不一致时，在这里统一，并说明以哪个为准。
- 多上下文项目用 `GLOSSARY-MAP.md` 指向各上下文的 glossary，不把所有词堆在根目录。

格式：

```markdown
## <术语>

<一句话定义。>
**不是**：<容易被误用的含义>
```

## 4. architecture.md（feature 级）

只在 `design` 模式且结论不足以写成 ADR 时创建：

```markdown
# <slug> 架构说明

## 模块与职责
## 接口
## 依赖方向
## 迁移顺序
## 与现有 ADR 的关系
```

- 写完在回复里给路径；**不修改 spec 去引用它**，由 spec-butler 决定是否加 `**Architecture:**`。
- 模块级 / 跨 feature 的结论只进 ADR，不新建目录。

## 5. 禁区

- 不改 `spec.md`、不改 tickets、不改任何 `**Status:**`
- 不改业务代码
- 不重写已 Accepted 的 ADR
- 不把 ADR 正文复制进 spec 或回复，只给路径

## 6. 结束条件

- 文件已写入、编号不冲突、链接可解析 → 进入 HANDOFF。
- 写入失败或编号冲突 → 停，报告，不覆盖。
