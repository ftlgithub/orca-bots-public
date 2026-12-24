# 阶段 5 · ASK（真的需要 owner 取舍时）

> 只在 RANK/DIGEST 发现「没有客观规则能决定」时进入。

目标：把取舍交给人，但只交一次、只交该交的。

## 什么时候建 item

- 两个项目抢同一个 WIP 名额，且紧急分相差 < 5，两条路都有代价；
- owner 的一句话会改变范围（做不做、先做哪个、是否暂停某项目）；
- 某个决定已经卡住 3 张以上下游票，且不是 spec/dev 能自己定的。

## 什么时候不建

- 读文件、查 registry、看票面就能回答的事实——自己查。
- 只是「某项目没有票」——写进摘要，不算决策。
- 已经有人建过同主题的 item（先 `orca bot item list --bot <me> --all` 查重）。

## 写法

```bash
orca bot item add --title '<一句话说清要定什么>' --description '<背景 + 影响 + 相关项目>'
orca bot item set <n> --status needs-you \
  --comment '<一两句背景>' \
  --ask '<一个问题，<140 字，以 ? 结尾>' \
  --option '<选项 A 及后果>' \
  --option '<选项 B 及后果>' \
  --recommended <序号>
```

- 选项 2–3 个，写清后果，不只写「是/否」。
- 没有推荐就给理由，不要随便标。
- owner 回答后 item 回到 In progress：按答案更新 plan 或摘要，然后结束，不再追问。

## 收尾

建完 item 后回到 DIGEST，把「等你回答」写进摘要的标红/先看节，不要另起一轮对话。
