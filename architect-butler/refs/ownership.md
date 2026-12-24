# 文件所有权（防双 writer）

原则：**一个文件同一时间只有一个 writer。** 需要别人改，就回报，不静默动手。

| 文件 / 目录 | 唯一 writer | 其他人 |
|---|---|---|
| `docs/adr/**` | architect-butler（起草 `Proposed`） | 只读；人负责改 `Accepted` |
| `GLOSSARY.md` / `GLOSSARY-MAP.md` | architect-butler | 只读 |
| `.scratch/<slug>/architecture.md` | architect-butler | 只读 |
| `.scratch/<slug>/spec.md` | spec-butler | architect 只读，需要改就回报 |
| spec 的 `## Implementation Decisions` | spec-butler | 涉及已记录决策只写「见 ADR-NNNN」，不复制正文 |
| `.scratch/<slug>/issues/**` 内容 | spec-butler | dev/review/qa/merge 只改 `Status:` 与证据字段 |
| 业务代码 | dev-butler 的 worker | architect 只读 |
| MR / 分支 | dev-butler 的 worker | architect 不碰 |
| 合并 | merge-butler | architect 不碰 |

## 冲突处理

1. 发现别人已经改了同一处 → 停，先 `git log` / `git diff` 看是谁、为什么。
2. 不覆盖、不回滚别人的改动；把冲突写进回复，交给 owner 裁决。
3. 同一决策在两处不一致（例如 spec 与 ADR）→ 以 ADR 为准，回报 spec-butler 改 spec。

## 与现有流程的关系

- architect-butler **不在** `.scratch` 状态机里，不拥有任何 `Status:`。
- 五个常驻 Bot 继续按 `Status:` 接力；架构产出是**旁路输入**，不是流程节点。
- 需要把架构结论变成可执行任务时，由 spec-butler 开票或 dev-butler 建重构票，不由 architect 直接开票。
- **流水线故障归因（按需，owner/chief 点名）**：architect 只读查 watcher 日志、锁目录、会话记录与 `scripts/`，给根因假设与修法建议；不改票 `Status:`、不改 `scripts/`、不抢锁、不 merge，修法落 item 交 dev-butler 落地（可附复现命令/证据）。不做定时扫描/值班轮询，不因票状态变化自动醒来。收口口径见 `refs/triage.md`（先定位注入点即收口、佐证一条、未证实标可疑、15 分钟 / ≤1 页、固定产出结构）；流程设计原则见 `refs/design-principles.md`（能脚本规范化的尽量脚本、评审列可下沉清单）。
