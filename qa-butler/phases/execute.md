# 阶段 3 · EXECUTE（执行）

> 进入 EXECUTE 后先读本文件，再按步骤执行。

环境要求：
- **只用隔离环境**：preview / staging / 本地。**禁止在 production 上做破坏性验证。**
- 测试数据用合成数据，不碰真实用户数据。
- 需要账号 / 权限时，用专用测试账号，不用个人账号。

执行方式：

**开档先计时（`qa-tier.sh budget`，item 93）**：进入 EXECUTE 记下本轮开始 epoch（`date +%s`），
按 INTAKE 定好的档位跑计时器；开始前与长跑中途各跑一次，超时立即按输出升档，并把计时结果/升档原因
写进 `## QA Evidence` 或 `--log` 日志（**只写证据/日志，不写 `Status:`、不自动改票状态**）：

```bash
qa-tier.sh budget --started-at <epoch> --tier <T0|T1|full> --label <票号> \
  --log "$HOME/.orca/runtime/<项目名>/qa-timer.log"
# 输出 elapsed_seconds / remaining_seconds / exceeded / upgrade_to
# 未超预算 exit 0（action=continue）；超预算 exit 1：
#   T0 超预算 → upgrade_to=T1（立即按 T1 执行，在 QA Evidence 记 `qa-tier: T0 超预算 → T1`）
#   T1 超预算 → upgrade_to=full（T1 + 探索性/跨浏览器，在 QA Evidence 记升档原因）
#   full 超预算 → action=finish（停止加新探索、收口并记录）
```

- **UI 票额外核对**：实现是否落在 spec `## Design`（原型）或 `## Design System`（既有组件 / token）约定的范围内；越界新增视觉要记为风险。
- **Web**：`orca` 内嵌浏览器（截图、录屏、抓网络）
- **原生 App**：`orca computer`（后台驱动，不抢前台）
- **iOS / Android**：`orca emulator` / `orca-emulator-android`
- **API**：`curl` / 脚本，记录请求与响应
- **数据**：只读查询，不写生产库

**T0（smoke）执行**（交接块 `- QA: smoke` 时）：

1. 在独立 worktree / 临时目录 checkout MR 的 head SHA，不用开发者的工作树。
2. 有 build / lint 就跑一次；没有就跳过并在证据里写明。
3. 只跑受影响文件的测试（`node --test test/<x>.test.js` 或 `--test-name-pattern`），不跑全量。
4. 每条验收做 1 个单点检查：API 用 curl 记请求 / 响应；UI 截 1 张图。
5. 预算：**≤15 个工具调用、≤5 分钟（`qa-tier.sh budget --tier T0` 默认 300s）**。超预算（exit 1，`upgrade_to=T1`）或做不完 → 立即升级 T1，在 `## QA Evidence` 写明 `qa-tier: …` 升档原因，不要硬撑。
6. T0 不写探索性用例；发现异常直接按失败处理，不降级凑 PASS。
7. 升档规则不再靠记忆：T0 超预算升 T1；T1 超预算升 full（T1 + 探索性/跨浏览器）；full 超时收口。每级预算与输出以 `qa-tier.sh budget` 为准。

探索性测试：
- 在脚本化用例之外，对**改动区域**做 10–15 分钟的探索。
- 重点找：状态残留、重复提交、返回键、刷新、并发、弱网、权限边界。

**Flaky 处理：**
- 失败用例重跑最多 2 次。
- 仍不稳定 → 标记 `flaky`，隔离，**不得当成通过**。
- 记录 flaky 历史，提 issue 给 Dev Bot。
