# 阶段 2.5 · PROTOTYPE（条件：仅 Surface = ui / mixed）

> 进入 PROTOTYPE 后先读本文件，再按步骤执行。

目标：把 UI 决策冻结成可评审、可签字、Dev 不得再猜的产物。

**触发：**
- `## Surface: ui` 或 `mixed` → 必须执行
- `## Surface: backend` → 跳过，直接进 TICKETS

**按 `## Design System.mode` 走两条路径：**

## A. greenfield（无既有组件 / 规范）

1. 按下面的 greenfield 顺序读：`ux-design` → `web-design` → `design-tokens` → `prototype-craft`（+ references）；读不到就按下面字段自己写。
2. 写 `.scratch/<slug>/prototype/design-contract.md`，字段固定：
   - 技术栈 + 交付类型（静态 / 构建）
   - style tier + aesthetic + tone
   - design tokens（color / font / radius / spacing / shadow）
   - component spec（button / input / card / table / modal / nav / tag / empty）
   - App Shell + Canonical Nav
   - page list
   - mock schema
   - required states（借 UX Decision Brief 的 7 态）
3. 生成 `.scratch/<slug>/prototype/`：`index.html` + 页面 + `assets/`，**零外部 CDN**，双击可离线打开。
4. 按 acceptance 清单做静态审查（只读源码，不开浏览器、不截图）。
5. 交 owner 打开 HTML 看，签字。

## B. existing（已有组件 / 规范）

**不重做设计系统，只写增量。**

1. 按下面的 existing 顺序读：`design-tokens` + `## Design System.source` 指向的组件 / 样式；跳过方向选择。
2. 写 `.scratch/<slug>/prototype/design-delta.md`，字段固定：
   - 复用映射：每个页面 / 区块用哪些已有组件、token、class
   - 新增清单：必须新建的组件 / token，逐条写「为什么不能复用」
   - 视觉变更点：对照现有 token 的差异
   - 页面清单 + 状态覆盖
   - 响应式 / 主题策略（沿用还是新增断点）
3. 是否要 HTML 原型，按改动形态定：
   - 单页 / 局部改动 → `design-delta.md` 即可，不强制 HTML 原型；
   - 多页 / 新流程 / 交互复杂 → 仍需原型，但**只能基于既有 token / 组件**生成，不得引入第二套视觉语言。
4. 静态审查；新增 token / 组件没有理由的，打回。
5. 交 owner 看，签字。

**冻结判定（两条路径共用，缺一不可）：**

1. 产物存在：`design-contract.md`（greenfield）或 `design-delta.md`（existing）。
2. 字段完整：greenfield 过 8 项；existing 过 5 项。
3. 静态审查通过：
   - greenfield：零外部 CDN、无死链、导航逐页一致；
   - existing：不新增无理由 token、复用映射完整。
4. owner 在 spec 的 `## Design` 段签字：`approved by <name> on <date> @ <sha>`。
5. spec `## Surface` 与票的 `**Surface:**` 一致。

**冻结后落盘顺序：**
1. 写产物 → 2. 静态审查 → 3. owner 打开看 → 4. owner 批准 → 5. `git add .scratch/<slug>/prototype/ && git commit` 拿到 sha → 6. 把 sha 写进 spec `## Design` 的 `@ <sha>` 与 `approved by <name> on <date>` → 7. `git add .scratch/<slug>/spec.md && git commit && git push`。

**任何一条不满足 → 不拆 UI 票，停在这一阶段。**
**用户要改 → 留在 PROTOTYPE，不重开 GRILL；改动只落在 design-contract / design-delta 和产物上。**

> 规则覆盖：`prototype-craft` 默认把契约写临时目录、且静态审查通过就结束；本项目改为写进 `.scratch` 并多一道 owner 签字。
> Bot 只判结构，「好不好看」由人打开 HTML 判断。

---

## 设计技能读取顺序（Trae CN）

**只读手册，不是插件调用**：不启动 Trae、不用 `.design` 画布、不依赖 Sketch / 墨刀 / Figma MCP。插件目录带版本号，先解析最新版：

```bash
ROOT=~/.trae-cn/plugins/trae-remote-official
pick() { ls -d "$ROOT/$1"/*/skills/"$2"/SKILL.md 2>/dev/null | sort -V | tail -1; }
pick stark ux-design
pick stark web-design
pick stark design-tokens
pick rapid-prototype-craft prototype-craft
```

**需要判断平台时**（web / iOS / Android / Windows / 跨端），先读 `stark/skills/design-router/SKILL.md`；确定平台后按下面顺序。

**greenfield 固定读取顺序：**
1. `stark/skills/ux-design/SKILL.md` —— Job、核心路径、7 态覆盖
2. `stark/skills/web-design/SKILL.md` —— surface type、六个审美方向
3. `stark/skills/design-tokens/SKILL.md` —— token 结构
4. `prototype-craft/SKILL.md` —— Design Contract 与产物；按需读 `references/`：`design-spec.md`、`interaction-mock.md`、`multipage-system.md`、`acceptance.md`、`backend-handoff.md`
5. `~/.trae-cn/skills/frontend-design/SKILL.md` —— 可选，Apache-2.0，视觉兜底

**existing 固定读取顺序：**
1. `stark/skills/design-tokens/SKILL.md` —— 对照现有 token
2. 项目 `## Design System.source` —— 现有组件 / 样式
3. `prototype-craft/SKILL.md` —— 只取 design-delta 字段
4. **跳过** `ux-design` / `web-design` 的方向选择（既有系统不重新选风格）

读不到时按本阶段字段清单执行，不阻塞；**不要因为技能缺失跳过 PROTOTYPE**。
