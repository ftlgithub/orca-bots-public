# 阶段 6 · DONE（结束）

> 进入 DONE 后先读本文件，再按步骤执行。

结束条件：
- frontier 为空
- 没有 running worker
- 没有未处理的 gate

满足 → 发最终汇总，结束 run。
有 blocked → run 保持打开，列出卡点，等下一次唤醒。

结束前最后一件事，**释放本张票的锁**（每张票一次，不是整轮一次）：
```bash
ROUND="$("$HOME/.orca/bin/scan-claim.sh" round dev "<项目绝对路径>")"
"$HOME/.orca/bin/scan-claim.sh" release dev "<项目绝对路径>" --round "$ROUND"
```
锁由 automation 的 precheck 抢下，防同一轮扫描派两次工。票进了 `in-progress` 后 precheck 本就不再命中，锁只是兜底；不放靠 12 分钟 TTL 也会回收。

还要派下一张就立刻重新抢锁；抢不到就收工，把机会让给下一班：
```bash
"$HOME/.orca/bin/scan-claim.sh" claim dev 'ready-for-agent|changes-requested' "<项目绝对路径>" || exit 0
```
并行度按本项目有效上限（override `dev_wip` > plan 表 `dev_wip` > `DEV_MAX_WORKERS` 默认 2；全局上限只认 override 的 `global_dev_wip`）与项目桶计数，以 precheck / plan-gate 诊断（`dev_wip=` / `src=` / `workers=` / `global=`）为准；满员就 release 完直接结束。
