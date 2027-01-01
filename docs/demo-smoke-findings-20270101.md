# demo 项目 Bot 流水线冒烟：发现的问题与修复方案

| 项 | 值 |
|---|---|
| 日期 | 2027-01-01 |
| 环境 | macOS / Orca 桌面端（runtimeState=ready）；仓库 `orca-dev-bots` @ `29cc01a` |
| 触发 | `./scripts/create-demo-project.sh ~/orca-demo` + `./scripts/init-project.sh demo ~/orca-demo --watcher none`（5 条 demo automation 已建且 enabled；4 条全局 chief automation 已 enabled） |
| 范围 | 只记录问题与建议修法，**不含任何实现改动** |
| 结论 | 主链路通（派工→实现→review→qa 全自动通过），停在 merge；共 5 条问题：真实项目成立 2 条（P1-3、P2-2）、条件成立 1 条（P1-2）、demo 特有 2 条（P1-1、P2-1） |

## 0. 真实项目适用性总览

真实项目 = 有 GitHub/GitLab remote、dev-butler 会建真实 MR、merge-butler 走 GATE/TEST/MERGE 的项目。

| # | 问题 | 真实项目是否成立 | 说明 |
|---|---|---|---|
| P1-1 | merge 因无 MR 收不了口 | **不成立** | 真实项目 dev-butler 在 `phases/monitor.md` 收口时填好 `**MR:**` 链接，merge-butler 正常走 GATE/TEST/MERGE；仅本地 demo（`MR: n/a`）特有 |
| P1-2 | `--watcher none` 被 watcher 守护抵消 | **条件成立** | 与项目类型无关：只要显式 `--watcher none` / `--no-watcher` / `--no-start`，`watcher 守护` 每 3 分钟扫 `~/.orca/ticket-watch/*.conf` 就会把 watcher 拉起；真实项目默认 `auto` 本来就要拉起，不会踩。`~/Documents` 等走 zshrc 网关的项目同理 |
| P1-3 | init-project 不登记 Orca repo registry | **成立** | 只要项目没在 Orca 侧（UI 或 `orca repo add`）登记过（换机器/新 clone 后只跑了 `init-project.sh`），dev-butler 首轮 `worktree create` 仍会报 `No project matches`；若项目原本已在 Orca 加过则不会踩 |
| P2-1 | review/qa 绕过 MR 门禁 | **不成立** | 真实项目有 MR，`review-gate.sh` 正常查 discussion，`ticket.sh status --port pass` 预闸生效；仅 demo `MR: n/a` 才走临时 gate / 裸 `status`。真实项目这里更常见的是 `gh`/`glab` 未登录 → rc=3（不静默放行），属另一类情况 |
| P2-2 | QA 证据落在系统临时目录 | **成立（风险仍在）** | 与后端无关：qa-butler phases 要求「证据挂在 MR / 票上，或给可访问链接」，但没规定本地证据落盘目录，agent 默认写到 `/tmp` / `/private/var/folders/.../opencode/`。真实项目若 QA 把日志贴到 MR 影响小些，但原始文件路径仍指向临时目录，会被清 |

**结论**：5 条里 2 条不成立（P1-1、P2-1，都是本地 demo 无 MR 特有）、2 条仍成立（P1-3、P2-2）、1 条条件成立（P1-2，仅显式 `--watcher none`/`--no-start`）。真实项目优先级：**P1-3 → P2-2 → P1-2**。

## 1. 运行经过（实测）

票：`~/orca-demo/.scratch/demo/issues/01-demo-ticket.md`（02 被 01 阻塞）。

| 时间（+08） | 事件 | 证据 |
|---|---|---|
| 20:23 | demo 仓库生成、登记注册表、5 条 automation 建立（`Frontier/待评审/待验收/待合并/退回票分诊 · demo`） | `init-project.sh` 输出；`~/.orca/bot-projects.md` |
| 20:24 | `Frontier 扫描 · demo` run 1（scheduled）派工；worker `opencode2` / `opendesign/deepseek-v4.1-flash`；worktree `/Users/fengtailong/orca/workspaces/orca-demo/01-demo-ticket`，分支 `feat/01-demo-ticket` | 运行快照；commit `e174f83` |
| 20:24 | `watcher 守护` run 1 拉起 `ticket-watch.sh --config ~/.orca/ticket-watch/demo.conf`（PID 3569） | `gate.log`；进程列表 |
| 20:26 | worker 完成实现：`scripts/greet.sh` + `scripts/test-greet.sh`（`feat/01-demo-ticket @ e8ae7f8`）；票面置 `in-review` | commit `e4b1115`、`346e2ed` |
| 20:28 | ticket-watch 触发 `待评审扫描 · demo` run 3（manual）→ APPROVE（R2，QA: full）→ `review-approved` | commit `5adff1d` |
| 20:31 | 触发 `待验收扫描 · demo` run 3（manual）→ PASS（full，3/3 验收 + 11 项独立用例）→ `ready-to-merge` | commit `265c574` |
| 20:35 | 触发 `待合并扫描 · demo` run 5（manual）→ **`needs-decision`**（无 MR iid 过不了 GATE/TEST/MERGE） | commit `df2a696` |
| 20:41 | 02 票仍 `ready-for-agent`（Blocked by 01）；扫描锁空、worker 已 exited、`stall-alerts.tsv` 空 | `~/.orca/scan-locks/orca-demo-1397109601/` 空目录；`orca orchestration worker-list` |

**通过的部分**：SOUL 加载、项目解析、认领锁、worktree/分支、review、QA、ticket-watch 事件触发、merge-butler 按规则拒绝（没有错改状态）都按预期工作。

## 2. 问题与修复方案

### P1-1 merge-butler 在本地 demo 无 MR 时无法收口，自动化流程到不了 `done`（真实项目：不成立，demo 特有）

- **现象**：01 到 `ready-to-merge` 后被 `待合并扫描 · demo` 置为 `needs-decision`，票面 Comment 写：`merge SCAN FAIL：票面 MR: n/a（本地 demo 无 GitHub/GitLab 远端，不创建真实 MR），无 MR iid 可过 GATE/TEST/MERGE`。02 因此永久阻塞。
- **证据**：`df2a696`；`merge-butler/phases/scan.md` §4「没有 MR 链接或链接解析不出 iid → `needs-decision`」；demo `README.md` 说明「不依赖 GitLab/GitHub，也不会创建真实 MR」，本地闭环靠人工 `scripts/ticket.sh close 1 --local .scratch/demo/issues`。
- **影响**：`bootstrap.sh --demo` / `init-project.sh ... --watcher none` 生成的 demo 项目可以自动跑到 `ready-to-merge`，但 merge 阶段必然停下并等人；demo 作为「端到端冒烟」的闭环不成立，每轮都要人工 close。
- **根因**：`merge-butler/phases/scan.md` 的 SCAN 规则没有「本地 demo 项目（`origin` 指向本机路径、`MR: n/a`）」分支；`ticket.sh` 的 `close --local` 能力没有被 merge-butler 的流程使用。
- **修复方案（任选其一，推荐 A）**：
  - **A（推荐，改 SOUL/阶段文档，不动脚本）**：`merge-butler/phases/scan.md` 增加分支：若票面 `**MR:**` 是明确的「n/a / 本地 demo」且项目 `origin` 是本机路径（无托管 remote）→ 跳过 GATE/TEST/MERGE，进本地闭环：在默认分支 checkout 上复核验收框已全勾 + 本地复测（`merge-butler/phases/test.md` 的本地命令）通过 → `scripts/ticket.sh close <id> --local .scratch/<slug>/issues --body "<证据>"`。`phases/merge.md` 补一句本地闭环不 push MR。
  - **B（改脚本）**：`merge-butler/scripts/merge-once.sh` 增加 `--local` 路径，识别 `origin` 为本地路径时直接本地 close，并在 `phases/scan.md` 指向它。
  - **C（最小改动）**：demo 生成脚本 `scripts/create-demo-project.sh` 在 README 之外，额外把 01 的 `**MR:**` 写成 `local` 占位，并在 `merge-butler/phases/scan.md` 把「`MR: local`」映射为本地闭环；同时 `scripts/init-project.sh --demo` 提示「merge 由人工 close」。
- **验收**：重新跑 demo，01 能从 `ready-to-merge` 自动走到 `done`（02 随之解阻塞开始），全程无人工干预；真实项目（有托管 remote）路径行为不变。

### P1-2 `--watcher none` / `--no-watcher` 被全局 `watcher 守护` automation 抵消（真实项目：条件成立，仅显式 none/no-start）

- **现象**：`init-project.sh demo /Users/fengtailong/orca-demo --watcher none` 按设计「只写 conf，不拉起常驻」，但 20:24 `watcher 守护 · ticket-watch/stall-watch 自动补起` 发现 `~/.orca/ticket-watch/demo.conf` 没有对应 `ticket-watch.sh` 进程，自动拉起了 PID 3569，并接管了后续 review/qa/merge 触发。
- **证据**：`~/.orca/ticket-watch/gate.log`（`20:24:33 seeded 2 张票的现状` 起）；`orca automations runs` 中 `watcher 守护 run 1` 输出「补齐 demo.conf 的 ticket-watch 进程，PID 3569」；`scripts/init-global.sh` 的 `GUARD_PRECHECK` 遍历 `~/.orca/ticket-watch/*.conf`（只排除 `stall.conf`）。
- **影响**：用户以为没开 watcher，实际上 3 分钟内会被自动拉起；demo 冒烟里「无 watcher 只靠定时扫描」的验证口径不成立；`--no-start` 同理会被守护补起。
- **根因**：watcher 守护只看「conf 存在且进程不在」就拉起，没有「该 conf 被标记为不自动拉起」的约定。
- **修复方案**：
  - **A（推荐）**：给 conf 增加可选键 `autostart=0`（由 `init-project.sh --watcher none|--no-watcher|--no-start` 写入），`init-global.sh` 的 `GUARD_PRECHECK` 与 `WATCHER_GUARD_PROMPT` 的循环跳过 `autostart=0` 的 conf；`sync-project.sh`/`sync-runtime.sh` 不改该键。
  - **B**：`--watcher none` 时不写 `demo.conf`（改为写 `demo.conf.disabled`），watcher 守护与 `ticket-watch.sh --config` 只认 `*.conf`；缺点是 `init-project.sh` 其它步骤/文档依赖 conf 存在，需要同步改 `effective.sh`/`runtime-health.sh` 的读取。
- **验收**：`init-project.sh <slug> <path> --watcher none` 后等 ≥2 个守护周期（6 分钟），`pgrep -f "ticket-watch.sh --config .*<slug>.conf"` 为空；`--watcher auto` 仍能自动补起。

### P1-3 `init-project.sh` / `register-project.sh` 不登记 Orca 的 repo registry，首轮派工报「No project matches」（真实项目：成立）

- **现象**：`Frontier 扫描 · demo` run 1 里 dev-butler 先尝试 `worktree create` 失败（「No project matches」），它自己 `orca repo add` 后重试才派工成功；该修复只记进了 dev-butler 的 MEMORY，不在安装脚本里。
- **证据**：`orca automations runs` 中 `Frontier 扫描 · demo run 1` 的 outputSnapshot：「顺带修复：`orca-demo` 之前没在 Orca 登记（`worktree create` 报「No project matches」），已 `orca repo add` 补上，并记进 MEMORY」；`grep -rn "orca repo" scripts/` 无结果。
- **影响**：每个新登记项目第一次派工都会失败一次（或每个 Bot 各自踩一遍），依赖 Bot 自己临场修；如果 Bot 不临场修，流水线直接卡在派工。
- **根因**：`init-project.sh` 第 3 步只写 `~/.orca/bot-projects.md`（Bot 的注册表），没写 Orca 自己的 repo registry（`orca repo list`）。
- **修复方案**：
  - **A（推荐）**：`scripts/init-project.sh`（或 `scripts/register-project.sh add`）登记成功后调用 `orca repo add <绝对路径>`；已存在则跳过（`orca repo list --json` 里按 path 匹配）。`--dry-run` 打印「会执行 orca repo add <path>」。
  - **B**：若不想让脚本依赖 Orca CLI 的 repo 子命令，在 `register-project.sh` 的验收输出里加一条明确提示/检查（`orca repo list --json` 缺该项目时 WARN 并给命令），并写进 `docs/multi-project-setup.md` 与 `agent-runbook.md` §4。
- **验收**：在干净机器 `init-project.sh` 后 `orca repo list --json` 能看到该项目；demo 重跑时 `Frontier 扫描` 首轮不再出现「No project matches」。

### P2-1 review / qa 在 demo 上绕过了 MR 门禁（真实项目：不成立，demo 特有）

- **现象**：`review-gate.sh` 对 `MR: n/a` 返回 rc=2 `no-mr`；review-butler 用「仅限本地路径 + MR n/a 的临时 gate」通过预检；qa-butler 的 `ticket.sh status --node qa --port pass` 被同一预闸拒绝，改为直接 `scripts/ticket.sh status 01 ready-to-merge --local`。两者都写进了票面 Evidence/Comment。
- **证据**：`review-butler` 运行快照「`review-gate.sh` 因本地 demo `MR: n/a` 报 `no-mr`；按「无托管 MR 则无可 resolve 线程」的事实，用仅限本地路径 + `MR n/a` 的临时 gate 通过预检」；`01-demo-ticket.md` 的 QA Evidence「端口路径 `status --port pass` 因该 gate 拒绝，改按 README 本地闭环写状态」。
- **影响**：demo 上 review/qa 的「状态端口」门禁实际被绕过（走裸 `status`），测不到端口预闸；真实项目不受影响。属于 demo 口径与门禁口径不一致，不是安全漏洞。
- **根因**：`review-gate.sh` 把「没有可解析 MR」一律当错误（rc=2），没有本地 demo 的合法分支；`ticket.sh status --port` 复用同一 gate。
- **修复方案**：
  - **A（推荐）**：`review-gate.sh` 增加「本地 demo 项目」判定（`origin` 是本机路径 且票面 `MR:` 明确写 `n/a` 或 `local`）→ 输出 `result=ok reason=local-no-mr` rc=0；`ticket.sh status --port pass` 的预闸据此放行。判定要严格：仅 `origin` 为本地路径（非 http/ssh remote）时生效，真实项目仍 rc=2。
  - **B**：与 P1-1 一起做：demo 票面 `**MR:**` 写 `local`，`review-gate.sh` 把 `MR: local` 视为无 MR 可查的本地闭环（rc=0）；README/runbook 写明。
- **验收**：demo 上 review/qa 用标准端口命令（`--port pass`）能通过并置状态；真实项目 `MR: n/a` 仍 rc=2 不放行。

### P2-2 QA 证据落在系统临时目录，不入仓库/票（真实项目：成立，风险仍在）

- **现象**：01 票的 QA Evidence 写「证据日志：`/private/var/folders/ls/…/T/opencode/qa-01-evidence.txt`」，证据脚本同目录；这些文件不在仓库、不在 ticket、不在 item，系统清理临时目录后会丢失。
- **证据**：`01-demo-ticket.md` 的 `## QA Evidence`；`ls` 临时目录可确认文件存在但无版本控制。
- **影响**：票面引用的证据可能失效；真实项目里复核/归因时拿不到原始日志。
- **根因**：qa-butler 的 `phases/` 未规定证据落盘位置（可放 `~/.orca/qa-evidence/<slug>/<ticket>/` 或票面附件路径），默认用了 agent 的临时目录。
- **修复方案**：
  - **A（推荐）**：qa-butler `phases/` 规定证据固定写到 `~/.orca/qa-evidence/<slug>/<ticket-id>/run-<n>/`（机器本地、不入库、不随仓库提交），票面写绝对路径；同时规定「证据目录不在 `/tmp`、`/private/var/folders`」。可在 `docs/` 记一条目录约定，并把该目录加进 `zombie-reap.sh`/保留期说明（可选）。
  - **B**：证据随票进仓库（如 `.scratch/<slug>/evidence/<ticket>-qa.txt`）——会增大仓库、且真实项目可能涉及日志敏感信息，不推荐。
- **验收**：重跑 demo，QA 证据文件出现在约定的非临时目录，票面路径可打开；重启/清理临时目录后仍可读。

### 附注（非缺陷，记录备查）

- `stall-watch` 20:18:54 启动时 `stall.log` 记了一条 `ERROR registry_missing`（当时注册表还没建），之后注册表建好未再报错、`stall-alerts.tsv` 为空；若在意首启噪声，可在 `init-global.sh` 启动 `stall-watch` 前检查注册表存在，缺失时提示而非记 ERROR。
- demo 的 `待合并扫描` 等 automation 由 ticket-watch 以 `manual` 触发（`gate.log` 的 `triggered review/qa/merge`），定时扫描兜底；这是预期行为，不是问题。
- 01 停在 `needs-decision` 后，02 仍为 `ready-for-agent`（Blocked by 01）——阻塞判断正确。

## 3. 复现命令（只读/本地）

```bash
# 现象 P1-1 / P2-1 / P2-2
cat ~/orca-demo/.scratch/demo/issues/01-demo-ticket.md
git -C ~/orca-demo log --oneline -8
# 现象 P1-2
grep -n "ticket-watch.sh --config" <(pgrep -fl "ticket-watch.sh") ; cat ~/.orca/ticket-watch/gate.log
# 现象 P1-3
orca automations runs --json | python3 -c "import json,sys; ..."   # 看 Frontier 扫描 · demo run 1 的 outputSnapshot
orca repo list --json | head
```

## 4. 建议的落地顺序

**真实项目优先**（P1-1 / P2-1 不成立，可不做）：
1. P1-3（init-project 登记 Orca repo）——影响每个新项目首轮派工。
2. P2-2（QA 证据落盘目录）——证据可追溯性。
3. P1-2（`autostart=0` 或等效）——仅在显式 `--watcher none/--no-start` 时踩。

**demo / 本地闭环**（若保留 demo 作为端到端冒烟）：
4. P1-1（merge 本地闭环）——没有它 demo 永远到不了 done。
5. P2-1（review-gate 本地 demo 分支）——与 P1-1 一起做最省事。

> 本文只记录问题与方案，未改任何脚本或配置；落地由 dev-butler 按 item 实施并跑 `scripts/tests/test-all.sh` + 重跑 demo 验收。
