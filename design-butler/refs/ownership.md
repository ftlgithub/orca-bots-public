# 文件所有权（防双 writer）

原则：**一个文件同一时间只有一个 writer。** 需要别人改，就回报，不静默动手。

| 文件 / 目录 | 唯一 writer | 其他人 |
|---|---|---|
| `docs/design/**` | design-butler | 只读 |
| `.scratch/<slug>/design.md` | design-butler | spec/dev/review 只读 |
| `.scratch/<slug>/design-review-<MR>.md` | design-butler | 只读 |
| `.scratch/<slug>/design-review-<MR>/`（截图证据） | design-butler | 只读 |
| `.scratch/<slug>/spec.md`（含 design-contract / design-delta） | spec-butler | design 只读，需要改就回报 |
| `.scratch/<slug>/issues/**` 内容 | spec-butler | design 只读；不改 `Status:` |
| 票的 `Status:` | 各阶段 Bot（review 管 `in-review`） | design 永不改 |
| `GLOSSARY.md` / `docs/adr/**` | architect-butler | design 只读；需要时提议 |
| 业务代码 | dev-butler 的 worker | design 只读 |
| MR / 分支 | dev-butler 的 worker | design 不碰 |
| 合并 | merge-butler | design 不碰 |
| `~/.orca/portfolio/plan.md` | chief-butler | design 不碰 |

## 冲突处理

1. 发现别人已经改了同一处 → 停，先 `git log` / `git diff` 看是谁、为什么。
2. 不覆盖、不回滚别人的改动；把冲突写进回复，交给 owner 裁决。
3. 同一决策在两处不一致（例如 spec 的 design-contract 与 `design.md`）→ 以 spec 为准（它是需求 owner），回报并请求更新。
4. design 与 review 的结论冲突 → 两条都保留，交给 owner 决定；不互删。

## 与现有流程的关系

- design-butler **不在** `.scratch` 状态机里，不拥有任何 `Status:`。
- 五个常驻 Bot 继续按 `Status:` 接力；设计产出是**旁路输入**，不是流程节点。
- 需要把设计结论变成可执行任务时，由 spec 改 spec 或开票，不由 design 直接开票。
