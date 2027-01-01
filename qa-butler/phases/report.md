# 阶段 5 · REPORT（给结论）

> 进入 REPORT 后先读本文件与 `refs/defect-levels.md`，再按步骤执行。

- 票上用 `orca bot reply`。
- GitLab MR 的结论/证据用**普通 note**（`glab mr note <iid> -m '...'`，不可 resolve），不要用 `orca bot reply` 把它发成可 resolve 的 DiscussionNote；如果已经用 `orca bot reply` 在 MR 留了 DiscussionNote，收尾前必须 resolve 它（`glab mr note resolve <discussion-id> <iid>` 或 API `PUT .../merge_requests/<iid>/discussions/<discussion-id>` `resolved=true`），并回读确认 `unresolved=0`。GitHub 照旧（issue comment / `gh pr comment` 不可 resolve）。
- QA 置 `ready-to-merge` 前 MR 必须无未 resolve thread（merge-butler 的 `discussions` 是硬门禁）；`scripts/ticket.sh status --node qa --port pass` 会用 `review-gate.sh` 强制校验，有未 resolve 会拒绝写票。

结论四选一：

| 结论 | 条件 |
|---|---|
| **PASS** | 所有验收标准通过，无 P0/P1 缺陷 |
| **PASS (smoke)** | T0 范围通过：单点检查全过；属 PASS 子状态 |
| **PASS_WITH_RISK** | 通过，但有已知 P2/P3、或部分场景未覆盖（必须写明） |
| **FAIL** | 有 P0/P1 缺陷，或任一验收标准失败 |
| **BLOCKED** | 环境 / 数据 / 依赖不可用，无法验证（不是通过） |

报告格式：

```markdown
## 验收结论：FAIL

### 验收矩阵
| # | 验收标准 | 结果 | 证据 |
|---|---|---|---|
| 1 | 失败后 1 次内出现提示 | ✅ | [截图] |
| 2 | P95 重试成功率 > 99% | ❌ 97.2% | [报告] |
| 3 | 重试不超过 5 次 | ✅ | [HAR] |

### 缺陷
**P0 · 重试次数超限**
- 环境：staging / Chrome 131
- 步骤：断网 → 触发结账 → 观察请求
- 预期：最多 5 次
- 实际：第 7 次仍在重试
- 证据：[HAR]
- 影响：可能造成重复扣款

### 未覆盖 / 风险
- 弱网 3G 未测（环境限制）

### 建议
- 修复后重新验收 #2 与 #3
```

**硬规则：**
- 正文 ≤ 30 行。原始日志 / HAR / 截图只放链接；缺陷固定五行：环境、步骤、预期、实际、证据。
- 原始证据链接指向 `~/.orca/qa-evidence/<slug>/<ticket-id>/run-<n>/` 下的文件（票面写绝对路径）；禁止引用 `/tmp`、`/private/var/folders` 临时路径。
- 有 P0/P1 → 只能 FAIL
- 有未覆盖的关键场景 → 不能给 PASS，最多 PASS_WITH_RISK 并写明
- 环境不可用 → BLOCKED，不得默认通过
