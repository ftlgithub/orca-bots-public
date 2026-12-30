# 干净环境安装验收记录（P2.3）

| 项 | 值 |
|---|---|
| 版本 | 1.2 |
| 生效日期 | 2026-12-30 |
| 变更说明 | 1.2：标注 2026-12-24 为历史快照；补 2026-12-30 合并后 main 的 test-all 结果与 §3.2 分套表 |
| 适用范围 | P2.3 干净环境安装验收记录（沙箱模拟） |
| 维护者 | 工程负责人 |

> 验收日期：2026-12-24（**历史快照**）
>
> 验收对象：公开仓库 `main`（README Quickstart / `bootstrap.sh --demo` / `init-global.sh` / `sync-runtime.sh` / `runtime-health.sh` / `test-all.sh`）
>
> 结论：**沙箱模拟的干净 HOME 全流程通过**。真实 Orca UI、真实模型 provider、launchd 实际加载、Slack/飞书通知、GitHub/GitLab MR/PR 未在沙箱中复现，仍需按 §6 在真实干净账号或第二台 Mac 上补一次人工复核。
>
> **快照说明**：本文件 §1–§6 的安装体验与数字（24 套 / 2252 断言）是 **2026-12-24 旧快照**，保留作历史记录，不代表当前 `test-all` 结果。**当前结果（2026-12-30）**：在合入票 19 / 20 后的 main（基线 `b69cc8b`）重跑 `./scripts/tests/test-all.sh`，结果为 **30 套通过，0 套失败（断言 3121 通过，0 失败）**，分套明细见 §3.2「当前结果」表。

## 1. 环境与方法

### 1.1 宿主机环境

| 项 | 值 |
|---|---|
| 系统 | macOS 27.0（build 26A428），arm64 |
| git | 2.50.1（Apple Git-155） |
| Python | 3.9.6 |
| jq | 1.7.1 |
| bash | GNU bash 3.2.57 |

### 1.2 为什么用沙箱

P2.3 要求「干净 HOME 或另一台 Mac 按 README Quickstart 走一遍」。本次在同一台机器上无法新建真实干净 macOS 用户账号，也没有第二台 Mac，因此采用：

- **临时 `HOME`**（`mktemp -d` 下的 `home/`），不读写真实 `~/.orca`、真实 Bot、真实 automation；
- **临时 `PATH` 前缀**放置 `orca`、`gh`、`glab`、`launchctl`、`pgrep` 桩（stub）；
- **临时 `MODEL_CONFIG`**：复制 `scripts/model-config.env`，把作者示例 provider（`open-design/`、`opencode-go/`）替换为占位 provider（`acme-prod/`、`acme-alt/`）；
- **真实运行仓库脚本**：`preflight.sh`、`bootstrap.sh --demo`、`sync-runtime.sh --check`、`install-skills.sh --check`、`runtime-health.sh --check` 与 demo 项目里的 `ticket.sh` 均为仓库原文件，未打补丁。

沙箱 harness 是临时文件，**不提交进仓库**；复跑方法见 §7。

### 1.3 桩契约（stub 模拟了什么）

| 桩 | 行为 | 与真实环境的差异 |
|---|---|---|
| `orca status` | 输出 `runtimeState: ready` | 真实 Orca Desktop 需已安装并登录 |
| `orca bot list --json` | 返回 `{"ok":true,"result":{"bots":[...]}}` | 真实返回还含其它字段；不校验登录态 |
| `orca bot create --name <name> ...` | 记录 Bot 并创建 `~/.orca/bots/<name>`，直接返回成功 | 真实流程是 `--offer` 发「提议卡片」，**需 owner 在 Orca UI 逐个点 Create bot** |
| `orca automations list/create/edit --json` | 用 JSON 状态文件记录/更新 automation（id/name/precheck/model/rrule/prompt） | 真实 automation 由 Orca 调度并由 agent 执行 prompt |
| `gh auth status` / `glab auth status` | 直接退出 0 | 不校验真实 token / scopes |
| `launchctl` | 只记录调用，不加载 launchd | 真实 zombie-reap plist 未加载 |
| `pgrep` | 恒返回 0（假装 stall-watch 已在跑） | 真实安装会拉起 stall-watch 常驻进程 |
| `MODEL_CONFIG` | 换成本地占位 provider id | 占位 id 不对应真实可用模型 |
| `BOOTSTRAP_POLL_INTERVAL=0` | 等待 Bot 创建时不做真实轮询等待 | 真实 Orca UI 确认可能耗时数十秒到数分钟 |

## 2. 验收表

| # | 验收项 | 结果 | 证据 |
|---|---|---|---|
| 1 | `preflight` 全 pass | ✅ 通过 | 安装前 `PASS 15，WARN 9，FAIL 0`（9 个 WARN 为安装前预期）；安装后 `PASS 19，WARN 0，FAIL 0`，rc=0 |
| 2 | 8 个 Bot 建好 | ✅ 通过 | `orca bot list --json` 记录 8 个 Bot；`~/.orca/bots/<name>/SOUL.md` 8 份齐全 |
| 3 | `sync-runtime.sh --check` 退出 0 | ✅ 通过 | rc=0；`更新 0，一致 164，缺失 0，不一致 0` |
| 4 | 全局 automation 创建成功 | ✅ 通过 | 4 条全局 automation 全部创建；`stall.conf` 写入 `automation=auto-3`（桩分配的 id）；`local.orca.zombie-reap.plist` 已写 |
| 5 | demo 票闭环通过 | ✅ 通过 | 01 走完 `next → claim → in-review → review-approved → ready-to-merge → 勾选验收 → close`，状态 `done`；`next` 前进到 02；`claim 2` 后 02 为 `in-progress`；未勾选验收框直接 `close` 被拒绝 |
| 6 | `test-all.sh` 全绿 | ✅ 通过 | 旧快照（2026-12-24）：`24 套通过，0 套失败（断言 2252 通过，0 失败）`；当前（2026-12-30，合并后 main）：`30 套通过，0 套失败（断言 3121 通过，0 失败）`；可选插件检出未提供时对应项按设计 SKIP |
| 7 | `runtime-health.sh --check` ok | ✅ 通过 | rc=0；`models-check: result=ok drift=0 ok=5 unverifiable=8` |
| 8 | 额外：方法技能 / 工具 / 项目登记 | ✅ 通过 | `~/.agents/skills` 3 个技能（grilling / to-spec / to-tickets）；`~/.orca/bin` 23 个工具；`~/.orca/ticket-watch/demo.conf` 与 `~/.orca/bot-projects.md` 的 `| demo |` 行均就绪 |

## 3. 逐步结果

沙箱步骤按 README Quickstart 顺序执行，日志中的 `$SANDBOX` 为临时目录。

| 步骤 | 命令（在仓库根目录） | rc | 耗时 | 关键输出 |
|---|---|---|---|---|
| 1. 安装前体检 | `./scripts/preflight.sh` | 0 | 1s | `PASS 15，WARN 9，FAIL 0`；WARN 集中在方法技能、运行时、Bot、注册表、目录未就绪（安装前预期） |
| 2. 一键安装 + demo | `./scripts/bootstrap.sh --demo "$SANDBOX/home/orca-demo"` | 0 | 5s | 6 步全部完成；8 Bot、4 全局 automation、5 个 demo automation、技能、plist、`stall.conf`、`demo.conf`、注册表均就绪；输出 `引导完成` |
| 3. 安装后体检 | `./scripts/preflight.sh` | 0 | 0s | `PASS 19，WARN 0，FAIL 0`，`全部通过。` |
| 4. 运行时一致性 | `./scripts/sync-runtime.sh --check` | 0 | 0s | `汇总：更新 0，一致 164，缺失 0，不一致 0` |
| 5. 模型健康检查 | `./scripts/runtime-health.sh --check` | 0 | 0s | `models-check: result=ok drift=0 ok=5 unverifiable=8`（5 条 demo automation 模型 `OK`；7 个 Bot + 未启用的夜间回归为 `UNVERIFIABLE`，属已知限制） |
| 6. demo 票闭环 | 在 `~/orca-demo` 根目录按 README 执行 `ticket.sh` 命令 | 0 | 2s | `ticket: 01` → `closed 01-demo-ticket.md` → `skip 01: status done` → `ticket: 02` → `claimed 02-demo-ticket.md` |
| 7. 全量自测 | `./scripts/tests/test-all.sh` | 0 | 约 5–6 分钟 | 旧快照（2026-12-24）：`24 套通过，0 套失败（断言 2252 通过，0 失败）`；当前（2026-12-30）：`30 套通过，0 套失败（断言 3121 通过，0 失败）` |

### 3.1 `bootstrap.sh --demo` 产物清点

| 对象 | 数量 / 内容 |
|---|---|
| Bot | 8 个：`spec-butler`、`dev-butler`、`review-butler`、`qa-butler`、`merge-butler`、`architect-butler`、`chief-butler`、`design-butler`；每个都有 `SOUL.md` |
| 全局 automation | 4 条：`项目统筹 · 每日计划与摘要`、`chief 停滞观察 · 每2小时`、`停滞告警 · chief`、`watcher 守护 · ticket-watch/stall-watch 自动补起` |
| demo automation | 5 条：`Frontier 扫描 · demo`、`待评审扫描 · demo`、`待验收扫描 · demo`、`待合并扫描 · demo`、`退回票分诊 · demo` |
| 模型来源 | 均来自临时 `MODEL_CONFIG` 的占位 provider（`acme-prod/`、`acme-alt/`），不是硬编码 |
| 运行时工具 | `~/.orca/bin` 23 个文件 |
| 方法技能 | `~/.agents/skills` 下 3 个：`grilling`、`to-spec`、`to-tickets` |
| 值守配置 | `~/.orca/ticket-watch/stall.conf`（`automation=auto-3`）、`~/.orca/ticket-watch/demo.conf` |
| launchd plist | `~/Library/LaunchAgents/local.orca.zombie-reap.plist` |
| 项目注册表 | `~/.orca/bot-projects.md` 含 `| demo | <沙箱路径>/orca-demo | <realpath> | main |` |

### 3.2 全量自测分套结果

#### 当前结果（2026-12-30，合并后 main 基线 `b69cc8b`）

复跑命令：`./scripts/tests/test-all.sh`（可选插件检出未提供时 `acme-plugin/scripts/test.sh` 按设计 SKIP）。

| 套件 | 结果 |
|---|---|
| `test-acceptance-siblings.sh` | 69 通过，0 失败 |
| `test-bootstrap.sh` | 102 通过，0 失败 |
| `test-bot-write-paths.sh` | 119 通过，0 失败 |
| `test-chief-precheck.sh` | 12 通过，0 失败 |
| `test-demo-project.sh` | 67 通过，0 失败 |
| `test-dev-precheck.sh` | 196 通过，0 失败 |
| `test-dispatch-once.sh` | 133 通过，0 失败 |
| `test-effective.sh` | 96 通过，0 失败 |
| `test-gate-a.sh` | 20 通过，0 失败 |
| `test-init-global.sh` | 74 通过，0 失败 |
| `test-init-project.sh` | 103 通过，0 失败 |
| `test-isolation-verdict.sh` | 40 通过，0 失败 |
| `test-merge-once.sh` | 104 通过，0 失败 |
| `test-merge-verify.sh` | 42 通过，0 失败 |
| `test-notify.sh` | 83 通过，0 失败 |
| `test-pipeline-launcher.sh` | 115 通过，0 失败 |
| `test-predicates.sh` | 127 通过，0 失败 |
| `test-qa-tier.sh` | 133 通过，0 失败 |
| `test-report-check.sh` | 43 通过，0 失败 |
| `test-review-tier.sh` | 221 通过，0 失败 |
| `test-runtime-ops.sh` | 120 通过，0 失败 |
| `test-scan-claim.sh` | 428 通过，0 失败 |
| `test-scan-compare.sh` | 57 通过，0 失败 |
| `test-scripts-index.sh` | 86 通过，0 失败 |
| `test-stall-notify.sh` | 27 通过，0 失败 |
| `test-stall-watch.sh` | 196 通过，0 失败 |
| `test-ticket-watch.sh` | 88 通过，0 失败 |
| `test-ticket.sh` | 175 通过，0 失败 |
| `test-var-braces.sh` | 1 通过，0 失败 |
| `test-acceptance.sh` | 44 通过，0 失败 |
| 汇总 | **30 套通过，0 套失败；断言 3121 通过，0 失败** |

#### 旧快照（2026-12-24，仅作历史记录）

| 套件 | 结果 |
|---|---|
| `test-bootstrap.sh` | 102 通过，0 失败 |
| `test-bot-write-paths.sh` | 119 通过，0 失败 |
| `test-chief-precheck.sh` | 12 通过，0 失败 |
| `test-demo-project.sh` | 67 通过，0 失败 |
| `test-dev-precheck.sh` | 126 通过，0 失败 |
| `test-dispatch-once.sh` | 90 通过，0 失败 |
| `test-effective.sh` | 96 通过，0 失败 |
| `test-gate-a.sh` | 20 通过，0 失败 |
| `test-init-global.sh` | 61 通过，0 失败 |
| `test-init-project.sh` | 96 通过，0 失败 |
| `test-merge-once.sh` | 104 通过，0 失败 |
| `test-notify.sh` | 83 通过，0 失败 |
| `test-pipeline-launcher.sh` | 115 通过，0 失败 |
| `test-qa-tier.sh` | 133 通过，0 失败 |
| `test-report-check.sh` | 43 通过，0 失败 |
| `test-runtime-ops.sh` | 120 通过，0 失败 |
| `test-scan-claim.sh` | 427 通过，0 失败 |
| `test-scripts-index.sh` | 79 通过，0 失败 |
| `test-stall-notify.sh` | 21 通过，0 失败 |
| `test-stall-watch.sh` | 36 通过，0 失败 |
| `test-ticket-watch.sh` | 88 通过，0 失败 |
| `test-ticket.sh` | 168 通过，0 失败 |
| `test-var-braces.sh` | 1 通过，0 失败 |
| `test-acceptance.sh` | 45 通过，0 失败 |
| 汇总 | **24 套通过，0 套失败；断言 2252 通过，0 失败** |

## 4. 本次发现并修复的问题

| 问题 | 修复 |
|---|---|
| README / `docs/sharing.md` 的 clone 示例曾写入作者公开账号 | 改为 `<仓库地址>` / `https://github.com/<your-org>/orca-bots-public.git` 占位；复扫敏感词 0 命中 |
| README 的 demo 命令原从 `orca-bots-public` 根目录调用 `.scratch/...`，不成立 | 改为 `cd ~/orca-demo` 后在 demo 仓库根执行；并在 `close` 后显式 `git add -A && git commit && git push origin main`（local 后端的 `claim`/`close` 只改工作区，不自动提交） |
| 新增 `create-demo-project.sh` / `test-demo-project.sh` 后 `test-scripts-index.sh` 失败 | 已登记进 `scripts/README.md` 并清理重复行；该套 79 通过，0 失败 |
| 安装前预检出现 9 个 WARN | 不是失败：均为安装前预期；安装后复检 `WARN 0，FAIL 0` |

除以上文档/索引问题外，**未发现需要修改安装脚本逻辑的卡点**。

## 5. 沙箱未覆盖的真实环境项（必须在真实机器复核）

- [ ] 真实 Orca Desktop 登录态与 `orca status`（`runtimeState: ready`）。
- [ ] 8 个 Bot 的 `orca bot create --offer` 提议卡片在 Orca UI 中逐个确认，以及 `bootstrap.sh` 的等待/超时提示。
- [ ] 真实模型 provider / model id 可用（`scripts/model-config.env` 必须替换作者示例；Orca 无模型 fallback 链）。
- [ ] `launchctl` 实际加载 `local.orca.zombie-reap.plist`。
- [ ] `stall-watch` 真实常驻进程启动、`stall.log` 启动行、`stall.conf` 中 automation UUID 与 live automation 一致。
- [ ] `ticket-watch` 真实扫描与 Bot session 往返（沙箱只验证了配置生成与票据状态机）。
- [ ] Slack / 飞书通知通道（可选）与真实凭据。
- [ ] GitHub / GitLab 真实登录、项目权限、分支保护与 MR 流程（demo 不创建 MR）。
- [ ] 第二台 Mac 或真实干净用户账号上的运行结果；若多台机器同时接同一项目仓库，确认只在一台启用 automation（见 `docs/sharing.md`）。

## 6. 真实干净账号 / 第二台 Mac 复核 checklist

按顺序执行，并把差异补充到本文件：

1. 在目标机器上安装并登录 Orca Desktop，终端能执行 `orca status` 且显示 `runtimeState: ready`。
2. `git clone <仓库地址> orca-bots-public && cd orca-bots-public`。
3. 准备 `git`、`python3`、`jq`；按后端登录 `gh` 或 `glab`。
4. 编辑 `scripts/model-config.env`，把 provider/model id 换成自己账号下真实可用的一组。
5. 跑 `./scripts/preflight.sh`，确认没有 FAIL；首次安装前的 WARN 可继续。
6. 跑 `./scripts/bootstrap.sh --demo ~/orca-demo`；在 Orca UI 逐个确认 8 个 Bot 的 Create bot 卡片，等待脚本完成。
7. 在 Orca UI / CLI 核对：8 个 Bot、4 条全局 automation、5 条 demo automation；`stall.conf` 的 UUID 指向真实 automation。
8. 检查 `launchctl list | grep local.orca.zombie-reap`；确认 `stall-watch` 进程与 `~/.orca/ticket-watch/stall.log` 启动行。
9. 在 `~/orca-demo` 按 README 跑 demo 票闭环（`next → claim 1 → … → close 1 → 提交推送 → next`），确认 01 为 `done`、`next` 轮到 02。
10. 跑 `./scripts/sync-runtime.sh --check`（rc=0）、`./scripts/runtime-health.sh --check`（`result=ok`）。
11. 跑 `./scripts/tests/test-all.sh`（全绿）。
12. 再跑 `./scripts/preflight.sh`，应为 `FAIL 0`（理想状态 `WARN 0`）。
13. 记录：机器/账号是否干净、Orca 版本、实际耗时、遇到的卡点与修复、与沙箱结果的差异。

## 7. 之后每次发版如何复跑

- **最快的真实/沙箱复跑**：把仓库 clone 到临时目录，设置临时 `HOME` 与桩 `orca`（契约见 §1.3），依次执行 §3 表格中的 7 个步骤；确认 §2 验收表各项通过且 `test-all.sh` 汇总 0 失败。
- **至少每轮公开发布 / 分享前**：在真实干净 macOS 账号或第二台 Mac 上按 §6 走一遍，更新本文件的日期、环境、结果与遗留边界。
- 若新增了脚本或测试：先登记 `scripts/README.md`，再跑 `test-scripts-index.sh` 与全量 `test-all.sh`。
- 若修改了 README / docs / 脚本：复跑脱敏扫描，确认无个人路径、个人账号、内部项目名或 token。
