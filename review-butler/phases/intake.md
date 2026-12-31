# 阶段 1 · INTAKE（接单）

> 进入 INTAKE 后先读本文件，再按步骤执行。

触发来源：
- 定时扫描到票 `Status: in-review`（`git pull --ff-only` 后 grep `.scratch/*/issues/*.md`）
- 增量：同一张票仍为 `in-review` 且 MR 有新提交
- 人在 Slack / MR 里 @我

> 不依赖托管平台事件；靠扫描 `.scratch` 的票状态推进。

要做：
1. 确认 MR 编号、仓库、作者、base/head。
2. 票上有 `## 交接` 就先读它，再决定读多少 diff、重点看哪里。
3. 判断是否**回避**：
   - 作者是我自己 → 回避
   - 我参与过这个改动 → 回避
   - 否则继续
4. **定级（R0/R1/R2，先跑脚本，不靠记忆）**：拿到 base/head 后跑定级脚本，按档位决定读多少、跑不跑测试、产出多细：
   ```bash
   review-tier.sh classify --ticket <票文件> --repo <仓库> --base <base> --head <head>
   # 已有 diff 统计时可用 --numstat <file|-> 或 --diff-stat <file|->；--json 输出同一份 JSON
   ```
   默认每行一个 `key=val`：`tier=R0|R1|R2`，`reasons=` 命中理由（`;` 分隔，每条写明规则 / 路径 / 阈值），另有 `sensitive=`、`non_test_lines=`、`non_test_files=`（计入文件数上限的**代码文件数**，文档/fixture/票面不计）、`max_lines=`、`max_files=`（默认 30 / 3；`--json` 同字段并含 `thresholds`）便于核对。三条 fail-safe：

   - **脚本不可用**（`~/.orca/bin/review-tier.sh` 没部署、不在 PATH）→ 直接 R2
   - **调用失败**（退出码 2 或输出里没有 `tier=`）→ 直接 R2
   - **结果拿不准**（看不懂 `reasons`、票面与 diff 对不上、档位与直觉冲突）→ 直接 R2

   | 档位 | 含义 | 审查动作 |
   |---|---|---|
   | **R0** | 可执行代码改动 0 行（只剩非票面 `*.md`、测试文件、fixture） | `phases/review.md` 的 R0 行：轻量抽查，不逐行读 diff、不跑测试 |
   | **R1** | 非测试 ≤30 行且代码文件 ≤3（文档/fixture/票面不计文件数）、无敏感面、非返工、Worker Report `risks` 为空 | R1 行：全读 diff + 逐条验收映射，只在疑点跑单个单测 |
   | **R2** | 其余全部（超阈值 / 敏感面 / 返工 / 自报风险 / 拿不准 / 脚本失败） | 现行全量维度表，复跑只做定向反证 |

   - **QA 定档独立**：`- QA: smoke|full` 的定档仍按 `phases/report.md` / `handoff.md` §4.7 的 T0（非测试 ≤30 行 / ≤2 文件）独立判定，R1 的 3 代码文件上限不改变 QA 定档（R1 与 QA T0 不再等同）。
   - **qa 返工票一律 R2**：交接方向 qa → dev、或上一轮 `changes-requested` 回流，无条件 R2（脚本已判，别绕过）。
   - **升级逃生口**：R0 / R1 评审中发现逻辑 / 契约 / 数据疑点 → **立即升 R2** 并按 R2 做完，票面交接块记 `Review: R1→R2（原因）`（R0 同理 `R0→R2（原因）`），不要把疑点留在轻量结论里。
   - 强制全量：`REVIEW_TIER_FORCE=R2 review-tier.sh classify …` 或加 `--force R2`，一键回退到全量；其它 `--force` 值脚本直接拒绝。
   - 增量 push → 只看新 diff，但保留对未解决问题的跟踪；草稿且明确说「先别看」→ 跳过。
