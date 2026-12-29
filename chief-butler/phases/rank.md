# 阶段 2 · RANK（排序）

> 进入 RANK 前先读 `refs/plan-contract.md`。

目标：把 SCAN 的输入表排成一个明确的顺序，并给每条一行理由。

## 候选集

- 排除 `override.md` 里写了 `hold <slug>` 的项目（它们不参与排序，摘要里标红）。
- `dev_wip <slug> 0` 的项目**仍参与排序**（它只停派新工，不停收口）；两者分工见 `refs/plan-contract.md`。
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
| dev | 该项目的**有效上限**（override `dev_wip` > plan 表 `dev_wip` > `DEV_MAX_WORKERS` 默认 2） | 只来自 override 的 `global_dev_wip <n>`；没写就不封顶 |
| review / qa | 不写进 plan，维持现状 | 维持现状 |
| merge | 不写进 plan，维持现状 | 维持现状 |

有效上限的优先级与 `0` 的三种含义只在 `refs/plan-contract.md` 写了一遍，这里不重复。

- 判断某项目是否满员，用它的**有效上限**，不是 plan 表里的原值：`in_progress >= 有效上限` 的项目，plan 表 `dev_wip` 写 0，表示“此刻满员只收口”（软满员，不是暂停）。
- 有 override `dev_wip` 的项目，plan 表那一列只是我的判断记录——闸门按 override 算，写 0 也不会盖过 override。
- plan 头部**不再有 `global_dev_wip`**：我不写，写了也不生效。全局上限由 owner 在 `override.md` 里决定，我只在摘要里指出当前是有上限还是不封顶，不替他模拟全局闸门。
- plan 只给建议，真正的并发闸门在 `dev-precheck.sh`（本项目桶）与 `dev-butler/scripts/plan-gate.sh`。

## 输出

排好的列表，每条带一行理由，例如：

```
1. acme-edge    blocked=3  oldest=26h  → 上游堵了 3 张下游票
2. acme-api blocked=0  oldest=4h   → 正常推进
3. acme-api        held by override       → hold
```

> 理由只能引用 SCAN 读到的数字；没有数字就写“无信号，按注册表顺序”。
