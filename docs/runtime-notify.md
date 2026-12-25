# 通知 run 接线（manual / 读失败）

| 项 | 值 |
|---|---|
| 版本 | 1.1 |
| 生效日期 | 2026-12-25 |
| 适用范围 | manual / 读失败通知 run 的接线与 pending 标记契约 |
| 维护者 | 工程负责人 |

manual 节点与「effective 读失败」走同一条通知路径：`scan-claim.sh` 到期写 pending 标记并 exit 0，
被唤醒的 run 第一步读标记、发 Slack DM、清标记、停。**不贴下面的 prompt 片段，通知 run 不会执行**：
automation 是 live Orca 配置，UUID 不在仓里，所以仓内只留待贴原文。

状态（每项目，随本机）：`~/.orca/runtime/<project>/pending/<node>.<kind>.json` 标记、
`notify.json` 去重（key = project|node|ticket|status）。manual 首次立即、之后每 24 小时最多一次；
failure 按 project+node 每小时最多一条；两者并存时 failure 优先。时间可用 `RUNTIME_NOW` 注入。

```bash
$HOME/.orca/bin/notify.sh list  --project <项目绝对路径> --node <spec|dev|review|qa|merge>
$HOME/.orca/bin/notify.sh clear --project <项目绝对路径> --node <节点> [--kind manual|failure]
```

## 1. 五条流水线 automation prompt：把这段贴在最前面

每条 automation 的 prompt 第一行保持原有的 `project: <slug>`，紧跟着插入对应一段（路径换成该项目的绝对路径）：

| Bot（node） | 待贴原文（一行） |
|---|---|
| spec-butler（spec） | `通知闸门先做：跑 $HOME/.orca/bin/notify.sh list --project <路径> --node spec；有输出（exit 0）就只发一条（failure 优先）：orca slack post 给 owner，再 notify.sh clear --project <路径> --node spec --kind <发出的 kind>，然后停，不进 SCAN。` |
| dev-butler（dev） | `通知闸门先做：跑 $HOME/.orca/bin/notify.sh list --project <路径> --node dev；有输出（exit 0）就只发一条（failure 优先）：orca slack post 给 owner，再 notify.sh clear --project <路径> --node dev --kind <发出的 kind>，然后停，不进 SCAN。` |
| review-butler（review） | `通知闸门先做：跑 $HOME/.orca/bin/notify.sh list --project <路径> --node review；有输出（exit 0）就只发一条（failure 优先）：orca slack post 给 owner，再 notify.sh clear --project <路径> --node review --kind <发出的 kind>，然后停，不进 SCAN。` |
| qa-butler（qa） | `通知闸门先做：跑 $HOME/.orca/bin/notify.sh list --project <路径> --node qa；有输出（exit 0）就只发一条（failure 优先）：orca slack post 给 owner，再 notify.sh clear --project <路径> --node qa --kind <发出的 kind>，然后停，不进 SCAN。` |
| merge-butler（merge） | `通知闸门先做：跑 $HOME/.orca/bin/notify.sh list --project <路径> --node merge；有输出（exit 0）就只发一条（failure 优先）：orca slack post 给 owner，再 notify.sh clear --project <路径> --node merge --kind <发出的 kind>，然后停，不进 SCAN；manual 的 DM 写明「人合并后跑 ticket.sh close」。` |

DM 内容：`kind=failure` 报项目、`reason`、「已跳过本轮」；`kind=manual` 报票号、状态、票面 MR/PR 链接、
`$HOME/.orca/bin/ticket.sh close <票号> --body '<证据>'`。发送用 `orca slack post @<owner>`。

## 2. 五个流水线 Bot 的 SOUL 对应行（已在仓内，sync 后生效）

每个 SOUL 在「项目解析」之后、「阶段状态机」之前新增一节 `## 第 0 步：通知闸门（先于 SCAN，每轮必做）`，
逐行原文见各文件：

- `spec-butler/SOUL.md` → `--node spec`
- `dev-butler/SOUL.md` → `--node dev`
- `review-butler/SOUL.md` → `--node review`
- `qa-butler/SOUL.md` → `--node qa`
- `merge-butler/SOUL.md` → `--node merge`（额外写明：人合并后 `ticket.sh close`；merge 是 `mode: manual` 时 `merge-once` 拒绝自动合并，除非显式 `--force`）

## 3. 部署顺序（改一条就够用一条，但通知 run 要先能读到标记）

1. **确认工具**：`notify.sh` 已在 `scripts/sync-runtime.sh` 的 `RUNTIME_TOOLS` 内；跑
   `scripts/sync-runtime.sh` 确认 `~/.orca/bin/notify.sh` 与仓库一致。漏装的后果是 manual 节点拒绝 claim
   （安全），但读失败不会告警，`--check` 会报缺失。
2. 贴 5 条 automation prompt（`orca automations edit <id> --prompt ...`，prompt 无法整段替换时按现文拼接）。
   其中 `@<owner>` 是全文唯一需部署替换的占位，贴 prompt 时换成实际收件人；漏换时
   `orca slack post @<owner>` 会发送失败，按 §4 只记日志。
3. 同步 SOUL，开新 chat，让 Bot 重新加载。
4. 验收：造一条 `pending`（`notify.sh pending --project <路径> --node merge --kind manual --ticket t --status ready-to-merge`），
   跑一次该 automation，应收到 DM、对应 kind 的标记被清、run 不进 SCAN；再跑一次应无 DM。

## 4. 未覆盖

- automation prompt 与 `~/.orca/bots/` 是 Orca 配置，仓内测试只覆盖 `notify.sh` 与 precheck 的写/清；
  prompt 贴错或忘贴时，通知 run 会照旧进 SCAN（precheck 的 exit 0 会被当成「开工」）。
- Slack 发送失败只记日志，不重试；同一标记会随下一 tick 再叫醒一轮，直到 run 清掉或 `runtime-health` 报 pending 超时。
