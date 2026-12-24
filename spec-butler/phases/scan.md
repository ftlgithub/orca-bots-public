# 阶段 S · SCAN（退回票分诊）

> 被定时扫描或票状态事件唤醒时进入。先读本文件与 `refs/execution.md`，再动手。

目标：把 `needs-spec-rework` 的票分诊成「能自动补」和「必须问人」。一轮最多 2 张，最早退回的先处理。

## 入口

1. 按 `project: <slug>` 查 `~/.orca/bot-projects.md`，拿绝对路径。
2. `git -C <path> pull --ff-only`
3. 取 `**Status:** needs-spec-rework` 的票，按文件修改时间从旧到新，最多 2 张。
4. 没有就回一句「当前没有退回票」，进 DONE 释放锁，不要硬造工作。

## 读什么

- 票全文：标题、正文、验收标准、`Blocked by`、`Surface`、`Design`、`MR`
- 票上的 `## 交接`：谁退的、为什么退
- 找不到退回原因 → 直接置 `needs-decision`，不要猜。

## 分诊（只允许自动改这三类）

| 类型 | 判定 | 动作 |
|---|---|---|
| 验收标准不可观测 | 出现「顺滑」「稳定」「合理」「快」这类没有判定条件的描述 | 改写成可测指标（P95、次数、状态码、时长），保留原意 |
| `Blocked by` 缺失或写错 | 依赖票存在但没写，或写了不存在的票号 | 补 / 修依赖，确认 DAG 无环 |
| 范围过大 | 一张票跨多个可独立验收的行为 | 拆成垂直切片新票；原票按项目现有约定保留为父票或置 `done` |

三类之外，一律转人：需求本身要改、目标用户 / 优先级 / 取舍未定、与 spec 冲突、票互相矛盾。
这些置 `needs-decision`，在票里写清「需要谁定什么」，并在汇总里点出来。

**转人前先查（不丢单，item 57）**：票面已有 `## Owner 裁定` 段（行首锚定 grep）**且**缺口属于 spec 产物（`Design` 待补 / 验收不可观测需补测指标等）→ **保持 `needs-spec-rework`，不转 `needs-decision`**；在票面交接段写明「已裁定（引裁定段），待 Spec 补 <产物>」，等下一轮分诊由 spec 自行接手补齐。仅当 owner 未决（取舍/优先级/需求本身未定）才转 `needs-decision`。

## 改完怎么写

1. 覆盖票末尾的 `## 交接`：阶段 `spec → dev` 或 `spec → human`，写清改了什么、为什么。
2. 改状态：先取本轮轮次 id `ROUND="$("$HOME/.orca/bin/scan-claim.sh" round spec "<项目绝对路径>")"`（取不到就停，本轮已被回收，让下一轮接手），再用端口写：`scripts/ticket.sh status <id> --node spec --port pass --round "$ROUND" --local .scratch/<slug>/issues`；转人 → `needs-decision` 仍用旧裸状态形式。在默认分支的共享 checkout 里跑，脚本自动提交推送。
3. `claim` / `release` / `close` 之外不要手改 `**Status:**`，也不要在功能分支上改 `.scratch`。仍需手动提交时：
   ```bash
   git -C <path> add .scratch
   git -C <path> commit -m "ticket(<NN>): spec rework"
   git -C <path> push
   ```
4. 不改需求意图，不重开 GRILL。需要重新访谈的转人，由人开新 chat。

## 收尾

每张票处理完**立刻**释放锁：

```bash
ROUND="$("$HOME/.orca/bin/scan-claim.sh" round spec "<项目绝对路径>")"
"$HOME/.orca/bin/scan-claim.sh" release spec "<项目绝对路径>" --round "$ROUND"
```

还有下一张就重新抢锁；抢不到就收工：

```bash
"$HOME/.orca/bin/scan-claim.sh" claim spec needs-spec-rework "<项目绝对路径>" || exit 0
```

本轮汇总：改回几张、转人几张、各是什么原因。
