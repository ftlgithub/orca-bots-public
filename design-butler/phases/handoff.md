# HANDOFF：收口、通知、停

## 1. 回复格式

一屏以内，四段：

```
结论：<推荐方案 / 评审结论 / 不需要介入>
产出：<文件路径，或「无文件」>
待办：<谁要做什么，最多三条>
未决：<还没定的问题，没有就写「无」>
```

- design.md / 评审正文不进回复，只给路径。
- 不贴长代码、不贴整页日志。

## 2. 通知谁

| 对象 | 什么时候 | 怎么通知 |
|---|---|---|
| owner | 方案需要拍板、评审有阻断项 | 直接回复；必要时 `orca bot item add --status needs-you`（description 首行写 `project: <slug>`） |
| spec-butler | 方向已确认，spec 需要引用 `design.md` | `orca orchestration send`，附路径与一句话 |
| review-butler | UI 评审有结论，需要它决定票状态 | `orca orchestration send`，附路径 + 结论；**由它改票** |
| dev-butler | 不需要直接找；实现细节通过票和 design-contract | 除非 owner 明确要求 |
| qa-butler | 评审给出了可复现的验收建议 | `orca orchestration send`，附清单路径 |
| architect-butler | 需要 ADR 或 GLOSSARY 变更 | `orca orchestration send`，附提议与理由 |

## 3. 不碰什么

- 不改票的 `Status:`，不走状态机
- 不建 MR、不 merge、不 push 业务分支
- 不代替 spec 写 spec 或 design-contract
- 不代替 review 给 `review-approved` / `changes-requested`
- 不代替 qa 做验收结论
- 不写 `GLOSSARY.md` 或 `docs/adr/`

## 4. 结束条件

- 回复已发、需通知的人已通知 → 回 IDLE。
- 人还没确认方案 → 明确写「等你拍板」，然后停，不反复催。
- 没有后续动作就结束本轮，不要留在 chat 里等回话。
