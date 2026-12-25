# events.jsonl v1（本地运行事件）

| 项 | 值 |
|---|---|
| 版本 | 1.0（events.jsonl v1） |
| 生效日期 | 2026-12-25 |
| 适用范围 | 本地运行事件 `events.jsonl` 契约（看板与归因读取） |
| 维护者 | 工程负责人 |
| 相关文档 | [`handoff.md`](./handoff.md) §2 |

> 本文件是 `events.jsonl` 契约的**唯一正文**。它记录 Bot / worker 的运行事件，供看板与归因读取；票字段契约见 [`handoff.md`](./handoff.md) §2，两者互不替代。

## 1. 定位

- **本地文件，不是票。** 票从 git ref 读，events 从当前 checkout 的工作树读。
- **不进 git。** `.scratch/*/events.jsonl` 已在 `.gitignore` 里，不随 `origin` 树走。
- **换机 / 换 checkout 会缺。** 缺失时读方标「未采到」，不影响票表，也不回填。
- 路径固定：`.scratch/<feature-slug>/events.jsonl`（每个 feature-slug 一个文件）。

## 2. 版本号

当前版本 `v = 1`。每行必须带 `"v":1`；读方遇到未知 `v` 时整行跳过并计入坏行，不猜字段含义。破坏性变更升 major，只加可选字段不升。

## 3. 一行样例

```json
{"v":1,"ts":1796914260000,"project":"acme-plugin","slug":"acme-plugin","ticket":"07","stage":"review","role":"bot","outcome":"in-review","session":"ses_…","run":"…","started":1796914000000,"ended":1796914260000}
```

一行一个完整 JSON 对象，不要数组、不要缩进换行。单行**小于 4KB**。

## 4. 字段

### 必填

| 字段 | 类型 | 说明 |
|---|---|---|
| `v` | number | 契约版本，固定 `1` |
| `ts` | number | 事件时间，Unix 毫秒 |
| `project` | string | 项目注册表 slug（`~/.orca/bot-projects.md`） |
| `slug` | string | feature-slug，即 `.scratch/<slug>/` |
| `ticket` | string | slug 内的裸票号，如 `"07"`，不带路径 |
| `stage` | string | 事件所属阶段，见枚举 |
| `role` | string | 写事件的执行体类型，见枚举 |
| `outcome` | string | 该事件的结果，见枚举 |

票的跨 slug 唯一键由 `slug` + `ticket` 拼出（对齐看板契约的 `key`），`ticket` 本身不跨 slug 唯一。

### 可选

| 字段 | 类型 | 说明 |
|---|---|---|
| `session` | string | Orca session id |
| `run` | string | run / dispatch 标识 |
| `started` | number | 开始时间，Unix 毫秒 |
| `ended` | number | 结束时间，Unix 毫秒 |
| `task` | string | 任务标识（如 Orca task id） |
| `parent` | string | 父事件 / 父会话标识 |

时间字段（`ts` / `started` / `ended`）一律为毫秒。缺可选字段时读方按 `null` 处理，不补默认值。

## 5. 枚举

枚举是**开放字符串**：写方只用下列值，读方必须容忍未知值并原样展示 / 忽略，不得报错、不得猜测映射。

| 字段 | 取值 |
|---|---|
| `stage` | `spec` / `dev` / `review` / `qa` / `merge` |
| `role` | `bot` / `worker` / `human` |
| `outcome` | 票状态：`ready-for-agent` / `in-progress` / `in-review` / `changes-requested` / `review-approved` / `ready-to-merge` / `done` / `hold` / `needs-spec-rework` / `needs-decision`；或门禁结果：`pass` / `fail` / `timeout` / `error` |

## 6. 写

- **一次 `write` + `O_APPEND` 写完一整行**，不要分多次写、不要先读后重写整个文件。
- 单进程内串行追加；并发写方各自一行，靠 `O_APPEND` 的原子追加，不共享内存缓冲。
- 写前不读历史。写失败只能丢弃该事件或落 stderr，不得截断 / 重写已有行。
- 不在 Bot 里加埋点属于 Spec 1 的范围；本规范只定义格式与读写约束。

## 7. 读

- 只读工作树文件**尾部**，上限 **10k 行 / 4MB**，先到哪条截哪条；不整文件载入。
- 坏行（JSON 解析失败、缺必填字段、`v` 未知、超长）**跳过并计数**，计入读结果的 `errors`；不能因一行坏掉整批。
- 文件不存在、被截断或读权限不足 → 该数据源标 `partial`，字段显示「未采到」，不写 0、不影响票表。
- 不按文件 mtime 或行序推断票状态；事件只是运行态补充，票状态仍以 `Status:` 为准。

## 8. 与看板的关系

- 看板把 events 作为**归因硬线索之一**：票 `**Worktree:**` 绝对路径 ↔ worker workspace ↔ events / 会话 `directory`。
- events 缺失时归因显示「未归因」，不回退到项目名 / worker 名猜测。
- 本文件与票契约分开演进：改事件字段不改 `handoff.md` §2，改票字段不改本文件。
