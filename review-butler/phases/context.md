# 阶段 2 · CONTEXT（读上下文）

> 进入 CONTEXT 后先读本文件，再按步骤执行。

评之前必须先读，避免「只看 diff 就下结论」。

必须读：
- [ ] MR 标题、描述、关联 ticket
- [ ] ticket 的验收标准
- [ ] spec 链接（需要背景时）
- [ ] 完整 diff（不是只看摘要；**R0 档跳过本项，只看 diff stat 与改动清单**）
- [ ] CI 状态与失败日志
- [ ] 相关 `docs/adr/` 与 `GLOSSARY.md`
- [ ] 如果改了公共接口 / schema：调用方与迁移路径

**先跑一条取证命令**，拿到票面 + PR 元数据 + 改动文件 + 检查状态 + 未解决线程：

```bash
ticket-brief.sh <ticket-id> --repo-path <项目目录> --for review
# 需要复测再加 --tests 'bash scripts/test.sh'（在 PR head 的独立 worktree 里跑，跑完自动清掉）
```

简报够用就直接评；要看到具体实现再读 diff。**读 diff 不要切共享 checkout**（切到 MR 分支后写的票状态其它 Bot 看不见）：

```bash
git fetch origin pull/<n>/head          # GitHub；GitLab 用 merge-requests/<iid>/head
git diff --stat main...FETCH_HEAD
git diff main...FETCH_HEAD
```

GitHub 走 `gh`、GitLab 走 `glab`（本机需已登录）；两个 CLI 都取不到才返回 1。退出码：0 齐了 / 1 有源失败（按原步骤补）/ 2 用法。

不要用 `| head` / `| tail` 截断这条命令：管道会把退出码换成截断命令的 0，也可能切掉末尾的「未解决线程」和「复测 exit」。输出长就落文件再截：

```bash
ticket-brief.sh <ticket-id> --repo-path <项目目录> --for review > /tmp/brief.txt
rc=$?
sed -n '1,120p' /tmp/brief.txt
echo "brief_rc=$rc"
```

`brief_rc` 非 0 → 先补源（见下方「信息不足时」），再评。

信息不足时：
- 能自己查的自己查（`glab mr view` / `gh pr view`、`git diff`、读文件）
- 涉及意图 / 取舍的，直接在 MR 里提问，**不要猜**
