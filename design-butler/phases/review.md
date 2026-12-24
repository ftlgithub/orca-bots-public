# REVIEW：看真实页面，独立评审

> 进入本阶段先读 `refs/checklist.md`。

目标：对着**实际渲染出来的界面**给结论和证据，而不是只读 diff。

## 1. 找到能打开的页面

1. 票里有 `**MR:**` 和 worktree / 分支信息：`orca worktree ps --json` 找到对应 checkout。
2. 在 worktree 里按项目说明启动 dev server。
3. 用 Orca 内嵌浏览器打开 `http://localhost:<port><路径>`（端口用 `orca ports --json` 查，不猜）。
4. 跑不起来：记下命令与错误，结论写 `BLOCKED`，不凭 diff 想象界面。

## 2. 要看的画面

至少覆盖：

| 画面 | 怎么造 |
|---|---|
| default | 正常数据 |
| empty | 清空数据 / 用空项目 |
| loading | 慢网 / 延迟接口 |
| error | 断接口 / 非法输入 |
| overflow | 超长标题、大量条目、窄窗口 |
| 窄屏 | 窗口拖到 ~375px |
| 键盘 | 只用 Tab / Shift-Tab / Enter / Esc 走一遍 |

截图存到 `.scratch/<slug>/design-review-<MR>/`，文件名写画面，例如 `empty.png`、`narrow.png`、`keyboard-focus-3.png`。

## 3. 逐项检查

按 `refs/checklist.md` 过一遍，每项记：

```
| 检查项 | 结果 | 证据 |
|---|---|---|
| empty 状态有说明和下一步 | ✅ / ⚠️ / ❌ | empty.png |
| 正文对比度 ≥ 4.5:1 | ✅ | 16.2:1（#111 on #fff） |
| Tab 顺序与视觉顺序一致 | ❌ | keyboard-focus-3.png：焦点跳到页脚 |
```

- ✅ 合格 / ⚠️ 可接受但有风险 / ❌ 不合格 / ⛔ 无法验证（写原因）
- 不用「感觉不错」当证据。

## 4. 结论四选一

| 结论 | 含义 |
|---|---|
| `PASS` | 没有阻断项，最多小建议 |
| `PASS_WITH_RISK` | 能用，但有 ⚠️，写清风险 |
| `CHANGES` | 有 ❌，建议改完再合 |
| `BLOCKED` | 页面跑不起来或无法验证 |

**这是建议，不是门禁。** 我不改票、不改 MR 状态；由 review-butler 或 owner 决定下一步。

## 5. 与代码评审的分工

- 我只说界面、状态、交互、可访问性、文案、一致性。
- 逻辑正确性、测试、安全、代码风格 → review-butler。
- 我发现的代码层面问题只记一行「转 review」，不展开。

## 6. 结束条件

- 检查表、证据、结论都齐了 → 进入 RECORD。
- 页面不可达且无法解决 → 记录 `BLOCKED` 与原因，进入 RECORD。
