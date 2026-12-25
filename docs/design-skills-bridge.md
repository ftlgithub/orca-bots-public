# 把 Trae CN 的设计技能桥接到 opencode（A + B）

| 项 | 值 |
|---|---|
| 版本 | 1.1 |
| 生效日期 | 2026-12-25 |
| 适用范围 | 将 Trae CN 设计技能链接进 `~/.agents/skills/` 的桥接操作 |
| 维护者 | 工程负责人 |

> 用途：在另一台电脑上，让 Bot 把 Trae CN 已安装的设计技能链接进
> `~/.agents/skills/`，供 design-butler（opencode2）按 ID 加载。
>
> 执行者：任意有 shell 的 Bot 或人。全程只读 Trae 目录，只在
> `~/.agents/skills/` 里新建符号链接，不启动 Trae、不改 Trae 配置、不动业务代码。

## 0. 背景（执行前读）

- opencode 的全局兼容技能目录是 `~/.agents/skills/`（design-butler 的
  `SOUL.md` 也从这里按 ID 加载）。
- Trae CN 的技能在 `~/.trae-cn/skills/`，设计库在
  `~/.trae-cn/design_libraries/`，`trae-design` 插件在
  `~/.trae-cn/plugins/trae-remote-official/trae-design/<version>/skills/`。
- **opencode 不会自动扫描 Trae 的目录**，也不会加载 Trae 的插件/扩展；必须显式链接。
- 只链接 A + B 两类，见下表。插件自带的画布/图像生成技能（`solo-design`、
  `solo-graphic-generation`、`solo-image-edit`、`design-library-creator`）
  **不链接**：它们依赖 Trae 画布、图像生成和 `.design` 格式，opencode 里跑不了。

## 1. A + B 清单

### A. 可直接用（参考/规则为主）

**A1 设计库**（`design_libraries/` 下所有 `dl_builtin_*`，本机共 16 个）：

```
dl_builtin_21th        dl_builtin_golden_time   dl_builtin_tik_tok
dl_builtin_apple       dl_builtin_google        dl_builtin_trae
dl_builtin_barbie      dl_builtin_minimalist    dl_builtin_trae_work
dl_builtin_claude      dl_builtin_motion_fit    dl_builtin_vercel
dl_builtin_doubao      dl_builtin_nerv          dl_builtin_vibe_camp
dl_builtin_volcengine
```

**A2 技能**：

```
brand-guidelines
theme-factory
web-design-guidelines
doc-page
chart-visualization
```

### B. 可加载，但只能当只读参考

```
frontend-design
frontend-skill
shadcn
algorithmic-art
figma
```

B 的限制（执行后仍成立，不要当成“已能跑”）：

| 技能 | 限制 |
|---|---|
| `frontend-design` / `frontend-skill` | 内容是生成前端实现代码，与 design-butler 只读业务代码冲突 |
| `shadcn` | 要 `npx shadcn` 改项目代码、加组件 |
| `algorithmic-art` | 产出 p5.js 代码 |
| `figma` | 依赖 Figma MCP；目标机若没配，加载了也调不到 |

## 2. 前置检查

在目标机先确认真实路径（Trae CN 的目录名可能因地区/版本不同）：

```bash
TRAE_HOME="${TRAE_HOME:-$HOME/.trae-cn}"
DEST="${AGENTS_SKILLS:-$HOME/.agents/skills}"

[ -d "$TRAE_HOME/skills" ] || { echo "找不到 $TRAE_HOME/skills，停：先确认 Trae CN 安装路径"; exit 1; }
[ -d "$TRAE_HOME/design_libraries" ] || echo "警告：没有 design_libraries，将只链技能"
mkdir -p "$DEST"
```

如果 Trae CN 装在别处，用 `TRAE_HOME=/实际路径` 覆盖，不要改脚本里的默认值。

## 3. 执行：建链接（幂等）

把下面整段存成 `link-trae-design-skills.sh` 后运行，或直接贴进 shell。
已存在的同名条目一律跳过，不覆盖、不删除。

```bash
#!/usr/bin/env bash
set -euo pipefail

TRAE_HOME="${TRAE_HOME:-$HOME/.trae-cn}"
DEST="${AGENTS_SKILLS:-$HOME/.agents/skills}"

A_SKILLS="brand-guidelines theme-factory web-design-guidelines doc-page chart-visualization"
B_SKILLS="frontend-design frontend-skill shadcn algorithmic-art figma"

[ -d "$TRAE_HOME/skills" ] || { echo "STOP: $TRAE_HOME/skills 不存在"; exit 1; }
mkdir -p "$DEST"

linked=0; skipped=0; missing=0

link_one() { # <源路径> <链接名>
  local src="$1" name="$2"
  local dst="$DEST/$name"
  if [ ! -e "$src" ]; then
    echo "MISSING $name（源不存在：$src）"
    missing=$((missing + 1))
    return 0
  fi
  if [ -e "$dst" ] || [ -L "$dst" ]; then
    echo "SKIP    $name（目标已存在）"
    skipped=$((skipped + 1))
    return 0
  fi
  ln -s "$src" "$dst"
  echo "LINK    $name -> $src"
  linked=$((linked + 1))
}

# A1：设计库（目标机上有多少链多少）
for d in "$TRAE_HOME"/design_libraries/dl_builtin_*; do
  [ -d "$d" ] || continue
  link_one "$d" "$(basename "$d")"
done

# A2 + B：技能
for s in $A_SKILLS $B_SKILLS; do
  link_one "$TRAE_HOME/skills/$s" "$s"
done

echo
echo "汇总：linked=$linked skipped=$skipped missing=$missing"
[ "$missing" -eq 0 ] || echo "有缺失项：先确认 Trae CN 里确实装了这些技能，再决定是否重跑"
```

## 4. 验证

每个链接都必须能读到 `SKILL.md`：

```bash
DEST="${AGENTS_SKILLS:-$HOME/.agents/skills}"
ok=0; bad=0
for l in "$DEST"/dl_builtin_* "$DEST"/brand-guidelines "$DEST"/theme-factory \
         "$DEST"/web-design-guidelines "$DEST"/doc-page "$DEST"/chart-visualization \
         "$DEST"/frontend-design "$DEST"/frontend-skill "$DEST"/shadcn \
         "$DEST"/algorithmic-art "$DEST"/figma; do
  [ -e "$l" ] || continue
  if [ -f "$l/SKILL.md" ]; then ok=$((ok + 1)); else echo "BROKEN $l"; bad=$((bad + 1)); fi
done
echo "ok=$ok bad=$bad"
```

本机参考结果：`ok=26 bad=0`（16 个设计库 + 10 个技能）。

可选：确认 design-butler 能看到（打开它的一个会话，让它列技能，或直接问
“用 dl_builtin_vercel 给我一套 Vercel 风格的 token”）。

## 5. 回滚

只删指向 Trae 目录的符号链接，不动别的技能：

```bash
TRAE_HOME="${TRAE_HOME:-$HOME/.trae-cn}"
DEST="${AGENTS_SKILLS:-$HOME/.agents/skills}"
for l in "$DEST"/*; do
  [ -L "$l" ] || continue
  case "$(readlink "$l")" in
    "$TRAE_HOME"/*) rm "$l"; echo "REMOVED $l" ;;
  esac
done
```

## 6. 已知坑

- **不要把 Trae 插件当成技能链。** `trae-design` 的 `solo-*` 依赖 Trae 画布和图像生成，
  opencode 没有这些工具。
- **坏链不要链。** 本机 Trae 的 `design-an-interface`、`qa`、`ubiquitous-language`、
  `batch-grill-me` 等是指向不存在目标的符号链接；脚本用 `[ -e "$src" ]` 会判定为
  MISSING，正确跳过。
- **`web-design-guidelines` 需要联网拉规则。** 如果执行环境没有对应的 fetch 工具，
  把规则文件下载到本地再让 Bot 读。
- **同名技能已存在时不覆盖。** 例如目标机 `~/.agents/skills/grilling` 已有，脚本 SKIP。
- **`figma` 只是可加载。** 没有 Figma MCP 时它无法取设计稿。
- **链接是全局的。** `~/.agents/skills/` 被本机所有 opencode 会话共享，不只是
  design-butler；介意污染就改用项目级技能目录（若目标 harness 支持）。

## 7. 变更记录

| 日期 | 变更 |
|---|---|
| 2026-12-16 | 建档：A（16 个设计库 + 5 个技能）+ B（5 个技能）的桥接脚本、验证、回滚与限制 |
