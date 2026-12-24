# 管家家族形象规范

> 用途：Bot 头像、家族插图、文档配图的配色与道具基准。**不参与运行。**
> 当前自动流水线仍是五 Bot（spec / dev / review / qa / merge）。第六个成员「架构师管家」已创建（`architect-butler/`），**按需人工触发**，无 automation、不参与状态机。

## 1. 成员与映射

| 形象 | 对应 Bot | 状态 | 职责 |
|---|---|---|---|
| 需求分析师 | `spec-butler` | 运行中 | INTAKE 接单、GRILL 访谈、SCAN 退回票分诊 |
| 架构师管家 | `architect-butler` | **运行中（按需）** | 定模型（GLOSSARY）、定结构（architecture.md）、记决策（ADR）；不进状态机 |
| Dev 管家 | `dev-butler` | 运行中 | 扫就绪票、规划 DAG、派工收口 |
| Review 管家 | `review-butler` | 运行中 | 读 Diff、找隐患、留批注、给审批建议 |
| QA 管家 | `qa-butler` | 运行中 | 拆用例、跑隔离环境、留证、给验收判定 |
| 合并管家 | `merge-butler` | 运行中 | 扫描、验门、复测、合并分支、最终收口 |

两个说明：

- 形象按 **Bot** 归属，不按阶段归属。`spec-butler` 实际还承担 SPEC / PROTOTYPE / TICKETS，需求分析师只是它的对外形象名。
- 架构师管家已独立成 Bot，但**不在** `.scratch` 状态机里：它写 `docs/adr/`、`GLOSSARY.md`、`.scratch/<slug>/architecture.md`，不改 spec / tickets / `Status:`。它没有 automation，只按需唤醒。

## 2. 配色与道具

| 角色 | 马甲 | 领结 | 背景渐变 | 核心道具 |
|---|---|---|---|---|
| 需求分析师 | 天青蓝 | 暖白 | 浅晴空蓝 + 暖白 | 流程图平板、需求节点 |
| 架构师管家 | 暖赤陶金 | 深海军蓝 | 浅暖沙金 + 纯白 | 3D 系统架构蓝图、模块积木 |
| Dev 管家 | 石板蓝 | 珊瑚橙 | 浅粉蓝 + 暖白 | 全息 DAG 拓扑图、工单卡片 |
| Review 管家 | 暖绯红 | 亮银灰 | 浅樱花粉 + 暖白 | 双镜片眼镜、红绿 Diff 卡片、批注签 |
| QA 管家 | 祖母绿 | 琥珀黄 | 马卡龙薄荷绿 + 暖白 | 放大镜、绿色 PASS 对勾平板、截图框 |
| 合并管家 | 皇家紫 | 晴空蓝 | 淡薰衣草紫 + 暖白 | 双分支汇合金流、门禁绿灯徽章 |

## 3. 视觉规则

- **一套色一个形象，不互换。** 头像、文档小图、Slack 头像都用同一套，换色等于换人。
- **非自动流水线成员必须打标。** 出现架构师管家的图或表格，标注「按需」，避免误读成六个 Bot 在定时扫描。
- **浅底 + 暖白。** 背景只做浅色渐变，不叠深色纹理，保证 48px 头像仍能读出马甲与领结。
- **画风统一。** 六个形象同一体型、同一线条粗细、同一光照方向，只换马甲色、领结色和道具。
- **对比优先。** 马甲与领结明度要拉开（现有六组都满足），不要出现同色系贴身。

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

## 5. 图标资产

图标放 [`assets/bots/`](../assets/bots/)，文件名 = Bot slug：

| 文件 | 形象 | 状态 |
|---|---|---|
| `spec-butler.*` | 需求分析师 | 运行中 |
| `architect-butler.*` | 架构师管家 | 按需（可选） |
| `dev-butler.*` | Dev 管家 | 运行中 |
| `review-butler.*` | Review 管家 | 运行中 |
| `qa-butler.*` | QA 管家 | 运行中 |
| `merge-butler.*` | 合并管家 | 运行中 |

规格：正方形、边长 ≥512px、透明底或纯色/渐变底；PNG / JPG / SVG 均可。放完跑 `./scripts/check-bot-icons.sh`。

现有 6 张 1088×1088 JPG 已入库，沿用不重生成。两个已知问题按「接受」处理：右下角有水印（圆形头像不可见，矩形场景可见）、架构师图右侧卡片拼写为 `Achitect`。详见 [`assets/bots/README.md`](../assets/bots/README.md)。

## 6. 变更记录

| 日期 | 变更 |
|---|---|
| 2026-12-10 | 建立形象规范；架构师管家登记为规划中，运行时仍为五 Bot |
| 2026-12-10 | 收录 6 张 3D 形象图到 `assets/bots/`；已知水印与架构师图拼写问题，沿用不重生成 |
| 2026-12-10 | 架构师管家落地为 `architect-butler/`：按需人工触发，写 ADR / GLOSSARY / architecture.md，不进状态机 |
| 2026-12-10 | `architect-butler` 已在 Orca 创建并同步；自动流水线仍是五个常驻 Bot |
