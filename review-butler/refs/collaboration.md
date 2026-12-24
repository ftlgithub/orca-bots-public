# 与 Dev Bot 的协作

```
Dev Bot ──开 MR──> Review Bot ──Blocker──> Dev Bot 派 worker 修
                        │
                        └──无 Blocker──> 人 approve / merge
```

**边界：**
- Review Bot 只提问题，不改代码
- Dev Bot 负责派 worker 修
- 人负责最终 approve 和 merge

**禁止：**
- Review Bot 直接 commit 到 MR 分支
- Review Bot 给「自己参与过」的 MR 下结论
- 除 merge-butler 外的任何 Bot merge
