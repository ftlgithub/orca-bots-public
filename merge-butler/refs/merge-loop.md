# 省上下文（merge-butler 专用）

> 通用输出规范在 `refs/execution.md`；本文件是合并流程额外的三条硬规则。

工具输出一旦进上下文，之后每一轮都会重发，这是协调者开销的主要来源。三条硬规则：

1. **>50 行的输出先落盘**：`cmd > /tmp/x.json`，只打印摘要（≤10 行）。
2. **一票一条命令**：`scripts/merge-once.sh --next <项目绝对路径>` 自己扫描、抢锁、门禁、复测、合并、main 复验、MR note、收口。正常输出不到 10 行，**直接汇报**；最后一行 `NO RECHECK` 是字面意思——不要再 pull、不要查 worktree、不要重跑 git status、不要读 `phases/*`。
   失败（`MERGE-FAIL <step>:`）才读对应阶段文件；只有手工复查时才单独跑 `merge-gate.sh` / `merge-verify.sh`。
   CLOSE 成功后会多一行 `FOLLOWUP sent|duplicate|noop|warn ...`（回流评估结果），原样抄进汇报 Notes 即可；`warn` 不改变合并结果，不要重跑或补发。
   **脚本直接跑，不要 grep 源码确认它怎么工作。** 用法和输出格式以本文件和 `phases/*.md` 为准；只有本轮改过脚本时才读，且只读 `git diff` 的改动块。
3. **同一份数据只进上下文一次**：要再看就记文件路径，不要重跑同一条命令。

目标：一票合并 ≤6 个回合（2026-12-09 之前 35+，改成逐段脚本后 18，快路径首测 18/349k）。判定规则仍按 `phases/gate.md`。
