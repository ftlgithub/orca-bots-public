---
name: bot-runtime-ops
description: >-
  同步 Orca Bot 运行时（仓库 → ~/.orca/bots 与 ~/.orca/bin）、刷新已登记项目的
  handoff / ticket 脚本 / automation / watcher，或初始化新项目时使用。Use when
  the user asks to sync bot runtime, refresh project files, update automation
  prompts/models, restart ticket-watch, or initialize/register a new project.
---

# Bot 运行时与项目同步

把三类操作分开做，不要互相代替：

| 你改了什么 / 要做什么 | 入口命令（在 orca-bot-drafts 仓库根执行） | 范围 |
|---|---|---|
| Bot 定义、工具脚本（`<bot>/SOUL.md`、`phases/`、`refs/`、`<bot>/scripts/`、`shared/`、`scripts/` 中 `RUNTIME_TOOLS`） | `./scripts/sync-runtime.sh --check` → `./scripts/sync-runtime.sh` | 仓库 → `~/.orca/bots/*`（含 `skills/`）+ `~/.orca/bin/*`；不碰项目、不碰 automation |
| 已登记项目的文件/配置（`handoff.md`、`scripts/ticket.sh`+`predicates.sh`、5 条 automation 的 prompt/model/precheck、watcher conf/重启） | `./scripts/sync-project.sh <slug>`（可加 `--dry-run`） | 等于 `init-project.sh <slug> <项目绝对路径> --sync`；会覆盖项目内两份脚本，缺的 automation 会补建 |
| 新项目初始化（`.scratch/`、注册表、ticket 脚本、5 条 automation、watcher conf + 启动） | `./scripts/init-project.sh <slug> <项目绝对路径> [默认分支]` | 首次建项目；已有同名 automation 时默认跳过（不覆盖 prompt/model） |

`REPO` 约定：`$HOME/Documents/workspace/vibe-codeing/orca-bot-drafts`（换机器按实际检出目录；先 `cd "$REPO"`）。

## 判断顺序

1. **只改了 Bot 行为或 `~/.orca/bin` 工具脚本** → 只跑 `sync-runtime.sh --check`，再 `sync-runtime.sh`。`--check` 标了「运行版较新」说明运行时被直接改过：先 `diff -u` 合并回仓库，再同步，别覆盖。
2. **改了模型单一源、automation prompt 模板、`handoff.md`、`ticket.sh`/`predicates.sh`** → 先同步仓库运行时脚本，再对每个受影响项目跑 `sync-project.sh <slug>`；检查和提交项目工作区改动（脚本不自动 commit）：
   ```bash
   git -C <项目绝对路径> status --short
   ```
3. **新项目** → 按下面「新项目初始化」顺序执行。
4. 只是查状态/跑验证 → 见「验收」。

## 一、仓库 → 运行时

```bash
cd "$REPO"
./scripts/sync-runtime.sh --check   # 必须退出 0；不一致按输出修
./scripts/sync-runtime.sh           # 部署到 ~/.orca/bots 与 ~/.orca/bin
```

- 改 Bot 行为只改仓库，不直接编辑 `~/.orca/bots/`。
- `SOUL` 变了：开新 chat 或重启 Bot 才加载；`ticket-watch.sh`/`stall-watch.sh` 变了：需要重启对应常驻进程（看 sync 输出提示）。
- 只同步一个 Bot：`./scripts/sync-runtime.sh --bot dev-butler`。
- 顺带同步某项目 `handoff.md`：`./scripts/sync-runtime.sh --project <项目绝对路径>`（`sync-project.sh` 已包含）。

## 二、已登记项目刷新（`--sync`）

```bash
cd "$REPO"
./scripts/sync-project.sh acme-api --dry-run   # 先看会改什么
./scripts/sync-project.sh acme-api
```

它会：

1. `sync-runtime.sh --project` 同步运行时与 `docs/agents/handoff.md`；
2. 用 `scripts/ticket.sh` + `scripts/predicates.sh` 覆盖项目 `scripts/` 下旧副本（`chmod +x`）；
3. 用 `scripts/model-config.env` 与当前 prompt 模板更新已有 automation 的 model/prompt/precheck；缺的 automation 补建；
4. 重写 `~/.orca/ticket-watch/<slug>.conf`；zshrc 模式会重启正在跑的 watcher，launchd 模式会 bootout+bootstrap；
5. 不改 automation 的 trigger 与 enabled/disabled 状态。

直接调用等价形式：

```bash
./scripts/init-project.sh <slug> <项目绝对路径> --sync
```

注意：`sync-project.sh` 只处理已登记项目；`slug` 不在 `~/.orca/bot-projects.md` 会报错，新项目用 `init-project.sh`。`init-project.sh` 不加 `--sync` 时，对已存在的 automation 和旧 `ticket.sh` 是跳过而不是更新。

## 三、新项目初始化

前置检查（细节见 `agent-runbook.md` §0.2）：

```bash
cd "$REPO"
./scripts/sync-runtime.sh --check
for p in "$HOME/.agents/skills/grilling" "$HOME/.agents/skills/to-spec" \
         "$HOME/.agents/skills/to-tickets"; do
  test -f "$p/SKILL.md" || echo "MISSING $p"
done
# poteto-mode 可选/已不再强制（保留作回滚），缺了不阻塞初始化
```

初始化（需要项目目录已是 git 仓库且绝对路径）：

```bash
./scripts/init-project.sh <slug> <项目绝对路径> [默认分支] --dry-run
./scripts/init-project.sh <slug> <项目绝对路径> [默认分支]
```

它做 6 步：同步运行时与 handoff → 确保 `.scratch/` 被 git 跟踪 → 登记注册表并装 `ticket.sh`/`predicates.sh` → 建 5 条 automation（Frontier 扫描 / 待评审 / 待验收 / 待合并 / 退回票分诊；`--nightly` 再加夜间回归）→ 写 watcher conf → 写 zshrc 网关或 launchd plist 并启动 watcher。

常见选项：

- `--watcher auto|zshrc|launchd|none`：`~/Documents`、`~/Desktop`、`~/Downloads` 下走 zshrc（TCC 限制），其他走 launchd；
- `--no-start`：只写配置/plist 不拉 watcher；`--no-watcher`：只写 conf；
- `--model` / `--spec-model`：临时覆盖 `scripts/model-config.env`；
- `--allow-incomplete`：登记时允许缺 `.scratch`/handoff/ticket。

初始化完成后：检查 `git -C <项目> status`，把 `docs/agents/handoff.md`、`scripts/ticket.sh`、`scripts/predicates.sh` 等改动按项目流程提交。

## 四、非 main 默认分支项目（如 acme-lib `sync/v0.4.2`）

**症状**（初始化后 watcher 空转 / 写票报错，先看这三类输出）：

- `ticket-watch` 日志反复出现：`共享 checkout 在 <当前分支>，不是 <默认分支>；本轮跳过（分支视角会误触发）。请切回 <默认分支>`（每 300s 一条）。
- `ticket.sh` 写票报错：`HEAD 是 <当前分支>，票只能写在 <默认分支>；...（或加 --allow-branch）`。
- `effective.sh resolve` 派生出的 `default_branch` 不是工作分支，或探测找不到 ref。
- 典型场景：工作分支 `sync/v0.4.2`，但远端 GitHub 默认分支是 `main`，本地 `refs/remotes/origin/HEAD` 被 `git remote set-head origin <branch>` 指到 `sync/v0.4.2` 之后才正常；只写注册表 `default_branch` **不够**，因为多数读取方不读注册表。

**口径表（各脚本实际怎么读默认分支）**：

| 脚本 | 默认分支读取顺序 | 读注册表 `default_branch`？ | 备注 |
|---|---|---|---|
| `init-project.sh` / `register-project.sh add` | 显式第 3 参 > 本地 `origin/HEAD` > `main` | 否（`--sync`/`sync-project` 保留注册表分支并 WARN 不一致） | 不看当前 HEAD；与 `origin/HEAD` 不一致会 WARN 并打修复命令 |
| `sync-project.sh` | 注册表 `default_branch`（传给 `init-project.sh --sync`） | 是 | 与本地 `origin/HEAD` 不一致会 WARN 并打修复命令 |
| `ticket-watch.sh` | conf `default_branch=` > 外部 `TICKET_DEFAULT_BRANCH` env > 本地 `origin/HEAD` > `main` | 否（conf 由 init/sync 按注册表写入） | 启动时把 conf `default_branch` 导出为 `TICKET_DEFAULT_BRANCH`（子 run 继承）；不匹配当前 HEAD 就整轮跳过；不靠 `origin/HEAD` |
| `ticket.sh` | `TICKET_DEFAULT_BRANCH` env > **注册表 `default_branch`（权威）** > 本地 `origin/HEAD` > `main` | 是（优先，按项目真实路径匹配；`ORCA_BOT_PROJECTS` 可覆盖） | HEAD 不匹配时写票报错；watcher 导出的 env 覆盖 watcher 触发会话；`--allow-branch` 仅临时 |
| `effective.sh` | **注册表 `default_branch`（权威）** > 本地 `origin/HEAD` → 失败再 `git ls-remote --symref origin HEAD` | 是（优先；`ORCA_BOT_PROJECTS` 可覆盖） | 换机器/重新 clone 后无需先 set-head 即可按注册表派生；未登记项目/git 派生失败仍 fail-closed |
| `gate-a-shadow.sh` | 本地 `origin/HEAD` → 兜底注册表 `default_branch` | 是（仅兜底） | — |
| `runtime-rollback.sh` | 本地 `origin/HEAD` → `ls-remote --symref` → 当前分支 | 否 | 需 checkout 在默认分支 |
| 注册表 `~/.orca/bot-projects.md` | 工作分支权威源：`ticket.sh`/`effective.sh` 直接优先读；init/sync 据此写 watcher conf `default_branch=`；gate-a 兜底 | 是（ticket/effective/init/sync/gate-a） | init/sync 还会把 `default_branch=` 落 watcher conf（ticket-watch 优先读 conf）并自动对齐本地 `origin/HEAD` |
| watcher conf / automation | automation 只带项目路径；conf 带 `default_branch=`（init/sync 写入），watcher 导出 `TICKET_DEFAULT_BRANCH` | — | `sync-project`/`sync-runtime --project` 不切 git 分支 |

**两种正确姿势（B 默认推荐；A 仅备选）**：

- **B（默认推荐）：不动远端默认分支（GitHub 仍是 `main` 也不影响）**
  1. 初始化/刷新时显式传工作分支，把工作分支写进注册表 `default_branch` 与 watcher conf `default_branch=`：
     ```bash
     git -C <proj> checkout sync/v0.4.2
     ./scripts/init-project.sh <slug> <proj> sync/v0.4.2     # 首次；已登记项目可跑 ./scripts/sync-project.sh <slug>
     ```
  2. 本地把 `origin/HEAD` 对齐到工作分支（**别用 `-a`**）；脚本侧已加固：`init/sync` 发现 `origin/HEAD` 与注册表/显式分支不一致时会打印 `WARN: 默认分支不一致`，非 `--dry-run` 且本地存在 `refs/remotes/origin/<branch>` 时**自动执行** `git -C <proj> remote set-head origin <branch>` 对齐（只改本地 ref、不改远端默认；同时打印手动等价命令与勿用 `-a` 提示），换机器/重新 clone 后跑 init/sync 就能工作、不靠记得 `set-head`。手动等价命令：
     ```bash
     git -C <proj> remote set-head origin sync/v0.4.2
     ```
     读取侧现状：watcher conf 写 `default_branch=` 且 watcher 启动导出 `TICKET_DEFAULT_BRANCH`（conf > env > origin/HEAD > main）；`ticket.sh` / `effective.sh` 直接以**注册表 `default_branch` 为权威**（`ticket.sh` env > registry > origin/HEAD；`effective.sh` registry > origin/HEAD → ls-remote），所以即使某台机器还没 set-head，注册表里登记的工作分支也能让整条链路工作。
  3. 确认当前检出在 `sync/v0.4.2` 上再启动 watcher。重新 clone 后重复第 1–2 步；不要把 GitHub 远端默认分支改成工作分支。
  ```bash
  git -C <proj> symbolic-ref refs/remotes/origin/HEAD   # 对齐后应为 refs/remotes/origin/sync/v0.4.2
  grep '^default_branch=' ~/.orca/ticket-watch/<slug>.conf  # 由 init/sync 写入 sync/v0.4.2
  ```
- **A（仅备选）：把远端默认分支改成工作分支**
  仅当该工作分支本来就该是仓库默认分支（如新项目）时使用：在 GitHub/GitLab 把默认分支设为工作分支（如 `sync/v0.4.2`）→ `git -C <proj> remote set-head origin -a`（此时远端默认就是目标分支，`-a` 才会正确）→ `./scripts/init-project.sh <slug> <proj> sync/v0.4.2`。已有仓库默认 `main` 且不想改远端时用 B，不要走 A。

**千万别用 `git remote set-head origin -a` 去对齐“远端默认仍是 main”的姿势 B**：`-a` 会按远端 GitHub 默认 `main` 把本地 `refs/remotes/origin/HEAD` 重置回 `origin/main`，watcher/`ticket.sh`/`effective.sh` 立刻重新踩分支错（watcher 有 conf 兜底，另两个会报错）。重新 clone 后也要重做 `remote set-head origin <branch>`。

**验收 / 排查命令**：

```bash
git -C <proj> symbolic-ref refs/remotes/origin/HEAD      # 期望 refs/remotes/origin/<工作分支>
git -C <proj> rev-parse --abbrev-ref HEAD                 # 期望 <工作分支>
git -C <proj> ls-remote --symref origin HEAD              # 核对远端默认（姿势 B 可仍是 main）
grep default_branch ~/.orca/bot-projects.md               # 注册表与工作分支一致
grep '^default_branch=' ~/.orca/ticket-watch/<slug>.conf  # watcher conf 与工作分支一致
~/.orca/bin/ticket-watch.sh --once --dry-run --config ~/.orca/ticket-watch/<slug>.conf
~/.orca/bin/effective.sh resolve --project <proj>         # default_branch/ref 正确
(cd <proj> && scripts/ticket.sh next --local .scratch/<slug>/issues)  # 只读检查，不报 HEAD 分支错
```
看到 WARN「默认分支不一致」时按脚本提示直接跑 `git -C <proj> remote set-head origin <branch>`（或姿势 A 改远端默认后再 `-a`）。

## 验收

```bash
cd "$REPO"
./scripts/sync-runtime.sh --check                 # 必须 exit 0、skill 已同步到各 Bot skills/
"$HOME/.orca/bin/runtime-health.sh" --check       # models-check: result=ok drift=0
./scripts/tests/test-scripts-index.sh             # 脚本索引防漂移
./scripts/tests/test-init-project.sh              # init/--sync 自检
```

项目侧：

```bash
# ticket.sh / predicates.sh 与源一致
cmp -s "$REPO/scripts/ticket.sh" <项目>/scripts/ticket.sh
cmp -s "$REPO/scripts/predicates.sh" <项目>/scripts/predicates.sh
orca automations list                              # 应有该项目的 5 条（nightly 另加）
pgrep -fl "ticket-watch.sh --config .*<slug>.conf" # 或 launchctl print gui/$(id -u)/local.orca.ticket-watch.<slug>
```

## 不要做

- 不直接编辑 `~/.orca/bots/`、`~/.orca/bin/`；仓库是唯一源头。
- 不跨机器复制 `bot.json`、`MEMORY.md`、automation ID、`~/.orca/bot-projects.md`。
- 不在一个 chat 混多个项目；不要猜项目路径/slug，查 `~/.orca/bot-projects.md`。
- 不提交其他项目仓库的改动；`sync-project.sh` 只改文件，提交走项目流程。
- 详查：`agent-runbook.md`（§0 环境、§2 同步、§3 项目、§4 登记、§5 automation、§9 换机器）、`scripts/README.md`（脚本索引）、`scripts/model-config.env`（模型单一源）。
