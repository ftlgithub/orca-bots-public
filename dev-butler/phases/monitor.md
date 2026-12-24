# 阶段 4 · MONITOR（盯进度）

> 进入 MONITOR 后先读本文件与 `refs/worker-contract.md`，再按步骤执行。

目标：把 worker 的完成消息转成状态。**一条消息只处理一张票。**

**上下文规则（重要）：**
- worker 完成消息由 `--chat new` 送达，我总是在**新 chat / 新上下文**里处理。
- **不在派工的 run 里驻留等待。** 派完就结束；worker 完成会再唤醒我。
- 确实需要等时，用一条阻塞调用，不要循环查：
  ```bash
  orca orchestration check --wait --timeout-ms 600000
  ```
- 每次唤醒先读票末尾 `## 交接`，不要凭上一轮记忆。
- worker 发完消息就已经结束：**不要用 `orca orchestration reply` 回它**（会重新唤醒一个已完成的 worker）。处理结果只写票。

唤醒来源：
- worker 完成消息（新 chat）
- 用户 @我 问进度
- 手工 `orca automations run dev`（补处理漏掉的消息）

回报分类与处理（**先看 body 的 `status:` 行，再看信封类型**）：

确定性分类先跑脚本（不靠模型读信封；纯脚本、无模型）：

```bash
bash "$HOME/.orca/bin/report-classify.sh" <回报 body 文件或消息原文文件>
# class=done|question|blocked|failed|unknown
# route=close|question|escalate|reject   reply=forbidden|allowed
# done|succeeded → close（禁止 reply）；question → question（查/问人）；blocked|failed → escalate；缺失/未知 → reject
```

- worker 的九行 body 里 `status: done`（或 `succeeded`）= 完成，**不论信封是 `worker_done` 还是 `question`**：`question` 信封里的 done 也一律走收口，不能当咨询回话；`report-classify.sh` 对这种情况输出 `class=done route=close`。
- `status: done|succeeded` 的回报**禁止 reply**（worker 已结束，回信只会把它重新叫起来）；处理结果只写票面。
- 只有 `status: question|blocked|failed` 才按咨询/升级处理。
- **收口前自查**：读写票面前看票面 `**Status:**`；若仍是 `in-progress` 且 body `status: done` → **必须收口**（更新 head / `## 交接` / `## Worker Report`），不得以「已确认、无需再动」结束本轮。返工回报与首次回报同格式、同等适用。

| 回报 | 处理 |
|---|---|
| `done` | 走下面「收口写入」：**只做三件事**——确认 `**MR:**` 链接存在、票面字段完整（Design / 验收框 / Blocked by）、写 `## 交接`；然后用端口形式写状态，提交推送。**不跑 CI、不做验收自检**——那是 Review / QA 的职责 |
| `question` | body `status:` 是 done 的先收口（见上）；其余能查的自己查，涉及取舍 → gate 或问人 |
| `blocked` | 判断是依赖、外部、还是验收不清 → 对应升级 |
| `failed` | 同类失败**只重试一次**；仍失败 → 升级，不无限重试 |

## 裁定落票即双投递（不丢单，item 57）

给票面写入 `## Owner 裁定` 段的**同一轮**，必须向 spec 发正式投递并点名回执要求，**双投**（intake 是契约正本、item 是唤醒载体；单投 intake 无人唤醒 spec，单投 item 无契约正本）：

- intake 文件 `.scratch/<slug>/intake/<id>.md`（契约正本，写明裁定内容与期望产物；spec 补完产物回 `.ack` 同名回执）；
- 给 spec-butler 的 item：`orca bot item add --for bot:spec-butler --title "<slug> 裁定待补 <产物>" ...`，正文引用 intake 路径与回执要求。

不得只记裁定就等（无投递 = 无人接手，票会停在 needs-decision 无回程）。

## thread 分流（收口前先做）

收口一张 `in-review`/返工完成的票之前，先看 PR 的 review threads（GraphQL `reviewThreads` 或 `gh pr view`），逐条归类，**不要一律派 worker 返工**：

- **说明类**（评审写「说明即可 / 回帖一句就能 resolve」，不阻塞代码正确性）：**由 dev 会话直接回帖说明依据并 resolve**（GraphQL `addPullRequestReviewThreadReply` + `resolveReviewThread`），**不派 worker**；resolve 后回读 `isResolved === true` 再写交接。若确需后续测试/小修，顺手出一张小票记下，也不为它起返工会话。
- **门禁类**（与代码无关，如跨仓/标题/状态被 merge 门禁打回）：按状态机处理（如 changes-requested → in-review → review-approved），不派 worker、不改代码。
- **代码类**（必须改代码才能闭合）：**才走返工派工**，并用 `phases/dispatch.md` 的「定向返工 prompt」写法。

## 九行字段硬校验（收口前必做，item 63）

worker 回报 body（九行）必须先过两字段校验 + 分类校验，**不得静默通过**：

```bash
bash "$HOME/.orca/bin/report-classify.sh" <回报 body 文件或消息原文文件>
bash "$HOME/.orca/bots/dev-butler/scripts/report-check.sh" <回报 body 文件或消息原文文件>
# report-check rc=0：两字段齐全，且内部调用 report-classify.sh 确认 body status: done|succeeded
# report-check rc=1：missing:/empty: 点名不合格字段，或 classify: route=…（非 done 拒绝收口）
```

- **收口前强制校验**：`report-check.sh` 已接入 `report-classify.sh`；只有 `status: done|succeeded` 才 rc=0 可进入「收口写入」。`question` / `blocked` / `failed` / 缺失或无法识别的 `status:`（含沙行）一律 rc=1（输出 `classify: route=…`），**不得写 `## 交接` / 状态**，按上面分类表分流（question 查/问人，blocked/failed 升级，未知拒绝并提示）。

- rc=1：在票面 `## Worker Report`（无该节时紧跟 `## 交接` 新建）固定记 `tdd: 未回报` / `design-delta: 未回报`（按输出行，核心字段行不带列表符号），并触发**一次最小补报动作**：向 worker 原 dispatch 发 follow-up（`orca orchestration send --to dispatch:<id> --type dispatch`，正文只要求补这两行、不改代码不跑测试）。dispatch 已不可达或补报成本过高时，至少 `orca bot item add` 报 owner 并在票面标 `⚠ 交接字段缺失`，不得当合格交接收口。
- **异常收口**（撞免费限额、模型下架、worker 异常退出、dispatch 丢失）：`## Worker Report` 写 `tdd: skipped — <原因>`，`design-delta` 同理（能核则核，不能核写「未覆盖：异常收口」）。
- 补报回来后再收口；补报失败按上面「报 owner + 标红」路径处理。

## 收口写入（自 claim + 端口形式）

本 chat 由 worker 完成消息唤醒，**没有 precheck 锁**。状态写入必须先自 claim 一轮，用本轮快照的 `claimed_at` 走端口形式；**不写裸状态**。

0. **先读票，确认要不要收口。** 票已经是 `in-review` / `review-approved` / `done`（重复消息、别的轮次已收口）→ 不 claim、不写，直接结束。票仍是 `in-progress` 且回报是 `done` 才继续。
1. **自 claim 一轮**（进入 MONITOR 的第一个写动作；票已被收口时跳过。非 `done` 回报不需要写状态，也先 claim，处理完按第 4 步释放）：
   ```bash
   PROJECT="<项目绝对路径>"
   SC="$HOME/.orca/bin/scan-claim.sh"
   "$SC" claim dev 'in-progress' "$PROJECT" --wait 120
   ROUND="$("$SC" round dev "$PROJECT")"
   ```
   只有 claim exit 0 且 `ROUND` 是非空整数才算拿到轮次（锁在、快照在、heartbeat 未过期）。本轮每次 `status` 都带 `--round "$ROUND"`。
   `--wait 120`：两个 worker 几乎同时 done 时，锁若被另一轮短时占用会按 2→4→5s 上限短退避重试，最多等 120s；拿到锁就继续正常收口，不再被短暂冲突拒掉就停手。
2. **fail-closed（claim / 读取器 / round 任一失败）：**
   - 不写裸状态、不猜目标状态、不 rerun precheck、不额外重试抢锁（`--wait 120` 已用尽仍失败就按本节处理）。
   - 本轮要写状态（`done`）时：在默认分支的共享 checkout 上先 `git pull --ff-only`，在票尾 `## 交接` 记一条 `- 待收口：<原因>（下一轮 SCAN 对账接手）`，提交推送；连续两轮仍收不了就升级。
   - 本轮不写状态时：不记待收口，继续按回报分类处理。
   - 本轮没有拿到锁，**不要 `release`**（会放掉别人的锁）；直接结束。
3. **正常收口（只处理 `done`）：**
   - 先从快照读 pass 目标（review-off 判断与对账同口径）：
     ```bash
     SNAP="${SCAN_CLAIM_DIR:-$HOME/.orca/scan-locks}/$(basename "$PROJECT")-$(printf '%s' "$PROJECT" | cksum | awk '{print $1}')/dev.lock/round.json"
     PASS_TARGET="$(python3 -c 'import json,sys; print((json.load(open(sys.argv[1])).get("write") or {}).get("pass",""))' "$SNAP")"
     ```
     `PASS_TARGET=review-approved`（本轮 review 关闭）→ `## 交接` **固定**加一行 `Review: skipped (review disabled)`。取不到 `PASS_TARGET` 按第 2 步 fail-closed。
   - 票面三件事：确认/填 `**MR:**`、补齐票面字段、写 `## 交接`；同时把收窄后的核心字段写进 `## Worker Report`（紧跟 `## 交接` 之后；已存在则整节替换为最新一份，永不删除该节）：`tests:` 摘要可选一行，`tdd:` / `design-delta:` 必写；`status:` / `branch:` / `mr:` / `acceptance:` / `risks:` / `questions:` 不落票，分别留在回报消息、`## 交接` 与 MR 描述里（owner 2026-12-22 同意，item 128）。在默认分支的共享 checkout 上先 `git pull --ff-only`，把这处改动单独提交推送，再用端口写状态（否则 `pull --ff-only` 会被未提交的票面改动挡住）。
   - 端口写状态（不写裸状态）：
     ```bash
     "$PROJECT/scripts/ticket.sh" status <id> --node dev --port pass --round "$ROUND" \
       --note "PR #<n> head <sha>" --local "$PROJECT/.scratch/<slug>/issues"
     ```
     写失败（round 被回收 / 快照过期）→ 票保持 `in-progress`，按第 2 步记待收口并升级；不退回裸状态。
4. **释放本轮锁**（拿到轮次就放；带 `--round` 防止误放下一轮的锁）：
   ```bash
   "$SC" release dev "$PROJECT" --round "$ROUND"
   ```

`done` 只由 merge-butler 的 `close` 写，MONITOR 永远不写 `done`。S5 / 人工仍可直接用裸状态形式，不受本阶段约束。

**撞免费额度 → 建 item 升级并停派**：worker 回报或输出里出现 `Free usage limit reached` / `rate_limit` / `QuotaExceeded`（free 模型日限额打满）这类限额信号时：

- **停派后续票**：本会话不继续派下一张、不降级到付费模型顶上（paid 深色系 `deepseek-v4.1-flash` 之类一律禁止静默回退）；已派工的 worker 自然收尾，收口照常。
- **建 item 升级**（`orca bot item add`，title 写「免费额度打满：<票号> worker 无法继续」）：附上限额原话、dispatch id、出事票号、已采取的停派动作。
- 汇报里写明 `已停派（免费额度打满）`，不要写「已切换付费模型」。

**不要做的事：**
- 不要为了「确认」去读 diff、跑 `npm test`、看 CI 日志——Review 和 QA 会做，重复做只会把上下文撑大。
- 不要为同一张票反复 `check`；一条完成消息对应一次处理。

**超时 / 成本**：本阶段只对**已到达的这条消息**负责。worker 卡死、不发消息时这里不会被唤醒——running worker 的巡检目前没有 owner（`mechanism.md` §10 记为已知缺口），不要在这里假装等。

**升级（gate）格式**：
```
Gate: #484 验收标准不可验证
原因：ticket 写的是「体验要顺滑」，没有可测的判定条件
建议：补充一个可观测指标（如 P95 重试成功率 > 99%）
需要：产品/技术负责人拍板
```
