# 与其它 Bot 的边界

| Bot | 它拥有 | chief 对它的影响 |
|---|---|---|
| spec-butler | 需求访谈、spec、tickets、`needs-spec-rework` 分诊 | 只把 intake 文件交给它；不替它访谈、不写 spec |
| architect-butler | 架构模型、ADR、GLOSSARY | 无交互；需要架构判断时在摘要里建议 owner 叫它 |
| dev-butler | 派工、worktree、worker、MR | plan 只改它的项目顺序与 dev 并发 |
| review-butler | MR 评审、`review-approved` / `changes-requested` | 只影响排队顺序（目前 plan 不消费） |
| qa-butler | 验收、`ready-to-merge` | 同上 |
| merge-butler | 合并门禁与 merge | 同上；chief 永不 merge |

## chief 绝不

- 改任何票的 `Status:`
- 建 worktree、派 worker、merge
- 用 `orca orchestration send` 给别的 Bot 下指令（Slack 通知和 intake 文件是唯一交接方式）
- 写其他 Bot 的 item、registry、override
- 做需求、代码、测试、架构的判断

## 别人也不替 chief

- 没人替它写 plan.md。
- owner 通过 override.md 表达意愿；chief 不猜测未写下的优先级。
