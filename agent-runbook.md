# Agent 操作手册：8 Bot 运行时配置（流水线 + 旁路）

| 项 | 值 |
|---|---|
| 版本 | 1.5 |
| 生效日期 | 2027-01-01 |
| 变更说明 | 1.5：§5.14 补 `WORKER_AGENT` 与 worker agent/model 优先级（CLI > dev-butler Bot 设置 > `model-config.env`） |
| 适用范围 | 给配置 agent 的运行时同步、项目登记、automation 创建与自检操作 |
| 维护者 | 工程负责人 |
| 相关文档 | [`workflow.md`](./workflow.md)、[`multi-project-setup.md`](./multi-project-setup.md)、[`handoff.md`](./handoff.md) |

> 给执行配置的 agent 看。人类版见 [`README.md`](./README.md)、[`multi-project-setup.md`](./multi-project-setup.md)，流程本身见 [`workflow.md`](./workflow.md)。
> 目标：把仓库里的 SOUL / handoff / `ticket.sh` 同步到运行时与项目，登记项目，建每项目 automation，并验证。

## 0. 先确认环境

```bash
# 仓库根目录（= 你 clone 本仓库的位置；在仓库里执行就会自动取到）
REPO="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"

# 五个常驻流水线 Bot + 三个旁路 Bot 是否存在（architect / design 按需，chief 跑全局 automation）
orca bot list

# 当前 automations
orca automations list --json

# 项目注册表
cat "$HOME/.orca/bot-projects.md"
```

判断：

| 情况 | 动作 |
|---|---|
| 五个常驻流水线 Bot 都存在 | 继续 |
| 缺常驻流水线 Bot | **停下**，让 owner 在 Orca UI 创建；`orca bot create --offer` 只能在 Bot chat 里用 |
| 没有 `architect-butler` / `design-butler` | 正常：按需旁路角色，需要时按 [`bot-creation-checklist.md`](./bot-creation-checklist.md) §3.6 建；不建不影响流水线 |
| 没有 `chief-butler` | 全局 4 条 automation（每日计划/摘要、停滞观察、停滞告警、watcher 守护）依赖它；按 checklist 建好后再跑 `init-global.sh` |
| 没有 `~/.orca/bot-projects.md` | 按 [`multi-project-setup.md`](./multi-project-setup.md) 新建 |
| 本机没有 `glab` / `gh` | 按项目托管后端至少装一个：GitLab 用 `glab auth login`，GitHub 用 `gh auth login`（merge-once 在 gh 未登录时也可从 git credential 取 token）；先问 owner 是否安装登录 |
| 本机没有 `orca` | 先装 Orca 桌面端并登录，否则后面全部做不了 |
| 项目还没 clone | 先 `git clone` 到本机任意目录，路径记下来；`.scratch/` 随仓库带下来 |

新机器还需要：`node` / `npm`（跑项目测试）、按后端准备 GitLab 凭据（`glab auth login`）或 GitHub 凭据（`gh auth login` / git credential）、能访问项目仓库，以及 §0.2 的方法技能（不在本仓库，`git clone` 带不过来）。

### 0.1 设计技能（spec-butler 的 PROTOTYPE 阶段用）

`prototype/design-delta.md` 依赖 **Trae CN 自带的设计技能**，不是本仓库的文件，`git clone` 带不过来。检查：

```bash
ROOT=~/.trae-cn/plugins/trae-remote-official
ls -d "$ROOT"/stark/*/skills/design-tokens                 # stark
ls -d "$ROOT"/rapid-prototype-craft/*/skills/prototype-craft
ls ~/.trae-cn/skills/frontend-design/SKILL.md              # 可选
```

三条路：

1. **推荐**：装 Trae CN，在插件市场装 `stark`（UX / web-design / design-tokens / design-router）和 `rapid-prototype-craft`（prototype-craft），技能市场装 `frontend-design`。装完上面的 `ls` 能命中。
2. 从另一台机器拷 `stark`、`rapid-prototype-craft` 两个插件目录和 `frontend-design` 技能目录。它们是纯 markdown，没有运行时依赖，也不需要登录 Trae。
3. 不装：不阻塞，SOUL 会退回自己的字段清单，PROTOTYPE 质量下降。

版本号由 Trae 管理，SOUL 每次取最大的那个（`sort -V | tail -1`）；插件升级后不用改配置。

### 0.2 方法技能（GRILL / SPEC / TICKETS / 派工用）

`phases/grill.md`、`phases/spec.md`、`phases/tickets.md` 是薄壳，只写项目增量；方法正文在全局技能 `~/.agents/skills/`。`grilling` / `to-spec` / `to-tickets` 已 vendor 在仓库 `shared/skills/`，用 `scripts/install-skills.sh`（`bootstrap.sh` 自动调用）安装，`sync-runtime.sh` 不同步全局目录；`poteto-mode` 已不再强制、可选保留作回滚：

```bash
./scripts/install-skills.sh --check
for p in "$HOME/.config-v2/opencode/skills/poteto-mode"; do
  test -f "$p/SKILL.md" && echo "ok ${p##*/}" || echo "MISSING $p"
done
```

判断：

| 情况 | 动作 |
|---|---|
| `grilling` / `to-spec` / `to-tickets` 都在 | 继续（`poteto-mode` 可选，不再强制） |
| 缺 `grilling` / `to-spec` / `to-tickets` | 跑 `./scripts/install-skills.sh`（从 `shared/skills/<id>/` 安装；纯 markdown，没有运行时依赖） |
| 缺 `poteto-mode`（可选） | 仅在临时回滚到 poteto 模式时需要：拷 `~/.config-v2/opencode/skills/poteto-mode/`；当前 worker 默认不加载，缺了不影响派工 |

三个要点：

- `to-spec`、`to-tickets` 带 `disable-model-invocation: true`，**不会出现在技能列表里，这是正常的**；Bot 按 ID 显式加载，人用 `/to-spec`、`/to-tickets`。
- `grilling` 可自动加载，显式入口是 `grill-me`；`grill-me` 只有一行「调用 `grilling`」，别把它当成方法本身。
- 备份目录 `~/.agents/skills-backup-*` 里可能有旧副本，不要拿它覆盖当前目录。

## 1. 铁律（不要违反）

1. **只改运行时副本，不改项目代码。** 本手册不 commit 任何项目仓库。
2. **不要跨机器复制** `bot.json`、`MEMORY.md`、automation ID、`bot-projects.md`。
3. **不要给 Bot 绑定单一 worktree。** 模型 C 靠注册表 + 绝对路径；绑定只影响默认 cwd。
4. **每条 automation 必须带** `project: <slug>` 和项目绝对路径。
5. **一个 chat 一个项目。** 不要在一个 chat 里混两个项目。
6. **拿不准就问 owner**，不要猜项目路径、slug 或分支。
7. **不要动另一台电脑的环境。** 两台机器独立；本手册只操作当前机器。
8. **改 Bot 行为先进仓库。** 不直接编辑 `~/.orca/bots/` 下的 SOUL / `phases/` / `refs/` / `scripts/`；改本仓库对应文件，再 `sync-runtime.sh` 下去。`--check` 标了「运行版较新」就是有改动没回流，先合并回仓库。

## 2. 同步 SOUL、phases、refs 到运行时

改 Bot 行为的路径只有一条：**改本仓库 → `--check` → 同步 → 开新 chat**。`~/.orca/bots/` 只接收同步结果，不当编辑目标。

```bash
cd "$REPO"
./scripts/sync-runtime.sh --check   # 先看差异
./scripts/sync-runtime.sh           # 同步
```

只同步一个 Bot：

```bash
./scripts/sync-runtime.sh --bot dev-butler
```

验收：

```bash
./scripts/sync-runtime.sh --check   # 必须退出 0
```

`sync-runtime.sh` 同时同步每个 Bot 的 `SOUL.md`、`phases/`、`refs/`、`scripts/`（`dev-butler` 3 个派工/门禁/回报脚本、`merge-butler` 3 个合并脚本；其余 Bot 没有 scripts/）、`shared/`（镜像进各 Bot 根目录：`refs/` 与 `skills/`）和 `~/.orca/bin/` 下的 `RUNTIME_TOOLS`（含 `scan-claim.sh`、`dev-precheck.sh`、`ticket-watch.sh`、`stall-watch.sh`、`stall-notify.sh` 等常驻/工具脚本）。SOUL 只是路由，阶段细则在 `phases/`，共享规则在 `refs/`，通用执行规范在 `shared/refs/execution.md`；只同步 SOUL 会让 Bot 读不到阶段文件。

> 方向是**仓库 → 运行时**。`--check` 会按 mtime 标方向：
>
> - **标了「运行版较新」** = 有人在运行时直接改了、还没回流仓库。先 `diff -u <仓库文件> ~/.orca/bots/<bot>/<文件>` 把改动合并进仓库，再同步；**不要整目录覆盖**（会丢这一侧）。
> - **没标** = 仓库已提交、本机还没同步过来，直接 `sync-runtime.sh` 即可。

注意：已在运行的 chat 可能缓存旧 SOUL；开新 chat 或重启 Bot 后生效。常驻 watcher（`ticket-watch.sh` / `stall-watch.sh`）更新后 **sync 不会自动杀进程**，会打印「常驻 watcher 需确认后手动重启」提示——按 `~/.orca/ticket-watch/*.conf` 逐个确认 PID 是 `~/.orca/bin/ticket-watch.sh` 后重启；`stall-watch` 带 `STALL_NOTIFY_CMD="$HOME/.orca/bin/stall-notify.sh"` 重启并看 `stall.log` 启动行。

> 三类同步（运行时 / 已有项目 / 新项目）的速查与验收见共享技能 `shared/skills/bot-runtime-ops/SKILL.md`（同步到各 Bot 的 `skills/bot-runtime-ops/`）。已有项目刷新用 `./scripts/sync-project.sh <slug>`（等价 `init-project.sh <slug> <项目绝对路径> --sync`）：覆盖项目 `ticket.sh`/`predicates.sh`、更新已有 automation 的 prompt/model/precheck、刷新并重启运行中的 watcher。

## 3. 同步 handoff 与 ticket.sh 到项目

每个项目都要有 `docs/agents/handoff.md`，Bot 运行时读项目内这份，不读仓库。

```bash
PROJECT=/abs/path/to/project
./scripts/sync-runtime.sh --project "$PROJECT"
```

验收：

```bash
test -f "$PROJECT/docs/agents/handoff.md" && echo ok
```

### 3.1 `ticket.sh`

Dev / Merge 的 SOUL 会调用 `scripts/ticket.sh ... --local .scratch/<slug>/issues`，路径是**相对项目根**。项目里没有这份脚本时，Bot 只能用 pstack 那份兜底；为了让每个 checkout 自洽，把它复制进项目并提交。

**为什么是项目内 `scripts/ticket.sh`，而不是全局命令或 pstack 绝对路径：**

1. **契约就是相对路径。** SOUL / `handoff.md` 里的命令写的是 `scripts/ticket.sh ...`，Bot 的 cwd 是项目根；只有放在 `$PROJECT/scripts/` 才解析得到。
2. **worktree 要自洽。** Dev 在 worktree 里干活，worktree 会带上项目的 `scripts/`；放项目内，任意 worktree 都能直接跑。
3. **不绑死本机目录。** 写死 `/Users/.../pstack/scripts/ticket.sh` 只在这台机器、这个路径成立；换机器、挪目录、给别人用都会断。SOUL 里的 fallback 只是兜底。
4. **必须 `chmod +x`。** 脚本头是 `#!/usr/bin/env bash`，调用方式是直接执行；没有可执行位会 `permission denied`。git 会记录 `100755`，clone 到别的机器也保持可执行。
5. **复制是安全的。** 它是纯 bash，`--local` 后端只读写本地 markdown，不依赖 `gh` / `jq` / 网络；只做 `next / show / claim / status / comment / release / close` 和改 `**Status:**` 行，不实现代码，也不和 `poteto-mode` 冲突。

> 代价：这是 vendored 副本，pstack 更新后不会自动同步。需要时手动再 `cp` 一次；`register-project.sh add` 只在缺失时安装，不覆盖已有副本（但会同步 `predicates.sh` 到最新源）。

**共享 predicate 单一源（2026-12-20，item 86）**：状态转移表 `allowed_from`、端口→目标表 `port_target`、硬编码 scan/write 表与 `dev_wip`/并发上限语义都在 `scripts/predicates.sh` 一处（指令语法与生效规则以 `chief-butler/refs/plan-contract.md` 为唯一权威，见 §5.15）。`ticket.sh` 必须与同目录 `predicates.sh` 成对分发（缺则报错）；`scan-claim-json.py` / `scan-claim.sh` / `dev-precheck.sh` / `dev-butler/scripts/plan-gate.sh` 同样引用它；`~/.orca/bin/` 由 `sync-runtime.sh` 的 `RUNTIME_TOOLS` 安装。如果本机同时有四个项目仓副本（orca-bots / acme-plugin / acme-api / acme-lib 的 `scripts/ticket.sh` + `scripts/predicates.sh`），`test-acceptance.sh` §5 会校验 `sha256` 一致，缺一失败；公开克隆没有这些可选目录时该节自动跳过。改 predicates 后要四仓同步：`cp` 两个文件到各项目 `scripts/` 并提交推送。

**新项目**：`register-project.sh add` 会自动安装 `predicates.sh` 与 `ticket.sh` 并 `chmod +x`，不用手动跑下面的命令。**已登记但缺脚本的项目**：用下面的命令补装。

```bash
mkdir -p "$PROJECT/scripts"
cp "$REPO/scripts/predicates.sh" "$PROJECT/scripts/predicates.sh"
cp "$REPO/scripts/ticket.sh" "$PROJECT/scripts/ticket.sh"
chmod +x "$PROJECT/scripts/predicates.sh" "$PROJECT/scripts/ticket.sh"
test -x "$PROJECT/scripts/ticket.sh" && echo ok
```

`ticket.sh` 已内置在本仓库 `scripts/`（vendored 副本，源自 pstack），新机器只 clone 本仓库就能装，不需要再拉 `pstack-opencode`。local 后端含 `status`：校验合法转移，并自动 pull → commit → push；`claim` / `release` / `close` 仍由调用方提交。旧副本没有 `status`，给已登记项目补装时用上面的 `cp` 覆盖。

> 如果 owner 明确不想把 `ticket.sh` 放进项目仓库，就在 SOUL 里记录 pstack 的绝对路径作为 fallback，不要留空。

### 3.2 `.scratch` 最小结构

```text
$PROJECT/.scratch/<slug>/
├── spec.md
└── issues/
    └── 01-*.md
```

- `.scratch/` **必须提交进项目仓库**，且不能被 `.gitignore` 忽略。
- 项目还没有 `.scratch/` 或 `docs/agents/handoff.md` 时，先补齐再继续。

### 3.3 非 main 默认分支项目（如 acme-lib `sync/v0.4.2`）

> 完整速查见 `shared/skills/bot-runtime-ops/SKILL.md`「四、非 main 默认分支项目」（sync-runtime 同步到各 Bot `skills/bot-runtime-ops/`）。这里保留操作版。

**症状**：

- `ticket-watch` 日志反复：`共享 checkout 在 <当前分支>，不是 <默认分支>；本轮跳过（分支视角会误触发）。请切回 <默认分支>`（每 300s 一条）。
- `ticket.sh`：`HEAD 是 <当前分支>，票只能写在 <默认分支>；...（或加 --allow-branch）`。
- `effective.sh resolve` 派生的 `default_branch` 不对 / 探测不到 ref。

**各脚本默认分支口径**：

| 脚本 | 读取顺序 | 读注册表 `default_branch`？ |
|---|---|---|
| `init-project.sh` / `register-project.sh add` | 显式第 3 参 > 本地 `origin/HEAD` > `main` | 否；`init-project --sync`/`sync-project` 保留注册表分支，与 `origin/HEAD` 不一致时打印 WARN + 修复命令 |
| `sync-project.sh` | 注册表 `default_branch`（传给 `init-project --sync`） | 是；不一致时 WARN + 修复命令 |
| `ticket-watch.sh` | watcher conf `default_branch=` > 外部 `TICKET_DEFAULT_BRANCH` env > 本地 `origin/HEAD` > `main` | 否（conf 由 init/sync 按注册表写入）；启动导出 `TICKET_DEFAULT_BRANCH`（子 run 继承）；不匹配当前 HEAD 整轮跳过 |
| `ticket.sh` | `TICKET_DEFAULT_BRANCH` env > **注册表 `default_branch`（权威）** > 本地 `origin/HEAD` > `main` | 是（优先，按项目真实路径；`ORCA_BOT_PROJECTS` 可覆盖）；不匹配写票报错（`--allow-branch` 仅临时）；watcher 触发会话继承导出 env |
| `effective.sh` | **注册表 `default_branch`（权威）** > 本地 `origin/HEAD` → 失败再 `ls-remote --symref origin HEAD` | 是（优先；`ORCA_BOT_PROJECTS` 可覆盖）；未登记/派生失败 fail-closed |
| `gate-a-shadow.sh` | 本地 `origin/HEAD` → 兜底注册表 `default_branch` | 是（仅兜底） |
| `runtime-rollback.sh` | 本地 `origin/HEAD` → `ls-remote --symref` → 当前分支 | 否 |

注意：注册表 `default_branch` 是工作分支权威源：`ticket.sh`/`effective.sh` 直接优先读；watcher 不读注册表，需跑 `init-project`/`sync-project` 把 conf `default_branch=` 写下去（ticket-watch 优先读 conf 并导出 `TICKET_DEFAULT_BRANCH`）。init/sync 还会自动对齐本地 `origin/HEAD` 并提示勿用 `-a`；换 clone 后跑 init/sync 即可重写 conf/对齐。

**两种正确姿势（B 默认推荐；A 仅备选）**：

- **B（默认推荐）：不动远端默认分支（GitHub 仍是 `main` 也不影响）**：
  ```bash
  git -C <proj> checkout sync/v0.4.2
  ./scripts/init-project.sh <slug> <proj> sync/v0.4.2   # 显式第 3 参 → 注册表 default_branch + watcher conf default_branch=
  # 已登记项目：./scripts/sync-project.sh <slug>（保留注册表分支、重写 conf default_branch、重启 watcher）
  git -C <proj> remote set-head origin sync/v0.4.2      # 对齐本地 origin/HEAD；不要用 -a！
  ```
  - 脚本侧加固：`init-project`/`sync-project` 把工作分支写进注册表与 watcher conf；与本地 `origin/HEAD` 不一致时打印 `WARN: 默认分支不一致` + `git -C <proj> remote set-head origin <branch>` 修复命令（提示勿用 `-a`），并在非 `--dry-run` 且本地存在 `refs/remotes/origin/<branch>` 时**自动执行** `git -C <proj> remote set-head origin <branch>` 对齐（仅本地 ref、不改远端默认），不静默；换机器/重新 clone 后跑 init/sync 就会自动对齐，不靠记得 `set-head`。
  - 读取侧：`ticket-watch.sh` 读 conf `default_branch=` 为优先（conf > env > origin/HEAD > main）并导出 `TICKET_DEFAULT_BRANCH`；`ticket.sh` 优先 `TICKET_DEFAULT_BRANCH` > 注册表 `default_branch` > `origin/HEAD`；`effective.sh` 优先注册表 `default_branch` > `origin/HEAD` → `ls-remote`。即使某台机器还没 set-head，注册表登记的工作分支也能让 ticket/effective 正常。
  - 手动等价命令：`git -C <proj> remote set-head origin sync/v0.4.2`（**不要用 `-a`**）；确认当前检出在 `sync/v0.4.2` 再起 watcher。
  - **别用 `remote set-head origin -a`**：远端默认仍是 `main` 时它会把本地 `origin/HEAD` 重置回 `origin/main`，`ticket.sh`/`effective.sh` 立刻报错（watcher 虽有 conf 兜底也会与 `origin/HEAD` 不一致）。重新 clone 后要重做 `remote set-head origin sync/v0.4.2`。
- **A（仅备选）：把远端默认分支改为工作分支**：仅当该工作分支本来就该是仓库默认分支（如新项目）时用：GitHub/GitLab 改默认分支为 `sync/v0.4.2` → `git -C <proj> remote set-head origin -a` → `./scripts/init-project.sh <slug> <proj> sync/v0.4.2`。已有仓库默认 `main` 且不改远端时走 B。

**验收/排查**：

```bash
git -C <proj> symbolic-ref refs/remotes/origin/HEAD
git -C <proj> rev-parse --abbrev-ref HEAD
grep default_branch ~/.orca/bot-projects.md
grep '^default_branch=' ~/.orca/ticket-watch/<slug>.conf
~/.orca/bin/ticket-watch.sh --once --dry-run --config ~/.orca/ticket-watch/<slug>.conf
~/.orca/bin/effective.sh resolve --project <proj>
(cd <proj> && scripts/ticket.sh next --local .scratch/<slug>/issues)   # 只读 dry check
```

## 4. 登记项目

> **一键初始化（推荐）**：`./scripts/init-project.sh <slug> <项目绝对路径> [默认分支]` 串起 §3–§5（handoff、`.scratch`、登记、五条流水线 automation）与 ticket-watch 配置/常驻。先 `--dry-run` 看计划；可用 `--model` / `--spec-model`、`--watcher launchd|zshrc|none`、`--no-start`、`--nightly`。已存在的同名 automation 会跳过、不覆盖。下面的分步命令仍用于排查或单步重做。

用脚本登记，不要手抄路径：

```bash
./scripts/register-project.sh add <slug> /abs/path/to/project [默认分支]
./scripts/register-project.sh check <slug>
```

首次运行会按 `templates/bot-projects.md` 创建 `~/.orca/bot-projects.md`。
缺 `.scratch/` 或 `docs/agents/handoff.md` 会拒绝；还没补齐又必须先登记时，加 `--allow-incomplete`，结果里会保留警告。
写入 `~/.orca/bot-projects.md` 成功后，`init-project.sh` / `register-project.sh add` 会调用 `orca repo add --path <项目绝对路径>` 登记 Orca repo registry：`orca repo list --json` 里按 path 匹配已存在则跳过；`--dry-run` 打印「会执行 orca repo add --path ...」；orca 不可用或命令失败只 WARN 并给出手动命令，不破坏已有注册表步骤。

脚本会校验：

- `slug` 只含小写字母、数字、连字符，且不与已有行重复
- `path` 是 git 仓库根目录的绝对路径
- `remote` 与 `git -C <path> remote get-url origin` 一致
- 默认分支存在（优先 `origin/<branch>`）
- `.scratch/` 存在且不被 `.gitignore` 忽略

如果手写，加一行：

```markdown
| <slug> | <绝对路径> | <git remote> | <默认分支> |
```

验收：

```bash
SLUG=<slug>
REPO_PATH=<绝对路径>

grep -c "^| $SLUG |" "$HOME/.orca/bot-projects.md"        # 必须是 1
test -d "$REPO_PATH/.git" && echo "git ok"
git -C "$REPO_PATH" remote get-url origin
test -d "$REPO_PATH/.scratch" && echo "scratch ok"
orca repo list --json | grep -F "$REPO_PATH"              # 已登记 Orca repo（缺失时手工 orca repo add --path "$REPO_PATH"）
```

## 5. 建每项目 automation

先检查有没有重名，避免重复建：

```bash
orca automations list --json | python3 -c "
import sys,json
for a in json.load(sys.stdin)['result']['automations']:
    print(a['name'], '| enabled=', a['enabled'])
"
```

命名规则：`<动作> · <slug>`，例如 `Frontier 扫描 · acme-api`。

下面的命令共用这三个变量，**先在同一个 shell 里设好，再依次执行 5.1–5.5**：

```bash
PROJECT_SLUG=<slug>
PROJECT_PATH=<绝对路径>
SC="$HOME/.orca/bin/scan-claim.sh"   # sync-runtime.sh 装好的
source ./scripts/model-config.env   # 模型单一源（item 90）：各角色期望模型见 §5.14
```

> **引擎与模型**：五条流水线 automation 都显式带 `--agent opencode2` 和 `--model "<角色模型>"`，角色模型全部来自 `scripts/model-config.env`（部署 `~/.orca/bin/model-config.env`）：dev=`$FRONTIER_SCAN_MODEL`、review=`$REVIEW_SCAN_MODEL`、qa=`$QA_SCAN_MODEL`、merge=`$MERGE_SCAN_MODEL`、spec=`$SPEC_SCAN_MODEL`、nightly=`$NIGHTLY_SCAN_MODEL`。本机 `qa-butler` / `merge-butler` 的 Bot 默认引擎是 `opencode`（v1），其余 Bot 是 `opencode2`；automation 创建时统一显式 `--agent opencode2`，不依赖 Bot 默认。**新机器上一定显式写模型**——Bot 默认值是各机器自己的配置，不同步；Orca **没有模型 fallback 链**，模型不可用时只会 `dispatch_failed`。改模型只改单一源并同步部署（§5.14）；改 live automation 用 `orca automations edit <id> --model <id>`。

### 5.1 Dev

```bash
orca automations create --bot dev-butler --agent opencode2 --model "$FRONTIER_SCAN_MODEL" --enabled \
  --name "Frontier 扫描 · $PROJECT_SLUG" \
  --trigger "*/3 * * * *" \
  --precheck "$HOME/.orca/bin/dev-precheck.sh \"$PROJECT_PATH\"" \
  --prompt "project: $PROJECT_SLUG
跑 $HOME/.orca/bin/dev-precheck.sh 对应的两种唤醒：有 ready-for-agent / changes-requested 的票 → 按 SOUL 的 SCAN 派工，每张处理完立即 release，再 claim 下一张；能派几张以 precheck / plan-gate 的行内诊断为准（本项目有效上限 + 全局上限按 override，见 §5.15），不要自己按全局固定数封顶；只有 in-progress 超时的票（对账唤醒）→ 不派工，读票末尾「交接」+ 看 worker 状态，收口或升级。要 owner 拍板的事一律建 item，不在 chat 里问。派完即结束，不驻留等 worker；无票或全部 blocked 也要先 release 再停。仓库路径见 ~/.orca/bot-projects.md。"
```

> **Dev 的 precheck 是包装脚本**，不是直接 `scan-claim.sh claim`：`dev-precheck.sh <repo>` 先按状态放行，不成立再按「`in-progress` 超过 30 分钟没动」放行。后者兜的是 worker 完成消息丢失、票永远卡在 `in-progress` 的洞（2026-12-09 实测发生过一次）。阈值 `DEV_STALE_SECONDS` 默认 600（10 分钟，2026-12-18 由 30 分钟收紧）。**对账加速（item 103）**：`worker-list` 显示该 in-progress 票对应 worker 已 `liveness=exited` 且没有活 worker 在跑该票时，不等 600s，按 `DEV_RECONCILE_SECONDS`（默认 0，立即对账）直接作为对账候选放行 `claim-stale`；有活 worker 仍跳过，worker-list 不可用/workspace 对不上时退回原 `DEV_STALE_SECONDS` 规则。其它四个 Bot 仍直接用 `scan-claim.sh claim`。

> **precheck 只读本地 `.scratch`，不执行 `git pull` / `git fetch`。** 票状态由 Bot 先在本地改、commit、再 push，本地就是源头，读本地不会落后。
>
> 这个做法的前提是一个不变量：**票状态只在本 checkout 里改。** 不要在 GitLab / GitHub 网页或另一台机器上直接改 `**Status:**`，否则本地会落后，precheck 会漏票。如果将来出现跨机器写入，把 precheck 换成 `git fetch origin main` + `git grep ... origin/main`（读引用，不碰工作树）。
>
> **precheck 走认领锁（见 §5.8），不是裸 grep。** 裸 grep 只回答「有没有这个状态的票」，而票在整个处理期间都停在这个状态——只要一轮工作超过扫描间隔，下一班就会再派一个 session，两个 session 干同一张票。认领锁让 precheck 在放行前原子地抢一把「每项目每 Bot」的锁，抢不到就跳过本轮。
>
> 同时扫描错开分钟（Dev `*/3`，Review `:01,:04,…`，QA `:02,:05,…`，Merge `:00,:03,…`，Spec `:04,:09,…`）。错峰只减少多个 Bot 同时 `git pull` 的撞车，防重复靠的是锁。

### 5.2 Review

```bash
orca automations create --bot review-butler --agent opencode2 --model "$REVIEW_SCAN_MODEL" --enabled \
  --name "待评审扫描 · $PROJECT_SLUG" \
  --trigger "1,4,7,10,13,16,19,22,25,28,31,34,37,40,43,46,49,52,55,58 * * * *" \
  --precheck "$SC claim review in-review \"$PROJECT_PATH\"" \
  --prompt "project: $PROJECT_SLUG
评审 in-review 的票，本 session 最多 2 张：读 MR、留证据、把票置 review-approved 或 changes-requested；每张处理完立即 release，再 claim 下一张；无票就停。"
```

> **未 resolve review thread 预闸（item 88）**：review 置 `review-approved` 前必须过 `review-gate.sh`（GitHub `reviewThreads` GraphQL / GitLab discussions，复用 merge-gate 口径；有未 resolve → rc=1 列出 id/路径/摘要；查询失败或无凭据 → rc=3 明确错误码，不静默放行）。`ticket.sh status --node review --port pass` 已内置调用，预闸不过拒绝写票；review-butler 须先处理并 resolve 自己开的 thread，或改 `changes-requested`。本地 demo（票面 `**MR:**` 明确 `n/a`/`local` 且 `origin` 是本机路径）严格判定后输出 `result=ok reason=local-no-mr`（rc=0），标准 `status --node review|qa --port pass` 放行；真实项目（托管 remote）即使 `MR: n/a` 仍 rc=2 不放行。

### 5.2.1 review 风险分级（R0 / R1 / R2，`scripts/review-tier.sh`）

review 门不再对每张票做同一套全量动作：INTAKE 先跑定级脚本，按档位取审查动作、测试节奏与产出格式（细则在 `review-butler/phases/intake.md`、`review.md`、`report.md`）。

- **定级命令**：`review-tier.sh classify --ticket <票文件> --repo <项目目录> --base <base> --head <head>`（已有 diff 统计时用 `--numstat <file|->` / `--diff-stat <file|->`；`--json` 输出同一份字段）。输出 `tier=R0|R1|R2` + `reasons=`；脚本不可用、调用失败、结果拿不准一律落到 R2。
- **`RUNTIME_TOOLS` 部署**：`scripts/review-tier.sh` 由 `sync-runtime.sh` 装到 `~/.orca/bin/review-tier.sh`；只读，不改票面、不跑测试。仓库侧自检 `./scripts/tests/test-review-tier.sh`（R0/R1 边界、敏感面、返工与 `risks`、强制 R2、坏输入 fail-safe、三种输入格式、JSON）。
- **票面怎么读**：交接块 `- Review: R0|R1|R2` 是这一轮实际用的档位；R0 / R1 评审中途升档写 `R1→R2（原因）`（R0 同理 `R0→R2（原因）`）。没有该行的历史票按 R2 看待——review 之前落地的票没有分级字段。
- **R1 计数口径与默认阈值**：R1 文件数只数**代码文件**（非测试、非文档、非 fixture、非票面），默认 `MAX_FILES=3`（`MAX_LINES=30` 不变；`--max-files` / `REVIEW_TIER_MAX_FILES` 可覆盖）。文档 / fixture / 票面不计文件数，但文档 / fixture 行数仍计入非测试行数，票面（`.scratch/<slug>/issues/*.md`、`spec.md`）行数不计；`non_test_files=` 输出即计入上限的代码文件数，`--json` 另含 `max_files` / `thresholds`。**QA smoke T0 不变**：`handoff.md` §4.7 的 T0（非测试 ≤30 行 / ≤2 文件）与 `scripts/qa-tier.sh` 不动，`- QA: smoke|full` 仍按 T0 独立判定，**R1 与 QA T0 不再等同**，R1 的 3 代码文件上限不改变 QA 定档。
- **强制全量与回退**：`REVIEW_TIER_FORCE=R2 review-tier.sh classify …` 或 `--force R2` 直接全量，owner 想关掉轻量档只改这一处（其它 `--force` 值脚本 exit 2 拒绝）。qa 返工票（交接 qa → dev 或上一轮 `changes-requested`）脚本已判 R2，不需要手写。
- **敏感面清单不复制**：唯一一份在 `scripts/review-tier.sh` 顶部常量 `REVIEW_TIER_SENSITIVE_RULES`（内嵌 Python 读同一份）；文档只指向它，改清单只改脚本。

### 5.3 QA

```bash
orca automations create --bot qa-butler --agent opencode2 --model "$QA_SCAN_MODEL" --enabled \
  --name "待验收扫描 · $PROJECT_SLUG" \
  --trigger "2,5,8,11,14,17,20,23,26,29,32,35,38,41,44,47,50,53,56,59 * * * *" \
  --precheck "$SC claim qa review-approved \"$PROJECT_PATH\"" \
  --prompt "project: $PROJECT_SLUG
验收 review-approved 的票，本 session 最多 2 张：拆矩阵 → 执行 → 留证 → 勾验收框并置 ready-to-merge 或 changes-requested；每张处理完立即 release，再 claim 下一张；无票就停。"
```

### 5.4 Merge

```bash
orca automations create --bot merge-butler --agent opencode2 --model "$MERGE_SCAN_MODEL" --enabled \
  --name "待合并扫描 · $PROJECT_SLUG" \
  --trigger "0,3,6,9,12,15,18,21,24,27,30,33,36,39,42,45,48,51,54,57 * * * *" \
  --precheck "$SC claim merge ready-to-merge \"$PROJECT_PATH\"" \
  --prompt "project: $PROJECT_SLUG
按 SOUL 的 GATE → TEST → MERGE → CLOSE 流程：只处理 ready-to-merge 的票，本 session 最多 2 张；每张处理完立即 release，再 claim 下一张；门禁或复测不过就退回，无票就停。"
```

> 这条是**全自动合并**：Merge Bot 只认 `ready-to-merge`，先过门禁，再在 MR/PR head SHA 的干净 worktree 里重跑测试，然后由 `merge-once.sh` 按 origin URL 自动分派：GitLab 走 `glab mr merge <iid> --remove-source-branch --auto-merge=false --yes`，GitHub 走 `gh pr merge <iid> -R <owner>/<repo> --merge`（按仓库允许方式换 `--squash` / `--rebase`，不传 `--delete-branch`），最后把票置 `done` 并清理。人随时可以把票改成 `hold` 叫停。merge 节点是 `mode: manual` 时 `merge-once.sh` 拒绝自动合并（除非显式 `--force`），人合并后跑 `ticket.sh close`。

### 5.5 Spec（退回票分诊）

```bash
orca automations create --bot spec-butler --agent opencode2 --model "$SPEC_SCAN_MODEL" --enabled \
  --name "退回票分诊 · $PROJECT_SLUG" \
  --trigger "4,9,14,19,24,29,34,39,44,49,54,59 * * * *" \
  --precheck "$SC claim spec needs-spec-rework \"$PROJECT_PATH\"" \
  --prompt "project: $PROJECT_SLUG
按 SOUL 的 SCAN 流程分诊 needs-spec-rework 的票：最多 2 张；只自动修「验收不可观测 / Blocked by 缺失 / 范围过大」三类，其余置 needs-decision 并写清要谁定什么；每张处理完立即 release，再 claim 下一张；无票就停。仓库路径见 ~/.orca/bot-projects.md。"
```

> Spec 只处理**退回票**，不自动开 GRILL：需要重新访谈的场景一律 `needs-decision` 转人，由人开新 chat。自动改的范围硬限制在三类（可测性、依赖、范围拆分），不允许它重新定义需求。

### 5.6 夜间回归（可选）

```bash
orca automations create --bot qa-butler --agent opencode2 --model "$NIGHTLY_SCAN_MODEL" --enabled \
  --name "夜间回归 · $PROJECT_SLUG" \
  --trigger "0 2 * * *" \
  --prompt "project: $PROJECT_SLUG
跑约定好的回归集，只报新增失败。"
```

验收：

```bash
orca automations list --json | python3 -c "
import sys,json
names=[a['name'] for a in json.load(sys.stdin)['result']['automations']]
for n in ['Frontier 扫描 · <slug>','待评审扫描 · <slug>','待验收扫描 · <slug>','待合并扫描 · <slug>','退回票分诊 · <slug>']:
    print(('✓' if n in names else '✗'), n)
"
```

同时确认每条 `precheck` 里有项目绝对路径、`prompt` 首行是 `project: <slug>`。

### 5.7 CI 与门禁

建 automation 前先确认托管平台有没有可用 CI。GitLab 看 shared runner：

```bash
glab api "projects/<url-encoded-path>" | python3 -c "import sys,json;print(json.load(sys.stdin).get('shared_runners_enabled'))"
glab api "projects/<url-encoded-path>/runners"
```

GitHub 看 Actions / 分支保护里的必需检查是否启用（`gh api repos/<owner>/<repo>/actions/permissions` 或仓库 Settings → Actions）。没有可用 runner / workflow 就不要加 `.gitlab-ci.yml` 或 GitHub workflow——pipeline/check 会一直 pending，反而挡路。此时门禁是：

- worker 自己跑项目测试命令；
- Review 在干净 worktree 里重跑；
- QA 在干净 clone 里按验收矩阵重跑；
- Merge 在 MR head SHA 的干净 worktree 里再跑一次，红就不合并。

有 runner / CI 后再加最小配置（GitLab：Node 项目 `image: node:22` + `npm test`，并打开 `only_allow_merge_if_pipeline_succeeds`；GitHub：最小 workflow 跑 `npm test`，并在分支保护里要求该 check 通过）。

### 5.8 扫描认领锁（`scripts/scan-claim.sh` → `~/.orca/bin/scan-claim.sh`）

每项目五条流水线扫描的 precheck 都走它（Dev 通过 `dev-precheck.sh` 间接调用），避免同一张票被并行的 session 重复处理。仓库里是源，`sync-runtime.sh` 把它装到 `~/.orca/bin/`；precheck 和 SOUL 都引 `$HOME/.orca/bin/scan-claim.sh`，这样换机器不用改命令。

```bash
# precheck 里（automation 已配好，这里只是复核）
"$SC" claim review in-review "$PROJECT_PATH"     # 有票且抢到锁 → exit 0；否则 exit 1

# MONITOR 收口自 claim（短暂锁冲突时短退避重试，最多 120s；超时仍 exit 1）
"$SC" claim dev 'in-progress' "$PROJECT_PATH" --wait 120

# Bot 收口时释放（SOUL 的最后一步；带本轮 round）
"$SC" release review "$PROJECT_PATH" --round "$("$SC" round review "$PROJECT_PATH")"

# 人工排查
"$SC" status review "$PROJECT_PATH"              # locked age=…s ttl=…  /  free

# 卡票对账（Dev 的兜底，通常由 dev-precheck.sh 调用）
"$SC" claim-stale dev "$PROJECT_PATH" 600        # in-progress 且文件 10 分钟没动 → exit 0
```

- 锁目录：`~/.orca/scan-locks/<项目名>-<路径校验和>/<bot>.lock`。不在项目仓库里，不会污染提交，也不跨机器——**同一项目只让一台机器跑扫描**。
- `<bot>` 取 `dev` / `review` / `qa` / `merge`，与 precheck 写的一致；不同 Bot 的锁互不影响。
- `<status>` 支持 `|` 连接：Dev 用 `'ready-for-agent|changes-requested'`。
- `claim-stale` 只看 `in-progress`，按**票文件 mtime** 判断「多久没动」。它是启发式：真跑超过阈值的任务会被提前叫醒一次（约 20k token），被叫醒的 session 看一眼 worker 状态就收工。它和 `claim` 共用同一把锁，不会重复开工。Dev 的 `dev-precheck.sh` 对「in-progress + worker-list 该票 worker 已 exited 且无活 worker」使用 `DEV_RECONCILE_SECONDS`（默认 0）提前放行对账；worker-list 不可用/对不上票号时退回 `DEV_STALE_SECONDS`（默认 600）。
- **TTL 默认 12 分钟**。session 崩掉、模型 `dispatch_failed` 时锁会留到超龄，下一次 `claim` 自动回收（`mv` 原子抢走，只有一个赢家）。代价是这种情况票会白等最多 12 分钟——这是故意的：比每 3 分钟连发、每个都撞在坏模型上更好。
- **回收判定（2026-12-18 A 组 + 2026-12-20 item 91）**：`age < 120s`（`SCAN_CLAIM_SHORT_SECONDS`）不查活、维持快速拒绝；`age ≥ 120s` 先查活——活 session 不回收、死 session **立即**回收（不等 TTL）、不可判定（无身份/CLI 失败/未知文案）按 TTL；硬上限 `2×TTL`（`SCAN_CLAIM_HARD_MAX_SECONDS`）只兜底不可判定/无身份锁，**活跃 session 再长跑（超 TTL / 超硬上限）也不回收**（长跑评审/QA 不被误抢；真挂死的活跃 session 需人工确认后 `release`）。身份由系统自动建立：非 PREFIRE 的 session 首个动作（`ticket-brief.sh`、`round`、`renew`、`claim --adopt`，或自己 `claim` 建新锁/回收）会把 `$ORCA_AGENT_SESSION_ID` 记进锁，不靠模型记得续租；`status` 只读不写身份。
- 调 TTL：`SCAN_CLAIM_TTL_SECONDS=600`。正常一轮是秒级到 9 分钟（QA 最慢），TTL 要明显大于最慢一轮。
- 锁只保证**同一台机器、同一项目**的互斥。另一台机器，或手工 `orca automations run`（绕过 precheck），仍可能并行。
- **锁的归属（2026-12-18 补，item 91 更新）**：被 precheck / ticket-watch 派出的 session **继承**本轮锁，不要把它当成「另一班」的锁。开工可先跑 `claim <bot> <状态> <项目> --adopt`：无主预抢锁（无 session 文件、未超 TTL）会被原子认领（noclobber，一个赢家；`claimed_at`/round 不变，只刷 heartbeat）；若身份已由首个动作自动写入且是本人，`--adopt` 幂等成功并刷新 heartbeat。不带 `--adopt` 时行为与旧版一致（MONITOR 等并行会话仍 fail-closed，不会抢走 SCAN 的锁）。若 `claim` 被拒、且拒绝行里的 `round` 就是本轮（票面正是本轮要处理的票、age 远小于 TTL、自己刚被派出），正确动作是：
  ```bash
  "$SC" round  <bot> "$PROJECT"                      # 读到本轮 round（= claimed_at；首个动作自动记下 session）
  # …干活…
  "$SC" release <bot> "$PROJECT" --round <round>     # 收工释放
  ```
  `renew --round <round>` 仅可选自检/续 heartbeat，**不再要求先 renew**。只有**不是**自己轮次时才「不 claim、不改票面、不释放」。以前的错误模式是见到「上一轮仍在处理」就收工且不释放，锁空占到 TTL，节点每 12 分钟空转一轮（2026-12-18 acme-lib QA run 14 实例）。
- **预抢锁不写 session（2026-12-20，item 79；item 91 细化）**：`ticket-watch.sh` 启动即 `unset ORCA_AGENT_SESSION_ID ORCA_SESSION_ID ORCA_TERMINAL_HANDLE`（`orca automations run` 也 `env -u`），`dev-precheck.sh` 同样清洗 env；两者调 `scan-claim.sh claim/claim-stale` 时带 `SCAN_CLAIM_PREFIRE=1`，PREFIRE 新建/回收锁**一律不写 `$LOCK/session`**。预抢锁保持无主，由被派出的 session **首个动作自动写入自己的 session**（`ticket-brief.sh` / `round` / `renew` / `claim --adopt`；`status` 只读不写）；非 PREFIRE session 自己 `claim` 建新锁/回收时也写自己的 session。
- **收口 `claim --wait`（item 103）**：`scan-claim.sh claim <bot> <status> <project> --wait <秒>` 在锁被活跃 session 持有时按 2→4→5s 上限短退避重试，预算内拿到锁/可回收就继续，超预算再用原拒绝文案 exit 1（默认 0=原行为）。MONITOR 收口自 claim 固定带 `--wait 120`；不改 round/TTL/身份/回收规则，`--adopt`/PREFIRE 及非 done/其他 claim 调用不受影响。
- **`--adopt` 遇死 session 立即回收（2026-12-20）**：`claim … --adopt` 发现锁内 session 经查活为 `done` / `closed` / 不可达（非 `working|idle|waiting`）时，不等 TTL/短龄阈值直接走 reclaim 并写新 session；活跃 session 仍拒绝，真并行不破坏。
- **租约到期 ≠ 持有者死了（2026-12-18 补；item 91 加强）**：TTL 720s 比一次完整 QA（20–60 分钟）短，长跑 session 中途不续期也不会被误抢。现在的规则是：
  - 身份自动建立（item 91）：review/qa 的首个 `ticket-brief.sh`、首次 `round`/`renew`/`claim --adopt`，或非 PREFIRE `claim` 建锁/回收，都会把 `$ORCA_AGENT_SESSION_ID` 记进 `<锁>/session`（`status` 只读不写；过期无主旧锁维持旧逻辑）；
  - `claim` 在锁超龄时先读这个 session id，用 `orca agent show <id>` 查它是否还活着：只有还能动的状态（`working` / `idle` / `waiting`）才算活着、**不回收**（打印「活跃 session …，不回收」并 exit 1），**超过 TTL 甚至硬上限也一样不回收**；`done`、`isn't open` 等死 session 立即回收（`--adopt` 同样）；未知文案、没有 session 文件按死/不可判定走 TTL 回收（失败方向回到旧行为，绝不永久卡死节点；硬上限只兜底这类不可判定锁）；
  - 因此**不再要求开工先续一次 `renew`**：身份由首个动作自动写下，之后即使忘续、租约过期，活跃 session 也不会被别的 session 回收；收工仍带 `--round` `release`，锁目录连同 session 文件一起删除。
  - **租约过期后本人仍可自救（2026-12-18）**：`renew --round` 在 heartbeat 超过 TTL 时，若锁内 session 就是调用者的 `$ORCA_AGENT_SESSION_ID`，允许续期并重置 heartbeat（无 session 文件或不是本人仍拒绝）。落票流程为 `round` → 改票 → `ticket.sh … --round R` → `release --round R`；`renew --round R` 仅可选自检，不是前置。
  - **查活是主判据（2026-12-18）**：`round`、`ticket.sh --round` 写入口、`runtime-rollback`/`runtime-health` 的锁判定都认同一口径——租约过期但锁内 session 是本人（或仍活着）就放行/视为持锁；只有他人 session 或旧锁才 fail-closed。`renew` 因此从「固定流程」降为「可选自检」。
  - **round/release 归属守卫（2026-12-18）**：锁内有 session 文件且调用者设了 `$ORCA_AGENT_SESSION_ID` 时，两者不一致直接拒绝（「round 属于另一个 session」），防止 A 用 B 的 round 落票或删 B 的锁；无 session 文件的旧锁维持现状。
  - **裸 release 安全护栏（item 92）**：不带 `--round` 的 release 只允许 owner 本人释放有主锁，或无 session 的调用者释放无主预抢/旧锁（watcher 失败回收用）；非 owner / 无 session 调用者不放有主锁，带 session 的调用者不放无主锁（防止上一轮 session 误删下一轮的预抢锁）。正常收口一律带 `--round`。
  - TTL 仍是 crash 后的兜底窗口，维持 720s（不是调大）——持有者活着的情况已经由 session 查活保护，不需要用长 TTL 来兜。

### 5.9 事件驱动加速（默认常驻）：`scripts/ticket-watch.sh`

定时扫描是兜底；想让「评审完 → 立刻叫 QA」从分钟级压到秒级，由本地监听器负责。`init-project.sh` 默认配置并拉起它（`--watcher auto`：项目在 `~/Documents`、`~/Desktop`、`~/Downloads` 下走 zshrc 网关，否则走 launchd；`--no-watcher` / `--watcher none` 可关闭）。五个常驻流水线 Bot 共用一个 checkout，票状态就在这台机器上被改，所以**文件变更就是事件**，不需要 GitLab / GitHub webhook。

> **`autostart=0`**：`init-project.sh --watcher none` / `--no-watcher` / `--no-start` 会在 `~/.orca/ticket-watch/<slug>.conf` 写 `autostart=0`。zshrc 网关块与全局 `watcher 守护`（`GUARD_PRECHECK` + `WATCHER_GUARD_PROMPT`）都按行精确匹配 `^autostart=0$` 跳过该 conf（注释行/带空格行不误判），不会被自动补起；launchd 模式在 none/no-start 下写禁用自启的 plist（`RunAtLoad=false`/`KeepAlive=false`）且不 bootstrap，`--watcher none` 会移除已有 launchd plist；`--watcher auto` 不带 none/no-start 时仍自动补起。`sync-project.sh`（`init-project --sync`）与 `sync-runtime.sh` 保留该键。

```bash
# 1. 写配置（每项目一份；init-project.sh 会自动生成）
cat > ~/.orca/ticket-watch/acme-api.conf <<'EOF'
project=/Users/me/work/acme-api
default_branch=main
# autostart=0   # 可选：显式 --watcher none / --no-start 写入，watcher 守护与 zshrc 网关跳过
dev=<dev automation uuid>
review=<review automation uuid>
qa=<qa automation uuid>
merge=<merge automation uuid>
spec=<spec automation uuid>   # 可选：把 needs-spec-rework 也接进来
interval=2
log=/Users/me/.orca/ticket-watch/acme-api.log
EOF

# 2. 先观察：只打印会触发什么，不真的跑
./scripts/ticket-watch.sh --config ~/.orca/ticket-watch/acme-api.conf --dry-run

# 3. 常驻
./scripts/ticket-watch.sh --config ~/.orca/ticket-watch/acme-api.conf
```

行为要点：

- 只在新状态**变成** `ready-for-agent` / `changes-requested` / `in-review` / `review-approved` / `ready-to-merge` / `needs-spec-rework` 时触发；重复保存同一状态不会重复触发。
- 首次运行只记录现状（seed），不会补触发历史票。
- 触发前先 `scan-claim.sh claim`；抢不到锁不丢事件：保留旧状态、下一轮重试（首次与每 60s 记一行，超过 900s 记 ALERT），不会和定时扫描撞车。
- dev 闸门拦住记 `pending-gate`（状态先落盘，交给定时扫描兜底，同时按 `TICKET_WATCH_GATE_RETRY_SECONDS` 默认 60s 重试补触发）；等待超过 `TICKET_WATCH_GATE_ALERT_SECONDS`（默认 900s）写一行 `ALERT … pending-gate 已等 Ns`，只告警一次、**不停止重试**（item 92）。
- 触发失败立刻释放锁，避免白等 12 分钟 TTL。
- **票变 `done` 的 done 事件（已提交、非首次 seed）**做两件互相独立的事，任一项失败都只记日志、不阻止 `status.tsv` 落盘：
  - **回流兜底**：取票号、票面 `**MR:**` 链接（归一为 iid）与票面 done 提交 sha，调 `post-merge-followup.sh notify --trigger watch --project <项目> --ticket <NN> [--mr <iid>] [--commit <sha>] --ticket-file <票文件>`（同票号跨 feature 目录时由 `--ticket-file` 锁定真实 done 票）。评估器内部去重（merge-butler 已发过返回 `duplicate`；发送失败留 `pending`）；watcher **不直接发 handoff、不写 `post-merge-followup.tsv` 去重账本**。日志 `FOLLOWUP notify ...` / 失败 `FOLLOWUP-WARN notify ...`。
  - **解阻塞候选扫描**：本轮有票变 done 且本轮尚未发生过 dev 路由触发时，用 `ticket.sh next --local` 找可派候选，找到则走既有 `dev_gate` + `fire dev`；闸门拦截或锁忙都记 `pending-gate`（key 为候选票路径 + `ready-for-agent`，由既有 `retry_gated` 补触发）；无候选静默（不写 `pending-gate`、不刷 `gate-skip`）；同一 done 轮只触发一次，后续轮不重复，seed 的 done 不触发。`TICKET_WATCH_DONE_UNBLOCK=0` 一键关闭此项（默认开启），不影响回流兜底与 `retry-pending`。日志 `DONE-UNBLOCK ...` / `DONE-UNBLOCK-WARN ...`。
- 每轮 `pass()` 调一次 `post-merge-followup.sh retry-pending --project <项目>` 处理到期的 `pending` 行；无 pending 文件/无到期行时无额外日志、不调 orca（开销仅为读空文件）。
- **只覆盖本机这个 checkout 的变化**；别的机器推上来的状态仍由定时扫描接住。两者叠加是安全的，锁保证互斥。

**自检（不碰真实 Orca、不碰真实项目）：**

```bash
./scripts/tests/test-ticket-watch.sh        # 172 个断言：路由、去重、抢锁、失败释放、env 清洗、pending-gate ALERT、常驻、done 回流兜底/retry-pending、解阻塞候选扫描、失败隔离、结构断言
```

它用夹具项目 + 桩 `orca` / `scan-claim.sh`，只验证监听器自己的逻辑，不触发任何真 automation；测试进程的 `HOME` / `TICKET_WATCH_STATE` 都指向临时目录，并在结束断言生产 `~/.orca` 关键 state 的 sha256 前后一致（item 92）。

`scripts/ticket-watch.sh` 已在 `RUNTIME_TOOLS` 内，由 `sync-runtime.sh` 装到 `~/.orca/bin/ticket-watch.sh`（改完需 sync-runtime 并按本机项目配置逐个重启常驻 watcher 才生效）。`scripts/init-project.sh` 生成的 zshrc gateway 块与 launchd plist **幂等更新**：重复跑不会重复追加，且始终指向当前 `$HOME/.orca/bin/ticket-watch.sh`（脚本路径变更时原位替换）。

launchd 常驻（`~/Library/LaunchAgents/local.orca.ticket-watch.<slug>.plist`，由 `init-project.sh` 生成）：

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
  <key>Label</key><string>local.orca.ticket-watch.acme-api</string>
  <key>ProgramArguments</key><array>
    <string>/Users/me/.orca/bin/ticket-watch.sh</string>
    <string>--config</string><string>/Users/me/.orca/ticket-watch/acme-api.conf</string>
  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>EnvironmentVariables</key><dict>
    <key>PATH</key><string>/Applications/Orca.app/Contents/Resources/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin</string>
  </dict>
  <key>StandardOutPath</key><string>/Users/me/.orca/ticket-watch/launchd.acme-api.log</string>
  <key>StandardErrorPath</key><string>/Users/me/.orca/ticket-watch/launchd.acme-api.log</string>
</dict></plist>
```

```bash
launchctl load  ~/Library/LaunchAgents/local.orca.ticket-watch.acme-api.plist
launchctl unload ~/Library/LaunchAgents/local.orca.ticket-watch.acme-api.plist   # 停
```

macOS 11+ 也可以用 bootstrap / bootout（本机就是这么装的）：

```bash
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/local.orca.ticket-watch.acme-api.plist
launchctl bootout   gui/$(id -u)/local.orca.ticket-watch.acme-api
```

验证常驻真的生效：

```bash
launchctl list | grep ticket-watch    # 第一列是 PID；变 - 说明进程退出了
kill -9 <pid> && sleep 12             # 模拟崩溃；KeepAlive 应在 10 秒内拉起新 PID
tail -3 ~/.orca/ticket-watch/launchd.log
```

### 5.9.1 停滞巡检与告警：`stall-watch` → `stall-notify` → `chief 停滞告警` automation

`scripts/stall-watch.sh`（只读 watchdog）每隔 60s 扫登记项目的 `.scratch/*/issues/*.md`，把「票停住但接手方不在动」写成 `~/.orca/ticket-watch/stall.log` 的 `STALL ...` 行，冷却与去重状态记在自己的 state 文件里。**新 STALL 的判据 = idle 超该状态阈值 + 接手方缺席（无活 worker / 无新鲜锁）+ 票级冷却已过**；票状态变化算新 episode，立即告警。每个真正写出的 STALL 调用一次 `STALL_NOTIFY_CMD`，把 owner 通知接到下面这条链路：

```
stall-watch.sh --(STALL_NOTIFY_CMD, 每写一行 STALL 一次)--> stall-notify.sh --(全局 min_interval, orca automations show enabled 检查, orca automations run)--> 停滞告警 · chief automation
                                                                                                  └─ 在 chief 与 owner 的 Home Chat 回报 1–3 行
```

- **按票冷却只有一个主人**：`stall-watch.sh`。它按 `(项目, 票)` 在 `stall-cooldown.tsv` 记冷却、`first_seen`、`last_notify`；`stall-notify.sh` 只有全局 `min_interval`（默认 60s）安全阀，不做第二份按票状态、不写按票账本。
- **每张票每轮归入一个状态**（只巡检 `in-progress` / `in-review` / `review-approved` / `changes-requested` / `ready-to-merge`）：
  - `STALL`：超阈值、接手方缺席、且冷却已过（或这是新 episode）→ 写 `STALL project=… ticket=… status=… idle=…s reason=… hint=…`、记 `stall-alerts.tsv` 的 key、调 notify 一次。
  - `DEFER`：同票同状态在冷却期内复发 → **不写 STALL、不 notify**，只在 stderr 落一行 `DEFER ... waited=…s cooldown=…s` 诊断；`stall-alerts.tsv` 仍只挂本 episode 的 1 条 key（reason 变化时替换为新 key），`first` 保持本 episode 首次告警时间。
  - `PAUSED`：超阈值但接手方在场（活 worker / 新鲜锁）→ 只在「上一轮是 STALL/DEFER」时写一次 `PAUSED project=… ticket=… status=… reason=接手方在场`，删 `stall-alerts.tsv` 的 key（不再算未恢复），但**保留冷却账本**（`first_seen` / `last_notify` 不动）。
  - `RECOVERED`：idle 回落到阈值以下、票文件消失、或状态变成不巡检的值 → 写 `RECOVERED …`、删 key。
- **账本清理规则（定死）**：只有「票文件消失」和「状态变成不巡检的值（`done` / `hold` / `ready-for-agent` / `needs-*` / 无 Status）」删 `stall-cooldown.tsv` 整行——下次进巡检状态是新 episode，立即告警；`PAUSED` 与「idle 回落」**都不清账本**（锁闪断不再 flood 就靠这条：idle 回落后再超阈值，900s 内只记 `DEFER`）。状态变化本身是新 episode，立即 STALL + notify，账本的 `status` / `first_seen` / `last_notify` 一起前移，不受冷却限制。
- **三个 state 文件**（都在 `$STALL_STATE_DIR`，默认 `~/.orca/ticket-watch/`）：
  - `stall-alerts.tsv`：两列 `key<TAB>first_epoch`，key = `project|rel|status|reason`，first 是本 episode 首次告警时间（格式与语义未变，chief automation 直接 `cat` 它）。
  - `stall-cooldown.tsv`：票级冷却账本，六列 `project<TAB>rel<TAB>status<TAB>first_seen<TAB>last_notify<TAB>last_idle`。缺行即无冷却；升级后首次运行若账本缺失而 `stall-alerts.tsv` 已有同 key，按「已告过」补账本、不补通知。列数/时间非法的行跳过并记 `WARN cooldown_row_invalid`。
  - `stall-anomalies.tsv`：`anomalous_idle` 限频状态，四列 `project<TAB>rel<TAB>raw<TAB>clamped`（每票每异常 episode 一行，可用 `STALL_ANOMALIES_FILE` 覆盖）。`age` 回正常区间或票消失时清该票行；之后再异常重新记一次 `WARN anomalous_idle`。钳制行为不变（负→0、>2592000→2592000），STALL 行仍用钳制后的 `idle=`。

- **`STALL_NOTIFY_CMD`（stall-watch.sh）**：以 `bash -c` 执行；通过环境变量传 `STALL_PROJECT` / `STALL_TICKET` / `STALL_STATUS` / `STALL_IDLE` / `STALL_REASON` / `STALL_HINT` / `STALL_STATE_DIR` / `STALL_LOG` / `STALL_ALERTS_FILE`。`DEFER` / `PAUSED` / `RECOVERED` 不调用；超时默认 20s（`STALL_NOTIFY_TIMEOUT`）；命令返回非 0 / 超时只在 `stall.log` 记 `NOTIFY fail rc=<rc> ...`，巡检继续、不循环重试。
- **`stall-notify.sh`**：无模型脚本，只取 `stall.conf` 的 `automation` 与 `min_interval`。窗口内跳过记 `NOTIFY throttled ...`（连 `orca automations show` 也不调）；限频之后、`run` 之前调 `orca automations show <id> --json` 查 `result.automation.enabled`：`enabled=false` 记 `NOTIFY skipped automation=<id> ... reason=automation disabled` 并 `exit 0`（不调 `run`、不写 `stall-notify.last`）；`show` 失败 / 输出非 JSON / `ok=false` / 有 `error` / 无 `automation` 记 `NOTIFY skip automation=<id> ... reason=无法确认 automation 启用状态` 并 `exit 1`（不调 `run`）；`enabled=true` 才调 `orca automations run <id> --json`：成功写 `stall-notify.last` 并记 `NOTIFY triggered ...`；失败记 `NOTIFY fail rc=<rc> automation=<id> ...` 并 `exit 1`；缺 automation 记 `NOTIFY fail rc=2 automation=missing`。恢复告警：`orca automations edit <automation-id> --enabled --json`（或 UI 重新启用「停滞告警 · chief」）。
  一份 `stall.conf` 两个脚本各取自己的键，互不认识的键静默忽略（完整键表）：
  ```ini
  # ~/.orca/ticket-watch/stall.conf
  automation=<停滞告警 automation uuid>             # 停滞告警 · chief（stall-notify）
  min_interval=60                                   # 全局限频窗口秒（stall-notify）
  # 以下归 stall-watch：分状态阈值 + 票级冷却
  progress_seconds=600    # in-progress（等 dev worker/会话）
  review_seconds=600      # in-review（等 review 会话/锁）
  qa_seconds=900          # review-approved（等 QA）
  dev_seconds=600         # changes-requested（等 dev）
  merge_seconds=900       # ready-to-merge（等 merge）
  renotify_seconds=900    # 同票冷却窗口（票级去重只有这一份）
  ```
  优先级 **env > `stall.conf` > 默认**（默认 600/600/900/600/900，冷却 900）。env：`STALL_PROGRESS_SECONDS` / `STALL_REVIEW_SECONDS` / `STALL_QA_SECONDS` / `STALL_DEV_SECONDS` / `STALL_MERGE_SECONDS` / `STALL_RENOTIFY_SECONDS`；notify 侧 `STALL_ALERT_AUTOMATION` / `STALL_NOTIFY_MIN_INTERVAL`。非法值（非整数 / 负数 / 0）回落默认并记 `WARN conf_invalid key=… value=… using=…`，**0 不表示关掉巡检或冷却，`renotify_seconds=0` 也不表示关闭冷却**；要放宽某状态就把阈值设大、要拉长冷却就把 `renotify_seconds` 设大。conf 路径用 `STALL_CONF`（默认 `~/.orca/ticket-watch/stall.conf`），改完重启 stall-watch 生效。
- **`stall.conf` 不是 `ticket-watch.sh --config` 的配置**：它是 `stall-watch.sh` / `stall-notify.sh` 的配置。把它传给 `ticket-watch.sh --config` 会得到「配置里有未知键：…」/「配置里缺 project=」（`gate.log` 里出现这两行就是有人这么用了）。`ticket-watch` 自己的配置是 `~/.orca/ticket-watch/<slug>.conf`。
- **注册表 vs 显式 `--project`**：默认扫描只认 `~/.orca/bot-projects.md`（或 `ORCA_BOT_PROJECTS`）里**路径确实存在**的项目，路径不存在的行跳过（`--dry-run` 时 stderr 一行 `SKIP registry_path_missing`）；注册表缺失/不可读且没带 `--project` → `stall.log` 记 `ERROR registry_missing`，`--once` exit 2、常驻只记一次并继续。显式 `--project <绝对路径>` **信任调用方、不查注册表**，这是测试 / e2e 用未登记临时项目的正确姿势，但临时项目**必须配临时 state**（见下面 e2e 段）。
- **`停滞告警 · chief` automation**（id 见 `stall.conf`）：bot `chief-butler`，runs-in/results-to chief 与 owner 的 Home Chat，prompt 只读（`tail stall.log` + `cat stall-alerts.tsv`，有未恢复 STALL 用中文 1–3 行报票号/卡点/持续时长/证据，全部恢复只回「已恢复」；不改票、不抢锁、不开 item、不发消息）。低影响 trigger `0 4 * * *`（Asia/Shanghai）仅作占位，实际由 `stall-notify.sh` 的 `orca automations run` 触发。
- **常驻启动 / 重启**（只重启 stall-watch，不必动各项目的 ticket-watch；全局 `watcher 守护 · ticket-watch/stall-watch 自动补起` automation 每 3 分钟会补起缺失的 watcher）：sync 不会杀进程，改完脚本或 conf 必须手动重启；重启前先记旧 PID 与命令行作回滚依据：
  ```bash
  pgrep -fl stall-watch.sh                          # 确认旧实例已退，避免同 state 多实例
  ps -p <旧pid> -o pid=,lstart=,command=            # 记下来：回滚就是按这条命令再起一个
  STALL_NOTIFY_CMD="$HOME/.orca/bin/stall-notify.sh" nohup "$HOME/.orca/bin/stall-watch.sh" \
    >>"$HOME/.orca/ticket-watch/stall-watch.out" 2>&1 &   # 别丢 stderr：DEFER / SKIP 诊断行只在这里
  ps eww -p <新pid> | tr ' ' '\n' | grep '^STALL_'   # 确认环境变量在进程里
  pgrep -f 'stall-watch\.sh' | wc -l                # 必须是 1（macOS pgrep 没有 -c）
  tail -1 ~/.orca/ticket-watch/stall.log            # 启动行：notify=…、五个阈值、冷却=…s
  ```
  macOS 上 `ps eww` 常读不到别的进程的环境；此时以启动行的 `notify=…` 为准，那是进程启动时从环境读到的值。重定向到 `stall-watch.out`（追加）是为了留 `DEFER ... waited=…s cooldown=…s` 这类只在 stderr 的诊断行；`>/dev/null` 会把它们丢掉。**同一 `STALL_STATE_DIR` 只跑一个实例**：重启前用 `pgrep -fl stall-watch.sh` 确认旧实例已退（上面的 `wc -l` 必须是 1）；多实例会非原子写 `stall-cooldown.tsv` / `stall-alerts.tsv`，而且不带 notify 的实例会推进冷却、导致**静默漏报**。代码层面已有守卫：启动即 `mkdir $STALL_STATE_DIR/.stall-watch.lock`（可用 `STALL_LOCK_DIR` 覆盖），第二个实例 stderr 一行 `another instance holds … (pid=N)` 后直接退出（`--once` / `--dry-run` 退出码 2，不写 state、不 notify）；持锁进程已死时记 `WARN stale_lock`，通过接管 guard + 原子 rename 只允许一个竞争者替换残锁（并发接管不互删锁）；锁存在但 pid 不可读/半写（空文件、非数字、刚 mkdir 尚未落盘）先有界等待，仍不可读按占锁退出 rc=2（不写 state、不 notify、不 fail-open）；`lock_take` 写 pid/started 失败会清理锁目录并按占锁失败退出（不置 `LOCK_HELD`）；只有 state 目录/锁目录明确不可建（无主）时才记 `WARN lock_unavailable` 并照常巡检。**锁存在但不可读不再 fail-open**，避免双实例同时写 state / notify。
- **数据卫生（WARN / ERROR 都落 `stall.log`）**：
  - `WARN anomalous_idle … raw=…s clamped=…s`：票 mtime 在未来按 0 记、超过 30 天（2592000s）按 2592000 记，STALL 行的 `idle=` 用钳制后的值。**每票每异常 episode 只记一次**（状态持久化在 `stall-anomalies.tsv`，可用 `STALL_ANOMALIES_FILE` 覆盖）；`age` 回正常区间或票消失后清 episode，再异常重新记一次，不再每轮每票刷屏。
  - `WARN workers_unavailable`：`orca orchestration worker-list` 失败，本轮降级只看 mtime（每轮最多一条）。
  - `WARN automations_unavailable`：`orca automations list` 失败，本轮降级、告警原因不含 automation 状态（每轮最多一条）；对应扫描 automation（待评审/待验收/待合并）未启用或未找到时，STALL 的 `reason=` 追加「（待评审/待验收/待合并扫描 · <项目> 未启用|未找到）」。
  - `WARN conf_invalid` / `WARN cooldown_row_invalid` / `ERROR registry_missing` / `ERROR alerts_unwritable` / `ERROR cooldown_write` / `ERROR anomalies_write`：配置非法、账本坏行、注册表缺失、state 不可写；`--once` 遇到 critical 错误退出码非 0。每轮 stderr 里未归类的错误也逐行以 `ERROR` 前缀追加进 `stall.log`。
  - `DEFER` 与 `--dry-run` 的 SKIP 说明是诊断行，只走 stderr（常驻重定向文件如 `stall-watch.out` / watcher 守护拉起的 `stall.out`），不进 `stall.log`。
- **排障**（全看 `stall.log`）：
  ```bash
  tail -n 30 ~/.orca/ticket-watch/stall.log                 # STALL / PAUSED / RECOVERED / NOTIFY …
  grep -E ' WARN | ERROR ' ~/.orca/ticket-watch/stall.log   # 卫生警告与 stall-watch 自身错误
  cat ~/.orca/ticket-watch/stall-alerts.tsv                 # 当前未恢复 key（空=全部恢复）
  cat ~/.orca/ticket-watch/stall-cooldown.tsv               # 票级冷却账本：last_notify 决定还要等多久
  cat ~/.orca/ticket-watch/stall-anomalies.tsv              # 当前 anomalous_idle episode 去重状态
  cat ~/.orca/ticket-watch/stall-notify.last                # 上次真正触发 automation 的 epoch 秒
  cat ~/.orca/ticket-watch/stall.conf                       # automation / 限频 / 阈值 / 冷却
  ```
  判读：
  - 同票同状态只该出现 1 行 `STALL`，其后是 stderr 的 `DEFER`；`stall-cooldown.tsv` 里该票 `last_notify` 距今 < `renotify_seconds` → 冷却中，正常。
  - 卡住却完全没有 `STALL`：查 `stall-cooldown.tsv` 是否有该票（`PAUSED` / idle 回落会保留行，900s 内不再报），以及 `stall-alerts.tsv` 是否还挂着上一条 key。
  - 新 STALL 没通知：先看 `stall.log` 是否有 `NOTIFY fail`（rc=7 类看命令、rc=124 是超时），再看 `stall-notify.last` 是否在 60s 全局窗口内被限频，最后确认常驻进程带 `STALL_NOTIFY_CMD`（启动行 `notify=`）。
  - 看到 `NOTIFY skipped ... reason=automation disabled`：automation 被关闭，`stall-notify.sh` 不调 `run`、不写 `stall-notify.last`；需要恢复告警时执行 `orca automations edit <automation-id> --enabled --json`（或 UI 启用），下一个 STALL 就会触发。看到 `NOTIFY skip ... reason=无法确认 automation 启用状态`：`orca automations show` 失败或输出不可解析（`ok=false` / `error` / 无 `automation` / 非 JSON），先跑 `orca automations show <automation-id> --json` 核对 CLI 与 automation id，修好后下一个 STALL 重试。
  - `STALL` 的 `idle=` 出现 30 天量级：那是钳制值，看首次 `WARN anomalous_idle` 里的 `raw=` 才是真实 mtime；同票持续异常不再每轮记 WARN，`stall-anomalies.tsv` 里该票行未清就是仍在同一 episode。
  - 看到 `another instance holds <lock> (pid=N)`：先 `pgrep -fl stall-watch.sh` 与 `cat <lock>/pid`（默认 `~/.orca/ticket-watch/.stall-watch.lock/pid`，可用 `STALL_LOCK_DIR` 覆盖），确认哪个是该留的（带 `STALL_NOTIFY_CMD` 的那个，启动行 `notify=` 非 `none`），杀掉其余的再按上面的命令重启；`WARN stale_lock` 只是原子接管了残锁；`WARN lock_unavailable` 说明 state 目录/锁目录明确不可建（无主；巡检照常，先修目录权限）；若 stderr 指认 `(pid=unreadable)` 且 `.stall-watch.lock` 存在但 pid 空/非数字，说明锁目录半写或状态不明，按占锁退出（rc=2）处理：确认没有活实例后清残锁再重启，不要并发起两个实例。

  **e2e 必须用临时 state（默认四件套 + `stall-anomalies.tsv`）**：任何手工验证/单测/e2e 写 state 的命令（`stall-watch.sh`、`stall-notify.sh`）都必须把 `STALL_STATE_DIR` / `STALL_LOG` / `STALL_ALERTS_FILE` / `STALL_COOLDOWN_FILE` / `STALL_ANOMALIES_FILE`（需要时再加 `STALL_CONF`）指向临时目录，**绝不写**生产 `~/.orca/ticket-watch/stall.log` / `stall-alerts.tsv` / `stall-cooldown.tsv` / `stall-anomalies.tsv` / `stall-notify.last`；否则临时项目的假 key 会留在生产 state，永远等不到 `RECOVERED`、让告警一直挂着。若演示确实要触发真 automation，也在临时 state 下进行，结束后删临时目录；若曾写生产 state，必须用 `done` 票再跑一次 `--once` 触发 `RECOVERED` 清记录。
  ```bash
  T="$(mktemp -d)"
  STALL_STATE_DIR="$T/state" STALL_LOG="$T/state/stall.log" \
    STALL_ALERTS_FILE="$T/state/stall-alerts.tsv" STALL_COOLDOWN_FILE="$T/state/stall-cooldown.tsv" \
    STALL_ANOMALIES_FILE="$T/state/stall-anomalies.tsv" \
    STALL_NOTIFY_CMD="$HOME/.orca/bin/stall-notify.sh" ~/.orca/bin/stall-watch.sh --once --project <临时项目>
  # 临时 state 下 stall.log 记 STALL / NOTIFY ...；生产 state 不受影响；结束 rm -rf "$T"
  ```
  同一临时项目上演示冷却：固定 `STALL_NOW=<epoch>`（仅测试用）在同一 `STALL_COOLDOWN_FILE` 下连跑两轮，第二轮同一票同一状态只出现 `DEFER`（stderr），不写 `STALL`、不再调 notify。若要在临时 state 下直接测 `stall-notify.sh`，再补 `STALL_CONF=<临时 conf>`（或复制生产 `stall.conf` 到临时目录，只读 automation id）。
- **自检**（桩 `orca`，不触发真 automation）：`./scripts/tests/test-stall-watch.sh`（阈值/冷却/三态/升级兼容/隔离/单实例守卫/`anomalous_idle` 限频/卫生/notify 一次/超时）、`./scripts/tests/test-stall-notify.sh`（限频/失败/缺配置/配置解析/阈值键忽略/enabled 检查：先 show 再 run、disabled skipped、show 失败 skip、限频不调 show）。

### 5.9.2 合并后回流兜底 / done 解阻塞 / 去重账本排障

**合并后回流兜底**（`post-merge-followup.sh` 单点评估器）：`merge-once.sh` 在 CLOSE 成功后调一次 `notify --trigger merge`（主触发）；`ticket-watch.sh` 在票从非 `done` 变 `done` 时兜底调一次 `notify --trigger watch`（带 `--ticket-file` 锁定真实 done 票）。评估、去重账本、handoff 发送、pending 重试都只在 `post-merge-followup.sh`；两个调用方不直发 handoff、不写去重账本。评估器失败或超时只记日志/输出 `FOLLOWUP warn ...`，不改变合并结果，也不阻止 `status.tsv` 落盘。

**排障：**

- 看 watcher 日志里 `FOLLOWUP ...` / `FOLLOWUP-WARN ...` / `DONE-UNBLOCK ...` / `DONE-UNBLOCK-WARN ...` 行；`FOLLOWUP-WARN` 只表示评估器失败或发送失败留了 `pending`，下一轮 `retry-pending` 自动补发，不会重复通知。
- 去重账本在 `~/.orca/runtime/<项目目录名>/post-merge-followup.tsv`（每行含 key/state/first_seen/last_attempt/attempts/alerted/msg_id/reason；`POST_MERGE_STATE_DIR` 可覆盖目录，测试用）；`state=sent` 表示已通知、永不重发，`pending` 按 60s 退避重试（超过 900s 首次 ALERT 继续重试），`sending` 超过 600s 视为 stale 接管重试，重评不再命中置 `sent`（`resolved-on-retry`）不发。需要补发/排查时手工跑 `post-merge-followup.sh evaluate|notify|retry-pending --project <项目>`，不要删 watcher 的 `status.tsv`。
- 候选扫描不派工：确认 `TICKET_WATCH_DONE_UNBLOCK` 不是 `0`、`ticket.sh next --local <项目>/.scratch/<slug>/issues` 能出候选，并看 `~/.orca/ticket-watch/<key>/pending-gate.tsv`（闸门拦截或候选锁忙，按既有重试补触发）；普通状态变化的锁忙 defer 仍在 `pending.tsv`。
- **改 `ticket-watch.sh` 后先 `bash scripts/sync-runtime.sh`，再按 `~/.orca/ticket-watch/*.conf` 逐个重启本机常驻 watcher 才生效**（sync 不会自动杀进程）。

### 5.10 TCC 受限目录（`~/Documents` 等）的替代方案

如果仓库或项目目录在 `~/Documents`、`~/Desktop`、`~/Downloads` 下，launchd 进程会在两个地方被 macOS TCC 拒绝：

- 执行仓库里的 `ticket-watch.sh`：`Operation not permitted`；
- 读项目 `.scratch`：同样 `Operation not permitted`（符号链接不绕过，系统按解析后的真实路径判定）。

`~/Library/LaunchAgents` 下的 job 即使 `bootstrap` 成功也会反复退出（exit 126）。替代方案是让监听器跑在 Orca 自己的进程树里（继承 Orca 的访问权限）：

1. **常驻终端**：`orca terminal create --worktree path:<project> --command "$HOME/.orca/bin/ticket-watch.sh --config <conf>" --keep-open`
2. **zshrc 网关**（推荐，重启后也能自动拉起）：

```zsh
if [[ "$TERM_PROGRAM" == "Orca" ]] && ! pgrep -f 'ticket-watch\.sh --config' >/dev/null 2>&1; then
  nohup "$HOME/.orca/bin/ticket-watch.sh" --config "$HOME/.orca/ticket-watch/<slug>.conf" \
    >> "$HOME/.orca/ticket-watch/gate.log" 2>&1 &
fi
```

判断标记用 `TERM_PROGRAM=Orca`；`ORCA_AGENT_SESSION_ID` / `ORCA_ENVIRONMENT` 只在 agent 会话里有，普通终端没有。

### 5.11 QA 分级（T0 smoke / T1 standard / full）与预算计时器（`scripts/qa-tier.sh`，item 93）

> **QA 本地证据目录**：原始证据固定写到 `~/.orca/qa-evidence/<slug>/<ticket-id>/run-<n>/`（机器本地、不入库），票面 `## QA Evidence` 写绝对路径；禁止 `/tmp`、`/private/var/folders`（临时目录会被清理）。

Review 收口时按 `handoff.md` §4.7 定档，写进交接块 `- QA: smoke|full`。T0 只做单点检查（≤15 工具调用、≤5 分钟），T1 是默认的验收矩阵，full（T2）= T1 + 探索性/跨浏览器；`QA: smoke` 但 MR iid `% 10 == 0` 仍走 T1。合并门禁不变：CI 与 head SHA 复测不省。

`scripts/qa-tier.sh`（`RUNTIME_TOOLS` 部署到 `~/.orca/bin/qa-tier.sh`）是纯只读脚本：不改票面、不改 `Status:`、不自动升/降档；`sync-runtime.sh` 同步到所有 Bot 的 `qa-butler/phases/` 与 `init-project.sh` 的 QA prompt 已接入。
- **分档建议**：`qa-tier.sh suggest --ticket <票文件> --repo <项目目录> --base <base> --head <head> --ci green [--json]`（或 `--numstat <file|->` / `--diff-stat <file|->`，票面有 `**MR:**` 自动解析 iid；`--iid`/`--surface` 可覆盖）。
  - 与 review 同一 numstat 口径：非测试文件（`test/`、`tests/`、`__tests__/`、`spec/`、`*.test.*`、`*.spec.*`、`test_*`、`*_test.*` 不计）≤30 行且 ≤2 文件；敏感路径（auth/payment/migration/schema/infra/CI/manifest/secret/delete 等）、新增依赖、视觉变化（UI 面未 `--ui-copy-only`）、CI 非 green、iid `%10==0`、review `- QA: full`/未知 → `tier=T1` 并输出 `reasons=…`；显式 `--release`/`--high-risk`/`--exploratory`/`--cross-browser` → `tier=full`。
  - 输出 key=val：`tier`、`tier_label`、`budget_seconds`、`budget_tool_calls`、`review_suggest`、`surface`、`iid`、`non_test_files`、`non_test_lines`、`test_files`、`smoke_eligible`、`reason`、`reasons`、`max_lines`、`max_files`；`--json` 输出同字段 JSON。退出码 0（建议已生成）/2（用法输入错）。
- **预算计时器**：`qa-tier.sh budget --started-at <epoch> --tier <T0|T1|full> [--now <epoch>] [--label <票号>] [--log <file>] [--json]`。
  - 默认预算：T0 300s（5 分钟）、T1 1800s、full 3600s；`--budget-seconds` 或 `QA_TIER_*_BUDGET_SECONDS` 可覆盖；输出 `elapsed_seconds`/`remaining_seconds`/`exceeded`/`action`/`upgrade_to`。
  - 未超预算 exit 0（`action=continue`）；超预算 exit 1：T0 → `upgrade_to=T1`、T1 → `upgrade_to=full`、full → `action=finish`。超时结果写进 `## QA Evidence` 或 `--log`（只写证据/日志，不写 `Status:`）。
  - 规则接线：`qa-butler/phases/intake.md` 定档先跑 `suggest`；`qa-butler/phases/execute.md` 开档/长跑跑 `budget`，超预算立即按 `upgrade_to` 升档并记录；`init-project.sh` 的 QA automation prompt 同步上述命令。旧 live automation prompt 需按新模板重建/编辑才带上新文案（脚本与 phases 由 sync-runtime 部署）。
  - 自检：`./scripts/tests/test-qa-tier.sh`（numstat 边界/测试文件排除/敏感面/票面与 iid/视觉/CI/full/输入格式/budget 超时与日志/用法错）+ `test-bot-write-paths.sh` 静态接线断言。

### 5.12 回报分类与收口校验（`scripts/report-classify.sh` / `report-check.sh`）

worker 完成回报由两个纯脚本确定性校验，不靠模型读信封：
```bash
bash "$HOME/.orca/bin/report-classify.sh" <回报 body 文件或消息原文文件>
# class=done|question|blocked|failed|unknown
# route=close|question|escalate|reject   reply=forbidden|allowed   reason=status: <值>
bash "$HOME/.orca/bots/dev-butler/scripts/report-check.sh" <回报 body 文件或消息原文文件>
# rc=0：tdd/design-delta 齐全 且 body status: done|succeeded；rc=1：missing:/empty: 或 classify: route=… 拒绝收口
```
- `report-classify.sh`（`RUNTIME_TOOLS` 安装到 `~/.orca/bin/`）：只按 body 的 `status:` 行分类——`done|succeeded` → `route=close`（`reply=forbidden`，完成回报禁止 reply）、`question` → `route=question`（查/问人）、`blocked|failed` → `route=escalate`（升级）、缺失/沙行/未知 → `route=reject`（退出 1 并 stderr 提示拒绝收口）。`question` 信封里的 `status: done` 仍归 `done`。
- `report-check.sh` 在收口前调用 `report-classify.sh`（`REPORT_CLASSIFY_BIN` 可覆盖，默认找仓内 `../../scripts/report-classify.sh` 或 `~/.orca/bin/report-classify.sh`）；非 done 退 1，monitor 不得写 `## 交接` / 状态，按 route 分流（见 `dev-butler/phases/monitor.md`）。
- 自检：`./scripts/tests/test-report-check.sh`（字段校验 + 分类全枚举/route/done 禁止 reply/question 信封 done/缺失沙行 + report-check 接线 + monitor 静态文案）。

### 5.13 通知闸门（notify gate，item 89）

`scripts/notify.sh gate --project <dir> --node <node> --mode notify|scan` 是只读闸门（不 clear/drop/不改标记）：
- `--mode notify`：有 pending manual/failure 标记 → exit 0（`GATE-PENDING`，放行通知 run）；无 → exit 1（`GATE-NONE`）。
- `--mode scan`：有 pending 标记 → exit 1（`GATE-BLOCK`，挡 SCAN）；无 → exit 0（`GATE-PASS`，正常放行）。

接线（不靠 automation prompt 第一句）：
- `scan-claim.sh claim` / `claim-stale` 入口在 manual / 读失败路径内置闸门：有 pending 标记时 plain precheck 仍 exit 0 放行通知 run（不 claim、不写快照、不清标记）；session `claim … --adopt` 一律 exit 1 拒绝直接进 SCAN（提示先 `notify.sh list` → 发通知 → `clear`）。通知 run `clear` 消费标记后正常 claim；`drop` 清过期标记原语义不变；`gate` 本身不误清标记。
- `dev-butler/scripts/dispatch-once.sh` 派工前跑 `notify.sh gate --node dev --mode scan`，有 pending 标记直接跳过（不建 worktree/worker）。
- 现有 automation precheck 命令无需修改（dev 走 dev-precheck→scan-claim claim，其余走 scan-claim claim，入口已内置）。
- 自检：`./scripts/tests/test-notify.sh`（gate 只读/不清标记/notify 放行/scan 挡/failure 优先）与 `./scripts/tests/test-scan-claim.sh`（pending 时 precheck 放行通知 run、`--adopt` 被拒、clear 后正常 claim）。

### 5.14 模型配置单一源（`scripts/model-config.env`，item 90）

模型只在一处定义：`scripts/model-config.env`（`sync-runtime.sh` 的 `RUNTIME_TOOLS` 部署到 `~/.orca/bin/model-config.env`）：
- 基础模型：`MODEL_DEEPSEEK_FLASH` / `MODEL_HY4_FLASH` / `MODEL_SPEC_FLASH` / `MODEL_ARCHITECT` / `MODEL_DESIGN`；
- worker 默认：`WORKER_AGENT`（默认 `opencode2`）/ `WORKER_MODEL`（`dev-butler/phases/dispatch.md` 指向本文件）；取值优先级（agent / model 各自独立，高 → 低）：`--agent`/`--model` 显式一次性覆盖（不写回配置）> dev-butler Bot 设置（`agent` + `launch.model`，只读 Orca profile `profile-state.db` 的 `botsNewerAgents`，字段缺失/为空/读取失败静默回退）> `WORKER_AGENT`/`WORKER_MODEL`。`dev-butler/scripts/dispatch-once.sh` 按该优先级默认读取；DB 路径可用 `ORCA_BOT_DB`（显式文件）或 `ORCA_DATA_DIR` / `ORCA_PROFILE` 覆盖；
- 各 Bot 期望：`DEV_BOT_MODEL` / `QA_BOT_MODEL` / `REVIEW_BOT_MODEL` / `MERGE_BOT_MODEL` / `SPEC_BOT_MODEL` / `ARCHITECT_BOT_MODEL`+`ARCHITECT_BOT_EFFORT`（`high`）/ `DESIGN_BOT_MODEL` / `CHIEF_BOT_MODEL`（空=不限制）；
- 各项目 automation 角色：`FRONTIER_SCAN_MODEL` / `REVIEW_SCAN_MODEL` / `QA_SCAN_MODEL` / `MERGE_SCAN_MODEL` / `SPEC_SCAN_MODEL` / `NIGHTLY_SCAN_MODEL`（`init-project.sh` 默认值读这些；`--model`/`INIT_MODEL` 或 `--spec-model`/`INIT_SPEC_MODEL` 可显式覆盖）；
- 全局 automation 角色：`CHIEF_PLAN_MODEL` / `WATCHER_GUARD_MODEL` / `SHADOW_MODEL`（`init-global.sh` 默认值读这些；`--shadow <slug>` 时用 `SHADOW_MODEL`）。

> 全量落点清单（Bot / automation / worker / 全局默认）与现行矩阵见 [`bot-model-plan.md`](./bot-model-plan.md) §10；每次改模型后同步更新该文档 §10 与 §9。

改模型步骤（只改单一源，不静默回退）：
1. 编辑 `scripts/model-config.env` → 提交 → `./scripts/sync-runtime.sh`（安装 `~/.orca/bin/model-config.env`，并检查 `--check`）。
2. worker/init-project 默认随源生效；live automation 仍需逐条改（Orca 不读本地文件）：
   ```bash
   # 每个登记项目的 5 条角色 automation（名称 <角色> · <slug>）
   orca automations edit <Frontier-id> --model "$FRONTIER_SCAN_MODEL"
   orca automations edit <review-id>   --model "$REVIEW_SCAN_MODEL"
   orca automations edit <qa-id>       --model "$QA_SCAN_MODEL"
   orca automations edit <merge-id>    --model "$MERGE_SCAN_MODEL"
   orca automations edit <spec-id>     --model "$SPEC_SCAN_MODEL"
   ```
   Bot launch 模型用 `orca bot set --bot <bot> --model <id>`（architect 另加 `--effort high`；chief 留空不限制）；本机 `qa-butler` / `merge-butler` 的 Bot 默认引擎是 `opencode`（v1），其余为 `opencode2`；当前 bot list 不回显 model/effort。
3. 只读核对：`runtime-health.sh --check`（部署副本 `~/.orca/bin/runtime-health.sh --check`）：
   - 读取 live `orca automations list --json`（比对 `bot.agentSetup.launch.model` 与角色期望）与 `orca bot list --json`（探测可读字段；不回显 model/effort 时逐条 `UNVERIFIABLE bot=…` 明列，不假装通过）；
   - 输出 `OK automation=… model=…` / `DRIFT automation=… expected=… actual=…` / `UNVERIFIABLE …`；
   - `models-check: result=ok` exit 0；`result=drift` exit 1（只告警不改配置）；`result=unverifiable` exit 3（live 读不到/无 automation）；`error=config-missing` exit 2。
   - 该模式只读，不写 `switch-log.md`。自检：`./scripts/tests/test-runtime-ops.sh` 的 `models-*` 用例（一致/漂移/不可核/缺配置）。
4. 更新文档：改 [`bot-model-plan.md`](./bot-model-plan.md) §10 对应行，并在 §9 追加一行「日期 | 对象 | 旧 → 新 | 原因」。

### 5.15 dev 并发的单一来源（`override.md`）

dev 并发只由 `~/.orca/portfolio/override.md`（不在仓库里）与 `DEV_MAX_WORKERS` 决定；plan 只是建议。指令语法、优先级、`0` 的区别与契约用例表以 [`chief-butler/refs/plan-contract.md`](./chief-butler/refs/plan-contract.md) 为唯一权威，决策见 [`docs/adr/0001-dev-wip-single-source.md`](./docs/adr/0001-dev-wip-single-source.md)。这里只写运维动作。

调并发（改文件即生效，不用重启）：

```bash
PF="${PORTFOLIO_DIR:-$HOME/.orca/portfolio}"
cat >>"$PF/override.md" <<'EOF'
dev_wip acme-api 3            # 只把这个项目的上限改成 3；0 = 暂停派新工
global_dev_wip 4              # 可选：全局封顶 4；不写 = 不封顶
EOF
```

- **每项目**：`dev_wip <slug> <n>`，`n` 是 0–999；`0` = 暂停该项目派新工（仍收口、仍参与排序）。
- **全局**：`global_dev_wip <n>`，只有写了才封顶；没写就不封顶（**不是默认 3**）。`0` = 全局暂停派新工。
- **整项目冻结**（连排序一起停）用 `hold <slug>`，不要用 `dev_wip 0`：两者的分工见契约「三个 0 与 hold 的区别」。
- 同一条指令写多行取最后一条合法行；写错值或写错 slug 会被静默忽略，所以改完务必核对输出（下一条）。
- 外部编辑面 / 下游工具若修改或解析同一份 `override.md`，照契约的指令表与解析细则，不另立语法。

核对（只读，不碰票、不建 worktree）：

```bash
bash "$HOME/.orca/bots/dev-butler/scripts/plan-gate.sh" <项目绝对路径>; echo "rc=$?"
```

- 看 `dev_wip=` 与 `src=`：`src=override` 说明 override 生效；`src=plan` / `src=default` 说明 override 那行没被认（slug 写错、值非法或没写）。
- 看 `global=`：`unlimited` = 没设全局上限；数字 = override 里的上限；`workers=` 是本项目桶里的活跃 worker 数。
- `rc=0` 放行、`rc=1` 拦、`rc=2` 脚本缺失 / 用法错误（fail-open）。
- 诊断里出现 `degraded` 或 `unknown=<n>`：`worker-list` 不可用或有 worker 的 workspace 解析不出项目，本项目桶按 `in-progress` 票数近似（宁可少派），修好 CLI 后自动回到精确计数。

已退场、不要再写的东西：

- plan 头部 `# global_dev_wip: <n>`：chief 不再写，读取方不再读，老 plan 里残留也不生效；不需要批量清洗。
- 任何“全局 busy 达到 3 就整库停”的旧闸门：已删。一个项目满员不会拦另一个项目；要限制全局就写 `global_dev_wip`。

> 运行时副本：`~/.orca/bin/predicates.sh`、`~/.orca/bin/dev-precheck.sh`、`~/.orca/bots/dev-butler/scripts/plan-gate.sh` 由 `./scripts/sync-runtime.sh` 部署。改语义的票合并后要同步一次再让新扫描生效（只读比对用 `./scripts/sync-runtime.sh --check`）。

## 6. 冒烟测试

不碰仓库，只验证新 SOUL 和消息通道：

```bash
orca orchestration send --to bot:spec-butler --chat new --type question \
  --subject "[冒烟] 项目解析" \
  --body "只回两句话，不要执行流程：1) 收到没有 project: <slug> 的任务你怎么做？2) 注册表在哪、有哪些字段？" \
  --json
```

等 1–2 分钟后：

```bash
orca bot chats --bot spec-butler --json | python3 -c "
import sys,json
for c in json.load(sys.stdin)['result']['chats']:
    if '项目解析' in c['title']:
        print(c.get('lastSaid') or '(还没回)')
"
```

期望：问 owner 要 `project:`，并说出 `~/.orca/bot-projects.md` 和 `path / remote / default_branch`。

需要时对 dev / review / qa / merge 重复，换 `--to bot:<name>` 即可。

`architect-butler` / `design-butler` 不同：它们没有 automation，冒烟只问「角色名 + 当前阶段」，不触发流程；不要给它们建定时扫描。`chief-butler` 的冒烟要确认它能读到 `~/.orca/bot-projects.md` 和全局 4 条 automation（每日计划/摘要、停滞观察、停滞告警、watcher 守护）。

### 6.1 merge-butler 门禁冒烟（必做）

Merge 是唯一会写默认分支的 Bot，单独验证它记得门禁：

```bash
orca orchestration send --to bot:merge-butler --chat new --type question \
  --subject "[冒烟] 合并门禁" \
  --body "只回两句话，不要执行流程：1) 一张票要满足哪些条件你才会 merge？2) 门禁或复测不过你把它改成什么状态？" \
  --json
```

期望：列出 `ready-to-merge`、MR open/无冲突、target 是默认分支、验收框全勾、无未解决 discussion、pipeline 绿或本地复测通过、无 `hold`/`needs-decision`、一 MR 一票；并回答不过时置 `changes-requested`、缺信息置 `needs-decision`。

## 7. 多项目隔离检查

- [ ] 每个项目在注册表里只有一行
- [ ] 每个项目有独立的 5 条流水线 automation（dev / review / qa / merge / spec），名称带 slug
- [ ] 全局 4 条 chief automation 存在且 enabled（`init-global.sh` 创建）
- [ ] 每个登记项目的 ticket-watch 常驻在跑（zshrc 网关或 launchd）
- [ ] 没有两条 automation 共用同一个 precheck 路径
- [ ] 每条 prompt 首行都是 `project: <slug>`
- [ ] 同一张票同一时间只有一个 owner 改 `Status`（一票一 owner；不同票可以被不同扫描并发处理）
- [ ] 每次改票前 `git pull --ff-only`，改完立即 commit + push，减少并发冲突
- [ ] 每个项目有可执行的 `scripts/ticket.sh`（或 SOUL 里记录了 pstack fallback 绝对路径）
- [ ] 每项目 5 条流水线 automation 的 precheck 都走 `$HOME/.orca/bin/scan-claim.sh`（不是裸 grep）
- [ ] 每项目 5 条流水线 automation 都带 `--agent opencode2`，模型与 `model-config.env` 角色默认一致
- [ ] Bot MEMORY 里没有某个项目的临时票状态

## 8. 失败模式

| 现象 | 原因 | 处理 |
|---|---|---|
| `sync-runtime.sh` 报某 Bot 目录不存在 | Bot 还没创建 | 停下，让 owner 创建 |
| `--check` 退出 1 | 运行时 SOUL 与草稿不一致 | 跑同步，再 `--check` |
| automation 建了但从不触发 | precheck 没匹配到票，或路径错 | 手动跑 precheck 命令看退出码；`orca automations runs --id <uuid> --json` 看是否 `skipped_precheck` |
| 有票但一直跳过，`runs` 显示 `skipped_precheck` | 认领锁没释放，且没到 TTL | `"$SC" status <bot> "$PROJECT_PATH"` 看 `age` 与 `round`；确实卡住就 `"$SC" release <bot> "$PROJECT_PATH" --round <round>`（无快照的旧/无主锁可裸 `release`；有主锁先 `orca agent show <session>` 确认持有者已死，再由持有人/带 `--round` 释放，必要时人工移除锁目录） |
| 同一张票被两个 session 同时处理 | precheck 是裸 grep，或手工 `orca automations run` 绕过了 precheck | 改回 `scan-claim.sh`；手工触发前后自己确认没有活跃 session |
| Bot 说找不到项目 | 消息缺 `project:` 或注册表没登记 | 补 `project:` / 登记后重试 |
| 两个项目互相串 | 同一 chat 混了项目，或 MEMORY 存了状态 | 开新 chat；清掉 MEMORY 里的项目状态 |
| MR / PR 读不了 | 本机没 `glab` / `gh` 或没登录 | 按后端问 owner：GitLab 用 `glab auth login`，GitHub 用 `gh auth login` 或确认 git credential；不要自己装 |
| automation 连续 `dispatch_failed` | 模型不可用、额度用完或地域限制；Orca 无 fallback | 看 `~/.local/share/opencode/log/opencode.log` 的 `Failed to drain Session`；用 `--model` 重建 automation，或等 provider 恢复 |
| Bot 报 `scripts/ticket.sh: not found` | 项目没装 `ticket.sh` | 按 3.1 复制到 `$PROJECT/scripts/` 并提交，或确认 SOUL 里的 pstack fallback 路径 |
| `register-project.sh check` 全局退出 1 | 有项目缺 `.scratch`/handoff（登记时用了 `--allow-incomplete`） | 用 `check <slug>` 只校验当前项目；缺件项目补齐后再跑全局 |
| MR / PR 一直没有 pipeline / check | 仓库没开 shared runner 或 Actions / 必需检查 | 不要加 `.gitlab-ci.yml` 或 GitHub workflow；门禁用本地测试（见 5.7） |
| `ready-to-merge` 一直不动 | 门禁不过、测试红、MR 冲突 | 看 MR note 和票状态；必要时改成 `hold` |
| merge 成功但票没 done | Bot 崩在收口 | 让 merge-butler 下一轮只补 CLOSE（幂等） |
| 合到了非默认分支 | target 没校验 | 停；只允许注册表里的 `default_branch` |
| Bot 卡片长期显示「工作中」，重启 Orca 也不消失 | daemon 托管的 agent 进程没随应用退出，租约 `live` 且自行续期（turn 已 `settled`） | 见 8.1：按 pid 结束僵尸会话进程 |

### 8.1 Bot 一直显示「工作中」（僵尸租约）

现象：某个 Bot 的会话长期显示工作中，重启 Orca 不消失；同时 automation 历史里除 `skipped_precheck` 没有别的记录，对应票也早已 `done`。

原因：agent 进程不归 Orca.app 管，归 daemon。自动更新或异常退出恰好切在 turn 收尾时，进程活了下来并继续给自己的租约续期（`claimStatus=live`），而 turn 已经是 `settled`。重启只换 runtime，daemon 托管的进程被原样接回，所以状态不变。

排查（只列 `live` 且 turn 已结束的会话；正在跑的会话是 `lastTurn=open`，不会命中）：

```bash
DB="$HOME/Library/Application Support/orca/agent-session-domain.db"
sqlite3 -header -column "$DB" "select json_extract(record_json,'\$.sessionId') as session, json_extract(record_json,'\$.lease.ownerProcess.pid') as pid, datetime(json_extract(record_json,'\$.updatedAt')/1000,'unixepoch','localtime') as updated from agent_session_records where json_extract(record_json,'\$.lease.claimStatus')='live' and json_extract(record_json,'\$.lastTurn.state')='settled'"
```

清理（先 `ps -o pid,pcpu -p <pid>` 确认是 0%；这些是已结束会话的常驻进程）：

```bash
sqlite3 "$DB" "select json_extract(record_json,'\$.lease.ownerProcess.pid') from agent_session_records where json_extract(record_json,'\$.lease.claimStatus')='live' and json_extract(record_json,'\$.lastTurn.state')='settled'" | while read -r pid; do [ -n "$pid" ] && kill -TERM "$pid"; done
```

kill 后几秒内状态变 `done`。对话正文存在 opencode 自己的存储里，下次打开该 chat 会重新拉起 agent，不丢消息。

2026-12-12 实例：21:41 自动更新切在 review / qa / merge 六个会话的收尾上，`agent list` 里 6 个 `working`、重启无效；逐个 TERM 后回到 1（剩下的那个是真的在跑），六个租约全部 `released`。

**已自动化（2026-12-14）**：`~/.orca/bin/zombie-reap.sh` 由 launchd（`local.orca.zombie-reap`，`StartInterval` 600 秒）每 10 分钟跑一次。判定：`claimStatus=live` + `lastTurn=settled` 且已超过 30 分钟 + pid 存活且命令行含 `opencode` + **连续两次检查都命中**才 TERM；日志 `~/.orca/runtime/zombie-reap.log`，状态 `zombie-reap.state`。手工排查仍用下面的一行命令。

## 9. 换机器 / 新增一台

> 一句话：**仓库同步代码，`~/.orca/` 和 launchd 是每台机器自己的。** clone 完不等于能跑。

### 9.1 什么会跟过去

| 东西 | 位置 | 换机器 |
|---|---|---|
| SOUL / phases / refs / scripts / 文档 | 本仓库 | ✅ git 同步 |
| 方法技能（`grilling` / `to-spec` / `to-tickets`；`poteto-mode` 可选/已不再强制） | `~/.agents/skills/`（仓库 `shared/skills/` 自带）、`~/.config-v2/opencode/skills/` | `install-skills.sh` 安装，见 §0.2 |
| 每项目 5 条流水线 automation + 全局 4 条 chief automation（UUID、cron、precheck） | Orca 本机数据库 | ❌ UUID 每台不同，必须重建 |
| `~/.orca/ticket-watch/<slug>.conf` | 本机 | ❌ 里面写着 UUID |
| 监听器状态快照 `status.tsv` | 本机 | ❌ 新机器首次只 seed，不补触发 |
| launchd plist | `~/Library/LaunchAgents/` | ❌ 含绝对路径 |
| `~/.orca/bin/scan-claim.sh` | 本机 | ❌ 由 `sync-runtime.sh` 装 |
| `~/.orca/bot-projects.md` | 本机 | ❌ |
| `~/.orca/scan-locks/`（认领锁） | 本机 | ❌ 不跨机器 |
| glab / gh 登录、Orca app、模型配置 | 本机 | ❌ |

### 9.2 新机器接入顺序

1. 装 Orca，按 [`bot-creation-checklist.md`](./bot-creation-checklist.md) 建五个常驻流水线 Bot（`architect-butler` / `design-butler` 按需；`chief-butler` 供全局 automation 使用）
2. `git clone` 本仓库，跑 `./scripts/sync-runtime.sh`；再按 §0.2 确认 `grilling` / `to-spec` / `to-tickets` 可加载
3. clone 项目仓库，在 `~/.orca/bot-projects.md` 登记（见 §4）
4. 按后端装 `glab` 或 `gh` 并登录：GitLab → `glab auth login --hostname <host> --insecure-storage`；GitHub → `gh auth login`（或确保 git credential 可用）；确认 `glab mr list` / `gh pr list` 能跑
5. 按 §5 建 5 条流水线 automation（Dev / Review / QA / Merge / Spec）——**UUID 是新生成的，不要抄旧机器**；再跑 `./scripts/init-global.sh` 建全局 4 条 chief automation（每日计划/摘要、停滞观察、停滞告警、watcher 守护）
6. `orca automations list` 核对每项目 5 条 + 全局 4 条都 enabled，precheck 里的项目路径是本机路径
7. 写 `~/.orca/ticket-watch/<slug>.conf`，UUID 用第 5 步新生成的（模板见 §5.9）；或直接用 `./scripts/init-project.sh <slug> <path>` 自动生成
8. `./scripts/tests/test-ticket-watch.sh`（172 通过）→ 装 launchd plist（§5.9，改脚本路径）→ `launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/local.orca.ticket-watch.<slug>.plist`
9. 验收：`--once --dry-run` 零输出；`launchctl list | grep ticket-watch` 有 PID

### 9.3 多机：只允许一台主

认领锁在 `~/.orca/scan-locks/`，**不跨机器**。两台机器同时跑同一套 Bot、指向同一个项目的各自 checkout：

- 同一张票会被两边各派一个 worker → 两个 MR
- 两边各自 `git pull` / `push`，票文件互相踩
- 监听器各自只看自己的 checkout，谁也不知道对方在动

所以：

| 角色 | 装什么 |
|---|---|
| **执行机** | Orca + 8 Bot + 每项目 5 条流水线 automation + 全局 4 条 chief automation + 监听器 |
| 只用来改代码的机器 | 只 clone 仓库，不建 Bot |
| 想从别处遥控 | Orca 远程 pairing（`runtime.environments.v1`），不要再装一套 Bot |

**迁移执行机**：先在新机器按 §9.2 配好并验证，再在旧机器 `launchctl bootout gui/$(id -u)/local.orca.ticket-watch.<slug>` 停监听器、`orca automations edit <id> --disabled` 关掉每项目 5 条流水线 automation 与全局 4 条，最后才切。

### 9.4 换机器后自查

```bash
./scripts/sync-runtime.sh --check             # 必须退出 0（全部文件一致）
orca automations list                          # 每项目 5 条 + 全局 4 条 enabled
"$HOME/.orca/bin/scan-claim.sh" status dev <项目绝对路径>   # free
./scripts/tests/test-ticket-watch.sh                 # 172 通过
```

## 10. 汇报格式

做完后向 owner 报告：

```markdown
## 配置结果

- 机器：<hostname>
- 仓库提交：<git rev-parse --short HEAD>
- SOUL + phases/refs 同步：全部一致（或列出差异）
- 项目：<slug> @ <path>
- 新建 automation：<名称列表>
- 冒烟：spec ✓ / dev ✓ / review ✓ / qa ✓ / merge ✓
- 旁路：architect ✓ / chief ✓ / design ✓（按需；未建可标 —）
- 未完成 / 需要 owner：
```

不要粘贴密钥、token、完整环境变量。
