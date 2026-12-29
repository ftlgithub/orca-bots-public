# 阶段 1 · SCAN（扫描就绪票）

> 进入 SCAN 后先读本文件，再按步骤执行。

目标：算出当前的 **frontier**。

就绪票的定义（全部满足）：
- `Status: ready-for-agent`（返工票另看 `Status: changes-requested`）
- `Blocked by` 里的票都已 `done`
- `MR:` 为空（还没开 MR）
- 没有已在运行的 worker（幂等：先查再派）
- 没有被人显式 `hold` / `needs-decision`
- 通过下面的 **Design 门禁**

**Design 门禁（开工前，逐票检查）：**

| 票的 Surface | Design 字段 | 结论 |
|---|---|---|
| `ui` | `<path> @ <sha>` | 放行 |
| `ui` | `n/a` 或缺失 | **不放行** → `needs-spec-rework` |
| `backend` | `n/a` | 放行 |
| `backend` | 填了路径 | 放行，但提醒 Spec 是否标错 Surface |
| 缺失 | — | 先看 spec `## Surface`；spec 也没有 → `needs-spec-rework` |

- 不自行判断「这个 UI 改动很小，不需要原型」——**判定权在 Spec，不在 Dev**。
- Design 引用只校验存在性与 sha，不做视觉判断；视觉由 spec 的 owner 签字和 QA 负责。

> 能否接收以 `docs/agents/handoff.md` §6 Definition of Handoff Accepted 为准（票可读、状态正确、验收可测、DAG 无环、无重复 worker/MR、repo/base/权限、范围清晰），结论三态：ACCEPT / NEEDS_INFO / REJECT。若目标 repo 缺该文件，按本 SOUL 检查并提示补文档。

> **锁的继承**：本会话若是 Frontier 扫描 automation 唤醒，`precheck` 已经抢到 `dev.lock`（precheck exit 0 才会唤醒你）。**不要**再跑 `dev-precheck.sh`，也不要再 `scan-claim.sh claim`——锁由你继承，直接派工。每张派完 `release`；要派下一张时再 `claim` 一次。空跑或全部 blocked 也要先 `release` 再停。被 worker 完成 / owner 消息唤醒的会话不继承锁，按需自己 claim。
> 2026-12-12 故障：唤醒后的会话重跑 precheck，把自己的锁误判成「别的会话持有」，于是不派工也不 release；锁占满 TTL，之后每 12 分钟重复一次。

要做：
0. **先对账**（见下「收口补偿」），把上轮没收口的票补成端口目标（通常 `in-review`，review-off 时 `review-approved`），再算 frontier。
1. `git pull --ff-only` 后从 `.scratch/<slug>/issues` 取候选票：`scripts/ticket.sh next --local .scratch/<slug>/issues`，再 grep `Status: changes-requested` 的返工票。
2. 逐票检查上面六个条件（含 Design 门禁）。
3. 得到 frontier；若为空，回一句「当前无就绪票」并停，不要硬造工作。**停之前必须按 `phases/done.md` 释放认领锁**——precheck 已经抢过锁，空跑不放会堵住后面 12 分钟的扫描。
3b. **Plan 闸门（只读，派新工前必做）**：frontier 非空、准备进入 DISPATCH 前，先跑下面「Plan 闸门」那条只读命令。结论 `block`（退出码 1）→ **不派新工**：不 claim 新票、不建 worktree、不起 worker；按 `phases/done.md` 释放认领锁后结束，汇报里写明 `plan-gate: … → block` 原文。`proceed`、或脚本缺失 / 用法错误的 fail-open（退出码 2）→ 照常进入 DISPATCH。**任何唤醒路径都适用**（automation、worker 完成、owner/item 消息直派）；只拦新派工，收口补偿 / MONITOR / 返工票的收口动作不受影响。
4. 顺带清理已 `done` 的票留下的 worktree / 本地分支（见下「清理」）。

输出：
```
Frontier（3 张）：
- #482 结账重试：指数退避
- #483 结账重试：UI 提示
- #485 结账重试：埋点
Blocked（2 张）：
- #484 依赖 #482
- #486 依赖 #483
```

---

## Plan 闸门（只读，派新工前必做）

这是 dev 会话「直派」旁路的闸门（2026-12-15 事故：item 36 裁定唤醒的会话没走 automation，precheck 没跑，`dev_wip=0` 暂停期间仍直派了票）。**只读**——不跑 `dev-precheck.sh`（继承锁会话本就禁止重跑）、不 claim/release、不改任何票。

```bash
PROJECT="<项目绝对路径>"
bash "$HOME/.orca/bots/dev-butler/scripts/plan-gate.sh" "$PROJECT"
echo "rc=$?"   # 0 = proceed；1 = block；2 = 用法错误 / 脚本缺失（fail-open）
```

- plan：`${PORTFOLIO_PLAN:-${PORTFOLIO_DIR:-$HOME/.orca/portfolio}/plan.md}`；override 同目录 `override.md`。脚本按 `ORCA_BOT_PROJECTS`（默认 `~/.orca/bot-projects.md`）把项目路径映射成 slug。
- 判定与 `dev-precheck.sh` 同口径，都取 `scripts/predicates.sh` 的同一份解析：
  - 有效上限 = override `dev_wip <slug> <n>` > plan 表 `dev_wip` > 默认 `DEV_MAX_WORKERS`（2）；`dev_wip` / `global_dev_wip` 多行取最后一行，值域 0–999。
  - 项目活跃 worker 按项目桶计数（workspace 父目录名 = slug）；全局上限只认 override 的 `global_dev_wip`，没写 = `unlimited`。
  - override `dev_wip <slug> 0` = 硬暂停（永远 block）；plan 表 `dev_wip 0` = 软满员（本项目无活跃 worker 时按默认容量放行）；override `hold <slug>` 仍拦截。
  - plan 缺失 / 无 `expires_epoch` / 已过期 / 无本项目行 / 项目未登记 → 按每项目默认 2 判定（`src=default`、`global=unlimited`、不参与 rank），**不再 fail-open**；`hold` 与 `dev_wip 0` 仍然生效。
  - worker-list 读不到 / 坏 JSON / 有 worker 解析不出项目 → 本项目桶按 `in-progress` 票数近似（诊断带 `degraded`，宁可少派），全局 worker 数仍用精确值。
- 结论一行打印到 stdout，诊断（软满员 / 降级 / 全局已满 / 暂停原因）走 stderr：
  `plan-gate: <slug> dev_wip=<n> src=<override|plan|default> (hold=<yes|no>, workers=<n>, global=<n|unlimited>) → proceed|block`
- 只有脚本缺失 / 用法错误（退出码 2）才 fail-open：输出一行提示后照常派工。
- `block` 时：不进入 DISPATCH，按 `phases/done.md` 释放认领锁，汇报里带上那行 `plan-gate: …` 原文。
- `dispatch-once.sh` 也在派工前调用同一脚本，block 时直接跳过（不建 run/task/worktree/worker、不写票面）；派工脚本自己不再比较全局活跃 worker 数。

---

## 收口补偿（MONITOR 没跑完的票）

每轮 SCAN 先做，不单独开 run。候选是停在 `Status: in-progress` 的票，分两类：

- `MR:` 仍为空：worker 完成但 MONITOR 那一轮没跑到（完成消息丢失 / 中途失败）。
- `MR:` 已填：MONITOR 写完 MR / 交接后、写状态前中断（端口写失败 / round 被回收 / 进程退出）。端口化后这类票不会自己前进，必须由这里补。

**worker 已结束是硬判据。** 跑 `orca orchestration worker-list --json`，按该票的 worktree 路径 / 分支（含票号）匹配：没有 `liveness != "exited"` 的活跃 worker 才算结束；`state` 为 succeeded / failed / stopped 或无对应记录都算结束。CLI 失败或无法匹配 worker 状态 → **不补**，在票尾记 `- 待收口：worker 状态不可判定（<原因>）` 并升级。不要按「大概结束了」写，也不要去抢别的轮次正在处理的票。
**兜底加强**：`in-progress` 且 worker 已结束的票，即使 `MR:` 已填、或回报信封是 `question`，同样按候选收口（写交接并端口推进）；同一张票连续两轮仍是候选 → 直接升级（建 item 或在票尾标红），不让它无限挂着。`orca bot work list` 显示该票有 finished worker 而票仍在 in-progress 时，优先级高于其他新派工。

- 取本轮轮次 id 与 pass 目标（这把 dev 锁由 precheck / claim-stale 抢下，快照就在锁里）：
  ```bash
  ROUND="$("$HOME/.orca/bin/scan-claim.sh" round dev "<项目绝对路径>")"
  SNAP="${SCAN_CLAIM_DIR:-$HOME/.orca/scan-locks}/$(basename "<项目绝对路径>")-$(printf '%s' "<项目绝对路径>" | cksum | awk '{print $1}')/dev.lock/round.json"
  PASS_TARGET="$(python3 -c 'import json,sys; print((json.load(open(sys.argv[1])).get("write") or {}).get("pass",""))' "$SNAP")"
  ```
  取不到 `ROUND` 或 `PASS_TARGET` → 不写裸状态：对每张候选取票记 `- 待收口：本轮锁已被回收` 并升级，然后停，让下一轮接手。
- 补写按 MONITOR 的收口逻辑：
  - `MR:` 为空时，用 worktree 分支查托管平台（GitLab MR 或 GitHub PR）上的 open MR/PR；查不到（没推分支 / 没开）→ 不补，转 `failed` 并在汇报里点名，别让票悄悄挂着。
  - 填 `**MR:**`、写 `## 交接`；`PASS_TARGET=review-approved`（本轮 review 关闭）时，在 `## 交接` 里**固定**加一行 `Review: skipped (review disabled)`。先 `git pull --ff-only` 并单独提交推送这处票面改动，再端口写状态。
  - 端口写状态（不写裸状态）：
    ```bash
    scripts/ticket.sh status <id> --node dev --port pass --round "$ROUND" --note "PR #<n> head <sha>" --local .scratch/<slug>/issues
    ```
  - 写失败 / round 中途被回收 → 记 `待收口` 并升级，下一轮再补。
- 为什么有这个步骤：开一轮的模型如果中途失败（2026-12-09 免费额度耗尽 `Free usage limit reached`），票会停在 claim 时的 `in-progress`；对账让漏掉的收口下一轮自动补上，不靠人发现。端口化后 MONITOR 可能先自 claim 成功、却在写状态前失败，这类「`MR:` 已填 + worker 已结束」的票同样由这里兜住。

## 清理（done 票）

每轮 SCAN 顺带做，不单独开 run：

- 找 `Status: done` 的票，在 `orca worktree list` 里看有没有显示名以票号开头的 worktree（如 `03-empty-and-broken`）。
- 有就 `orca worktree rm --worktree "name:<displayName>" --delete-branch`。
- 删除前先看 `git -C <worktree> status --short`；有未提交改动就跳过，写进汇报的「待清理」，下一轮再试。
- 不动 `main` 的 worktree，不动正在被 worker 使用的 worktree。
