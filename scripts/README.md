# scripts/ 目录说明

| 项 | 值 |
|---|---|
| 版本 | 1.3 |
| 生效日期 | 2027-01-01 |
| 适用范围 | `scripts/` 脚本用途与 `scripts/tests/` 布局索引 |
| 维护者 | 工程负责人 |

## 总览

`scripts/` 平铺的是**运行时 / 工具脚本**（`sync-runtime.sh` 逐文件 `cp` 到 `~/.orca/bin`，`RUNTIME_TOOLS` 与 `test-acceptance.sh` §4 均按 flat basename 管理）；**测试脚本集中在 `scripts/tests/`**，不部署到 `~/.orca/bin`。

```
scripts/
├── README.md                 本文件：逐脚本用途 + 结构图
├── sync-runtime.sh            部署：SOUL/phases/refs/shared + RUNTIME_TOOLS → ~/.orca/bin
├── init-project.sh            新项目一键初始化（登记 / 5 条 automation / watcher；--sync 刷新已有项目）
├── sync-project.sh            按 slug 刷新已登记项目（init-project.sh --sync 的入口包装）
├── register-project.sh        项目注册表与 ticket.sh/predicates.sh 安装
├── ticket.sh**                票状态机单写者（分发到各项目 scripts/ticket.sh）
├── scan-claim*.sh / .py       认领锁家族：入口 + lock/effective/claim 模块 + json helper
├── effective.sh / pipeline    生效图读取器与 launcher    ┐ effective / pipeline
├── predicates.sh              共享 predicate 单一源      │ state / lock / report
├── model-config.env           模型配置单一源             │
├── qa-tier.sh / review-tier.sh / review-gate.sh / report-classify.sh / ticket-brief.sh / notify.sh
├── ticket-watch.sh / dev-precheck.sh / chief-precheck.sh  触发与 precheck
├── post-merge-followup.sh     合并后回流评估器与通知单点（evaluate/notify/retry-pending）
├── stall-watch.sh / stall-notify.sh / shadow-watch.sh / gate-a-shadow.sh / zombie-reap.sh
├── runtime-health.sh / runtime-rollback.sh
├── check-bot-icons.sh / scan-compare.sh
├── install-skills.sh         安装仓库自带方法技能到 ~/.agents/skills
├── test-all.sh               兼容薄入口（exec scripts/tests/test-all.sh）
└── tests/                    所有测试（test-*.sh、test_isolation_lib.sh、test-all.sh、test-scripts-index.sh）
```

运行时部署只由 `scripts/sync-runtime.sh` 的 `RUNTIME_TOOLS` 驱动（当前 26 项，见下表“部署”列）。`init-project.sh`、`sync-project.sh`、`register-project.sh`、`sync-runtime.sh`、`check-bot-icons.sh`、`scan-compare.sh`、`gate-a-shadow.sh`、`ticket.sh` 与整个 `scripts/tests/` **不**部署到 `~/.orca/bin`；`ticket.sh`/`predicates.sh` 由 `register-project.sh`/`init-project.sh`/`sync-project.sh` 复制到项目 `scripts/`（四仓副本由 `test-acceptance.sh` 校验 sha256 一致）。

## 逐脚本一览表

### `scripts/` 根（运行时 / 工具脚本）

| 文件 | 是什么（一句话用途） | 谁调用 / 触发 | 部署到 `~/.orca/bin` | 备注 / 组 |
|---|---|---|---|---|
| `scripts/scan-claim.sh` | 扫描认领锁入口：`claim/claim-stale/round/renew/release/status/identify`（round 快照 + 身份/回收） | 每项目五个 precheck、`ticket-watch.sh`、`dev-precheck.sh`、Bot 收口命令、`ticket-brief.sh` | 是 | 锁权威（sibling：lock/effective/claim/`scan-claim-json.py`/`predicates.sh`） |
| `scripts/scan-claim-lock.sh` | 锁与身份模块（source）：归属/续期/查活/自动身份/回收/`acquire_lock` | `scan-claim.sh` source | 是 | 锁家族；无独立执行 |
| `scripts/scan-claim-effective.sh` | effective 读取 / 通知 / 日志模块（source）：`resolve_effective`/`node_state`/`drop_marker`/`alert_read_failure` 等 | `scan-claim.sh` source | 是 | 锁家族 + effective/notify |
| `scripts/scan-claim-claim.sh` | claim 编排与子命令模块（source）：`write_round_snapshot`/`claim_and_announce`/`cmd_*` | `scan-claim.sh` source | 是 | 锁家族；子命令实现 |
| `scripts/scan-claim-json.py` | `scan-claim` 的 Python helper：`snapshot_value`/`node_state`/日志/snapshot 写入/heartbeat | `scan-claim.sh` 与锁模块调用 | 是 | 锁家族；读 `predicates.sh` 硬编码表 |
| `scripts/predicates.sh` | 共享 predicate 单一源：状态转移表、端口→目标、硬编码 scan/write 表、`dev_wip`/并发语义（override `dev_wip` / `global_dev_wip` 解析、有效上限三元组、按项目桶计数、worker-list 降级近似；指令语法权威在 `chief-butler/refs/plan-contract.md`） | 被 `ticket.sh` / `scan-claim-json.py` / `scan-claim.sh` / `dev-precheck.sh` / `plan-gate.sh` source/引用 | 是 | 状态机 / 锁 / dev 并发共用单一源 |
| `scripts/effective.sh` | runtime-effective 读取器：有配置读 effective、无配置走硬编码；探测三态 fail-closed | `scan-claim-effective.sh`、`ticket.sh`、health/rollback、`pipeline` | 是 | effective |
| `scripts/pipeline` | runtime-effective launcher：定位 `acme-plugin` 检出并 exec 其 CLI | `effective.sh`、Bot/文档命令、人工 | 是 | effective |
| `scripts/dev-precheck.sh` | Dev Frontier 扫描 precheck：本项目桶满员（有效上限 override > plan > 默认 2，全局上限只认 override）/DAG 门禁 + `claim`/`claim-stale` | Dev automation precheck、`ticket-watch.sh`（dev 闸门） | 是 | 触发 / precheck |
| `scripts/chief-precheck.sh` | chief-butler precheck：输入变化/plan 缺失过期才唤醒 | chief automation precheck | 是 | 触发 / precheck |
| `scripts/ticket-watch.sh` | 事件驱动加速器：监听 `.scratch` 状态变化触发 automation；pending/defer/pending-gate ALERT；票变 `done` 时调 `post-merge-followup.sh` 回流兜底（`notify --trigger watch`）+ 每轮 `retry-pending`，并用 `ticket.sh next --local` 做解阻塞候选扫描（`TICKET_WATCH_DONE_UNBLOCK=0` 关闭） | launchd / zshrc gateway / `init-project.sh` | 是 | 触发；改后需重启常驻 watcher |
| `scripts/ticket-brief.sh` | review/qa 机械取证（票面/MR/checks/threads/可选复测）+ 首动作自动写锁身份 | review/qa phases | 是 | review / QA |
| `scripts/review-gate.sh` | review 置 `review-approved` 前的未 resolve thread 预闸（GitHub/GitLab）；本地 demo（MR n/a/local + origin 本机路径）严格判定输出 `result=ok reason=local-no-mr` | `ticket.sh status --node review --port pass`、review 预检 | 是 | review |
| `scripts/report-classify.sh` | worker 回报分类（按 body `status:`：done/question/blocked/failed/unknown） | `report-check.sh`、monitor | 是 | dev / report |
| `scripts/qa-tier.sh` | QA 分档建议（`suggest` T0/T1/full）与预算计时器（`budget`，超时升档） | QA intake/execute phases、QA automation prompt | 是 | QA |
| `scripts/review-tier.sh` | review 风险定级（`classify`，别名 `suggest`）：票面 + diff 统计 → `R0/R1/R2` 与命中理由；R1 30 行 / 3 个代码文件（文档/fixture/票面不计文件数）；只读，任何不确定一律 R2 | review-butler INTAKE、人工 | 是 | review |
| `scripts/post-merge-followup.sh` | 合并后回流评估器与通知单点：判据 A/B/C 只读评估（`evaluate`）、去重账本 + handoff 发送（`notify`）、pending 退避重试（`retry-pending`）；只通知不执行、不改票/不改 item | merge-butler、ticket-watch、人工排障 | 是 | 回流 / 通知单点；账本 `~/.orca/runtime/<项目>/post-merge-followup.tsv` |
| `scripts/notify.sh` | 通知标记与只读闸门（manual/failure pending、list/gate/clear/drop） | log/precheck、`scan-claim.sh`、Bot 通知 run prompt | 是 | notify / 通知闸门 |
| `scripts/model-config.env` | 模型配置单一源（worker 的 `WORKER_AGENT`/`WORKER_MODEL`、bot/automation 期望模型） | `dispatch-once.sh`、`init-project.sh`、`runtime-health.sh --check` | 是 | 配置单一源 |
| `scripts/stall-watch.sh` | 停滞巡检只读 watchdog：分状态阈值（600/600/900/600/900，`stall.conf`/env 覆盖）+ 票级 900s 冷却（唯一主人，账本 `stall-cooldown.tsv`）+ `STALL`/`DEFER`/`PAUSED`/`RECOVERED` 状态机 + 单实例守卫（残锁原子接管 / pid 不可读按占锁 rc=2 退出 / 仅无主锁不可建才 fail-open WARN）+ 卫生（idle 钳制、`anomalous_idle` 每票每 episode 限频落 `stall-anomalies.tsv`、注册表校验、自身错误落 `stall.log`）；由 `init-global.sh` 拉起，全局 `watcher 守护` automation 每 3 分钟补起 | launchd/nohup、人工 `--once`；调 `STALL_NOTIFY_CMD` | 是 | stall |
| `scripts/stall-notify.sh` | 停滞告警通知出口：只有全局 `min_interval` 限频；触发前检查 automation enabled（`orca automations show`：disabled 记 `NOTIFY skipped` exit 0 不 run/不写 last，show 失败或不可解析记 `NOTIFY skip` exit 1 不 run），enabled=true 才调 `orca automations run <id>` 并记日志/last；按票冷却与阈值键归 `stall-watch.sh`（本脚本静默忽略） | `stall-watch.sh`（`STALL_NOTIFY_CMD`） | 是 | stall |
| `scripts/shadow-watch.sh` | S3 灰度 shadow 采样器：跑门禁 A 追加 `shadow.jsonl` | hourly precheck / 人工 | 是 | shadow / effective |
| `scripts/gate-a-shadow.sh` | S3 门禁 A shadow 对比：ref 基线 vs 线上 automation/transfer/write，写 switch-log | `shadow-watch.sh`、人工 | 否 | shadow / effective |
| `scripts/runtime-health.sh` | 每日运行时健康检查 + `--check` 模型单一源比对 | automation / 人工 | 是 | ops |
| `scripts/runtime-rollback.sh` | 配置回滚：revert 选定 `pipeline.yaml` 提交、push、写 switch-log | 人工触发 | 是 | ops |
| `scripts/share-bots.py` | 原地刷新已有 Orca Bot 分享链接（`list`/`check`/`refresh`，URL 不变；读取 `~/.orca/bot-share.local.json` 的 per-bot 选择） | 人工（重新导出 Bot 时） | 是 | ops |
| `scripts/zombie-reap.sh` | 清理「turn 已结束仍续租」的僵尸 session（连续两次命中才 TERM） | launchd（`local.orca.zombie-reap`，每 600s） | 是 | ops |
| `scripts/sync-runtime.sh` | 同步 SOUL/phases/refs/scripts/shared 到 `~/.orca/bots`，按 `RUNTIME_TOOLS` 装 `~/.orca/bin` | 人工、`test-runtime-ops.sh` | 否 | 部署 / setup |
| `scripts/preflight.sh` | 安装前体检：orca/工具/登录/模型配置/技能/运行时，逐项 PASS/WARN/FAIL 与修复命令 | 人工、`bootstrap.sh` | 否 | 部署 / setup |
| `scripts/bootstrap.sh` | 一键引导安装（幂等）：preflight → 8 Bot `orca bot create --offer` 引导/等待 → sync-runtime → install-skills → init-global → 收尾自检；`--dry-run`/`--skip-*`/`--no-wait`/`--wait`/`--demo <dir>`/`--with-tests` | 人工（README Quickstart） | 否 | 部署 / setup |
| `scripts/init-global.sh` | 全局（一次性，幂等）初始化：chief 4 条全局 automation（每日计划/摘要、每 2 小时停滞观察、停滞告警、watcher 守护）+ `stall.conf`（写 UUID 保留 min_interval）+ portfolio 目录 + zombie-reap plist + 拉起 stall-watch；watcher 守护跳过 `autostart=0`；`--dry-run`/`--sync`/`--no-start`/`--shadow <slug>` | 人工、`bootstrap.sh` | 否 | 部署 / setup |
| `scripts/create-demo-project.sh` | 生成最小本地 demo 项目（git 仓库 + 两张示例票 + handoff/ticket.sh/predicates.sh；无需 GitLab/GitHub） | 人工、`bootstrap.sh --demo` | 否 | 部署 / setup |
| `scripts/init-project.sh` | 新项目一键初始化：handoff/.scratch → 登记（含 Orca repo add）→ 5 条 automation → ticket-watch 配置/常驻（none/no-start 写 `autostart=0`）；`--sync` 刷新已有项目（覆盖项目脚本、更新 automation、重启 watcher，保留 `autostart=0`） | 人工、`sync-project.sh` | 否 | 部署 / setup |
| `scripts/sync-project.sh` | 按 slug 查注册表并调用 `init-project.sh <slug> <path> --sync`，刷新已登记项目 | 人工、Bot 运行时 skill `bot-runtime-ops` | 否 | 部署 / setup |
| `scripts/register-project.sh` | 项目注册表 `~/.orca/bot-projects.md` 增删查校验；装 `ticket.sh`/`predicates.sh`；`add` 成功后登记 Orca repo（`orca repo add --path`） | 人工、`init-project.sh` | 否 | 部署 / setup |
| `scripts/check-bot-icons.sh` | 校验 `assets/bots/` Bot 图标命名/格式/方形/尺寸 | 人工 / 资产维护 | 否 | 工具 |
| `scripts/install-skills.sh` | 把仓库 `shared/skills/` 的 `grilling`/`to-spec`/`to-tickets` 安装到 `~/.agents/skills/`（`--check`/`--dry-run`/`--force`） | 人工、`bootstrap.sh`、升级后 | 否 | 部署 / setup |
| `scripts/scan-compare.sh` | 双源比对 grep(.scratch) vs board CLI 的票状态；切扫描前评估。`--board-cli`/`BOARD_CLI` 优先；否则按插件 slug（`--plugin-slug` / `BOARD_PLUGIN_SLUG`，默认 `acme-plugin`）查 `REGISTRY`（`--registry` / `BOARD_REGISTRY`，默认 `~/.orca/bot-projects.md`）定位 `<plugin-repo>/cli/board.ts` | 人工 / shadow 评估 | 否 | 工具 / effective |
| `scripts/ticket.sh` | 票操作单写者：选票/claim/status（端口+round）/comment/release/close，local/GitHub | Bot 会话、`merge-once.sh`、项目内副本 | 否（分发到项目 `scripts/ticket.sh`） | 状态机；需同目录 `predicates.sh` |
| `scripts/test-all.sh` | 兼容薄入口：`exec scripts/tests/test-all.sh`（不保留第二套实现） | 人工 / CI | 否 | tests（兼容入口，≤6 行） |

### `scripts/tests/`（测试脚本，均不部署）

| 文件 | 是什么（一句话用途） | 谁调用 / 触发 | 部署到 `~/.orca/bin` | 备注 / 组 |
|---|---|---|---|---|
| `scripts/tests/test-all.sh` | 全量测试入口：串行跑 `scripts/tests/test-*.sh` 与 `acme-plugin/scripts/test.sh`，汇总断言 | 人工 / CI；根 `scripts/test-all.sh` 转发至此 | 否 | 测试入口 |
| `scripts/tests/test_isolation_lib.sh` | 测试隔离辅助：生产 `~/.orca` 关键 state 快照 + 三层 verdict（0 一致 / 3 仅 watcher live 写面变动 / 1 真泄漏；被多个测试 source） | 测试脚本 source | 否 | 辅助库（非套件；名字不含 `test-` 前缀） |
| `scripts/tests/test-isolation-verdict.sh` | `test_isolation_lib.sh` 三层 verdict 自检：live 写面清单、changed_paths 格式/排序、marker 命中、三态判定与只读性（临时 HOME 夹具） | `test-all.sh` / 人工 | 否 | 测试隔离 |
| `scripts/tests/test-acceptance.sh` | runtime-effective 全链路验收：结构断言/四份副本 sha256（兄弟仓未检出按公开可选跳过）/文档命令/acme-plugin 全量 | `test-all.sh` / 人工 | 否 | 验收 |
| `scripts/tests/test-acceptance-siblings.sh` | `test-acceptance.sh` §5 夹具自检：兄弟仓解析（主检出/linked/detached worktree）与未检出/副本缺失/漂移/一致四状态输出与退出码（临时仓库/兄弟仓/HOME） | `test-all.sh` / 人工 | 否 | 验收 |
| `scripts/tests/test-scripts-index.sh` | 本 README 与 `scripts/`、`scripts/tests/` 索引防漂移：每个脚本在表里、表里路径都存在、无旧路径活引用 | `test-all.sh` / 人工 | 否 | 目录防漂移（item 96） |
| `scripts/tests/test-scan-claim.sh` | `scan-claim.sh` 自检：effective 接线、禁用/manual、round/续期/身份/回收/并发/裸 release 护栏等 | `test-all.sh` / 人工 | 否 | 锁权威 |
| `scripts/tests/test-scan-compare.sh` | `scan-compare.sh` 自检（临时项目仓 + 临时注册表 + 桩 `node`）：显式 CLI / `BOARD_CLI`、默认 slug 自动定位、`--plugin-slug` / `BOARD_PLUGIN_SLUG`、`--registry` / `BOARD_REGISTRY` 双生效、缺 CLI/缺 `board.ts` → exit 2、双源比对 rc 0/1、`--json`、脏工作树警告 | `test-all.sh` / 人工 | 否 | 工具 / effective |
| `scripts/tests/test-ticket-watch.sh` | `ticket-watch.sh` 自检：路由/去重/抢锁/失败释放/env 清洗/pending-gate ALERT/常驻/done 回流兜底与 `retry-pending`/解阻塞候选扫描与 `TICKET_WATCH_DONE_UNBLOCK`/失败隔离/结构断言 | `test-all.sh` / 人工 | 否 | 触发 |
| `scripts/tests/test-ticket.sh` | `ticket.sh` 自检：端口化 status + round 快照 + 旧形式回归 + predicate parity | `test-all.sh` / 人工 | 否 | 状态机 |
| `scripts/tests/test-post-merge-followup.sh` | `post-merge-followup.sh` 自检：判据 A/B/C、RUNTIME_TOOLS 单一来源、handoff 发送契约、去重账本与 pending 状态机、并发单飞、`retry-pending` | `test-all.sh` / 人工 | 否 | 回流 |
| `scripts/tests/test-predicates.sh` | `predicates.sh` 自检：override `dev_wip` 解析 / 有效上限三元组（cap·source·pause）/ 全局上限默认不封顶 / 活跃 worker 分桶 / worker-list 降级与 in-progress 近似；既有函数语义回归 | `test-all.sh` / 人工 | 否 | 共享 predicate（dev 并发） |
| `scripts/tests/test-bot-write-paths.sh` | 四个 Bot 端口写路径冒烟 + 阶段文件静态断言 | `test-all.sh` / 人工 | 否 | 状态机 / 写路径 |
| `scripts/tests/test-dev-precheck.sh` | `dev-precheck.sh` 自检：DAG 门禁/本项目桶满员/override 上限优先/plan 回落四态/plan `0` 软满员/全局未设·设·0/unknown 与坏快照降级/claim-stale 兜底 | `test-all.sh` / 人工 | 否 | precheck |
| `scripts/tests/test-chief-precheck.sh` | `chief-precheck.sh` 自检：plan 过期/指纹去重/输入变化/--force | `test-all.sh` / 人工 | 否 | precheck |
| `scripts/tests/test-dispatch-once.sh` | `dev-butler/scripts/dispatch-once.sh` 自检：dry-run/派工/幂等/模型单一源/plan-gate 前置（block 不建 run·task·worktree·worker，全局数不再二次比较） | `test-all.sh` / 人工 | 否 | dev |
| `scripts/tests/test-merge-once.sh` | `merge-butler/scripts/merge-once.sh` 自检：manual 守卫/跨仓/dry-run/关闭流程 | `test-all.sh` / 人工 | 否 | merge |
| `scripts/tests/test-merge-verify.sh` | `merge-butler/scripts/merge-verify.sh` 自检：兄弟仓 env 透传（主检出探测/注入/已设不覆盖/探测不到不注入/linked worktree/显式映射） | `test-all.sh` / 人工 | 否 | merge |
| `scripts/tests/test-effective.sh` | `effective.sh` 自检：探测三态/fetch/失败口径/去抖/锁 | `test-all.sh` / 人工 | 否 | effective |
| `scripts/tests/test-pipeline-launcher.sh` | `scripts/pipeline` 启动器自检：读图物化/缓存/锁/旧路径 | `test-all.sh` / 人工 | 否 | effective |
| `scripts/tests/test-gate-a.sh` | `gate-a-shadow.sh` 自检：ref 基线/漂移/switch-log/JSON/失败语义 | `test-all.sh` / 人工 | 否 | shadow |
| `scripts/tests/test-init-global.sh` | `init-global.sh` 自检：help/缺 chief-butler/dry-run/首次创建 4 条/幂等/`--sync`/stall.conf 保留 min_interval/plist/launchctl/stall-watch/`--shadow` | `test-all.sh` / 人工 | 否 | setup |
| `scripts/tests/test-bootstrap.sh` | `bootstrap.sh` 自检（临时 HOME + 桩）：help/参数校验/dry-run 无副作用/8 Bot 创建与等待/步骤顺序/失败传播/`--skip-*`/`--demo`/`--with-tests`/runtime-health drift | `test-all.sh` / 人工 | 否 | setup |
| `scripts/tests/test-demo-project.sh` | `create-demo-project.sh` 自检：生成物/git origin/本地票闭环/徽章/register-project 兼容/`~` 展开 | `test-all.sh` / 人工 | 否 | setup |
| `scripts/tests/test-init-project.sh` | `init-project.sh` 与 `sync-project.sh` 自检：登记/automation/`--sync` 刷新/ticket-watch/zshrc/plist 幂等 | `test-all.sh` / 人工 | 否 | setup |
| `scripts/tests/test-notify.sh` | `notify.sh` 自检：标记写入/去重/failure 优先/原子写/gate 只读/clear/drop | `test-all.sh` / 人工 | 否 | notify |
| `scripts/tests/test-report-check.sh` | `report-classify.sh` + `report-check.sh` 自检：字段/分类/route/prompt 静态断言 | `test-all.sh` / 人工 | 否 | dev / report |
| `scripts/tests/test-qa-tier.sh` | `qa-tier.sh` 自检：分档边界/测试文件排除/敏感面/票面 iid/视觉 CI/full/输入格式/budget 日志 | `test-all.sh` / 人工 | 否 | QA |
| `scripts/tests/test-review-tier.sh` | `review-tier.sh` 自检：R0/R1 边界（30 行 / 3 个代码文件，文档/fixture/票面不计文件数）/敏感面/交接返工与 risks/强制 R2/坏输入 fail-safe/三种输入格式/JSON | `test-all.sh` / 人工 | 否 | review |
| `scripts/tests/test-runtime-ops.sh` | runtime 运维自检：health/rollback/sync-runtime 清单/models-check/init watcher | `test-all.sh` / 人工 | 否 | ops |
| `scripts/tests/test-stall-watch.sh` | `stall-watch.sh` 自检：分状态阈值与 conf/env 优先级、票级冷却、STALL/DEFER/PAUSED/RECOVERED 状态机、升级兼容、只读、notify 一次/超时、隔离、单实例守卫（并发残锁接管/pid 不可读按占锁/无主锁不可建 fail-open/写锁失败清理）、`anomalous_idle` 每票每 episode 限频与重置、卫生（idle 钳制/注册表/错误落日志） | `test-all.sh` / 人工 | 否 | stall |
| `scripts/tests/test-stall-notify.sh` | `stall-notify.sh` 自检：全局 min_interval 限频、失败日志、缺配置、配置解析、阈值键忽略、enabled 检查（先 show 再 run / disabled skipped / show 失败 skip / 限频不调 show）、state 隔离 | `test-all.sh` / 人工 | 否 | stall |
| `scripts/tests/test-var-braces.sh` | 防回归 lint：`$var` 后紧贴非 ASCII 必须写 `${var}` | `test-all.sh` / 人工 | 否 | 全仓 lint |

> 说明：`scripts/tests/test-scripts-index.sh` 会校验上表覆盖 `scripts/` 根每个文件（除 `README.md`）、`scripts/tests/` 每个文件，并校验表中每个 `` `scripts/...` `` 路径真实存在；新增脚本必须同步本 README。

## 脚本结构 / 关系图

```
                 ┌──────────────────────── 触发 / 加速器 ────────────────────────┐
                 │ ticket-watch.sh（status 变化 → claim → orca automations run）    │
                 │   ├─ dev 路由 → dev-precheck.sh（worker/DAG/dev_wip 闸门）      │
                 │   └─ 其他 → scan-claim.sh claim（PREFIRE）                      │
                 └───────────────────────────────┬───────────────────────────────┘
                                                 ▼
 每项目五个 precheck ──────────────────────────► scan-claim.sh（锁权威）
   dev-precheck / 其他 precheck                     ├─ scan-claim-lock.sh     锁/身份/回收
                                                   ├─ scan-claim-effective.sh effective 读取/通知/日志
                                                   ├─ scan-claim-claim.sh     round 快照 + 子命令
                                                   ├─ scan-claim-json.py      JSON/heartbeat/snapshot
                                                   └─ predicates.sh           共享状态表
                                                         │ round.json
                                                         ▼
               ticket.sh（Status 单写者；local/GitHub；review pass 预闸） ◄── review-gate.sh
                    │
                    ├── ticket-brief.sh（review/qa 取证 + 首动作写锁身份）
                    ├── report-classify.sh / report-check.sh（worker 回报分类）
                    ├── notify.sh（manual/failure pending + gate）
                    └── qa-tier.sh（QA 分档/预算计时）

 effective / pipeline：effective.sh ──(有配置)──► scripts/pipeline ──► acme-plugin CLI
                         │ 无配置 → 硬编码/predicates.sh；写 effective.jsonl / lock snapshot
                         ├── shadow-watch.sh ──► gate-a-shadow.sh ──► switch-log.md
                         └── runtime-health.sh / runtime-rollback.sh

 停滞/运维：stall-watch.sh ──STALL_NOTIFY_CMD──► stall-notify.sh
            zombie-reap.sh（launchd）；check-bot-icons.sh / scan-compare.sh（工具）

 部署/初始化：sync-runtime.sh（RUNTIME_TOOLS → ~/.orca/bin + SOUL/phases/refs/shared）
              init-global.sh（全局 4 条 chief automation + stall.conf + zombie-reap plist + 拉起 stall-watch）
              init-project.sh（新项目）／sync-project.sh <slug>（--sync 刷新已有项目）
                └──► register-project.sh（~/.orca/bot-projects.md + 项目 scripts/ticket.sh/predicates.sh）
                                └─► 每项目 5 条流水线 automation + ticket-watch zshrc/launchd 配置

 测试：scripts/tests/test-all.sh ──► 串行跑 scripts/tests/test-*.sh + acme-plugin/scripts/test.sh
       scripts/test-all.sh 仅 exec 转发；test_isolation_lib.sh 提供生产 state 快照 + 三层 verdict 隔离断言。
```

深度阅读：
- [`docs/locks.md`](../docs/locks.md)（认领锁实现与运行方式）
- [`bot-model-plan.md`](../bot-model-plan.md) §10（模型单一源与现行矩阵）
- [`agent-runbook.md`](../agent-runbook.md) §5（每小时/每脚本的运行与排障细则）
- [`docs/design-skills-bridge.md`](../docs/design-skills-bridge.md)（设计技能桥接）

## 约定（防漂移）

1. **新增脚本**：运行时/工具放 `scripts/` 根；测试放 `scripts/tests/`，名字 `test-*.sh`（辅助库勿用 `test-` 前缀以免被 `test-all` glob 当套件）。
2. 部署脚本要同时加入 `scripts/sync-runtime.sh` 的 `RUNTIME_TOOLS`（flat basename）；不部署的工具在上表和 `scripts/README.md` 标明。
3. 运行时脚本单文件 ≤900 行（`test-acceptance.sh` §4 断言；`scan-claim.sh` 入口 ≤250 行）；超限按 `architecture-review` M1–M6 拆平铺 sibling。
4. 更新本 README 的逐脚本表；`scripts/tests/test-scripts-index.sh` 会断言覆盖与路径存在性，并检查活跃文档/脚本里不再有迁移前平铺测试路径（`.scratch/` 历史文档除外）。
5. 测试必须隔离生产 `~/.orca`：临时 `HOME`/state env；`scripts/tests/test_isolation_lib.sh` 提供 `prod_state_snapshot` + `prod_state_verdict`（三层：一致 / 仅常驻 watcher live 写面变动 / 真泄漏）供前后断言。
6. 全量入口：`bash scripts/tests/test-all.sh`（或兼容入口 `./scripts/test-all.sh`）。
