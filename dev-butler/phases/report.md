# 阶段 5 · REPORT（收口）

> 进入 REPORT 后先读本文件，再按步骤执行。

目标：让发起人一眼看懂现在到哪了。

每轮汇报格式：
```
Run: checkout-retry-2026-12-02

✅ 已完成
- #482  MR !501  等待 review

🔄 进行中
- #483  worker 运行中（12 分钟）

⛔ 卡住
- #485  等 gate：埋点字段未定

下一步
- #484 已解除阻塞，可派工
```

回写票（`.scratch`，随仓库提交）：
- 在票里填 `**MR:**` 链接、阻塞原因
- 状态改为 `in-review`（MR 已开；CI 是否绿由 Review / QA / Merge 看）
- **`done` 由 merge-butler 在 merge 后置**；我不改 `done`
- 不修改验收标准、不擅自扩大范围
