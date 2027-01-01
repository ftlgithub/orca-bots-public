# 阶段 1 · SCAN（扫描待合并票）

> 进入 SCAN 后先读本文件，再按步骤执行。

1. `git -C <repo> pull --ff-only`
2. 列出候选：
   ```bash
   grep -rlE '^\*\*Status:\*\* ready-to-merge' <repo>/.scratch/*/issues/*.md
   ```
3. 读票：`**MR:**`、验收框、`Blocked by`、是否有 `hold` / `needs-decision`。
   MR 行里可能同时有**别的仓**的链接（跨仓票：票在需求归属仓，代码在实现仓，如票在 `acme-plugin`、MR 是 `orca-bots#15`）。只认 `**MR:**` 行里属于本项目的那个链接；正文/Evidence 里提到的 PR 不算。规则：
   - 恰好一个本仓链接 → 用它（代码仓 = 票仓，和以前一样）
   - 恰好一个别仓链接 → 用它，代码仓按链接的 remote 去 `~/.orca/bot-projects.md` 的 `remote` 列反查 `path`（`.git` 后缀、大小写、https 与 ssh 两种写法都认；`BOT_PROJECTS` 可覆盖注册表路径）。注册表里没有这个 remote → 停（`unregistered-remote`），不改票、不猜路径
   - 本仓与别仓混着好几个 → 有且只有一个本仓链接才用本仓那个；否则停（`AMBIG`），不猜
   - 一个链接都没有且不属于下面的本地 demo 分支 → 没有 MR 链接，停
   跨仓时票仓只负责 `.scratch` 与票面状态；门禁、复测、合并、收口清理都在代码仓（见 `phases/merge.md`）。
   演练只解析不合：`scripts/merge-once.sh --next <票仓> --dry-run` 会打出 `PICK ticket=… iid=… code_repo=… remote=…`（跨仓再打一行 `CROSS-REPO ticket_repo=…`）后退出 0。票还没到 `ready-to-merge`、或两个仓的 iid 重号时，用 `--ticket=<票文件> --dry-run` 指定这张票演练。
4. **本地 demo 分支（严格判定，仅无托管 remote）**：票面 `**MR:**` 是明确的 `n/a` 或 `local`，且项目 `origin` 是本机路径（`git -C <repo> remote get-url origin` 以 `/` 或 `file://` 开头，不是 http/ssh 托管 remote）→ 本地 demo 项目，**跳过 GATE/TEST/MERGE**，走本地闭环：
   1. 在默认分支的共享 checkout 复核（先确认/切到默认分支并 `git -C <repo> pull --ff-only`）：
      - 验收框已全勾（`grep -c '^- \[ \]' <票>` 为 0）
      - 本地复测通过：按 `phases/test.md` 的本地命令重跑项目测试（`test_cmd` / `scripts/test.sh` 等；无测试入口则据实记录）
   2. 任一不过：按 `phases/report.md` 退回 `changes-requested` / `needs-decision`，不写 `done`。
   3. 全过：在默认分支 checkout 执行
      `scripts/ticket.sh close <id> --local .scratch/<slug>/issues --body "<验收框全勾 + 本地复测证据>"`
      （在默认分支 checkout 上把票置 `done`）；若工作区仍有票面改动，按 `phases/close.md` 第 2 步 `git add .scratch && git commit && git push` 到本地默认分支。
   4. 本地闭环**不 push MR**、不查 discussion / pipeline / merge；收口后按 `phases/close.md` 释放 merge 扫描锁。真实项目（origin 是 http/ssh 托管 remote，即使票面写了 `MR: n/a` / `local`）不走本分支，按下面第 6 步处理。
5. 幂等判断：
   - 票已 `done` → 跳过
   - MR 已 merged 但票没 `done` → 直接进 **CLOSE**
   - MR closed 且未 merged → `needs-decision`
   - 没有 MR 链接或链接解析不出 iid → `needs-decision`（本地 demo 已在第 4 步分支处理）
6. 一次只处理一张票，按票号顺序。处理完再取下一张。
