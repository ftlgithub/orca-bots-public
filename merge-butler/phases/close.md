# 阶段 5 · CLOSE（收口）

> 正常路径由 `scripts/merge-once.sh <iid> <repo>` 代跑（票置 done、提交推送、清 worktree、释放锁，含在一条命令里）；本文件用于失败处理、手动收口、以及 `--no-close` 之后的补做。

## 合并后自动回流评估（merge-once 内置）

CLOSE 成功（`CLOSE OK ticket=... commit=...` 之后、`MERGE-ONCE DONE` 之前）`merge-once.sh` 会调用一次 `post-merge-followup.sh notify --trigger merge --project <票仓> --ticket <NN> --mr <iid> --commit <merge_sha> --files <合并点第一父 diff 列表>`：

- 评估/去重/发送 handoff/留 `pending` 都只在 `post-merge-followup.sh`；merge-butler 只调用一次、不重试、不直发 handoff、不碰去重账本。
- 改动文件取 `git diff --name-only "$msha"^1 "$msha"`（二父 merge commit 与单父 squash commit 都成立），不复用票面还原用的 `prev_sha`。
- 输出一行 `FOLLOWUP ...`：
  - `FOLLOWUP noop ...`：普通合入，无回流命中；
  - `FOLLOWUP sent ...`：命中并已发 handoff 给 dev-butler；
  - `FOLLOWUP duplicate ...`：同一事件已通知过，去重跳过；
  - `FOLLOWUP warn ...`：评估器非 0、超时或发送失败；失败由评估器记 `pending`，之后由 ticket-watch 每轮 `retry-pending` 重试。**只记这一行，不改变合并结果**（`MERGE-ONCE DONE` 照常输出、退出码 0、票仍 `done` 且已 push），不要重跑 merge-once 或自己补发。
- `MERGE-ONCE DONE` 的 `warnings=` 与 `FOLLOWUP ...` 行都原样写进汇报 Notes。
- `--no-close`、`MERGE-REFUSE manual` 与合并前失败路径不调用评估器；这些情况（人合并 + `ticket.sh close`、或后续手工补 CLOSE）由 ticket-watch 检测票变 `done` 时兜底覆盖。
- 「已合并但票没 done」的幂等恢复路径（`SKIP already merged` 后补完 CLOSE）同样在 CLOSE 成功后调用一次。


## 先看：慢模型下用「一条命令收口」

模型/额度紧张时每一步要等 1–3 分钟，收口拖太久会被人工停掉，票停在 `ready-to-merge`、MR 已合并。所以默认**用一次 shell 调用**跑完下面全部动作，只在需要排查时才拆开逐步做：

`scripts/ticket.sh close` 会拒绝非默认分支；共享 checkout 先切回默认分支再收口。

```bash
REPO=<项目绝对路径>; ID=<票号如 01>; SLUG=<slug>; IID=<mr-iid>; SHA=<merge commit 短 sha>
cd "$REPO"; FILE="$(ls .scratch/$SLUG/issues/$ID-*.md | head -1)"
scripts/ticket.sh close "$ID" --local ".scratch/$SLUG/issues" \
  --body "MR !$IID merged at $SHA; tests: npm test PASS"
sed -i '' -E 's/^(- 阶段：).*merge.*$/\1merge → done/' "$FILE"
git add .scratch && git commit -m "ticket($ID): done (MR !$IID merged by merge-butler)" && git push
orca worktree list | grep -q "displayName: $ID-$SLUG" && \
  orca worktree rm --worktree "name:$ID-$SLUG" --delete-branch
ROUND="$("$HOME/.orca/bin/scan-claim.sh" round merge "$REPO")"
"$HOME/.orca/bin/scan-claim.sh" release merge "$REPO" --round "$ROUND"
git log --oneline -1
```

`git push` 被拒（别的 session 抢先收口）就先 `git pull --ff-only` 再看票是否已 `done`；已 `done` 就只补 worktree 清理和 release。

## 逐步版（参考）

1. 票置 `done`，并把证据写进 `## Outcome`（同时覆盖 `## 交接`：阶段 merge → done；**不得删除或改写 `## Worker Report`**，其中只保留可选 `tests:` 摘要 + `tdd:` / `design-delta:` 核心字段）：
   ```bash
   scripts/ticket.sh close <id> --local .scratch/<slug>/issues \
     --body "MR !<iid> merged by merge-butler at <short-sha>; tests: <cmd> PASS"
   ```
   项目里没有 `scripts/ticket.sh` 时，用 pstack 的那份；再没有就手改：
   ```bash
   perl -0pi -e 's/^\*\*Status:\*\*.*$/**Status:** done/m' <ticket>
   printf '\n## Outcome\n\nMR !%s merged by merge-butler at %s; tests: %s PASS\n' "$IID" "$SHA" "$TEST_CMD" >> <ticket>
   ```
2. 提交并推送：
   ```bash
   git -C "$REPO" add .scratch
   git -C "$REPO" commit -m "ticket(<NN>): done (MR !<iid> merged by merge-butler)"
   git -C "$REPO" push
   ```
3. 清理 worktree / 本地分支：
   - `orca worktree list` 找显示名以票号开头的 worktree
   - 先 `git -C <worktree> status --short`；有未提交改动 → 跳过，写进汇报
   - 没有 → `orca worktree rm --worktree "name:<displayName>" --delete-branch`
4. 不动 `main` 的 worktree，不动正在被其它 Bot 使用的 worktree。
5. **释放扫描锁**（每张票收尾都做，不是整轮只做一次）：
   ```bash
   ROUND="$("$HOME/.orca/bin/scan-claim.sh" round merge "<项目绝对路径>")"
   "$HOME/.orca/bin/scan-claim.sh" release merge "<项目绝对路径>" --round "$ROUND"
   ```
   锁由 automation 的 precheck 抢下，防同一张票被并行的 session 重复合并。不放也能靠 12 分钟 TTL 回收，但这张票会白等一轮。
6. 还要合下一张就立刻重新抢锁；抢不到就收工，把机会让给下一班：
   ```bash
   "$HOME/.orca/bin/scan-claim.sh" claim merge ready-to-merge "<项目绝对路径>" || exit 0
   ```
   本 session 最多合 2 张；满了就 release 完直接结束。
