# 阶段 3 · DISPATCH（派工）

> 进入 DISPATCH 后先读本文件与 `refs/worker-contract.md`，再按步骤执行。

目标：每张就绪票，一个独立 worktree，一个 worker。

> 机械部分优先用一条命令：`scripts/dispatch-once.sh <票号> --repo <项目绝对路径> [--dry-run] [--agent <id>] [--model <id>]`
> 它做：建 run/task → 建 worktree → 把 prompt 写文件 → 起 worker → 写 `**Worktree:**` → claim → 释放锁 → 记映射。
> 先 `--dry-run` 看 prompt；失败或需要人工判断（接收检查、owner 确认）时按下面步骤手工做。

**派第一张新票前的自检（Plan 闸门）**：先有 `phases/scan.md`「Plan 闸门」的 `proceed` 结论（`plan-gate: <slug> dev_wip=<n> src=<override|plan|default> (hold=<yes|no>, workers=<n>, global=<n|unlimited>) → proceed`），或脚本缺失 / 用法错误的 fail-open 提示（rc=2）。本会话若是直派（owner/item/worker 消息唤醒、没经过 SCAN），先跑那条只读命令自检：`block`（rc=1）就**不 claim 新票、不建 worktree、不起 worker**，按 `phases/done.md` 释放认领锁后结束，汇报里带上 `plan-gate: … → block` 原文。`dispatch-once.sh` 也会在派工前跑同一脚本拦截，并且自己不再比较全局活跃 worker 数。闸门只拦新派工，收口 / 返工收口不受影响。

每票步骤：
1. 建 worktree（基于仓库 base ref）：
   ```bash
   orca worktree create --repo <repo> --branch feat/<id>-<slug> --base <base-ref>
   ```
2. 派 worker：
   ```bash
   # 受监督 worker：opencode2 支持启动期选模型（2026-12-31 复核），不带 --effort
   # agent / model 各自独立按优先级解析（高 → 低）：
   #   1. 本次 CLI 显式覆盖：--agent <id> / --model <id>（一次性，不写回配置）
   #   2. dev-butler Bot 设置：agent + launch.model（只读 Orca profile profile-state.db 的 botsNewerAgents）
   #   3. model-config.env 回退：WORKER_AGENT（默认 opencode2）/ WORKER_MODEL
   # 字段缺失/为空/DB 读取失败静默回退下一级；--dry-run 与真实派工都打印：
   #   worker: agent=<id> (source=<cli|bot|model-config>) model=<id> (source=<cli|bot|model-config>)
   orca orchestration worker-start <task-id> --worktree <selector> \
     --agent <AGENT（按上述优先级解析）> --model <MODEL（按上述优先级解析）>
   ```
   `--agent` 取 `orca agent installed` 里的 id。`dispatch-once.sh` 按统一优先级解析 agent/model 并传给 `worker-start --agent/--model`（手工派工也按同一优先级取值）。**dev-butler Bot 设置**只读自 Orca profile `profile-state.db` 的 `profile_state_documents`（`domain='botsNewerAgents'`，按 `name='dev-butler'` 取 `agent` 与 `launch.model`）；这是 Orca 内部存储（非稳定 CLI API），只读打开、不写入，字段缺失/为空/读取失败静默回退到下一级，不阻断派工。路径可用 `ORCA_BOT_DB`（显式文件）或 `ORCA_DATA_DIR` / `ORCA_PROFILE` 覆盖。
   opencode2 支持启动期选模型（2026-12-31 复核），但仍**必须显式写 `--model`**，且不带 `--effort`；回退值来自 `model-config.env` 的 `WORKER_AGENT`（默认 `opencode2`）/ `WORKER_MODEL`（item 90 模型单一源；改模型只改 `scripts/model-config.env` 并同步部署，不在本文/脚本里写死）。`--dry-run` 与真实派工都会输出实际取值与来源 `worker: agent=... (source=...) model=... (source=...)`（来源 `cli` / `bot` / `model-config`），派工前可核对、派工后可审计；撞限额走 `phases/monitor.md` 的建 item 升级，**不静默换模型顶上**。
3. 记录映射：`ticket → worktree → branch → worker → dispatch-id`
4. 认领票：`scripts/ticket.sh claim <id> --local .scratch/<slug>/issues`（→ `in-progress`），然后提交推送。
   `dispatch-once.sh` 已把这两步做成自动的（claim 后自己 `add` 本票文件 + commit + push；`--local` 写入口本身不提交），手工派工时才需要自己补提交推送。
5. **派完即收口**：不再等 worker 完成（完成消息会以新 chat 唤醒 MONITOR）；按 `phases/done.md` 释放认领锁、结束本 run。填 `**MR:**`、写 `## 交接`、置 `in-review` 在 `phases/monitor.md` 做，不在本阶段做。

**返工派工（changes-requested / 代码类 thread）的定向 prompt**

返工 prompt 只做被点名的 thread，**禁止写成全票重派**——不得把原票验收全文当返工任务重做一遍（除非 thread 涉及契约面变更，并在 prompt 里写明理由）。prompt 必须包含：

- thread 清单：每条原文 + 文件:行（`path:line`）+ thread id；
- 每条的期望动作（改什么、改成什么；哪些只需回帖说明并 resolve —— 说明类按 `phases/monitor.md` 由会话直接处理，不派给 worker）；
- 允许改动面：文件清单（只列 thread 涉及的文件；越界要先回问）；
- 测试命令：**只跑相关测试集**的命令写进 prompt；全套测试**只在收尾交接前跑一次**，明确写出来；
- 原票的模块/约束仍适用（不新增职责、不碰票面、不 merge），但不要复制整张票的验收清单当任务描述；
- 完成回报：列出每条 thread 的处理结果（已改 + 测试 / 说明并 resolve），未闭合的写明原因。

**幂等要求**：每次唤醒先查该票是否已有 running worker / 已开 MR（`MR:` 非空）。
已有就跳过，绝不重复派工、绝不重复建 worktree。

**worker 提示词必须包含**：
- ticket 链接与全文（标题、正文、验收标准）
- **模块落点**：票的 `**模块:**` 路径；职责改动必须落在该模块内，装配入口只允许几行改动，不许新增职责
- spec 链接（需要背景时自己读）
- **Design 引用**：`**Design:**` 指向的 design-contract / design-delta 路径；worker 必须先读它再动手，UI 必须落在契约/增量清单内，不得自创视觉
- 目标 repo、base ref、分支名
- 项目测试/构建命令，以及 `refs/worker-contract.md` §测试节奏里的命令原文（worker 的 cwd 是 worktree，读不到本 Bot 的 `refs/`，必须把命令抄进提示词）
- **测试 seam**：票面 `**测试 seam:**` 原文；缺失时按 `**模块:**` + 项目测试命令预置 1–2 个公共行为边界，并在回报 `tdd:` 列出
- **实现纪律 6 条**（从 `refs/worker-contract.md` 的「实现纪律（Matt implement/tdd 精简版）」抄入 prompt；worker 的 cwd 是 worktree，读不到本 Bot 的 `refs/`）
- 明确的**禁止事项**（见 `refs/worker-contract.md`）
- **输出契约**（见 `refs/worker-contract.md`，九行第 8 行为 `tdd:`；dev 落票只保留可选 `tests:` 摘要 + `tdd:` + `design-delta:`，其余字段留在回报消息、交接与 MR）
- **完成回报**：worker 结束时必须执行 `orca orchestration send ... --chat new` 把结果发给 dev-butler（命令原文见 `refs/worker-contract.md` §完成回报）；不要只把结果留在自己的最后一条消息里。
- **回报首行 status 是收口唯一依据**：body 必须写 `status: done|question|blocked|failed`；收口轮先用 `~/.orca/bin/report-classify.sh` 按 body 的 `status:` 行分类（信封类型不作准，`question` 信封 + `status: done` 仍走 done → `route=close` 且禁止 reply），再用 `report-check.sh` 强制校验（非 done 退 1 拒绝收口）；`blocked`/`failed` 走升级，`question` 查/问人。

**实现纪律（Matt implement/tdd 精简版，必须抄进 worker prompt）**

worker 按以下内联纪律实现（worker 读不到 `refs/worker-contract.md`，prompt 必须抄入同样要点）：

1. **只实现票面既定内容**：先读票面 + `**测试 seam:**`，用一两句复述目标与范围；不重新讨论方案、不改验收标准、不越 `**模块:**`、不新增职责。
2. **测试只打公共 seam**：优先复用/扩展票面 seam 指向的现有测试入口或公共接口（CLI/HTTP/脚本行为）；不 mock 内部协作者、不测私有函数、不同义反复断言。
3. **先红后绿、一次一片**：每个新行为先写最小失败测试并确认失败原因正确，再做最小实现使其通过；不先批量写「想象中」的水平测试；重构不在红绿循环里做。
4. **测试不可行时**：写明原因（如真机/外部服务/厂商镜像不可用），用票面允许的最近似可执行验证（脚本/命令/探针/日志断言）代替；不造假测试、不删/弱化既有断言迁就错误实现。
5. **测试节奏沿用现有 worker-contract**：迭代只跑受影响测试；收尾跑一次全量（`tail -25`）；同一命令连跑 3 次仍失败 → 停手报 `blocked`。
6. **自查不等于评审**：结束前自查 diff 只含本票、无越界/新依赖/密钥；不调 `code-review`/不派子 agent——review 由 review-butler + review-gate 独立完成，QA 由 QA bot 独立做。

**测试 seam 与回报**：票面 `**测试 seam:**` 原文抄进 prompt（缺失时按 `**模块:**` 与项目测试命令预置 1–2 个公共 seam）；九行回报第 8 行为 `tdd:`（按 seam 的红→绿证据：测试入口 + 先失败点 + 修复后通过；跳过写原因与最接近验证；纯 `n/a` 票写 `n/a`），与 `design-delta:` 一起由 `report-check.sh` 硬校验。

**不要**使用 `/next-ticket` / `ticket-runner`，也不要执行 `ticket.sh next/claim/close`；票状态由我统一管理。
