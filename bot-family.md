# 管家家族形象规范

| 项 | 值 |
|---|---|
| 版本 | 1.1 |
| 生效日期 | 2026-12-25 |
| 适用范围 | Bot 头像、家族插图与文档配图的配色/道具基准（不参与运行） |
| 维护者 | 工程负责人 |

> 用途：Bot 头像、家族插图、文档配图的配色与道具基准。**不参与运行。**
> 当前共 8 个 Bot：5 个常驻流水线 Bot（spec / dev / review / qa / merge）+ 3 个旁路 Bot（architect-butler / chief-butler / design-butler）。旁路 Bot 不进票状态机；architect / design 按需人工触发、无项目扫描 automation，chief 跑全局 4 条 automation。

## 1. 成员与映射

| 形象 | 对应 Bot | 状态 | 职责 |
|---|---|---|---|
| 需求分析师 | `spec-butler` | 运行中 | INTAKE 接单、GRILL 访谈、SCAN 退回票分诊 |
| 架构师管家 | `architect-butler` | **运行中（按需）** | 定模型（GLOSSARY）、定结构（architecture.md）、记决策（ADR）；不进状态机 |
| Dev 管家 | `dev-butler` | 运行中 | 扫就绪票、规划 DAG、派工收口 |
| Review 管家 | `review-butler` | 运行中 | 读 Diff、找隐患、留批注、给审批建议 |
| QA 管家 | `qa-butler` | 运行中 | 拆用例、跑隔离环境、留证、给验收判定 |
| 合并管家 | `merge-butler` | 运行中 | 扫描、验门、复测、合并分支、最终收口 |
| 统筹管家 | `chief-butler` | **运行中（全局 automation）** | 跨项目排优先级、写 plan、每日计划/摘要、停滞观察与告警；不进状态机 |
| 设计管家 | `design-butler` | **运行中（按需）** | UI/UX 方向、设计系统、设计评审；不进状态机 |

三个说明：

- 形象按 **Bot** 归属，不按阶段归属。`spec-butler` 实际还承担 SPEC / PROTOTYPE / TICKETS，需求分析师只是它的对外形象名。
- 架构师管家已独立成 Bot，但**不在** `.scratch` 状态机里：它写 `docs/adr/`、`GLOSSARY.md`、`.scratch/<slug>/architecture.md`，不改 spec / tickets / `Status:`。它没有 automation，只按需唤醒。
- 统筹管家跑全局 4 条 automation（每日计划/摘要、停滞观察、停滞告警、watcher 守护），只写 plan/摘要，不改票、不抢锁；设计管家按需唤醒，无 automation。**不要给 architect / design 建项目扫描 automation。**

## 2. 配色与道具

| 角色 | 马甲 | 领结 | 背景渐变 | 核心道具 |
|---|---|---|---|---|
| 需求分析师 | 天青蓝 | 暖白 | 浅晴空蓝 + 暖白 | 流程图平板、需求节点 |
| 架构师管家 | 暖赤陶金 | 深海军蓝 | 浅暖沙金 + 纯白 | 3D 系统架构蓝图、模块积木 |
| Dev 管家 | 石板蓝 | 珊瑚橙 | 浅粉蓝 + 暖白 | 全息 DAG 拓扑图、工单卡片 |
| Review 管家 | 暖绯红 | 亮银灰 | 浅樱花粉 + 暖白 | 双镜片眼镜、红绿 Diff 卡片、批注签 |
| QA 管家 | 祖母绿 | 琥珀黄 | 马卡龙薄荷绿 + 暖白 | 放大镜、绿色 PASS 对勾平板、截图框 |
| 合并管家 | 皇家紫 | 晴空蓝 | 淡薰衣草紫 + 暖白 | 双分支汇合金流、门禁绿灯徽章 |
| 统筹管家 | 炭灰细条纹 | 香槟金 | 浅蓝灰 + 暖白 | 清单板、怀表、笔记本 |
| 设计管家 | 待定 | 待定 | 待定 | 待定（暂无图标资产，启用前先定色） |

## 3. 视觉规则

- **一套色一个形象，不互换。** 头像、文档小图、Slack 头像都用同一套，换色等于换人。
- **旁路 Bot 必须打标。** 出现 architect / chief / design 的图或表格，标注「按需」或「全局 automation」，避免误读成项目定时扫描 Bot。
- **浅底 + 暖白。** 背景只做浅色渐变，不叠深色纹理，保证 48px 头像仍能读出马甲与领结。
- **画风统一。** 所有形象同一体型、同一线条粗细、同一光照方向，只换马甲色、领结色和道具（设计管家补图时同样遵守）。
- **对比优先。** 马甲与领结明度要拉开（现有已入库形象都满足），不要出现同色系贴身。

## 4. 生成提示词模板

`generate_image` 用英文，按下表填色名，一次生成一个半身像：

```text
flat vector illustration, friendly butler character, <blazer> blazer,
<bowtie> bow tie, background gradient from <bg-from> to <bg-to>,
holding <prop>, clean thick outlines, soft shadows, centered bust portrait
```

| 角色 | blazer | bow tie | bg-from → bg-to | prop |
|---|---|---|---|---|
| 需求分析师 | sky blue | warm white | pale sky blue → warm white | tablet with a flow chart and requirement nodes |
| 架构师管家 | terracotta gold | navy | pale sand gold → white | 3D system architecture blueprint and modular blocks |
| Dev 管家 | slate blue | coral orange | pale powder blue → warm white | holographic DAG topology and ticket cards |
| Review 管家 | crimson | silver grey | pale sakura pink → warm white | dual-lens glasses, red/green diff cards, annotation tags |
| QA 管家 | emerald | amber yellow | mint green → warm white | magnifying glass, tablet with a green PASS check, screenshot frame |
| 合并管家 | royal purple | sky blue | lavender → warm white | two branches merging into a golden flow, gate green-light badge |
| 统筹管家 | charcoal pinstripe | champagne gold | pale blue-grey → warm white | checklist board, pocket watch and notebook |
| 设计管家 | 待定 | 待定 | 待定 | 待定（暂无图标资产） |

## 5. 图标资产

图标放 [`assets/bots/`](./assets/bots/)，文件名 = Bot slug：

| 文件 | 形象 | 状态 |
|---|---|---|
| `spec-butler.*` | 需求分析师 | 运行中 |
| `architect-butler.*` | 架构师管家 | 按需（可选） |
| `dev-butler.*` | Dev 管家 | 运行中 |
| `review-butler.*` | Review 管家 | 运行中 |
| `qa-butler.*` | QA 管家 | 运行中 |
| `merge-butler.*` | 合并管家 | 运行中 |
| `chief-butler.*` | 统筹管家 | 运行中（全局 automation） |
| `design-butler.*` | 设计管家 | 按需（暂无图标） |

规格：正方形、边长 ≥512px、透明底或纯色/渐变底；PNG / JPG / SVG 均可。放完跑 `./scripts/check-bot-icons.sh`（目前脚本校验五个流水线 Bot，`architect-butler` 可选提示；`chief-butler` 图标已入库但尚未纳入脚本校验，`design-butler` 暂无图标）。

现有 7 张 Bot 主图（spec / dev / review / qa / merge / architect / chief）均为 1088×1088 JPG，已入库，沿用不重生成。两个已知问题按「接受」处理：右下角有水印（圆形头像不可见，矩形场景可见）、架构师图右侧卡片拼写为 `Achitect`。详见 [`assets/bots/README.md`](./assets/bots/README.md)。

## 6. 变更记录

| 日期 | 变更 |
|---|---|
| 2026-12-10 | 建立形象规范；架构师管家登记为规划中，运行时仍为五 Bot |
| 2026-12-10 | 收录 6 张 3D 形象图到 `assets/bots/`；已知水印与架构师图拼写问题，沿用不重生成 |
| 2026-12-10 | 架构师管家落地为 `architect-butler/`：按需人工触发，写 ADR / GLOSSARY / architecture.md，不进状态机 |
| 2026-12-10 | `architect-butler` 已在 Orca 创建并同步；自动流水线仍是五个常驻 Bot |
| 2026-12-25 | 补充 `chief-butler`（统筹管家，全局 automation）与 `design-butler`（设计管家，按需，暂无图标）；现有 Bot 主图 7 张 |
