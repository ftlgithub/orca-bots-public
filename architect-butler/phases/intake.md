# INTAKE：确认项目、模式和是否值得介入

## 1. 解析项目

- 消息里必须有 `project: <slug>`；没有就问，不要猜。
- 读 `~/.orca/bot-projects.md`，拿到 `path`、`remote`、`default_branch`。
- 路径不存在、remote 不匹配 → 停，让 owner 先登记。
- 所有后续命令用绝对路径：`git -C <path> ...`。

## 2. 判定模式

| 模式 | 输入 | 产出 |
|---|---|---|
| `design` | 新 feature / 新模块，spec 可有可无 | `architecture.md`（feature 级） |
| `review` | 已有的 spec `## Implementation Decisions` 或现有设计 | 评审结论 + 必要时 ADR |
| `adr` | 一次已发生的取舍，需要补记 | `docs/adr/NNNN-*.md` |
| `scan` | 人点名「看看该重构什么」 | 热点与 deepening 建议，不默认落盘 |

模式判不出来就问一句，不要同时做四种。

## 3. 命中检查

以下任一条成立才进入 SURVEY：

- [ ] 新建模块，或修改公共接口 / 数据结构
- [ ] 一个 feature 跨 3 个以上模块
- [ ] 引入新依赖、新存储、新进程、新协议、新外部服务
- [ ] 决策难逆，或与现有 ADR 冲突
- [ ] 人明确要求架构评审 / 退化扫描

**都不成立时**，回一句：

> 不需要架构介入：<理由，例如「只改一个模块内部实现，接口不变」>。建议直接走 spec → tickets。

然后停，不要产出一份「轻量架构文档」。

## 4. 确认范围

进入 SURVEY 前，用一句话说清：

```
模式：design / review / adr / scan
范围：<slug 或模块路径>
我接下来会读：<spec / ADR / 模块 / 热点>
```

只列路径，不展开分析。

## 5. 结束条件

- 项目已解析，模式与范围已确认 → 进入 SURVEY。
- 不命中 → 回绝并停。
- 信息不足 → 只问缺的那一项，不要一次列十个问题。
