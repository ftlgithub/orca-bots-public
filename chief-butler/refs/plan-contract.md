# plan 与 override 契约

`~/.orca/portfolio/` 下两个文件：

| 文件 | 谁写 | 谁读 |
|---|---|---|
| `plan.md` | chief-butler | dev-precheck.sh、chief、owner |
| `override.md` | owner | chief、dev-precheck.sh |

## plan.md

纯文本 Markdown，头部是 `# key: value`，之后一张表。

```markdown
# chief plan v1
# generated: 2026-12-14T09:00+08:00
# expires: 2026-12-15T00:00+08:00
# expires_epoch: 1797163200
# global_dev_wip: 3
# reason: acme-edge 有阻塞 3 张下游票的合并
# starved: none
# hold: none

| rank | slug | dev_wip | note |
|---|---|---|---|
| 1 | acme-edge | 2 | blocked=3 oldest=26h |
| 2 | acme-api | 1 | blocked=0 oldest=4h |
```

### 字段

| 字段 | 必填 | 含义 |
|---|---|---|
| `expires_epoch` | 是 | 过期时间（epoch 秒）。**过期 = 计划作废**，dev 回到注册表顺序 |
| `global_dev_wip` | 否 | 全局 dev 并发上限，默认 3 |
| `rank` | 是 | 1 起，越小越先 |
| `slug` | 是 | 必须与注册表里的 slug 完全一致 |
| `dev_wip` | 是 | 该项目允许的 dev 并发；0 = 满员，只收口不派新工 |
| `note` | 否 | 一行理由，引用数字 |

### 读取方（dev-precheck.sh）的规则

- 只读 `expires_epoch`、`global_dev_wip`、`rank`、`slug`、`dev_wip`；其余行忽略。
- plan 缺失、过期、没有本项目的行：退回注册表顺序与原来的默认上限。
- 表里没有某个项目：按注册表顺序排在表内项目之后。
- **永远不因为 plan 而放行**：DAG 门禁、认领锁、票面检查仍然先过。

## override.md

owner 手写，永远优先于 plan；chief 只读不写。

```markdown
# 每行一条；# 开头是注释
hold acme-edge
first acme-edge
global_dev_wip 2
slack: #eng-updates
```

| 指令 | 效果 |
|---|---|
| `hold <slug>` | 该项目停止接收新派工；chief 不把它排进 plan 表 |
| `first <slug>` | 强制排最前；多行按出现顺序 |
| `global_dev_wip <n>` | 覆盖全局 dev 并发上限 |
| `slack: <#channel>` | 摘要发到这个频道；没有就不发 Slack |

- slug 必须与注册表一致；不认识的指令忽略并在摘要里提示。
- override 不存在 = 没有覆盖。
- 修改后下一轮 chief 或 dev-precheck 立即生效，不需要重启。
