# 轮数优化：把探索性试错换成计划性执行

| 项 | 值 |
|---|---|
| 版本 | 1.1 |
| 生效日期 | 2026-12-25 |
| 适用范围 | 轮数优化 P0–P3 的讨论稿、实测依据与目标值 |
| 维护者 | 工程负责人 |

> **历史口径说明（2026-12-25）**：本文是 2026-12-06 起的历史讨论稿与实测快照，当时的模型、价格与 automation 结构已与当前不同（当前为每项目 5 条扫描 + 全局 4 条 automation）；模型单一源见 [`scripts/model-config.env`](./scripts/model-config.env)，现行矩阵见 [`bot-model-plan.md`](./bot-model-plan.md) §10。

2026-12-06，基于 `acme-api` 一天的实测（60 个会话、1955 轮、2195 次工具调用）。这是讨论稿。

> 2026-12-07 更新：P0（automation 限 2 张 + 逐票 release）、P1（共享 `shared/refs/execution.md`、worker 测试节奏、证据 ≤30 行）、P2（`## 交接` 块、Review Digest）已落地并同步；P3 只在 merge automation 上试了 `--effort low`。

> 结论：按当前价格，**轮数几乎不是省钱问题**。一天总费用约 $1.23，但工具往返约 4 小时。轮数优化省下的是**时间、延迟和返工风险**，钱只省几美分。

价格基准：DeepSeek V4.1 Flash 1017，60% off 实付 $0.12 / $0.48 / $0.0024（输入 / 输出 / 缓存读，每 1M）。用量数据来源见 [`token-usage.md`](./token-usage.md) §5。

---

## 1. 先把账算对

| 指标 | 今天实测 |
|---|---:|
| 会话数 | 60 |
| assistant 轮数 | 1955 |
| 工具调用 | 2195 |
| 平均每次工具耗时 | 6–7 秒 |
| 模型往返总时长 | **≈ 4 小时** |
| 总费用 | **$1.23** |
| 输出中 reasoning 占比 | **49%**（44 万 / 90 万） |
| top 20% 会话占总成本 | **55%** |

最后一行很关键：**优化要找长尾，不是平均使劲**。今天最贵的 6 个会话吃掉了 38% 的费用。

各角色的轮数基线（今天）：

| 角色 | 会话 | 工具中位 | p75 | 最大 |
|---|---:|---:|---:|---:|
| dev-butler（扫描/派工） | 12 | 12 | 47 | 74 |
| merge-butler | 8 | 24 | 37 | 257（首次配置，一次性） |
| qa-butler | 11 | 50 | 59 | 89 |
| review-butler | 8 | 50 | 52 | 67 |
| spec-butler | 2 | 24 | 33 | 33 |
| Dev worker | 8 | 45 | 90 | 138 |

---

## 2. 三个习惯的真实代价

### 2.1 整文件读：不是钱的大头，是噪声的大头

| 实测 | 数字 |
|---|---:|
| 文本 `read` 调用 | 126 次 |
| 没带 `offset/limit`（整文件） | **69 次** |
| 其中 >5KB 的整文件读 | 36 次，约 13 万 token |
| 占当天新增输入 | **约 3%** |

所以「少读整文件」省的 token 有限。它真正的代价是：

- 1300 行的 `server.js` 里，只有 20 行和这张票相关，其余 1280 行会一直留在上下文里被反复推理；
- 无关代码会诱导模型去改不该改的地方，增加 edit 轮数；
- 一个 26KB 的整读之后，后面每一轮都要在这个上下文上继续。

**更准确的说法**：不是「读整文件很贵」，而是「读整文件会让后面的每一轮都更贵、更慢、更容易错」。

### 2.2 重复跑测试：一天 157 次

| 会话 | `npm test` 次数 |
|---|---:|
| 项目归档与恢复功能 | **17 次** |
| Orca first-run setup | 13 次 |
| 新增项目写入路径 | 13 次 |
| 项目列表卡片布局 | 11 次 |
| 全部会话合计 | **157 次** |

钱上大约 $0.04，时间上约 18 分钟。但更值得注意的是**迭代方式**：17 次全量套件里，大部分是在「改一行 → 跑全量 → 看失败 → 再改」。正确做法是：

```bash
node --test test/archive.test.js        # 迭代期只跑相关文件
npm test 2>&1 | tail -25                # 收口跑一次全量
npm test 2>&1 | grep -A 30 "not ok"     # 只在失败时看细节
```

Node 的测试运行器还支持按名字过滤，不必为了验证一个用例跑整套：

```bash
node --test --test-name-pattern "archive" test/archive.test.js
```

### 2.3 证据写多次：聊天、票、MR 各一遍

一份验收矩阵写三遍，输出按 $0.48/M 计，而且票会被下游 Bot 整读。真正的浪费不是写入，是**同一信息在三个地方各存一份，后两个 Bot 还要重新读**。

正确做法：**只写进票一次**，MR 评论只放链接，聊天收尾只报 5 行。

---

## 3. 两个被忽略的大头

### 3.1 返工，比微优化贵一个数量级

「项目归档与恢复」这个 worker 会话：

| 指标 | 数值 | 对比 |
|---|---:|---:|
| 轮数 | 141 | worker 中位 45 |
| edit | 42 次 | — |
| shell | 59 次 | — |
| 费用 | $0.127 | 中位 worker 约 $0.035（3.6 倍） |

42 次 edit 说明中间换过方向。**一次做对，比十次「少读 5 行」省得多。** 这也解释了为什么 spec / GRILL 的质量直接决定下游成本：spec 里少写一条约束，Dev 就要多试错 30 轮。

### 3.2 并发重复：纯浪费

票 06 的三个 review session（21:19 / 21:22 / 21:25）：

| session | 费用 | 产出 |
|---|---:|---|
| 21:19 | $0.058 | 有效 |
| 21:22 | $0.053 | 重复 |
| 21:25 | $0.010 | 空跑 |
| 正常单次 | ≈ $0.03 | — |

多花约 **$0.09 和 10 分钟**。认领锁（[`scripts/scan-claim.sh`](./scripts/scan-claim.sh)）已经解决这个问题，但前提是**每条 SOUL 的收口都真的 release**；漏一次，TTL 内就会白等 12 分钟。

---

## 4. 按收益排序的动作

| 优先级 | 动作 | 省什么 |
|---|---|---|
| **P0** | automation prompt 把「所有」改成「最多 2 张」；每张处理完立即 release | 避免长会话持锁 30 分钟、其他扫描全跳过 |
| **P1** | 大文件读规则：先 `rg -n`，再 `sed -n` / read `offset+limit`；>300 行不整读；`git diff --stat` 先行（SOUL 已拆为 router + `phases/`/`refs/`，阶段文件按需读取） | 每会话 5–10 轮 |
| **P1** | 测试规则：迭代只跑失败文件，收口全量一次 | 每票 5–10 次全量 |
| **P1** | 证据模板 ≤30 行：矩阵 + 命令 + 结果 + 截图路径，不贴原始日志 | 输出 token 和下游整读 |
| **P2** | 交接块 10 行，替代长上下文 | 跨阶段重读 |
| **P2** | Review 写 digest（改动文件 / 风险点 / 建议测试），QA 直接读 | QA 重新推导 |
| **P3** | reasoning effort 试 low（merge、状态更新等机械阶段） | 输出 token 和延迟 |

几点说明：

- **P0 的「最多 2 张」**：现在 review / QA 的 automation prompt 写的是「评审**所有** in-review 的票」「验收**所有** review-approved 的票」。积压时一个 session 会连续处理很多张，持锁 30 分钟以上，后面的扫描全部跳过。设上限能保证轮转。
- **P1 的读文件规则**：`read` 工具支持 `offset` / `limit`；shell 用 `rg -n` 定位后 `sed -n 'a,bp'`，不要 `cat`。
- **P2 的交接块**：新会话的开场成本大约是 SOUL 5k + 票 2k + 代码索引 1k ≈ 8k token（$0.001），比在 1M 上下文里继续漂移便宜。
- **P3 的 effort**：模型确实支持 `low` / `high` / `max`（`reasoning_options`），但 Orca 侧怎么传我还没验证，建议先小范围试，不要直接改五条流水线 automation。

---

## 5. 不要砍什么

1. **不要为了少轮数跳过测试或验收。** 一次漏测会走 `dev → review → qa` 重来，成本约 3 倍，还多一天延迟。
2. **不要把「少读」变成「盲改」。** 票、spec、失败测试必须读全；只砍与当前改动无关的部分。
3. **「一张票一个 session」不是铁律。** 实测 2 张票批处理反而摊薄了开场成本（$0.048 处理 2 张 ≈ $0.024/张）。上限设 2–3 张即可，超过后上下文变长、串票风险上升。
4. **不要过度压缩证据。** 证据是给下一个 Bot 读的交接资产，不是写给自己看的日志；矩阵和命令必须留，原始输出可以不留。

---

## 6. 目标值

| 指标 | 现状 | 目标 |
|---|---:|---:|
| worker 工具数 p75 | 90 | ≤ 60 |
| review / QA 工具数 p75 | 52 / 59 | ≤ 50 |
| 重复会话 | 已由锁控制 | 0 |
| 新增输入 / 工具 | ≈ 1.9k | ≤ 1.5k |
| 单票费用 | $0.10–0.14 | ≤ $0.12 |
| 单票时长 | 6–8 分钟/阶段 | ≤ 10 分钟全程 |

### 6.1 2026-12-08 复测

`home-meta-archived`/01 与 `html-no-cache`/01，均为小票，去已知浪费后的数据：

| 指标 | 目标 | 票 1 | 票 2 |
|---|---:|---:|---:|
| worker 工具 | ≤60 | 37 ✅ | 36 ✅ |
| review / QA 工具 | ≤50 | 61 / 46 ❌/✅ | 70 / 43 ❌/✅ |
| 新增输入 / 工具 | ≤1.5k | 1.65k ❌ | 1.53k ❌（临界） |
| 单票费用 | ≤$0.12 | $0.103 ✅ | $0.097 ✅（含重试 $0.123） |
| 全程时长 | ≤10m | 29.5m ❌ | 32m ❌ |
| Dev claim→in-review | — | 11.5m | 5.0m |

结论：Dev 阶段明显下降；Review、Worker、Merge 是下一轮瓶颈。T0 路径跑通，但票 2 总 diff 26 行 ≤30，未证明「排除测试」改变定档；需一张测试 >30 行的票复测。

---

## 7. 怎么测量

按来源汇总「会话 / 工具 / 新增输入 / 费用」：

```bash
sqlite3 -header -column ~/.local/share/opencode/opencode.db "
with p(pin,pout,pcache) as (values (0.12, 0.48, 0.0024))
select
  case when s.directory like '%/.orca/bots/%'
       then substr(s.directory, instr(s.directory,'/.orca/bots/')+12)
       else 'worker/other' end as src,
  count(*) as sessions,
  sum((select count(*) from session_part sp
       where sp.session_id = s.id and sp.type = 'tool')) as tools,
  round(avg(s.tokens_input)) as avg_new_input,
  round(sum(s.tokens_input)/1e6*p.pin
      + sum(s.tokens_output + s.tokens_reasoning)/1e6*p.pout
      + sum(s.tokens_cache_read + s.tokens_cache_write)/1e6*p.pcache, 3) as usd
from session_v2 s, p
where s.time_created > (strftime('%s','now','start of day')*1000)
group by src
order by usd desc;"
```

看单个会话的轮数与费用：

```bash
sqlite3 -header -column ~/.local/share/opencode/opencode.db "
with p(pin,pout,pcache) as (values (0.12, 0.48, 0.0024))
select
  substr(s.directory,-14) as dir,
  substr(s.title,1,34) as title,
  (select count(*) from session_part sp where sp.session_id=s.id and sp.type='tool') as tools,
  s.tokens_input as new_in,
  round(s.tokens_input/1e6*p.pin
      + (s.tokens_output+s.tokens_reasoning)/1e6*p.pout
      + (s.tokens_cache_read+s.tokens_cache_write)/1e6*p.pcache, 4) as usd,
  round((s.time_updated-s.time_created)/60000.0, 1) as minutes
from session_v2 s, p
where s.time_created > (strftime('%s','now','start of day')*1000)
  and s.directory like '%/.orca/%'
order by usd desc limit 20;"
```

读法：

- `tools / sessions` 看单个会话的轮数是否异常；
- `avg_new_input` 看每次会话新读进来多少内容；
- `usd` 和 `minutes` 一起看，判断是「贵」还是「慢」；
- 按 `src` 分组时，`worker/other` 那行包含 Dev 派出的 worker（跑在 `~/orca/workspaces/` 下），不能漏。

---

## 8. 一句话总结

**轮数优化的本质，是把探索性试错换成计划性执行。** 省下的不是那几美分，而是每张票十几分钟的模型往返，以及一次返工带来的 3 倍成本。

---

## 附：数据口径

- 时间窗：2026-12-06 当天；项目：`acme-api`（`registry-crud` 6 张票）。
- 会话范围：`~/.orca/bots/<bot>/`（Bot 会话）+ `~/orca/workspaces/`（Dev worker），不含人工对话。
- 费用：按 DeepSeek V4.1 Flash 1017 的 60% off 实付价；`tokens_reasoning` 按输出价、`cache_write` 按输入价计。
- 轮数：`session_part` 中 `type='tool'` 的条数；assistant 轮数：`session_message` 中 `type='assistant'` 的条数。
- 耗时：`time_updated - time_created`，包含模型思考和工具等待，不含人工回复间隔（spec 的 GRILL 会话因此显示很长，不代表实际工作时间）。
- 缺陷：一天、一个项目、样本量 60；量级可用，精确值会随票的大小浮动。
