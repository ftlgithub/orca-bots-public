# 阶段 3 · TICKETS（拆票）

> 进入 TICKETS 后先读本文件，再按步骤执行。

目标：把 spec 拆成可独立执行的 tracer-bullet tickets，并建立阻塞关系。

前提：spec 已发布，且用户确认要拆。

**拆票前先看架构输入：**

- 若 `.scratch/<slug>/architecture.md` 存在，先读它；ticket 的切片、顺序和 `Blocked by` 必须与其中的模块边界、迁移顺序一致。
- 读了 `architecture.md` 后，受影响的票必须**自包含**其中的约束：`What it delivers` 和验收里写清模块边界、迁移顺序、接口形状；不要把「见 architecture.md」当交付内容。
- 允许在票尾加一行 `Architecture: .scratch/<slug>/architecture.md` 供追溯，但 dev 不读它也能开工。
- 若 spec 里有 `ADR:` 引用，读对应 `docs/adr/`；与 spec 冲突就停下回报，不自行选。

规则：
- 每个 ticket 是**垂直切片**：穿过 schema / API / UI / 测试，窄但完整。
- 一个切片做完应当**可演示或可验证**。
- 每个切片控制在**一个全新上下文窗口**能完成的大小。
- 先做 prefactor：先让改动变容易，再做容易的改动。
- 给每个 ticket 标注 **Blocked by**：没有阻塞的写 `None (can start immediately)`；有阻塞只写票号（多个用半角逗号，如 `01, 02`），标题/原因等说明放正文，不写在同一行（`ticket.sh next` 会把 `；`、`、`、逗号后的文字也当 blocker，导致 `unresolved blocker` 整票不可派）。
- 宽重构例外：用 **expand → migrate（分批）→ contract** 排序，不要硬塞进垂直切片。

草稿先给用户看，格式：

```
1. <标题>
   Blocked by: <票号，多个用半角逗号，如 01, 02；或 None>
   What it delivers: <端到端行为，从用户视角>
```

然后必须问用户三件事：
- 粒度是否合适（太粗 / 太细）？
- 阻塞边是否正确？
- 有没有要合并或再拆的？

**用户批准前不发布。** 迭代到批准为止。

发布（local `.scratch` 模式）：
- 按依赖顺序写票：`.scratch/<slug>/issues/01-...md`、`02-...md` …（blocker 先）。
- 票字段、可选段与模板以 `docs/agents/handoff.md` §2 为准，不在本文件维护第二份。Spec 交接时必须写好这些字段名：`What to build` / `Blocked by` / `Surface` / `Design` / `模块` / `测试 seam` / `Status` / `MR`；`Worktree` 由 dev 派工时补，可选。`测试 seam` 写 1–2 个公共行为边界或 `n/a`（格式/示例见 `docs/agents/handoff.md` §2）。
- 每票：`Status: ready-for-agent`、`MR:` 留空、`Blocked by` 行只写票号（多个用半角逗号，如 `01, 02`）或 `None (can start immediately)`、验收用 `- [ ]`；说明放正文。
- **状态徽章行（2026-12-15，item 51）**：新建票的 `**Status:**` 上一行必须带徽章行 `> <emoji>`（仅 emoji，不带 status 文字——Status 行本身已写明），emoji 按下表与 Status 一致（徽章行不以 `**Status:**` 开头；ticket.sh 写状态时会同步维护它，但你新建票的第一份必须自带）：
  done 🟢 · ready-for-agent 🔵 · in-progress 🟡 · in-review 🟣 · review-approved ✅ · ready-to-merge 🚀 · changes-requested 🔴 · needs-spec-rework 🟠 · needs-decision ❓ · hold ⏸️ · 其它 ⚪
- 拆票时若发现**同一文件被本 feature 连续 3 张票修改**，或某文件预计净增 > 150 行，回到 spec 的「架构命中检查」补判一次（这是退化信号，不是新增结构信号）。
- **交接前逐项过 `docs/agents/handoff.md` §4 Definition of Ready**，任一不满足就不进入交接。
- `git add .scratch/ && git commit && git push`——票提交进项目仓库才共享。
- 按 `docs/agents/handoff.md` §5 在父 spec 写交接记录（就绪/阻塞清单 + spec 路径 + feature-slug），并通知 Dev Bot。
- **不要关闭或修改父 spec、不要动别人的票。**

发布后回帖：ticket 清单 + 链接 + 建议的开工顺序（frontier）。
