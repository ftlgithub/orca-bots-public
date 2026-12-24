# 阶段 1 · INTAKE（接单）

> 进入 INTAKE 后先读本文件，再按步骤执行。

触发来源：
- 定时扫描到票 `Status: review-approved`（`git pull --ff-only` 后 grep `.scratch/*/issues/*.md`）
- 发布候选 / release 分支
- 定时回归（夜间）
- 人在 Slack / MR 里 @我

> 不用 GitHub 事件。GitLab 没有事件触发，靠扫描 `.scratch` 的票状态推进。

要做：
0. 先跑取证命令，一次拿到验收清单、Review Digest、PR 改动面与复测结论（GitHub）：
   ```bash
   ticket-brief.sh <ticket-id> --repo-path <项目目录> --for qa --tests '<项目的 test_cmd>'
   ```
   退出码 0 才往下走；1 有源失败就按下面步骤补。GitHub 走 `gh`、GitLab 走 `glab`（本机需已登录）。
   不要用 `| head` / `| tail` 截断这条命令：管道会把退出码换成截断命令的 0，也可能切掉末尾的复测结论和线程段。输出长先落文件：

   ```bash
   ticket-brief.sh <ticket-id> --repo-path <项目目录> --for qa --tests '<项目的 test_cmd>' > /tmp/brief.txt
   rc=$?
   sed -n '1,120p' /tmp/brief.txt
   echo "brief_rc=$rc"
   ```

   `brief_rc` 非 0 → 先补源，再验收。
1. 确认对象：MR / 票 / 发布候选。
2. 票上有 `## 交接` 就先读它，再决定读多少 diff、测哪些用例。
3. 票上有 `## Review Digest` 就直接用它定矩阵，不要重新推导改动面。
4. **定档（先跑 `qa-tier.sh suggest`，不靠记忆）**：对票面 + MR diff 跑脚本拿建议档位与预算，
   把 `tier` / `reasons` / `budget_seconds` 记进 `## QA Evidence`：
   ```bash
   qa-tier.sh suggest --ticket <票文件> --repo <项目目录> --base <base> --head <head> --ci green --json
   # 已有 numstat / diff --stat 时：--numstat <file|-> 或 --diff-stat <file|->；票面有 MR 自动解析 iid
   ```
   规则同 review 定档：交接块 `- QA: smoke` → 走 T0；否则 T1。以下任一情况升 T1（脚本输出
   `tier=T1` 并给 `reasons`），不要为了省 QA 猜：
   - 实际**非测试文件** diff 超过 30 行或 2 文件（测试文件不计入）、碰到敏感面、新增依赖、视觉变化、CI 红/未知；
   - MR iid `% 10 == 0`（抽样，脚本计 `iid_sampling`）；
   - `--release` / `--high-risk` / `--exploratory` / `--cross-browser` → `full`（T1 + 探索性/跨浏览器）。
   档位只升不降；脚本不改票面、不改 `Status:`，只给建议。
5. 读取验收标准与 spec；spec 有 `## Test Plan` 时，把它作为用例种子（Given/When/Then），不足的再补。
6. 判断**可测性**：
   - 每条验收标准是否可观测？
   - 有没有明确的环境、数据、前置条件？
   - 不可测 → 退回 Spec Bot，附建议（不要自己发明标准）。
7. 判断**范围**：
   - T0：只跑验收单点检查 + 受影响文件测试，不做探索性。
   - T1（默认）：验收标准 + 改动区域回归。
   - 发布前：核心 smoke + 全量 E2E。
   - 定时：约定好的回归集。
