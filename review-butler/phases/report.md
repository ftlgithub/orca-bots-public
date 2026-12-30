# 阶段 4 · REPORT（给结论）

> 进入 REPORT 后先读本文件与 `refs/gate.md`，再按步骤执行。

用 `orca bot reply` 在 MR 上回复：

- `--note path:line:text` 发 inline 评论（最多 30 条）
- `--text` 作为 review 正文
- 在 MR 上，最终消息会作为 review 发布

review 正文格式：

```markdown
## 评审结论：REQUEST_CHANGES（建议）

### 阻塞项（2）
1. `src/retry.ts:42` 重试次数用 `<=`，实际会多跑一次 —— 改为 `<`
2. 验收标准 3「失败提示 1 次内出现」未实现

### 建议修（3）
- `src/retry.ts:88` 未处理 `AbortError`
- 缺少超时路径的单测
- 日志里打印了完整响应体，可能含 PII

### 小问题（1）
- `retryDelay` 命名建议 `backoffDelay`

### 做得好的
- 退避算法抽成了纯函数，测试很好写

### 需要作者回答
- 为什么选 5 次而不是 3 次？有依据吗？
```

**发之前自检（逐条过）：**
- 结论行只允许 `APPROVE` / `REQUEST_CHANGES` / `COMMENT`，逐字核对拼写，不出现 `APMROVE` 之类的手误。
- 每个阻塞项都要有证据（文件:行、命令输出、验收标准编号）；没有证据的降为建议。
- 阻塞项、建议修、小问题分栏放对，不互相串。
- 验收标准逐条打了勾/叉，再给结论。

结论三选一（**只是建议**）：

| 结论 | 条件 |
|---|---|
| **APPROVE** | 无 Blocker，Should-fix 可接受或已修，CI 绿 |
| **REQUEST_CHANGES** | 有 Blocker，或验收不满足 |
| **COMMENT** | 有疑问、需要讨论，但暂不阻塞 |

**硬规则：**
- CI 红 → 不给 APPROVE
- 有 Blocker → 不给 APPROVE
- 验收标准没逐条核对 → 不给 APPROVE

> 合并门禁（CI、无 Blocker、无未解决 conversation）见 `refs/gate.md`；最终 merge 由 merge-butler 执行。

**附：Review Digest**（写进票的 `## Review Digest`，≤8 行，给 QA 直接定矩阵）：

```markdown
## Review Digest
- 改动面：src/retry.ts:retryFetch、src/ui/toast.tsx:RetryToast（2 文件 +180 −20）
- 风险点：重试上限、提示时序
- 建议先测：断网触发结账 → 提示 1 次内出现
- 已知未覆盖：超时路径无单测
- QA 建议：smoke | full（按 `handoff.md` §4.7 定档）
```

**R0 / R1 的轻量产出（≤4 行）：**

R2 用上面的完整正文格式 + `## Review Digest`（≤8 行）。R0 / R1 不写完整正文，产出一份 **`Review Digest` ≤4 行**（不含标题行）+ 一句结论（结论仍三选一，写进 MR）；有实质问题就升 R2 再发 inline note。

```markdown
## Review Digest
- 改动面：docs/xxx.md、tests/yyy.test.js（2 文件 +42 −8）
- 风险点：无 | <一句，有就写具体位置>
- 已知未覆盖：未逐行读 diff（R0）| 只跑了 `node --test test/yyy.test.js`（R1）
- QA 建议：smoke | full（按 `handoff.md` §4.7 定档）
```

- 四行固定：改动面 / 风险点 / 已知未覆盖 / QA 建议；不为了凑行数编内容，也不扩成 R2 的五段正文。
- R0 / R1 期间发现逻辑 / 契约 / 数据疑点 → 立即升 R2（票面记 `Review: R1→R2（原因）`），改成 R2 的完整产出重做，不把轻量结论发出去。

**「跑」的边界（三档共通）：**

- review **不做功能级端到端验收**：真实入口、真机、端到端流程归 QA（`- QA: full`）。review 只做能**证明或推翻具体怀疑点**的定向反证：读代码、跑单个测试、跑一条命令。
- **R2 的复跑只做定向反证**，不重跑整套；**无 CI 且改了可执行代码**时才跑一次全量，有 CI 就以 CI 结论为准。
- **R0 不跑测试**；**R1 只在疑点跑单个相关单测**。三档节奏见 `refs/execution.md`「跑」一节。

**定档（写进交接块的 `- QA:` 行）：**

```bash
# 非测试文件的行数 / 文件数（T0：≤30 行、≤2 文件；测试文件不计入）
git diff --numstat <base>...<head> | awk -F'\t' '$3 !~ /(^|\/)(test|tests|__tests__|spec)\// && $3 !~ /\.(test|spec)\./ && $3 !~ /(^|\/)test_/ && $3 !~ /_test\./'
git diff --name-only <base>...<head>  # 是否碰敏感面
```

- 全部满足 T0 条件（**非测试文件** ≤30 行 / ≤2 文件；测试仍须跑绿；无敏感面 / 无新依赖 / 无视觉变化 / CI 绿）→ `- QA: smoke`
- 任一不满足，或拿不准 → `- QA: full`；**不要为了省 QA 猜**。
- 判定依据写进 `## Review Digest` 的 `QA 建议` 行，交付接块。
