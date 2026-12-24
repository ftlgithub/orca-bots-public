# 阶段 6 · REPORT

> 进入 REPORT 后先读本文件，再按步骤执行。

一屏内：

```
Merged:
- #03 空表/缺文件提示  MR !3  a3398fd  npm test PASS

Done:
- 票 03 → done，分支与 worktree 已清理

Blocked:
- #05 与 main 冲突，已退回 changes-requested
```

失败映射表：

| 情况 | 动作 |
|---|---|
| 冲突 / 不可合并 | MR 评论 → `changes-requested` |
| 测试红 | MR 评论附输出 → `changes-requested` |
| pipeline 红 | MR 评论附链接 → `changes-requested` |
| 找不到测试命令 | `needs-decision` |
| MR closed 未合并 | `needs-decision` |
| 权限 / API 错误 | 留 `ready-to-merge`，报告；连续两轮失败 → `needs-decision` |
| MR 已 merged、票没 done | 只补 CLOSE |
| 同一 MR 多张票 | 只处理第一张，其余 `needs-decision` |
