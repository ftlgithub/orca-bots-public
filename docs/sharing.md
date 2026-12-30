# 分享与安装边界（给新使用者）

| 项 | 值 |
|---|---|
| 版本 | 1.2 |
| 生效日期 | 2026-12-30 |
| 适用范围 | 分享与安装边界：需要自备什么、什么不能跨机器复制 |
| 维护者 | 工程负责人 |

这份文档回答三件事：**拿到仓库后需要自己准备什么**、**什么东西不能从别人机器上复制**、**哪些边界必须在共享前说清**。  
安装步骤见根目录 [`README.md`](../README.md)；安装前自检见 [`preflight.sh`](../scripts/preflight.sh)。

## 1. 一句话原则

**仓库只共享「方法、脚本和模板」，不共享「账号、凭据和本机状态」。**

每台机器各自 `git clone` → 各自 `./scripts/bootstrap.sh` → 各自在自己的 Orca 里创建 Bot 与 automation。  
Bot 的对话记忆、automation UUID、项目注册表、认领锁全部是**机器本地**的，不要跨机器拷贝。

## 2. 新使用者 checklist

- [ ] 已安装 **macOS 桌面端 Orca** 并登录自己的账号（`orca status` 显示 `runtimeState: ready`）。
- [ ] 终端能找到 `orca` CLI（`command -v orca`；不在 `PATH` 时临时 `export PATH="/Applications/Orca.app/Contents/Resources/bin:$PATH"`）。
- [ ] 具备 `git`、`python3`、`jq`；按后端安装并登录 `gh`（GitHub）或 `glab`（GitLab）。
- [ ] 已把 [`scripts/model-config.env`](../scripts/model-config.env) 里的**作者示例 provider** 改成自己账号下真实可用的 provider/model id。
- [ ] 了解每个 Bot 的触发方式，且知道自己 Slack / 飞书 / 通知通道要单独连接（可选）。
- [ ] 如果要接已有项目仓库：确认**没有另一台机器**同时在扫同一个项目（见 §4）。
- [ ] 跑 `./scripts/preflight.sh`：没有 FAIL（WARN 可按需处理）。
- [ ] 跑 `./scripts/bootstrap.sh`（或分步执行，见 [README Quickstart](../README.md#quickstart)）。

## 3. Credentials 清单（全部自备，不共享）

| 凭据 / 配置 | 位置（本机） | 是否必需 | 用途与获取方式 |
|---|---|---|---|
| Orca Desktop 登录 + `orca` CLI | 本机 Orca 账号 / `/Applications/Orca.app/Contents/Resources/bin/orca` | 必需 | 建 Bot、建 automation、Bot 间通知；用**自己的** Orca 账号登录并确保 `orca status` ready |
| 模型 provider 凭据与 id | Orca 账号内 / `scripts/model-config.env` | 必需 | 所有 Bot 与 automation 的模型都来自 `model-config.env` 单一源；把示例 `open-design/*` / `opencode-go/*` 换成自己账号实际可用的 provider/model id |
| git 提交身份 | `~/.gitconfig` | 必需 | Bot 提交/合并时用；`git config --global user.name` / `user.email` |
| GitHub 登录（GitHub 后端） | `gh auth status` / `~/.config/gh` | 按后端 | `gh auth login`；项目仓库权限由自己的 GitHub 账号授予 |
| GitLab 登录（GitLab 后端） | `glab auth status` / git SSH 或 HTTPS 凭据 | 按后端 | `glab auth login --hostname <你的 GitLab 主机>`；`git push` / MR（GitLab）或 PR（GitHub）权限用自己的账号 |
| Slack 连接 | `~/.orca/` 下本机 Orca 配置 | 可选 | 自己的 workspace、自己的 owner `@handle`；`orca slack post @<owner>` 发给自己的账号，不要复用别人的 workspace 或账号 |
| 飞书 / Lark 应用 | `~/.orca/lark/apps.enc` | 可选 | 只在本机配置自己的 app；**不要**从别人机器复制加密文件或 app 凭据 |
| 外部工具凭据 | `~/.orca/bot-tool-credentials/*.json` | 可选 | 按需为某个 Bot 配自己的 token；**不要**复制 |
| 通知 / webhook / 第三方 token | 各服务自己的密钥管理 | 可选 | 谁使用谁申请；不要写进仓库、automation prompt 共享包或 `docs/` |
| 仓库里没有的东西 | — | — | 仓库**不包含**任何真实 token、私钥、workspace id、automation UUID 或他人的项目路径 |

> 模型没有 fallback 链：`model-config.env` 里的每个 id 都必须在自己账号下可用，否则对应 Bot/automation 会启动失败。改完模型后按 README「日常操作」同步。语义提示：QA 需看图，`QA_BOT_MODEL` 必须指向支持图像输入的模型变量（示例 `MODEL_HY4_FLASH`）；`MODEL_SPEC_FLASH` 派生自 `MODEL_DEEPSEEK_FLASH`。

## 4. 不要复制什么（跨机器 / 跨账号）

以下内容都是**机器本地状态或私人数据**，由各自机器上的脚本重新生成；拷贝会带来串号、重复派工或泄漏：

| 不要复制 | 原因 | 正确做法 |
|---|---|---|
| `~/.orca/bots/*/bot.json` | 绑定本机 Orca 账号、Bot id、模型配置 | 各机器用 `orca bot create --offer` 创建自己的 Bot |
| `~/.orca/bots/*/MEMORY.md`、`memory/` | 前一个使用者的对话记忆与项目上下文，可能含私人信息 | 留空，让新 Bot 自己积累 |
| automation ID / `~/.orca/` 下 live automation 配置 | UUID 属于原机器账号；复制会造成“看得见但跑不了/重复跑” | 用 `init-global.sh` / `init-project.sh` 在各机器重建 |
| `~/.orca/bot-projects.md` | 里面的项目路径、remote、slug 属于原机器 | 各机器 `init-project.sh` 重新登记 |
| `~/.orca/scan-locks/` | 本机认领锁；跨机器复制会锁住新机器 | 不复制，让新机器从空目录开始 |
| `~/.orca/ticket-watch/`（含 `stall.conf`、pending、去重状态） | 含 automation UUID、本机事件状态 | `init-global.sh` / `init-project.sh` 重新写 |
| `~/.orca/portfolio/`、`~/.orca/runtime/` | 前一个使用者的跨项目摘要、运行状态 | 新机器生成自己的 |
| `~/Library/LaunchAgents/local.orca.zombie-reap.plist`、`local.orca.ticket-watch.<slug>.plist` | 指向本机路径与标签 | `init-global.sh` / `init-project.sh` 重新生成并加载 |
| `~/.orca/bin/`、`~/.agents/skills/` | 由 `sync-runtime.sh` / `install-skills.sh` 从仓库部署 | 各自跑 `bootstrap.sh` 或同步命令 |
| Slack / 飞书 / `bot-tool-credentials` 等任何凭据 | 属于个人或组织账号 | 各人用自己账号重新连接（见 §3） |

补充：

- 仓库里的 `scripts/model-config.env` 只是**变量名与示例值**，不含密钥；真实模型 id 按个人账号修改，但不要把自己的密钥写进配置文件后提交。
- `shared/skills/` 里的第三方方法技能已随仓库 vendor，可随仓库共享（见 [`NOTICE`](../NOTICE)）。
- Bot 记忆/项目聊天记录不属于共享内容；新使用者从干净 Bot 开始。

## 5. 共享边界（必须遵守）

1. **同一项目仓库同一时间只能一台机器跑扫描。**  
   认领锁（`~/.orca/scan-locks/`）、watcher、automation ID 都是机器本地的；两台机器同时扫同一个项目会各自派 session、改票，互相不可见，冲突无法被锁发现。
   - 换机器前：在旧机器停用/删除该项目的 5 条流水线扫描 automation、该项目 watcher，以及全局 4 条 chief automation（或至少不再运行），再在新机器 `init-project.sh` / `init-global.sh`。
   - 同一台机器上对一个项目只跑一套（不要重复 `init-project.sh` 同一 slug）。
2. **凭据不共享。** 见 §3；任何共享包、issue、README 里都不要贴 token 或截图里的密钥。
3. **模型 provider 自备。** 仓库默认值只是作者示例；Orca 没有 model fallback 链。
4. **票状态只在默认分支的 checkout 上改。** precheck 只读本地 `.scratch`，不做 `git pull`；不要在多台机器或托管平台网页上并行改同一个票的 `**Status:**`。
5. **外部通知是可选的。** Bot 之间的推进不依赖 Slack/飞书；不接外部通道仍可跑完整流水线，只是收不到 DM/摘要。
6. **仅 macOS 运行真实 Bot/automation。** Orca 桌面端只提供 macOS；`scripts/tests/test-all.sh` 与 demo 生成可在非 macOS 上跑脚本自测，但不能真实建 Bot/automation。
7. **仓库只含公开内容。** 不把内部项目名、内部路径、个人标识、真实 workspace id、automation UUID 写回公开仓库；示例和测试用中性占位（`acme-api`、`~/orca-demo`）。

## 6. 从别人那里拿到仓库后（推荐顺序）

```bash
git clone <仓库地址> orca-bots-public
cd orca-bots-public

./scripts/preflight.sh          # 1) 体检：先修 FAIL
./scripts/bootstrap.sh --dry-run # 2) 看计划，不做改动
./scripts/bootstrap.sh           # 3) 安装：Bot 提议需在 Orca UI 确认
./scripts/runtime-health.sh --check
```

- `bootstrap.sh` 会为缺失的 Bot 发 `orca bot create --offer` 提议卡片，**需要你在 Orca UI 里确认创建**；脚本会轮询等待。确认后若仍有缺失，按提示重跑即可（幂等）。
- 之后跑一个本地 demo 冒烟（不依赖 GitHub/GitLab）：
  ```bash
  ./scripts/bootstrap.sh --demo ~/orca-demo
  ```
- 想接真实项目时见 [`multi-project-setup.md`](../multi-project-setup.md)，或先跑 `./scripts/init-project.sh <slug> <项目绝对路径> --dry-run`。

## 7. 排障索引

| 现象 | 先看 |
|---|---|
| `preflight` 报模型仍是作者示例 | 改 `scripts/model-config.env` 后重跑 `./scripts/runtime-health.sh --check` |
| Bot 创建提议发出后一直缺 | 在 Orca UI 确认创建卡片；或按 `bootstrap.sh` 打印的手动命令建好后重跑 `./scripts/bootstrap.sh --skip-preflight` |
| `sync-runtime.sh --check` 报漂移 | `./scripts/sync-runtime.sh` 重新部署；运行时 watcher 变更后按提示重启/开新 chat |
| 模型/automation 不一致 | `./scripts/init-global.sh --sync`、`./scripts/sync-project.sh <slug>`，再 `./scripts/runtime-health.sh --check` |
| demo 票推进不了 | 确认在 demo 仓库根跑 `scripts/ticket.sh --local .scratch/demo/issues ...`；本地后端不发起真实 MR |
| 多项目登记/刷新 | 见 [`multi-project-setup.md`](../multi-project-setup.md) 与 [`../scripts/README.md`](../scripts/README.md) |
| 干净环境验收记录 | 见 [`onboarding-verification.md`](./onboarding-verification.md) |

## 8. 维护者分享前自检

- [ ] 公开仓库无内部项目名、个人路径、真实 token / workspace id / automation UUID。
- [ ] `scripts/tests/test-all.sh` 全绿（CJK 变量花括号、脚本索引、脱敏检查都在内）。
- [ ] 在干净 HOME 或另一台 Mac 按 README Quickstart 走通，并把卡点与结果记入 [`onboarding-verification.md`](./onboarding-verification.md)。
- [ ] 新脚本/测试已登记 [`scripts/README.md`](../scripts/README.md)。
- [ ] 本文件 §3 / §4 的凭据与禁止复制清单与当前脚本一致。
