# 阶段 3 · TEST（在 MR head SHA 上复测）

> 进入 TEST 后先读本文件，再按步骤执行。

不信任工作树，也不只信「QA 跑过了」。在干净 worktree 里按 MR 的 head SHA 重跑：

```bash
REPO=<绝对路径>
IID=<mr-iid>
ENC=<url-encoded-path>

# 1. 读 MR 的 head SHA 和源分支
glab api "projects/$ENC/merge_requests/$IID" > /tmp/mr.json     # GitLab
gh api "repos/<owner>/<repo>/pulls/<n>" > /tmp/mr.json          # GitHub（head.sha / head.ref）
SHA=$(python3 -c 'import json;print(json.load(open("/tmp/mr.json"))["sha"])')
SRC=$(python3 -c 'import json;print(json.load(open("/tmp/mr.json"))["source_branch"])')

# 2. fetch 源分支，核对 SHA
git -C "$REPO" fetch origin "$SRC"                              # GitLab
git -C "$REPO" fetch origin "refs/pull/$IID/head"               # GitHub：跨仓 PR 的 head 只有这个 ref 一定在
test "$(git -C "$REPO" rev-parse FETCH_HEAD)" = "$SHA" || {
  echo "SHA mismatch: MR moved; re-read MR and retry"
  exit 2
}

# 3. 干净 worktree
TMP=$(mktemp -d)
git -C "$REPO" worktree add --detach "$TMP" "$SHA"
```

测试命令按优先级选，**找不到就不合并**：

0. `~/.orca/bot-projects.md` 该项目的 `test_cmd` 列（显式指定，路径或 remote 匹配）
1. `package.json` 有 `scripts.test` → `npm test`
2. `Makefile` 有 `test:` → `make test`
3. `scripts/test.sh` 存在 → `bash scripts/test.sh`
4. 都没有 → 票 `needs-decision`，原因写「无测试命令」

> 非 Node 项目（如 orca 插件：`orca plugin test plugin`）走第 0 条，别为此改被测仓库。

**快路径（推荐，2026-12-09 起）**：

```bash
$HOME/.orca/bots/merge-butler/scripts/merge-verify.sh <iid> <repo>
```

自动完成 fetch → 核对 head SHA → 干净 detached worktree → 按上面优先级选命令 → 清理，只回一行 `VERIFY PASS sha=… tests=…` 或 `VERIFY FAIL …`（失败时附最后 20 行）。`--sha <commit>` 可用于合并后复验。失败时仍按下面的规则贴日志、退票。

Node 项目补充：
- 有 `package-lock.json` → 先 `npm ci`
- 没有锁文件 → `npm install`
- 超时 15 分钟，超时按失败处理

```bash
(cd "$TMP" && npm test)
RC=$?
git -C "$REPO" worktree remove --force "$TMP"
```

- 失败：把最后 40 行输出贴到 MR note，票 `changes-requested`，**不 merge**。
- 成功：记下命令和结果，进 MERGE。
