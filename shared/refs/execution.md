# 通用执行规范（所有 Bot、所有阶段）

> 任何阶段都适用，不需要路由表点名。与阶段文件冲突时，以阶段文件为准。

## 读

1. 先定位再读窗口：`rg -n "<关键词>" .` → `sed -n 'a,bp' <file>`，或 read 的 `offset` / `limit`。
2. 单文件 >300 行不整读；动手前先 `git diff --stat` / `git diff --name-only` 圈范围。
3. 必须读全的例外：票全文、spec、失败测试输出、要改的函数所在块、完整 diff。
4. 同一段代码只读一次，行号直接用于后续 edit。

## 跑

1. 迭代期只跑相关文件：`node --test test/<x>.test.js`，或 `node --test --test-name-pattern "<case>" test/<x>.test.js`。
2. 收口跑一次全量：`npm test 2>&1 | tail -25`。
3. 只有失败才看细节：`npm test 2>&1 | grep -A 30 "not ok"`。
4. 同一命令连跑 3 次「再确认」= 停，写 blocked / 风险回报。

**review 三档的测试节奏**（`review-tier.sh classify` 定级后；只收窄、不放宽上面的规则）：

| 档位 | 怎么跑 |
|---|---|
| **R0** | **不跑**：只有文档 / 夹具 / 测试改动，测试交给 CI，验收交给 QA |
| **R1** | 只跑**疑点相关的单个单测**（`--test-name-pattern "<case>"` 或单文件），不跑全量 |
| **R2** | **定向反证**：为证明或推翻具体怀疑点跑最小命令；**无 CI 且改了可执行代码**时才跑一次全量（第 2 条），有 CI 以 CI 结论为准 |

- 与第 1、2 条不冲突：迭代期只跑相关文件仍是默认（R1 沿用并再收窄），收口全量归 R2（且仅无 CI），R0 明确不跑。
- review 不做功能级端到端验收（真实入口 / 真机 / 端到端流程归 QA 的 `full`）。

## 扫描锁（认领锁，scan-claim.sh）

1. 被 precheck / ticket-watch 派出的 session **继承**本轮锁，不要当「另一班」的锁收工不释放。开工可先跑 `claim <bot> <状态> <项目绝对路径> --adopt`（看到 locked 也先 claim 接管；无主预抢锁会被原子认领，round 不变；已是本人身份时幂等成功）；被拒（已有他人活跃 session）才停手。
2. 身份由系统自动建立（item 91）：非 PREFIRE 的 session 首个动作就会把你的 `$ORCA_AGENT_SESSION_ID` 记进锁——`ticket-brief.sh`（review/qa 首个取证）、`round`、`renew`、`claim --adopt`，以及非 PREFIRE session 自己 `claim` 建新锁/回收时。`status` 只读不写；PREFIRE（watcher/precheck）永远不写。**不需要先 `renew`**；`renew --round "$ROUND" <bot> <项目绝对路径>` 仅可选自检/续 heartbeat。
   回收判定：短龄（<120s）不查活；超龄先查活（活→不回收，死→立即回收，不可判定→按 TTL）；**活跃 session 再长跑（超 TTL/硬上限）也不回收**，硬上限只兜底不可判定/无身份锁。租约过期**不影响本人**取 round、写票、放锁；但锁一旦被他人回收，旧 round 仍会失败。
3. 落票固定顺序：`round` → 改票 → `ticket.sh … --round R` → `release … --round R`（`renew --round R` 可选，不是前置）。正常收口**必须带 `--round`**；裸 release 只保留给 owner 本人/无主预抢锁（watcher），非 owner 或无 session 调用者会被拒（item 92）。
4. 收口自 claim 用 `--wait 120`（MONITOR：`claim dev 'in-progress' "$PROJECT" --wait 120`）：锁被活跃 session 占据时按 2→4→5s 上限短退避重试，预算内抢到或可回收就继续收口；超预算仍按原拒绝文案 exit 1，退回 fail-closed 记待收口。`--wait` 默认 0 保持旧行为；不改 round/TTL/身份/回收规则，其他 claim 调用（非 done / 派工 / watcher）不传。
5. `round` / `release --round` 带归属守卫：锁内 session 与调用者不一致会被拒；无 session 文件的旧锁兼容。
   细则见 `agent-runbook.md` §5.8。

## 写

1. 结论 ≤30 行：结论 + 矩阵 + 命令 + 结果 + 链接。
2. 不贴原始日志 / HAR / 截图字节，只给路径或链接。
3. 同一份信息只写一处（票），MR 评论和 chat 只放链接 + 3–5 行摘要。
