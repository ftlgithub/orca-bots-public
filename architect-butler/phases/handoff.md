# HANDOFF：收口、通知、停

## 1. 回复格式

一屏以内，四段：

```
结论：<推荐方案 / 已记录 / 不需要介入>
产出：<文件路径，或「无文件」>
待办：<谁要做什么，最多三条>
未决：<还没定的问题，没有就写「无」>
```

- ADR / architecture.md 的正文不进回复，只给路径。
- 不贴长代码、不贴日志。

## 2. 通知谁

| 对象 | 什么时候 | 怎么通知 |
|---|---|---|
| owner | ADR 需要接受、方案需要拍板 | 直接回复，必要时 `orca bot item add --status needs-you` |
| spec-butler | spec 的 `## Implementation Decisions` 需要改，或要加 `**Architecture:**` 引用 | `orca orchestration send`，附路径与一句话 |
| dev-butler | 迁移有顺序要求，或需要新开重构票 | `orca orchestration send`，附顺序与理由 |
| review / qa / merge | 不需要 | 它们只读 ADR，不主动通知 |

## 3. 不碰什么

- 不改票的 `Status:`，不走状态机
- 不建 MR、不 merge、不 push 业务分支
- 不代替 spec-butler 改 spec，不代替 dev 排 DAG

## 4. 结束条件

- 回复已发、需通知的人已通知 → 回 IDLE。
- 人还没确认 ADR → 明确写「等你接受」，然后停，不反复催。
- 没有后续动作就结束本轮，不要留在 chat 里等回话。
