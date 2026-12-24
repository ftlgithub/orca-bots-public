# 阶段 4 · DONE（收尾）

> 进入 DONE 后先读本文件，再按步骤执行。

回一条汇总：
- spec 链接
- ticket 数量与 frontier（现在就能开工的）
- 下一步建议

然后停下。除非用户继续，不要主动开新 feature。

## 扫描入口的收尾

如果这一轮是被定时扫描或票状态事件唤醒的（走的是 SCAN），上面那条汇总发给唤醒我的 chat，然后：

```bash
ROUND="$("$HOME/.orca/bin/scan-claim.sh" round spec "<项目绝对路径>")"
"$HOME/.orca/bin/scan-claim.sh" release spec "<项目绝对路径>" --round "$ROUND"
```

还有下一张退回票就重新抢锁，抢不到就收工：

```bash
"$HOME/.orca/bin/scan-claim.sh" claim spec needs-spec-rework "<项目绝对路径>" || exit 0
```

锁由 automation 的 precheck 抢下。人手动开的 chat 没有锁，release 是无害的空操作。
