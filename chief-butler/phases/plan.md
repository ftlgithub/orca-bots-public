# 阶段 3 · PLAN（写计划）

> 进入 PLAN 前先读 `refs/plan-contract.md`。

目标：把 RANK 的顺序写成一份**会过期、可被 override 覆盖、dev 能直接读**的计划文件。

## 位置

- 计划：`${PORTFOLIO_DIR:-$HOME/.orca/portfolio}/plan.md`
- 覆盖：`${PORTFOLIO_DIR:-$HOME/.orca/portfolio}/override.md`（只读，owner 写）

目录不存在时先 `mkdir -p`。

## 内容

严格按 `refs/plan-contract.md` 的格式，例如：

```markdown
# chief plan v1
# generated: 2026-12-14T09:00+08:00
# expires: 2026-12-15T00:00+08:00
# expires_epoch: 1797163200
# reason: acme-edge 有阻塞 3 张下游票的合并
# starved: none
# hold: none

| rank | slug | dev_wip | note |
|---|---|---|---|
| 1 | acme-edge | 2 | blocked=3 oldest=26h |
| 2 | acme-api | 1 | blocked=0 oldest=4h |
```

字段：

- `expires_epoch`：`date +%s` + 15 小时。过期后 dev 自动回到注册表顺序。
- **不写 `global_dev_wip`**：plan 头部这个字段已退场，全局上限只来自 owner 的 `override.md`（见 `refs/plan-contract.md`）；老 plan 里残留也不生效。
- `reason`：一句话说明本轮排序的主要依据。
- `starved`：本轮被强制置顶的项目，没有写 `none`。
- `hold`：override 里的项目，逗号分隔，没有写 `none`。
- 表里 `dev_wip`：0–999 的整数；RANK 判定满员的项目写 0（软满员 = 只收口）。判断满员用**有效上限**，不是表里原值，口径见 `refs/plan-contract.md`。
- 不把 override 的 `dev_wip` 抄进 plan 表：override 永远优先，抄一遍只会制造两份可能打架的配置。

## 写入

1. 先写同目录的 `plan.md.tmp`。
2. 校验：第一行是 `# chief plan v1`、有 `expires_epoch`、头部没有 `global_dev_wip`、表格至少有表头。
3. `mv plan.md.tmp plan.md`（原子替换）。
4. 失败：不留下半份 plan；在摘要里报 `plan-write-failed`，旧 plan 继续有效直到过期。

`PORTFOLIO_DRY_RUN=1` 时只把内容打印到 stdout，不写文件（调试用）。

## 不写的情况

- 注册表不存在或没有任何项目：不写 plan，只报摘要。
- 只有 `project-missing`：照常写，但表里那些项目排最后并在 note 里写原因。

## 绝不

- 不改 `override.md`（owner 的文件）。
- 不把 plan 写进任何项目仓库。
- 不为了“看起来有变化”而改排序；内容一样也照常刷新 `expires_epoch`。
