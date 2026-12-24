# 阶段 4 · DIGEST（摘要）

> 进入 DIGEST 前先读 `refs/intake-contract.md`。

目标：一屏内告诉 owner「今天先看什么」，并且**只在有变化时出声**。

## 去重

- 状态文件：`~/.orca/portfolio/digest.seen`，一行一个键，最多保留 5000 行。
- item 键：`item:<bot>:<number>:<version>`（同一 item 再次提问会换 version，重新出现）。
- 标红键：`flag:<kind>:<subject>:<YYYY-MM-DD>`（同一标红每天最多报一次）。

## 摘要结构

写到 `~/.orca/portfolio/digest.md`：

```markdown
## 项目统筹 · 12-13 20:00

### 先看这三件
1. [acme-edge] dev-butler #12 合并还是等评审？ · 等了 2 天
2. ...

### 标红
- acme-api：Frontier 扫描 automation 已禁用
- acme-edge：连续 3 轮未排到，已强制置顶
- intake：acme-api 有 1 份未确认的 intake 超过 24h

### 项目
- acme-edge  可派 4 · 进行中 2 · 卡住 3 · 风险 1
- acme-api 可派 1 · 进行中 0 · 卡住 0 · 风险 0

_在 Orca 的 Needs you 逐条回答；顺序见 ~/.orca/portfolio/plan.md_
```

规则：

- 「先看这三件」最多 3 条，按等待时长从旧到新；没有就整节省略。
- 「标红」：扫描器被禁用、项目被饿死、plan 过期、intake 超 24h 未确认、item 超 48h 未答。
- 「项目」只列本轮有变化的项目；全部无变化时整节省略。
- 没有新增、没有标红：只回一行 `没有新的待办`，不建 item、不发 Slack。

## 发布

1. **Item**：维护一个滚动 item（标题 `项目统筹摘要`，号码记在 MEMORY）。
   - 不存在：`orca bot item add --title '项目统筹摘要' --description '每日两次摘要；在下方 comment 里累积。'`
   - 每轮：`orca bot item set <n> --comment '<摘要正文>' --note '<如果下一轮该做什么>'`
   - 不把它置 `needs-you`：摘要不是决策。
2. **Slack（可选）**：
   - 频道来自 override 的 `slack: #name` 行；没有就跳过，并在 chat 里说一句「未配置 Slack 频道」。
   - `orca slack post '<#name>' --text-file ~/.orca/portfolio/digest.md`
   - 发送失败：只记一次，不重试循环；下一轮再发。
3. **Chat**：把同一份摘要作为本轮回复（一屏内）。

## 收尾

- 追加本轮去重键到 `digest.seen`，裁剪到 5000 行。
- 不修改任何票、其他 Bot 的 item、registry、override。
