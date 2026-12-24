# 阶段 2 · RANK（排序）

> 进入 RANK 前先读 `refs/plan-contract.md`。

目标：把 SCAN 的输入表排成一个明确的顺序，并给每条一行理由。

## 候选集

- 排除 `override.md` 里写了 `hold <slug>` 的项目（它们不参与排序，摘要里标红）。
- registry 里路径不存在的项目仍然列出，但排在最后并注明原因。
- 没有可派票的项目仍参与排序（它可能卡在 review/qa/merge），只是得分低。

## 排序规则（自上而下，先满足先定）

1. **override 的 `first <slug>`**：按出现顺序排最前；可写多行。
2. **紧急分**（只在没有 `first` 的项目之间比较）：

   ```
   score = 50 × blocked
         + 25 × risk
         + min(oldest_dispatchable_age_hours, 72)
         + (dispatchable > 0 ? 10 : 0)
         + (needs_you_items > 0 ? 5 : 0)
   ```

   - `blocked`：被这个项目卡住的下游票数——上游越堵越该先做。
   - `risk`：`needs-decision` + `hold` 的票数。
   - 等待时长封顶 72，避免一个老项目永远压住新项目。
3. **同分**：按注册表出现顺序，再按 slug 字母序。
4. **饿死保护**：读 `~/.orca/portfolio/rank-history.tsv`（每轮每项目一行 `date rank slug dispatchable`）。
   若某项目有可派票、却连续 3 轮排在第 1 之外，本轮机**强制置顶**，并在理由里写 `starved: 已连续 3 轮`。
   每轮结束后追加本轮记录；只保留最近 200 行。

## WIP 上限

| 阶段 | 每项目 | 全局 |
|---|---|---|
| dev | plan 表里的 `dev_wip`（默认 2） | plan 头部 `global_dev_wip`（默认 3） |
| review / qa | 不写进 plan，维持现状 | 维持现状 |
| merge | 不写进 plan，维持现状 | 维持现状 |

- 每项目 WIP 用在写 plan 时对 `in_progress` 的判断：`in_progress >= dev_wip` 的项目 `dev_wip` 写成 0，表示“满员只收口”。
- 全局 WIP 只是提示，真正的并发闸门在 `dev-precheck.sh`。

## 输出

排好的列表，每条带一行理由，例如：

```
1. acme-edge    blocked=3  oldest=26h  → 上游堵了 3 张下游票
2. acme-api blocked=0  oldest=4h   → 正常推进
3. acme-api        held by override       → hold
```

> 理由只能引用 SCAN 读到的数字；没有数字就写“无信号，按注册表顺序”。
