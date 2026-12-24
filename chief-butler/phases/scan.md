# 阶段 1 · SCAN（收集）

> 进入 SCAN 后先读本文件，再按步骤执行。

目标：把排序需要的输入收集齐。**只读**，不写任何文件；需要落盘的中间结果放本轮上下文或 `mktemp`。

## 1. 注册表

```bash
REG="${ORCA_BOT_PROJECTS:-$HOME/.orca/bot-projects.md}"
awk -F'|' '/^\|[^|]*\|/ {
  slug=$2; path=$3; branch=$4
  gsub(/^[ \t]+|[ \t]+$/, "", slug); gsub(/^[ \t]+|[ \t]+$/, "", path); gsub(/^[ \t]+|[ \t]+$/, "", branch)
  if (slug=="" || slug=="slug" || slug ~ /^-+$/) next
  if (slug ~ /^_/ ) next
  print slug "\t" path "\t" branch
}' "$REG"
```

- 注册表不存在或为空：记一条 `registry-missing`，本轮只做摘要，不写 plan。
- 路径不存在的项目：记 `project-missing`，跳过它的票面统计，但保留在摘要里。

## 2. 每项目的票面计数

对每个已登记项目：

```bash
P=<path>
grep -h '^\*\*Status:\*\*' "$P"/.scratch/*/issues/*.md 2>/dev/null \
  | sed -E 's/^\*\*Status:\*\*[[:space:]]*//' | sort | uniq -c
```

另外记：

- `dispatchable`：`ready-for-agent` + `changes-requested` 的张数（dev 能接的）
- `in_progress`：`in-progress` 的张数
- `blocked`：所有票 `Blocked by` 列表里未 done 的条目总数（阻塞下游的规模）
- `risk`：`needs-decision` + `hold` 的张数
- `oldest_dispatchable_age`：可派票中最早的文件 mtime（小时）

## 3. 待 owner 拍板的 item

```bash
orca bot list --json | jq -r '.result.bots[].name'
# 对每个 bot：
orca bot item list --bot <name> --status needs-you --json
```

对每条记：`bot`、`number`、`title`、`version`、`createdAt`、`question`。
读不到某个 bot 的 item：记 `items-unreadable:<bot>`，不要猜。

## 4. 锁与扫描器状态

- 认领锁：`ls -la "${SCAN_CLAIM_DIR:-$HOME/.orca/scan-locks}"/*/ 2>/dev/null`，记锁文件与 mtime。
- 扫描 automation：`orca automations list --json`，对每条记 `name`、`enabled`、`lastRunAt`、`nextRunAt`。
  **enabled=false 的扫描器要进摘要的标红项**（例如 dev 的 Frontier 扫描被关掉）。
- 卡票对账：`scan-claim.sh status <bot> <project>`（可选，只读）。

## 5. 计划现状

- 读 `~/.orca/portfolio/plan.md` 与 `~/.orca/portfolio/override.md`（可能不存在）。
- 记：plan 是否过期、上一轮 rank 顺序、history 里连续轮数。

## 6. 输出：输入表

在上下文里整理成一张表，供 RANK 使用：

| slug | path | dispatchable | in_progress | blocked | risk | oldest(h) | items | lock | scanner |
|---|---|---|---|---|---|---|---|---|---|

> 任何一项读不到就写 `?` 并记原因；不要用 0 冒充“没有”。
