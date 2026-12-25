# Bot 图标资产

| 项 | 值 |
|---|---|
| 版本 | 1.1 |
| 生效日期 | 2026-12-25 |
| 适用范围 | Bot 图标资产命名、规格与状态 |
| 维护者 | 工程负责人 |

管家家族的头像与插图源文件。命名、规格、状态都在这里对齐，避免出现 `3D-需求分析师-最终版.png` 这类无法引用的文件名。

## 命名

文件名 = Bot slug，扩展名 `.png` / `.jpg` / `.svg`：

| 文件 | 形象 | 状态 |
|---|---|---|
| `spec-butler.*` | 需求分析师 | 运行中 |
| `architect-butler.*` | 架构师管家 | **按需** |
| `dev-butler.*` | Dev 管家 | 运行中 |
| `review-butler.*` | Review 管家 | 运行中 |
| `qa-butler.*` | QA 管家 | 运行中 |
| `merge-butler.*` | 合并管家 | 运行中 |
| `chief-butler.*` | 统筹管家 | 运行中（全局 automation） |
| `design-butler.*` | 设计管家 | **按需（暂无图标）** |

- 一个 Bot 只留一份主图；尺寸变体用 `@2x` 后缀（`spec-butler@2x.png`），不要用 `-final` / `-v2`。
- 中间稿、参考图、多套配色不要放这里，放 `assets/bots/.drafts/`（已 gitignore）或本机其他地方。
- `architect-butler` / `design-butler` 是按需角色：图可以入库，但引用它们的文档要标「按需」，不要误读成项目定时扫描 Bot；`chief-butler` 标「全局 automation」，它不建项目扫描 automation。

### 当前目录文件

| 文件 | 说明 |
|---|---|
| `spec-butler.jpg` / `dev-butler.jpg` / `review-butler.jpg` / `qa-butler.jpg` / `merge-butler.jpg` | 五个流水线 Bot 主图 |
| `architect-butler.jpg` | 架构师管家（按需） |
| `chief-butler.jpg` | 统筹管家（全局 automation） |
| `ops-butler.jpg` / `ui-butler.jpg` | 未映射到当前 Bot slug 的备用/早期形象 |
| `qa-butler-miss.jpg` / `ui-butler-miss.jpg` | 未映射的备选图（命名带 `-miss`，不作主图） |

`design-butler` 暂无图标文件，启用前按 [`bot-family.md`](../../bot-family.md) 补色并补图。

## 规格

| 项 | 要求 |
|---|---|
| 格式 | PNG（透明底）、JPG（渐变底）、SVG（需带 `viewBox`） |
| 形状 | 正方形，1:1 |
| 尺寸 | PNG / JPG 边长 ≥512px；SVG 不限，但 `viewBox` 要正方形 |
| 背景 | 透明，或纯色/渐变底；不要带场景或文字（现有图的水印见下） |
| 留白 | 主体占画面 70–85%，四周留安全边距，48px 头像不裁到脸 |

配色以 [`bot-family.md`](../../bot-family.md) §2 为准，不要单独调色。

当前 7 张 Bot 主图是 1088×1088 JPG，已决定沿用、不重新生成；备用/备选图同样为 1088×1088 JPG。

## 已知问题（已接受）

| 问题 | 影响 | 处理 |
|---|---|---|
| 右下角有生成工具水印 | 圆形头像不可见；矩形场景（头图、截图）可见 | 接受，不处理；圆形与矩形场景都用现有图 |
| `architect-butler.jpg` 右卡片拼写 `Achitect Steward`（少 `r`） | 大图可见 | 接受，不重生成；不修图 |

矩形场景（README 头图、演示截图）直接用现有图，不裁切、不局部修图——裁切会让各张尺寸和构图不一致，拼写错误也修不掉。水印和拼写都按上表接受。

## 校验

放完文件后跑：

```bash
./scripts/check-bot-icons.sh
```

它检查：五个流水线 Bot 的图标是否存在、格式是否为 PNG/JPG/SVG、位图是否正方形且 ≥512px；`architect-butler` 缺失只提示不报错。`chief-butler` 图标已入库但脚本尚未纳入校验，`design-butler` 暂无图标。

## 引用

- [`bot-family.md`](../../bot-family.md)：形象、配色、道具的规范
- [`README.md`](../../README.md)：仓库索引
