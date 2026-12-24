# 阶段 2 · GATE（合并门禁）

> 进入 GATE 后先读本文件，再按步骤执行。

用 API 读 MR，不用 `glab mr view` 的人类可读输出：

```bash
glab api "projects/<url-encoded-path>/merge_requests/<iid>"   # GitLab
gh api "repos/<owner>/<repo>/pulls/<n>"                      # GitHub
```

GitHub 侧的字段对应：`state`（`open` + `merged:true` 才算 merged）、`base.ref` → target、`mergeable` + `mergeable_state`（只有 `mergeable:true` 且 `clean` 才算可合并；`unknown` 要等几秒重读，仍是 `unknown` 按不过处理，**不要当 PASS**）、`head.sha` → head SHA、`draft:true` 视为未放行。

**快路径（2026-12-09 起）**：先跑

```bash
$HOME/.orca/bots/merge-butler/scripts/merge-gate.sh <iid> <repo>
```

一次拿到逐条 `CHECK` 和 `GATE OK / GATE FAIL`，再按下面逐项复核。脚本只报告事实，不决定合并；判定规则以本文件为准。脚本按 `origin` 自动认 GitLab / GitHub，不需要额外参数。

逐项核对，全部满足才继续：

- [ ] 票 `Status: ready-to-merge`
- [ ] MR `state == opened`
- [ ] `target_branch ==` 注册表里的 `default_branch`
- [ ] `has_conflicts == false`，且 `merge_status` 为 `can_be_merged` / `checked`（是 `checking` / `unchecked` 就等 5 秒重读；仍不是就退回）

> GitLab 14 的 `merge_status` 只有 `can_be_merged` / `cannot_be_merged` / `unchecked` / `checking`；没有 `detailed_merge_status`。
- [ ] 票里没有未勾选的验收框（`grep -c '^- \[ \]'` 为 0）
- [ ] 票面文件不在 PR 里（策略 2026-12-12）：`scratch-ticket` 项应该显示 `none`
  PR 分支不带 `.scratch/<slug>/issues/*.md`、`spec.md` 的改动。旧分支带了也不算失败：`merge-once` 在**进门禁之前**就把分支票面归一成 main 版并推上去（`SCRATCH NORMALIZE n ...`），所以门禁看到的是干净的分支。
  **注意 `.scratch/*/fixtures/**` 是测试数据，不是票面**，允许出现在 PR 里；别把整棵 `.scratch` 当票面拦。
- [ ] 没有未解决 discussion：
  ```bash
  glab api "projects/<enc>/merge_requests/<iid>/discussions"   # GitLab：resolvable && !resolved
  ```
  GitHub 的 resolve 状态只有 GraphQL 给，REST 拿不到：
  ```bash
  gh api graphql -f query='query($o:String!,$n:String!,$num:Int!){repository(owner:$o,name:$n){pullRequest(number:$num){reviewThreads(first:100){nodes{isResolved path comments(first:1){nodes{databaseId}}}}}}}' \
    -F o=<owner> -F n=<repo> -F num=<n>
  ```
  过滤 `isResolved == false`；有就停（`isOutdated` 不等于已解决）
- [ ] pipeline：`head_pipeline` 为空 → 记录 `no pipeline`；存在 → 必须 `success`
  GitHub 没有 pipeline 概念：`check-runs` 与提交 `status` 都没有任何条目时记 `no pipeline`
  （注意 `/status` 在**没有** status 时也会回 `state=pending`，必须看 `total_count`，否则会把无 CI 误判成卡住）
- [ ] 若 `## QA Evidence` 写 `PASS (smoke)`：交接块有 `- QA: smoke`；smoke **不豁免** CI 与 head SHA 复测
- [ ] 票和 MR 里没有 `hold` / `DO NOT MERGE` / `needs-decision` 标记
- [ ] 同一个 MR 没有被另一张票引用

> 门禁**不含「人类 approve」**：`ready-to-merge` 本身就是人放行，我全自动合并。人只保留 `hold` 叫停权。

任一项不过：

| 原因 | 动作 |
|---|---|
| 冲突 / 不可合并 | MR 留评论 → 票 `changes-requested` |
| 冲突**只在票面文件**（`mr-conflict-face` 显示「仅在票面」） | 先让 `merge-once` 归一：它会把这批票面文件按 main 版推到分支再合（owner 2026-12-12 批准），通常不需要人。只有跨仓 PR 或推送被拒时才停 —— 不退回 Dev，票留 `ready-to-merge`，报告点名要人工让分支取 main 版 |
| 有未解决 discussion | MR 留评论指出线程 → 票 `changes-requested` |
| pipeline 红 | MR 留评论附失败链接 → 票 `changes-requested` |
| 验收框没勾完 | 票 `needs-decision`（QA 没交完整） |
| 缺 MR / 状态矛盾 | 票 `needs-decision` |

**退回时把原因写进票面**（2026-12-23）：状态置 `changes-requested` 前，先在同一共享 checkout 执行 `scripts/ticket.sh comment <id> --body 'merge 门禁 FAIL：<失败项与摘要>（MR 评论已指明）'`，再执行状态命令（两者改同一票面文件，状态命令会一并 commit+push）。这样票面自带失败原因，dev / stall-watch / owner 不必只靠 MR 评论猜为什么被打回；「冲突仅在票面文件」不退回的例外不写。

改非 done 状态用 `scripts/ticket.sh status <id> <state> --local .scratch/<slug>/issues`（校验转移并自动 commit+push）；`done` 用 `ticket.sh close` 后按 `close.md` 补提交。命令要在**默认分支的共享 checkout** 里执行（`status` / `close` 会拒绝非默认分支）。
