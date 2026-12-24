# 六个 Bot 的模型分配方案（OpenCode Go）

> 状态：**现行矩阵见 §10（2026-12-22 核对）**。§0–§8 是 2026-12-12 的选型过程与 Go 配额分析，模型值已过时，保留作背景；§9 是变更记录。**改任何模型后必须同步更新 §10 和 §9。**
> 数据来源：`https://opencode.ai/inference/go/v1/models` 与 `/v1/usage`（本机 key 实测，2026-12-12）、
> `orca-opencode-usage.json`（12-10 至 12-12 实际用量）、`token-usage.md`（每 Bot 中位 token）。
> 关联：[`token-usage.md`](./token-usage.md)（成本口径）、[`acme-plugin.md`](./acme-plugin.md）（下一个试点项目）。

## 0. 结论

**现在跑的是「四个走 Go、两个留免费」，其中 review 单独用 GLM 家族，与写码的 DeepSeek 分开。**

两个理由：

1. **配额换算反直觉**：额度占比 = `本次用量$ / 该模型上限$`。GLM-5.3 上限 $200，DeepSeek Pro 只有 $15；同样的 review 会话，GLM 花 0.23% 月额度，DeepSeek Pro 花 1.31%——贵 5.7 倍。
2. **评审必须跨家族**：dev worker 用 DeepSeek 写码，review 若也用 DeepSeek，等于同一套训练偏好自己审自己。换 GLM 才有真正的独立错误模式。

| Bot | 当前模型 | 月额度占用（每次会话） | 建议 |
|---|---|---|---|
| spec-butler | `opencode/deepseek-v4.1-flash-free` | 0 | 可升 `go/glm-5.3`（0.46%） |
| dev-butler（协调） | `opencode-go/deepseek-v4.1-flash` | 0.007% | 保持 |
| dev worker（写码） | `opencode-go/deepseek-v4.1-flash` | 0.010% | 保持；难题临时升 `glm-5.3` |
| review-butler | **`opencode-go/glm-5.3`** | **0.228%** | 已升（T1b）；观察 Blocker 质量 |
| qa-butler | `opencode-go/deepseek-v4.1-flash` | 0.024% | 保持（需要看图）；**不建议换 hy4-flash** |
| merge-butler | `opencode-go/hy4-flash` | 0.005% | 保持（T1a 试点） |
| architect-butler | `opencode/deepseek-v4.1-flash-free`（显式钉住） | 0 | 可升 `go/glm-5.3` |

当前组合一票（dev + worker + review + qa + merge）约 **0.274%** 月额度，Go 计划约能跑 **365 票/月**；全部走 flash 时是 0.069% / 1450 票。

## 1. Go 配额的三个硬事实

### 1.1 额度是"共享美元池"，不是"每模型配额"

- Go $10/月，所有付费模型共用**一个** allowance。
- 每个模型标一个"月度上限"：`deepseek-v4.1-flash` = $100、`glm-5.3` = $200、`hy4-flash` = $100、`kimi-k3.1-pro` = $60、`deepseek-v4-pro` = $15、`kimi-k3` = $15。
- 消耗公式：**`占比 = 本次用量 $ / 该模型上限 $`**。

所以"单价便宜"不等于"额度便宜"。反例：

| 模型 | 每会话 $ | 上限 $ | 每次会话占月额度 |
|---|---:|---:|---:|
| glm-5.3 | 0.456 | 200 | **0.228%** |
| deepseek-v4-pro | 0.196 | 15 | **1.31%** |
| kimi-k3 | 0.780 | 15 | **5.20%** |

`deepseek-v4-pro` 单价是 `glm-5.3` 的 1/2，但额度占用是它的 5.7 倍。

### 1.2 还有 5 小时和每周闸门

- **5 小时上限 = 月额度的 20%**，从首次使用开始计 5 小时。
- **每周上限 = 月额度的 50%**，周一 00:00 UTC 重置。
- 所以"每月 366 票"不等于可以一天跑完；单日最多约 **73 票**（20%），一周约 **183 票**。

### 1.3 DeepSeek 两个模型在工作时段双倍计费

`deepseek-v4.1-flash` 和 `deepseek-v4-pro` 带一条 multiplier：

```
周一至周五，UTC 01:00–04:00 与 06:00–10:00 → 价格 ×2
```

换算成北京时间是 **09:00–12:00 和 14:00–18:00**，正好是整个上班时段。也就是说白天跑票，DeepSeek 的实际额度消耗翻倍；`hy4-flash`、`glm-5.3-flash`、`mimo-v2.6-flash` 没有这条规则。

### 1.4 另外三个约束

- **opencode2 不支持 `--effort`。** `orca agent models --agent opencode2` 明确报 `capability_unsupported`，Go 模型也没有 effort 档位。唯一的杠杆就是换模型。
- **数据保留**：`gpt-*`、`claude-*`、`gemini-*`、`grok-4.7` 都是 30–55 天保留（非 ZDR）；`deepseek`、`glm`、`kimi`、`hy4`、`mimo`、`qwen`、`minimax` 是 0 天。
- **训练数据**：`muse-spark-*-contributor`、`iceman-contributor-free`、`beam-contributor` 会拿 prompt 训练。私有代码仓库**不要用**。

## 2. 六个 Bot 的角色画像

来自 `token-usage.md` 的实测中位数：

| Bot | 单次会话 token（中位） | 缓存占比 | 会话频率 | 关键能力 |
|---|---|---|---|---|
| spec | 246 万 | 94% | 每 feature 1–3 次 | 长上下文、深度推理、写作 |
| dev（协调） | 25 万 | 83% | 每天几十次（多数被 precheck 跳过） | 工具调用稳定、快、便宜 |
| dev worker | 65 万 | 90% | 一票一次 | **写代码、跑测试、自主迭代** |
| review | 120 万 | 92% | 一票一次 | 读 diff、挑错、抗"看起来对" |
| qa | 136 万 | 93% | 一票一次 | **看图（截图）**、执行、留证 |
| merge | 51 万 | 92% | 一票一次 | 机械门禁、命令执行忠实度 |

两个结论：

1. **只有 qa 必须支持图像输入**。`glm-5.3` 和 `glm-5.3-flash` 是纯文本，不能给 qa。
2. **dev 协调的会话最短最频繁**，这里省下来的额度意义不大，但**失败代价最高**（一挂就整轮空转）。所以要选稳定的，不是选最便宜的。

## 3. 推荐配置

### 3.1 主表

| Bot | 当前生效 | 为什么 | 建议 / 换掉会怎样 |
|---|---|---|---|
| **spec-butler** | `opencode/deepseek-v4.1-flash-free` | 免费够用；spec 每 feature 只跑 1–3 次 | 升 `go/glm-5.3`：写 spec 要长推理，0.46%/次，$200 上限让它的额度成本只有 deepseek-pro 的 1/6 |
| **dev-butler** | `opencode-go/deepseek-v4.1-flash` | 已在用、已验证；工具调用稳；0.007%/次 | 换 `hy4-flash`：更省，但规划/派工的稳定性未验证 |
| **dev worker** | `opencode-go/deepseek-v4.1-flash` | 就是 poteto-mode 的原默认；编码够用，一票 0.010% | 难题临时升 `glm-5.3`：一票 0.11%，仍低于 review |
| **review-butler** | `opencode-go/glm-5.3` | **跨家族**独立评审，避免和 DeepSeek 作者共享盲区；纯文本够用；0.228%/次 | 换回 `deepseek-v4.1-flash`：省 10 倍，但等于自己审自己 |
| **qa-butler** | `opencode-go/deepseek-v4.1-flash` | **支持图像**（截图证据）；工具调用多；0.024%/次 | 换 `qwen3.8-flash`：同为视觉模型，0.13%/次，判断更稳但更贵 |
| **merge-butler** | `opencode-go/hy4-flash` | 纯机械：查门禁、重跑测试、merge；0.005%/次；T1a 试点 | 换 `deepseek-v4.1-flash`：同样活，白天双倍 |
| **architect-butler** | 继承全局 `opencode/deepseek-v4.1-flash-free` | 按需触发，不占额度 | 升 `go/glm-5.3`：ADR 要深度，0.46%/次；`kimi-k3.1-pro` 要 1.79%，只在重构级决策时值 |

### 3.2 为什么不用那些"看起来更强"的

| 模型 | 名义更强 | 为什么不推荐 |
|---|---|---|
| `kimi-k3` | 旗舰 | 上限 $15，一票 16.5% 月额度，6 票就把月额度吃光 |
| `gemini-4-argon` | 全模态 | 上限 $15、单价 $4/$20，一票 17%；且 55 天保留 |
| `grok-4.7` | 长上下文 | 上限 $15、缓存 $0.5，一票 17%，非 ZDR |
| `glm-5.4` | GLM 顶配 | 上限只有 $15（`glm-5.3` 是 $200），同样的价，额度小 13 倍 |
| `qwen3.8-max` / `qwen4-max` | 参数大 | 上限 $15，一票 11%–16% |
| `deepseek-v4-pro` | 推理强 | 上限 $15，spec 一次 1.31% |
| `muse-spark-*-contributor` | 极便宜 | 拿你的 prompt 训练；私有代码不可用 |

### 3.3 免费模型

`beam-contributor`、`iceman-contributor-free`、`subq-savant-1.4-free`、`muse-ember-1.1-free` 是 $0，但全部**没有 ZDR 或会训练**。只适合跑公开仓库或一次性试验，不要接 Bot。

## 4. 容量测算

按第 2 节的中位 token 和一票五会话算（单位：占 Go 月额度的百分比）：

| 方案 | 一票占用 | 票/月 | 单日上限（20%） | 说明 |
|---|---:|---:|---:|---|
| 全 `hy4-flash` | 0.040% | 2513 | 503 | 最省，质量未验证 |
| **当前生效**（四 Go + hy4 merge） | **0.069%** | **1450** | **290** | spec/architect 不计入；最稳 |
| **建议组合**（review 升 glm-5.3） | **0.273%** | **366** | **73** | 贵 4 倍换挑错能力 |
| **UI 重项目实测**（`acme-plugin` S1/S2） | **0.32%** | **≈310** | **62** | 21 票实测：UI 取证 + 返工 + 扫描开销，是上面 0.069% 的 4.7 倍 |
| 全 `glm-5.3` | 0.742% | 135 | 27 | 质量优先 |
| 全 `kimi-k3` | 16.5% | 6 | 1 | 不可用 |

参考现在的实际负载：12-10 全 Bot 合计约 $0.13/天，按当前组合约 0.069%/票，**一天 5 票只占 0.35% 月额度**，余量非常大。

但**按 UI 重项目实测（0.32%/票）规划**：一天 10 票就是 3.2%，30 天约 96% —— 正好吃满一个月额度。做容量承诺时用实测行，不要用后端小票行；（实测数据为内部案例，已脱敏留作量级参考。）

## 5. 怎么改

### 5.1 四层模型配置（优先级从高到低；现行值见 §10.3）

| 层 | 存在哪 | 怎么改 | 2026-12-22 当前值 |
|---|---|---|---|
| ① 单个 Bot | Orca profile `bots` / `botsNewerAgents` 的 `launch.model` | `orca bot set --bot <name> --model <id>`（可加 `--effort`） | 8 个 Bot 各自显式设置，见 §10.1 |
| ② Orca 全局默认（opencode V1） | `profile-state.db` → `settings` → `nativeChatSessionOptions.opencode.model` | **只能在 Orca 设置里改**，没有 CLI | `opencode/deepseek-v4.1-flash-free` |
| ③ OpenCode V1 CLI 默认 | `~/.config/opencode/opencode.json` → `model` | 直接编辑 JSON | `opencode/deepseek-v4.1-flash-free` |
| ④ OpenCode V2 CLI 默认 | `~/.config-v2/opencode/opencode.json` → `model` | 直接编辑 JSON | `opencode/deepseek-v4.1-flash` |

① 有值时不用 ②③④；未设 launch 的 Bot 和临时会话才吃全局/CLI 默认。

> ② 没有 CLI：`orca bot set` 只认具体 Bot。不要直接 UPDATE `profile-state.db`——Orca 在跑时会用内存状态覆盖，还可能写坏。

### 5.2 定时扫描（automation）

```bash
# 看当前（全部 automation 的模型与运行方式）
orca automations list --json | jq -r '.result.automations[] | [.name,.bot.runsIn,(.bot.agentSetup.launch.model // "-")] | @tsv'

# 改单个
orca automations edit <automation-id> --model open-design/deepseek-v4.1-flash
orca automations edit <automation-id> --model opencode-go/hy4-flash      # review / merge
```

`runsIn=chat` 的 automation 不能单独设 `--model`（Orca 报 `--model needs --runs-in new`），它继承所在 chat 的模型；要改只能改该 Bot 的默认模型。`--effort` 只对支持的模型生效，改前用一次 `orca bot set` 验证，别批量带。

### 5.3 dev 派出的 worker

worker 继承 dev 的 opencode2 默认模型；要单独钉住，在 `dev-butler/phases/dispatch.md` 的 `worker-start` 命令里加：

```bash
orca orchestration worker-start <task-id> --worktree <selector> \
  --agent opencode2 --model opencode-go/deepseek-v4.1-flash
```

`--model` 要求已有 worktree（dev 本来就是先建 worktree 再派工）且模型可用；**`orca orchestration dispatch` 不支持 `--model`**，只能走 `worker-start`。

### 5.4 一次性校验

```bash
# 模型在 Go 里可用吗
orca agent models --agent opencode --json | jq -r '.result.models[].id' | grep opencode-go

# 额度用掉多少
curl -s https://opencode.ai/inference/go/v1/usage \
  -H "Authorization: Bearer $(jq -r '.opencode.key' ~/.local/share/opencode/auth.json)" | jq .usage
```

## 6. 上线节奏

### 6.0 已应用（2026-12-12）

| 对象 | 模型 | 改动前 |
|---|---|---|
| dev-butler | `opencode-go/deepseek-v4.1-flash` | free |
| review-butler | `opencode-go/glm-5.3`（T1b） | free |
| qa-butler | `opencode-go/deepseek-v4.1-flash` | free |
| merge-butler | `opencode-go/hy4-flash`（T1a 试点） | free |
| spec-butler | `opencode/deepseek-v4.1-flash-free` | 不变 |
| architect-butler | `opencode/deepseek-v4.1-flash-free`（显式钉住） | 未设，继承全局 |
| dev worker | `--model opencode-go/deepseek-v4.1-flash`（写进 `phases/dispatch.md`） | 继承全局默认 free |
| 5 条 automation | dev/qa → go/flash；review → go/glm-5.3；merge → go/hy4-flash；spec → free | 都是 `opencode/deepseek-v4.1-flash`（付费非 Go） |

**为什么 T0 让四个都统一用 `deepseek-v4.1-flash`，而不是直接上 glm-5.3 / hy4-flash**：一次只动一个变量。先确认"Go 通道能用"，再调角色差异，出问题才归因得出来。T1a 已单独把 merge 换成 hy4-flash；T1b 再动 review。

冒烟结果（run 441）：`completed`，会话 `providerID: opencode-go`，锁正常释放，`/v1/usage` 的 `allowance` 有微小增长。

### 6.1 后续阶段

| 阶段 | 做什么 | 验收 |
|---|---|---|
| **T1a（已做，2026-12-12）** | merge 从 go/flash 降到 `hy4-flash`，其余不动 | 见 §6.2 |
| **T1b（已做，2026-12-12）** | review 从 go/flash 升到 `glm-5.3` | 见 §6.3 |
| **T2（稳定后）** | 可选：dev worker 遇到重试票时升 `glm-5.3`；qa 升 `qwen3.8-flash` | 只改一个变量，观察两票 |

### 6.2 hy4-flash 在 merge 位置的实测（2026-12-12）

选 merge 而不是 qa 做第一个试点，理由：结论是二值的（通过/不通过）、可回滚（合错了能 revert）、频率低。

- 改动：`merge-butler` 的 bot 默认 + `待合并扫描 · acme-api` 两条都设为 `opencode-go/hy4-flash`。
- 冒烟（run 654，手动触发）：`completed`，会话 `providerID: opencode-go` / `model: hy4-flash`。
- 它正确完成了：读 `.scratch`（25 张票全 `done`）、确认 `ready-to-merge` 为 0、查扫描锁、跑 `git pull --ff-only`，然后停。
- **额外发现（已在同日修复）**：它在 21:17 指出 `~/.orca/bots/merge-butler/scripts/merge-once.sh` 不存在。核实后确认三个脚本**在仓库里从来没有过**（`git log --all` 无记录），但 `SOUL.md`、`refs/merge-loop.md`、`phases/{gate,test,merge,close}.md` 都在引用它们——merge-butler 一直走手工兜底。**21:45 的提交 `4a31ba4` 已把 `merge-once.sh` / `merge-gate.sh` / `merge-verify.sh` 入库并同步到运行时**，此缺口已关闭。
- 用量：30,365 input / 167,424 cache / 2,337 output → `hy4-flash` $0.0033（0.0033% 额度），同样内容 `deepseek-v4.1-flash` 是 $0.0065（0.0065%）。约省一半。
- 未验证：真正的门禁判断（复测失败时会不会正确拦下）。要等下一张 `ready-to-merge` 票才能看到。

### 6.3 review 切 glm-5.3（2026-12-12）

**为什么换家族**：写码的 worker 是 DeepSeek。review 若同族，等于用同一套训练偏好自己审自己——它觉得"这么写很自然"，正是漏 bug 的地方。换 GLM 才有独立的错误模式。

- 改动：`review-butler` bot 默认 + `待评审扫描 · acme-api` 都设为 `opencode-go/glm-5.3`。
- 冒烟（run 680，手动）：`completed`，会话 `providerID: opencode-go` / `model: glm-5.3`；正确做了项目校验、`git pull --ff-only`、扫 27 张票、确认无 `in-review`、查锁后停。
- 实测用量：22,470 input / 176,000 cache / 3,194 output+reasoning → $0.0913，占月额度 **0.046%**（比中位会话便宜，因为这次没有 diff 可读）。
- **基线**（换模型前，`acme-plugin` 14 张有 Review Digest 的票）：`无 Blocker` 7 张、`1 Blocker` 5 张，平均约 0.5 个 Blocker/票，首轮通过约一半。
- **观察指标**：下一张真票的 Blocker 数量与性质。如果从 0.5 涨到 3+ 且都是格式/风格问题，说明它在挑刺；如果找出 flash 漏掉的真实缺陷，才算换对了。

**不要一次全换。** 每次只动一个角色，才有归因。

## 7. 风险

- **模型质量没有本地基准。** 上面按价格、上限、模态、ZDR 选，**不是按能力评测**。`hy4-flash` 和 `glm-5.3` 在本流水线上的实际表现要跑票才知道。
- **白天双倍**：DeepSeek 在 09:00–12:00 / 14:00–18:00（北京时间）翻倍，容量测算要按最坏情况看。
- **共享池**：任何一次试验（比如拿 `kimi-k3` 跑一票）都会挤占正式流水线的额度。
- **5 小时闸门**：一次大批量返工（比如 10 张票同时重跑）可能撞到 20% 上限，表现为 `rate-limited`，不是模型故障。
- **免费模型不再兜底**：换到 Go 之后，429 的形态会变成额度闸门；Orca 没有模型 fallback 链，仍然需要人工重跑。
- **`glm-5.3` 纯文本**：任何需要看截图的角色都不能用它（qa 尤其）。

## 8. 待拍板

1. spec / architect 是否要升 `glm-5.3`（现在都是免费，额度占用为 0）？
2. hy4-flash 在 merge 的真实门禁还没测到（复测失败能否拦下），要不要等下一张票再看？
3. review 换家族后 Blocker 会不会变噪音，要跑几张票才有结论？
4. 是否需要"难题升级"规则，还是保持单一模型便于归因？

## 9. 变更记录

| 日期 | 变更 |
|---|---|
| 2026-12-12 | 建档；T0 应用：dev/review/qa/merge → `go/deepseek-v4.1-flash`，spec/architect 留免费，worker 钉住 |
| 2026-12-12 | T1a 应用：merge → `go/hy4-flash`，冒烟通过；同日补 merge 三脚本并同步 |
| 2026-12-12 | 文档对齐实际配置：§0 改为「当前生效 vs 建议」，§4 增加当前组合容量 |
| 2026-12-12 | architect-butler 显式钉住 free，为后续把 ② 改为 Go 做准备；补 §5.1 三层优先级 |
| 2026-12-12 | T1b 应用：review → `go/glm-5.3`（跨家族评审），冒烟通过；记录 Blocker 基线 |
| 2026-12-15 | 全量切换免费模型（见 §10）：dev/chief/qa/merge → `opencode-go/muse-ember-1.1-free`（含 worker 与扫描），review → `opencode-go/subq-savant-1.4-free`；spec/chief 的 5 个 automation 保留 `opencode/deepseek-v4.1-flash-free` |
| 2026-12-22 | 迁 open-design：dev / QA / architect → `open-design/deepseek-v4.1-flash` / `deepseek-v4-pro`（`3b792c8`）；spec / 退回票分诊 / S3 shadow / 每日摘要 → `open-design/deepseek-v4.1-flash`（`4818391`）；review / merge 留 `opencode-go/hy4-flash`；禁用 free 模型 |
| 2026-12-22 | S3 shadow 检查、watcher 守护 试点 `open-design/deepseek-v4.1-flash-eco`（1–2 天后按漏报/格式评估） |
| 2026-12-22 | 补全 §10：8 个 Bot + 35 条 automation + 全部模型落点 + 维护规则 |
| 2026-12-22 | merge-butler 会话模型 `opencode-go/subq-savant-1.4-free` → `opencode-go/hy4-flash`（owner 确认；与待合并扫描一致） |
| 2026-12-22 | review-butler 会话模型 `open-design/deepseek-v4.1-flash-1214` → `opencode-go/hy4-flash`（owner 确认；与 `REVIEW_BOT_MODEL` 统一，评审不再依赖 1214 checkpoint） |

## 10. 当前模型矩阵与全部落点（2026-12-22 核对）

> 本节是唯一“现行”口径。§0–§8 是历史选型过程，模型值不再回填。**每次调整模型后，必须更新本节与 §9 变更记录。**
> 模型 id 速查：`open-design/deepseek-v4.1-flash`（默认，输出 128k）/ `deepseek-v4.1-flash-1214`（1214 checkpoint，输出 32k）/ `deepseek-v4.1-flash-eco`（试点，更便宜）/ `open-design/deepseek-v4-pro`（architect，effort high）/ `opencode-go/hy4-flash`（review / merge）。

### 10.1 Bot 会话模型（8 个）

| Bot | Agent | 会话模型 | effort | 用途 |
|---|---|---|---|---|
| spec-butler | opencode2 | `open-design/deepseek-v4.1-flash` | 默认 | spec 撰写、拆票、退回票分诊的人工裁决 |
| dev-butler | opencode2 | `open-design/deepseek-v4.1-flash` | default | 协调、Frontier 派工、monitor 收口 |
| review-butler | opencode2 | `opencode-go/hy4-flash` | 默认 | 独立评审（2026-12-22 与单一源统一，原 `-1214`） |
| qa-butler | opencode（V1） | `open-design/deepseek-v4.1-flash` | 默认 | 验收、截图取证（需视觉） |
| merge-butler | opencode（V1） | `opencode-go/hy4-flash` | 默认 | 合入门禁（2026-12-22 由 free 修正） |
| architect-butler | opencode2 | `open-design/deepseek-v4-pro` | high | ADR、架构评审 |
| design-butler | opencode2 | `open-design/deepseek-v4.1-flash`（`DESIGN_BOT_MODEL`，默认 `MODEL_DEEPSEEK_FLASH`） | 默认 | 按需设计（已纳入 model-config.env；live 若仍为 free 见 10.4） |
| chief-butler | opencode2 | `open-design/deepseek-v4.1-flash-1214` | 默认 | 统筹、派活、升级裁决 |

### 10.2 Worker 与 Automation（live）

**Worker**（dev 派工唯一路径）：`open-design/deepseek-v4.1-flash`。来源 `~/.orca/bin/model-config.env` 的 `WORKER_MODEL`；`dispatch-once.sh` 以 `--agent opencode --model "$WORKER_MODEL"` 启动（V1 agent）。

| Automation | 模型 | runsIn | 用途 |
|---|---|---|---|
| Frontier 扫描 · acme-ext | `open-design/deepseek-v4.1-flash` | new | 抢 dev.lock、扫 ready 票、派 worker |
| Frontier 扫描 · acme-mobile | `open-design/deepseek-v4.1-flash` | new | 同上 |
| Frontier 扫描 · acme-lib | `open-design/deepseek-v4.1-flash` | new | 同上 |
| Frontier 扫描 · orca-bots | `open-design/deepseek-v4.1-flash` | new | 同上 |
| Frontier 扫描 · acme-plugin | `open-design/deepseek-v4.1-flash` | new | 同上 |
| Frontier 扫描 · acme-api | `open-design/deepseek-v4.1-flash` | new | 同上 |
| 待评审扫描 · acme-ext | `opencode-go/hy4-flash` | new | review 扫描、决定是否评审 |
| 待评审扫描 · acme-mobile | `opencode-go/hy4-flash` | new | 同上 |
| 待评审扫描 · acme-lib | `opencode-go/hy4-flash` | new | 同上 |
| 待评审扫描 · orca-bots | `opencode-go/hy4-flash` | new | 同上 |
| 待评审扫描 · acme-plugin | `opencode-go/hy4-flash` | new | 同上 |
| 待评审扫描 · acme-api | `opencode-go/hy4-flash` | new | 同上 |
| 待验收扫描 · acme-ext | `open-design/deepseek-v4.1-flash` | new | QA 扫描、决定是否验收 |
| 待验收扫描 · acme-mobile | `open-design/deepseek-v4.1-flash` | new | 同上 |
| 待验收扫描 · acme-lib | `open-design/deepseek-v4.1-flash` | new | 同上 |
| 待验收扫描 · orca-bots | `open-design/deepseek-v4.1-flash` | new | 同上 |
| 待验收扫描 · acme-plugin | `open-design/deepseek-v4.1-flash` | new | 同上 |
| 待验收扫描 · acme-api | `open-design/deepseek-v4.1-flash` | new | 同上 |
| 待合并扫描 · acme-ext | `opencode-go/hy4-flash` | new | merge 扫描、门禁与合入 |
| 待合并扫描 · acme-mobile | `opencode-go/hy4-flash` | new | 同上 |
| 待合并扫描 · acme-lib | `opencode-go/hy4-flash` | new | 同上 |
| 待合并扫描 · orca-bots | `opencode-go/hy4-flash` | new | 同上 |
| 待合并扫描 · acme-plugin | `opencode-go/hy4-flash` | new | 同上 |
| 待合并扫描 · acme-api | `opencode-go/hy4-flash` | new | 同上 |
| 退回票分诊 · acme-ext | `open-design/deepseek-v4.1-flash` | new | needs-spec-rework 分诊（判断/改票） |
| 退回票分诊 · acme-mobile | `open-design/deepseek-v4.1-flash` | new | 同上 |
| 退回票分诊 · acme-lib | `open-design/deepseek-v4.1-flash` | new | 同上 |
| 退回票分诊 · orca-bots | `open-design/deepseek-v4.1-flash` | new | 同上 |
| 退回票分诊 · acme-plugin | `open-design/deepseek-v4.1-flash` | new | 同上 |
| 退回票分诊 · acme-api | `open-design/deepseek-v4.1-flash` | new | 同上 |
| S3 shadow 检查 · acme-api | `open-design/deepseek-v4.1-flash-eco` | new | shadow 失败时发 Slack（试点） |
| watcher 守护 · ticket-watch/stall-watch 自动补起 | `open-design/deepseek-v4.1-flash-eco` | new | 补起/重启 watcher（试点） |
| chief 停滞观察 · 每2小时 | 继承 chief chat（`-1214`） | chat | 2 小时停滞观察、异常摘要 |
| 停滞告警 · chief | 继承 chief chat（`-1214`） | chat | 停滞告警汇总 |
| 项目统筹 · 每日计划与摘要 | `open-design/deepseek-v4.1-flash` | new | 每日计划与摘要 |

统计（35 条）：open-design flash 19、hy4-flash 12、eco 试点 2、继承 chat 2。项目维度 6 个：acme-ext、acme-mobile、acme-lib、orca-bots、acme-plugin、acme-api。

### 10.3 模型落点清单（改模型要同步的地方）

| # | 落点 | 存储 / 命令 | 当前值 | 影响 |
|---|---|---|---|---|
| 1 | Bot 会话默认 | Orca profile `bots` / `botsNewerAgents`；`orca bot set --bot <name> --model <id> [--effort]` | 见 10.1 | 该 Bot 未来 chat，以及未单独钉模型的 automation |
| 2 | 单条 automation | `orca automations edit <id> --model <id>`；`runsIn=chat` 不可设 | 见 10.2 | 该定时任务；`chat` 型继承所在 chat |
| 3 | dev worker | `scripts/model-config.env` 的 `WORKER_MODEL` → 部署 `~/.orca/bin/model-config.env`；`dispatch-once.sh` 默认读取 | `open-design/deepseek-v4.1-flash` | 所有新派 worker |
| 4 | 角色单一源 | `scripts/model-config.env` → `./scripts/sync-runtime.sh` → `~/.orca/bin/model-config.env` | 见文件 | `init-project.sh` 默认 + `runtime-health --check` |
| 5 | OpenCode V2 默认 | `~/.config-v2/opencode/opencode.json` → `model` | `opencode/deepseek-v4.1-flash` | 未设 launch 的 opencode2 会话 |
| 6 | OpenCode V1 默认 | `~/.config/opencode/opencode.json` → `model` | `opencode/deepseek-v4.1-flash-free` ⚠️ | qa / merge / worker 用 V1 agent，但均显式传模型 |
| 7 | Orca 全局默认（V1 chat） | Orca 设置 `nativeChatSessionOptions.opencode.model`（无 CLI） | `opencode/deepseek-v4.1-flash-free` ⚠️ | 无 Bot 归属的 opencode 会话 |
| 8 | 本文档 | `bot-model-plan.md` §10 / §9 | — | 人的查阅口径 |

### 10.4 已知漂移与例外（2026-12-22）

- ~~**merge-butler 会话仍是 free**~~：2026-12-22 已改为 `opencode-go/hy4-flash`，与其待合并扫描一致（owner 确认，见 §9）。
- **design-butler 会话模型**：已纳入 `scripts/model-config.env` 的 `DESIGN_BOT_MODEL`（默认 `MODEL_DEEPSEEK_FLASH`）；`runtime-health --check` 的 bot 行核对它（`orca bot list` 不回显模型时仍为 `UNVERIFIABLE`）。若 live 仍为 `opencode/deepseek-v4.1-flash-free`，启用前先在 Orca 里换成 `DESIGN_BOT_MODEL` 的值。
- ~~**review / chief 用 `-1214`**~~：review 已于 2026-12-22 统一为 `opencode-go/hy4-flash`，与 `model-config.env` 一致。**chief 仍用 `-1214`**（输出上限 32k，未固定版是 128k）；它的两条 automation 是 `runsIn=chat`，只能跟随该会话模型。
- **eco 试点**：S3 shadow、watcher 守护自 2026-12-22 起用 `-eco`；1–2 天后按漏报、格式、工具调用稳定性决定保留或回退 flash。
- **chief 两条 automation 不能单独设模型**：`runsIn=chat`，继承 chief chat（`-1214`）。
- **bot 模型不可自动核**：`orca bot list --json` 不回显 model/effort，`runtime-health --check` 的 `ok/drift` 只覆盖 automation；bot 行固定 `UNVERIFIABLE`，需按 §10.5 从 profile 核对。

### 10.5 维护规则（每次调整模型必做）

1. 改单一源：若属 `model-config.env` 中的角色，先改 `scripts/model-config.env`；临时例外写进 §10.4。
2. 应用到 live：`orca bot set`（bot）或 `orca automations edit`（定时任务）。
3. 更新本文：改 10.1 / 10.2 对应行，并在 §9 追加一行「日期 | 对象 | 旧 → 新 | 原因」。
4. 部署与核对：`./scripts/sync-runtime.sh`；`~/.orca/bin/runtime-health.sh --check` 期望 `drift=0`（bot 行 `UNVERIFIABLE` 属已知限制）。
5. 不把 free 模型接回 automation：free 额度耗尽会表现为 `dispatch_failed`，且 Orca 没有 fallback 链；回退必须显式 `--model <paid>`。
