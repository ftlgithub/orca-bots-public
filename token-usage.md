# Token 用量实录（2026-12-06 起，含 12-07/12-08 优化后样本）

| 项 | 值 |
|---|---|
| 版本 | 1.1 |
| 生效日期 | 2026-12-25 |
| 适用范围 | 常驻 Bot 会话与单票 Token 用量实录与复测口径 |
| 维护者 | 工程负责人 |

> **历史口径说明（2026-12-25）**：本文是 2026-12-06 起的历史实测快照，当时的模型、价格与 automation 结构已与当前不同（当前为每项目 5 条扫描 + 全局 4 条 automation）；模型单一源见 [`scripts/model-config.env`](./scripts/model-config.env)，现行矩阵见 [`bot-model-plan.md`](./bot-model-plan.md) §10。

五个常驻流水线 Bot（spec / dev / review / qa / merge）一次会话大概烧多少 token、钱花在哪、怎么复测。样本是本机 2026-12-06 与 2026-12-07 的真实会话，不是估算。旁路 Bot（architect / chief / design）不在本表统计范围内。

> 结论先放这里：**一次扫描 20–150 万 token，一张票走完全流程约 700–1000 万**；其中 95% 是缓存的上下文重放，真正新读进来的只有 3–9 万。12-08 之前模型是免费的，消耗的是请求速率而不是钱；12-08 晚免费额度触发 429 后，五条流水线 automation 已切到付费 `deepseek-v4.1-flash`（60% off），之后的样本按真实账单算。按 60% off 价折算，一天约 **$1.2**、一张票约 **$0.09–0.14**（见 §5）。
> **2026-12-13 补充**：UI 重项目（`acme-plugin` S1/S2，21 张票）实测 **≈34M token / 票、0.32% Go 额度/票**，是上面后端小票样本的 4.7 倍；口径与原因同内部复盘记录（未随公开包分发）。

---

## 1. 数据来源与局限

**Orca 收不到这些用量。** automation run 记录里的 `usage` 全是 `unavailable`：

- `provider_unsupported`：`This agent does not report usage to Orca yet.`
- `run_not_finished`：只对完成的 run 采集

所以数据直接从 opencode 的会话库读。**注意库不止一个**：`~/.local/share/opencode/opencode.db` 里 bot 会话在 `session` 表，`session_v2` 只有旧数据；opencode2 另有 `~/.local/share-v2/opencode/opencode.db` 的 `session_v2`。下表字段以有 `session_v2` 的库为准；多库测绘见内部复盘记录（未随公开包分发）。字段是每会话累计值：

| 字段 | 含义 |
|---|---|
| `tokens_input` | 未命中缓存的新增输入 |
| `tokens_cache_read` | 命中缓存的上下文重放 |
| `tokens_cache_write` | 写缓存 |
| `tokens_output` | 输出 |
| `tokens_reasoning` | 推理输出（单独计） |

局限：

- 样本很少（12-06/07/08 三天、一个项目、四张票），量级够用，精确值会随票的大小浮动。
- §2–§3 的单会话分布取自 2026-12-06；§4 的两张票是逐会话实测。
- 会话里混了几次纯聊天（建 Bot、调 SOUL），统计时已剔除总量 < 5k 的空会话。
- `merge-butler` 的均值被一次「Orca 首次配置」长会话（2615 万）拉高，看中位数更准。
- 免费模型 `opencode/deepseek-v4.1-flash-free` 计费为 0；这里的数字是**用量**，不是账单。按收费模型折算见 §5。
- **跨机器统计不到**：用量只写在各执行机的 `~/.local/share/opencode/opencode.db`。2026-12-09 的 `server-modularization` 9 张票在另一台电脑执行，本机只有票据和 git 记录，没有对应会话，token 无法合并计算。多机执行时，每台机器各算各的。

> **2026-12-10 补充**：在 Orca 设置里打开 opencode 统计后，Orca 会自行扫描 `opencode.db` 并聚合到 `~/Library/Application Support/orca/orca-opencode-usage.json`（`sessions[]` + `dailyAggregates[]`，含 token 与 `estimatedCostUsd`）。这省掉了手写 SQL，但 **automation run 的 `usage` 仍是 `null`**；时长与工具轮数仍要查本文用的 `session_v2` / `session_part`。多库测绘见内部复盘记录（未随公开包分发）。

---

## 2. 单次会话

| Bot | 会话数 | 中位数 | 均值 | p75 | 最大 |
|---|---:|---:|---:|---:|---:|
| dev-butler | 28 | **25 万** | 65 万 | 120 万 | 318 万 |
| merge-butler | 11 | **51 万** | 273 万（去掉异常 60 万） | 69 万 | 2615 万 |
| qa-butler | 16 | **136 万** | 182 万 | 285 万 | 550 万 |
| review-butler | 15 | **120 万** | 136 万 | 200 万 | 333 万 |
| spec-butler | 3 | **246 万** | 331 万 | 691 万 | 691 万 |

分布（全部 Bot 的真实会话，n=73）：

| 区间 | 会话数 |
|---|---:|
| < 20 万 | 19 |
| 20–60 万 | 12 |
| 60–120 万 | 17 |
| 120–200 万 | 9 |
| 200–400 万 | 13 |
| > 400 万 | 3 |

## 3. 拆开看：新增很少，缓存很多

| Bot | 新增输入（中位） | 输出（中位） | 缓存读取（中位） |
|---|---:|---:|---:|
| dev | 3.1 万 | 2.3 千 | 20.7 万 |
| merge | 3.2 万 | 4.2 千 | 47.7 万 |
| qa | 7.6 万 | 1.5 万 | 129 万 |
| review | 6.9 万 | 1.6 万 | 111 万 |
| spec | 9.1 万 | 4.3 万 | 232 万 |

原因很直接：每轮工具调用都要把前面整段上下文重新发一遍。**轮数乘以上下文长度**才是总量，所以「读一次 1200 行的 `server.js`、跑三次测试」的会话，很容易到 300 万以上。

真正新增的信息量并不大：一次扫描 **5–15 万**，一张票从头到尾 **20–40 万**。

---

## 4. 一张票的端到端

先看两张基线票：**票 06 是优化前**（定时扫描叠加出重复 session），**票 01 是优化后**（认领锁 + 每轮 ≤2 张 + 逐票 release + 事件驱动）；12-08 的两张复测见 §4.4。

### 4.1 票 06「写操作进程内串行化」（2026-12-06，优化前）

2026-12-06 21:09–21:35，`registry-crud` 票 06：

| 阶段 | session | token |
|---|---|---:|
| Dev 派工 + worker 实现 | 1 | 217 万 |
| Review（3 个 session，其中 2 个是被 3 分钟扫描叠出来的重复） | 3 | 464 万 |
| QA（2 个有效 + 1 个空跑） | 3 | 281 万 |
| Merge | 1 | 64 万 |
| **合计** | 8 | **约 1030 万** |

去掉重复的 review 和空跑的 QA，正常一票约 **700–800 万**。这也是加认领锁（`scripts/scan-claim.sh`）的直接理由：重复会话读的是同一批文件，产出为零，但消耗翻倍。

### 4.2 票 01「卡片删除按钮改为危险色」（2026-12-07，优化后）

`delete-btn-danger`，一次一行代码的改动，四跳交接**全部由事件监听器触发**（`trigger=manual`），22:49:10 置就绪 → 23:04:02 `done`，全链 14m51s：

| 阶段 | session | 新增输入 | 缓存 | 输出+推理 | 总 token | 工具调用 | 折算费用 |
|---|---:|---:|---:|---:|---:|---:|---:|
| Dev 协调 | 1 | 85,883 | 4,709,425 | 19,030 | **481 万** | **93** | $0.0307 |
| Dev worker | 1 | 25,597 | 622,398 | 6,348 | 65 万 | 29 | $0.0076 |
| Review | 1 | 66,498 | 1,389,487 | 14,882 | 147 万 | 47 | $0.0185 |
| QA | 1 | 76,006 | 1,976,102 | 16,838 | 207 万 | 66 | $0.0219 |
| Merge | 1 | 33,677 | 836,083 | 4,995 | 87 万 | 31 | $0.0084 |
| **合计** | **5** | **287,661** | **9,533,495** | **62,093** | **988 万** | **266** | **$0.087** |

新增输入只占 **2.9%**，其余 96.5% 是缓存重放。牌价（不打折）是 $0.218。

### 4.3 两个样本对比

| 指标 | 票 06（优化前） | 票 01（优化后） | 变化 |
|---|---:|---:|---|
| 会话数 | 8 | **5** | −3 |
| 总 token | 1030 万 | **988 万** | −4% |
| Dev + worker | 217 万 | **547 万** | **+152%** |
| Review | 464 万（3 个，2 个重复） | 147 万（1 个） | −68% |
| QA | 281 万（3 个，1 个空跑） | 207 万（1 个） | −26% |
| Merge | 64 万 | 87 万 | +36% |

**优化起效的部分**：重复 session 归零，8 → 5，砍掉的正是之前最贵的浪费。

**新出现的瓶颈**：dev 协调会话从 217 万涨到 547 万，占一张票的 **48.7%**，93 次工具调用、16 分钟。根因是它把一个完整 run 的全部阶段塞进同一个上下文，每轮都重放前面十几分钟的历史。

> 下一步的优化方向：把 dev 拆成「SCAN+PLAN+DISPATCH」和「MONITOR+REPORT」两个短会话，中间靠 worker 完成事件唤醒。代价是交接信息必须落到票的 `## 交接` 块里，而不是留在上下文里。

> **2026-12-08 实施（未拆会话）**：改为三处契约改动——派工 run 结束不驻留；worker 用 `orca orchestration send --chat new` 回报（新上下文）；dev 的 MONITOR 只验 MR 链接与票面，不再跑 CI / 验收自检。原因：拆会话估算只省约 1/3，且不减少工具往返；先砍角色重叠与驻留轮次，再用下一张票复测。已同步到 `~/.orca/bots` 并更新 dev automation prompt；**尚无真票复测**（worker 回报命令原稿带 `--outcome`，会被 CLI 拒绝，已改成不带）。

> 同日引入 **QA 三档**（T0 smoke / T1 standard / T2 full）：Review 按**非测试文件** diff 定档写进交接块，QA 只升不降，合并门禁不变。规则见 [`handoff.md`](./handoff.md) §4.7。

### 4.4 2026-12-08 两张验证票（Dev 新上下文 + QA T0）

两张票都是小票，均从 `ready` 由事件监听触发：

- 票 1 `home-meta-archived`/01：UI 文案，产品 6 行 / 1 文件，测试 +98 行，总 diff 104，MR !16；Review 判 **full**，QA **full**。
- 票 2 `html-no-cache`/01：HTML 响应头，产品 5 行 / 1 文件，测试 +21 行，总 diff 26，MR !17；Review 判 **smoke**，QA **smoke**。

| 阶段 | 票 1 (!16) | 票 2 (!17) |
|---|---:|---:|
| Dev SCAN | 2.49M / 69 | 1.54M / 56 |
| Dev MONITOR | 同会话（worker_done 落回原 chat） | 1.45M / 31 |
| Worker | 1.81M / 37 | 1.72M / 36 |
| Review | 1.40M / 61 | 1.58M / 70 |
| QA | 1.31M / 46（full，约 3m） | 0.91M / 43（smoke，约 2m25s） |
| Merge | 1.15M / 58 | 0.39M / 26 + 1.76M / 74 |
| **实际合计** | **9.71M / 341 / $0.119** | **9.36M / 336 / $0.123** |
| **去已知浪费** | **8.16M / 271 / $0.103** | **7.60M / 262 / $0.097** |

已知浪费：

- 票 1：手动 run 301 与定时 run 302 撞车，301 取消前消耗 1.55M / 70 工具；实际是重复派工，不是扫描重复。
- 票 2：merge run 320 完成合入后被取消，run 323 通过锁 TTL 接管并完成 CLOSE，多消耗 1.76M / 74 工具。
- 两张票 93–94% 是缓存重放，新增输入 5–6%；token 量级由轮数 × 上下文决定。

与票 01 优化后基线的对比（票 01 是一行 CSS，当前两张都带测试，worker 不可直接对比）：

| 指标 | 票 01 | 票 1 | 票 2 |
|---|---:|---:|---:|
| 总 token | 9.88M | 8.16M | 7.60M |
| 总工具 | 266 | 271 | 262 |
| Dev | 4.81M / 93 | 2.49M / 69 | 3.00M / 87 |
| Worker | 0.65M / 29 | 1.81M / 37 | 1.72M / 36 |
| Review | 1.47M / 47 | 1.40M / 61 | 1.58M / 70 |
| QA | 2.07M / 66 | 1.31M / 46 | 0.91M / 43 |
| Merge | 0.87M / 31 | 1.15M / 58 | 实际 2.15M / 100 |
| 费用（60% off 折算） | $0.087 | $0.103 | $0.097 |

判断：

- **Dev 方向有效**：4.81M/93 → 2.49M/69（票 1）或 3.00M/87（票 2 拆分），token 降 38–48%；但票 2 的 MONITOR 新上下文比票 1 同会话多 20%，最长会话从 2.49M 降到 1.54M，总成本反而上升。
- **QA T0 有效但盘子小**：full 1.31M/46/约 3m → smoke 0.91M/43/约 2m25s，QA token 降 30%；QA 只占整票约 12–16%，净省约 0.4M。
- **Review 没变便宜**：diff 更小，工具反而 61→70，超过 ≤50 的目标；Review 成本由读全文件和 MR 上下文决定。
- **Worker 是最大单项**：两张都 1.7–1.8M，测试 21 行与 98 行 token 几乎一样，说明整读 `server.js` 的固定上下文才是大头。
- **操作浪费大于档位节省**：重复 dev 1.55M + merge 重试 1.76M = 3.31M，是 QA 节省 0.4M 的 8 倍。
- **T0 规则这次没有被真正验证出差异**：票 2 总 diff 26 行 ≤30，旧规则也会判 smoke；Review 确实用了非测试口径（5 行 / 1 文件），但不能证明「排除测试」改变了定档。!16 按新规则重算会是 smoke（产品 6 行 / 1 文件，总 104 行），只是已合并，需一张测试 >30 行的票再验。
- **目标对照**：worker 工具 37/36（≤60 ✅）；review 61/70（≤50 ❌）；QA 46/43（≤50 ✅）；新增输入/工具 1.65k/1.53k（≤1.5k ❌，后者临界）；单票费用 0.103/0.097（含浪费 0.119/0.123，后者略超）；全程 29.5m/32m（≤10m ❌），但 Dev claim→in-review 从 11.5m 降到 5.0m。

结论：这轮把 Dev 从最贵阶段拉下来了，T0 路径可用；整票总账没有显著下降，因为 worker、review、merge 三个固定成本阶段没动，操作浪费又吃掉了收益。下一轮优先 worker 定向读、review 定向读、merge 单次收口，而不是继续压 QA。

---

## 5. 按收费模型折算（DeepSeek V4.1 Flash 1017）

`opencode` provider 里的显示名是「DeepSeek V4.1 Flash 1017」（模型 ID `deepseek-v4.1-flash`）。**当前 60% off**：

| 项 | 牌价 | 60% off 实付 |
|---|---:|---:|
| 输入（未命中缓存） | $0.30 | **$0.12** |
| 输出 | $1.20 | **$0.48** |
| 缓存读取 | $0.006 | **$0.0024** |

单位 USD / 1M tokens，来自 opencode.ai console 的模型页（2026-12-06）。折扣结束后按牌价，费用 ×2.5。

下面所有数字都按 **60% off** 的实付价算。

### 5.1 一天总量

把 Bot 会话和 Dev 派出的 worker（跑在 worktree 里，`directory` 不含 `/.orca/bots/`）都算上，2026-12-06 共 65 个会话、**1.197 亿 token**：

| Bot / 来源 | 会话 | 新增输入 | 缓存读取 | 输出 | 估算费用 |
|---|---:|---:|---:|---:|---:|
| dev-butler | 16 | 69 万 | 1104 万 | 8.1 万 | **$0.15** |
| merge-butler | 13 | 79 万 | 2908 万 | 11.6 万 | **$0.22** |
| qa-butler | 13 | 86 万 | 2467 万 | 25.8 万 | **$0.29** |
| review-butler | 8 | 55 万 | 1525 万 | 15.7 万 | **$0.18** |
| spec-butler | 2 | 13 万 | 285 万 | 5.5 万 | **$0.05** |
| Dev worker（worktree） | 8 | 107 万 | 3135 万 | 23.6 万 | **$0.32** |
| 其他杂项 | 5 | 13 万 | 28 万 | 1.1 万 | **$0.02** |
| **合计** | **65** | **422 万** | **1.145 亿** | **91 万** | **约 $1.23** |

费用拆开：新增输入 $0.51、缓存 $0.27、输出 $0.44。

> 单看 `/.orca/bots/` 目录会漏掉 Dev worker——它跑在 `~/orca/workspaces/<项目>/<票>/` 下，账要按 `directory` 补上。

### 5.2 单次会话

| Bot | 中位 | p75 | 最大 |
|---|---:|---:|---:|
| dev | $0.005 | $0.017 | $0.045 |
| merge | $0.008 | $0.010 | $0.150 |
| qa | $0.026 | $0.034 | $0.048 |
| review | $0.023 | $0.028 | $0.037 |
| spec | $0.025 | $0.038 | $0.038 |

一次空扫描（precheck 不通过）不创建会话，**$0**。

### 5.3 一张票

| 样本 | 会话 | 总 token | 折算费用 |
|---|---:|---:|---:|
| 票 06（优化前，含 2 个重复 review） | 8 | 1030 万 | **$0.14** |
| 票 01（优化后，无重复） | 5 | 988 万 | **$0.087** |

票 06 里 Review 有两个重复 session 多花了约 $0.02，正常一票 **$0.10–0.12**。票 01 的分布：

| 阶段 | 费用 |
|---|---:|
| Dev 协调 | $0.031 |
| Dev worker | $0.008 |
| Review | $0.019 |
| QA | $0.022 |
| Merge | $0.008 |

> 注意 Dev 协调现在是单票最大头（35% 费用、49% token）。「便宜」靠的是缓存价，不是轮数少。

### 5.4 两个提醒

1. **便宜是因为缓存价只有输入价的 1/50。** 60% off 下缓存读是 $0.0024，若按输入价 $0.12 计，今天同样的量要 **$14.69（一个月约 $440）**。真实计费里缓存命中价是关键变量。
2. 今天包含大量搭 Bot、调 SOUL 的一次性会话。按**每天 3–5 张票**的稳定节奏，大约 **$0.5–1/天，$15–30/月**；今天 $1.23 属于偏重的一天。

计算口径：`tokens_reasoning` 按输出价计（与多数 provider 一致），`cache_write` 按输入价计；这两项今天合计不到 $0.01，不影响结论。

---

## 6. 影响大小的因素

| 因素 | 影响 |
|---|---|
| 工具轮数 | 第一位。每轮都重放上下文 |
| 被测代码规模 | `server.js` 1283 行，读一次就是几万 token |
| MR diff 大小 | Review 读 diff + 全文件，p75 到 200 万 |
| 测试次数 | QA 起服务、跑 `npm test`、多场景复验，输出最多 |
| 重复 session | 直接翻倍（3 分钟扫描叠加时） |
| 会话长度 | spec 的 GRILL 逐问逐答，单会话能到 700 万 |

---

## 7. 复测

按 Bot 汇总（macOS，`sqlite3`）：

```bash
sqlite3 -header -column ~/.local/share/opencode/opencode.db "
select
  substr(directory, instr(directory,'/.orca/bots/')+12) as bot,
  count(*) as sessions,
  sum(tokens_input) as input,
  sum(tokens_output+tokens_reasoning) as output,
  sum(tokens_cache_read+tokens_cache_write) as cache,
  sum(tokens_input+tokens_output+tokens_reasoning+tokens_cache_read+tokens_cache_write) as total
from session_v2
where directory like '%/.orca/bots/%'
  and time_created > (strftime('%s','now','start of day')*1000)
group by bot
order by total desc;"
```

看单个会话：

```bash
sqlite3 -header -column ~/.local/share/opencode/opencode.db "
select substr(directory,-12) as bot, title,
       tokens_input, tokens_output, tokens_cache_read,
       datetime(time_created/1000,'unixepoch','localtime') as at
from session_v2
where directory like '%/.orca/bots/%'
order by time_created desc limit 20;"
```

看**一张票的时间窗口**（把起止换成票的状态变化时间，毫秒；起止差几天也适用）：

```bash
sqlite3 -header -column ~/.local/share/opencode/opencode.db "
select case when directory like '%/.orca/bots/%'
            then substr(directory, instr(directory,'/.orca/bots/')+12)
            else 'dev-worker' end as src,
       datetime(time_created/1000,'unixepoch','localtime') as at,
       tokens_input as inp, tokens_output as outp, tokens_reasoning as rs,
       tokens_cache_read+tokens_cache_write as cache,
       tokens_input+tokens_output+tokens_reasoning+tokens_cache_read+tokens_cache_write as total
from session_v2
where time_created between 1796654900000 and 1796656000000
order by time_created;"
```

工具轮数（每轮都会重放上下文，是成本的第一驱动）：

```bash
sqlite3 -header -column ~/.local/share/opencode/opencode.db "
select session_id, sum(type='tool') as tool_calls, count(*) as parts
from session_part
where session_id in ('ses_xxx','ses_yyy')
group by session_id;"
```

对比 Orca 的 run 记录时注意：run 的 `usage` 一定是 `unavailable`，别拿它当「没花钱 / 没消耗」的证据。

按 §5 的实付价直接算钱（当前 60% off；牌价是 `0.30/1.20/0.006`，折扣结束就换回这三个常量）：

```bash
sqlite3 -header -column ~/.local/share/opencode/opencode.db "
with p(pin,pout,pcache) as (values (0.12, 0.48, 0.0024))
select
  case when directory like '%/.orca/bots/%'
       then substr(directory, instr(directory,'/.orca/bots/')+12)
       else 'worker/other' end as src,
  count(*) as sessions,
  round(sum(tokens_input)/1e6*p.pin
      + sum(tokens_output+tokens_reasoning)/1e6*p.pout
      + sum(tokens_cache_read+tokens_cache_write)/1e6*p.pcache, 3) as usd
from session_v2, p
where time_created > (strftime('%s','now','start of day')*1000)
group by src
order by usd desc;"
```

> 注意 `worker/other` 那行：Dev 的 worker 跑在 worktree 里，`directory` 不含 `/.orca/bots/`，漏掉它就少算一大块。

---

## 8. 结论

1. **钱不是问题**（免费模型），**速率与时间是**。按 60% off 价折算一天约 $1.2、一票约 **$0.09–0.14**，也远低于人工成本。一次 QA/Review 会话 1–3 分钟起，重的一轮 10 分钟。
2. **优化要从轮数下手**：少读整文件、少重复跑同一套测试、把证据写进票而不是反复贴进上下文。
3. **重复会话是最贵的浪费**：一次叠加就多 100–300 万。认领锁已解决同一台机器上的重复；跨机器仍然靠「一个项目只让一台机器跑扫描」。
4. 想估预算就按 **单票 800–1000 万 token / 约 $0.09–0.12、单次扫描 100 万 / 约 $0.01** 算，样本足够应付日常判断；一个月按 3–5 票/天估 **$15–30**。
5. **下一个瓶颈是 Dev 协调会话**：票 01 里它占 48.7% token / 93 次工具调用。拆分方式见 §4.3。

轮数层面的优化（读文件、跑测试、写证据、返工与并发）单独整理在 [`turn-optimization.md`](./turn-optimization.md)。

## 9. UI 重项目实测（2026-12-11 → 12-13）

`acme-plugin` S1（12 票）+ S2（9 票）全流程 340 个会话、≈716M token：worker 307M、dev 135M、review 134M、qa 105M、merge 30M、spec 4M；约 **34M / 票**，0.32% Go 额度/票（≈310 票/月）。

与 §4 的 700–1000 万/票不矛盾，差别在项目形态：UI 票带回原型与截图取证、退工（review 7 次 + QA 2 次）、以及 14 个 Bot 会话/票的扫描开销。
