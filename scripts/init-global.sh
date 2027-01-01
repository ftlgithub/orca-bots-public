#!/usr/bin/env bash
# 全局初始化（一次性，幂等）：chief 的 3 条 automation + watcher 守护 + stall.conf + portfolio 目录 + zombie-reap launchd。
#
# 只管「全局」对象；每个项目的 5 条扫描 automation 与 ticket-watch 由 init-project.sh 负责。
#
# 用法：
#   ./scripts/init-global.sh              # 创建缺失项（已存在同名 automation 跳过）；写好 stall.conf / plist 并启动守护
#   ./scripts/init-global.sh --dry-run    # 只打印会做什么，不写文件、不建 automation、不启动进程
#   ./scripts/init-global.sh --sync       # 刷新已存在的全局 automation（prompt / model / precheck），缺的补建
#   ./scripts/init-global.sh --no-start   # 只写配置与 plist，不加载 launchd、不拉起 stall-watch
#   ./scripts/init-global.sh --shadow <slug> # 额外创建「S3 shadow 检查 · <slug>」（可选，默认不建）
#
# 创建的 automation（bot 都是 chief-butler）：
#   1. 项目统筹 · 每日计划与摘要       0 9,17 * * *       runsIn=new   模型 CHIEF_PLAN_MODEL
#   2. chief 停滞观察 · 每2小时        0 9-23/2 * * *     runsIn=chat
#   3. 停滞告警 · chief                0 4 * * *          runsIn=chat（由 stall-notify.sh 触发，UUID 写入 stall.conf）
#   4. watcher 守护 · …                每 3 分钟           runsIn=new   模型 WATCHER_GUARD_MODEL
#
# 环境变量（测试 / 非常规安装用）：
#   ORCA_CMD                 默认 orca
#   ORCA_BIN_DIR             默认 ~/.orca/bin
#   ORCA_TICKET_WATCH_DIR    默认 ~/.orca/ticket-watch
#   ORCA_PORTFOLIO_DIR       默认 ~/.orca/portfolio
#   ORCA_LAUNCH_AGENTS_DIR   默认 ~/Library/LaunchAgents
#   ORCA_ZOMBIE_LABEL        默认 local.orca.zombie-reap
#   MODEL_CONFIG             默认 <repo>/scripts/model-config.env
#   INIT_GLOBAL_PGREP        默认 pgrep（测试桩）
#   INIT_GLOBAL_LAUNCHCTL    默认 launchctl（测试桩）
#
# 退出码：0 成功；1 失败；2 用法错误。
set -uo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ORCA_CMD="${ORCA_CMD:-orca}"
BIN_DIR="${ORCA_BIN_DIR:-$HOME/.orca/bin}"
WT_DIR="${ORCA_TICKET_WATCH_DIR:-$HOME/.orca/ticket-watch}"
PORTFOLIO_DIR="${ORCA_PORTFOLIO_DIR:-$HOME/.orca/portfolio}"
LAUNCH_DIR="${ORCA_LAUNCH_AGENTS_DIR:-$HOME/Library/LaunchAgents}"
ZOMBIE_LABEL="${ORCA_ZOMBIE_LABEL:-local.orca.zombie-reap}"
MODEL_CONFIG="${MODEL_CONFIG:-$REPO_ROOT/scripts/model-config.env}"
PGREP="${INIT_GLOBAL_PGREP:-pgrep}"
LAUNCHCTL="${INIT_GLOBAL_LAUNCHCTL:-launchctl}"

DRY_RUN=0
SYNC=0
NO_START=0
SHADOW_SLUG=""
SHADOW_MODEL_OVERRIDE=""

die() { printf '\033[31m✗ %s\033[0m\n' "$*" >&2; exit 1; }
ok() { printf '\033[32m✓\033[0m %s\n' "$*"; }
note() { printf '\033[36m·\033[0m %s\n' "$*"; }
say() { printf '\n\033[1m%s\033[0m\n' "$*"; }

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRY_RUN=1 ;;
    --sync) SYNC=1 ;;
    --no-start) NO_START=1 ;;
    --shadow)
      [ $# -ge 2 ] && [ -n "${2:-}" ] || { echo "--shadow 需要 <slug>" >&2; exit 2; }
      SHADOW_SLUG="$2"; shift ;;
    -h|--help) awk 'NR>1 && /^#/ { sub(/^# ?/, ""); print; next } NR>1 { exit }' "$0"; exit 0 ;;
    *) echo "未知参数：$1" >&2; exit 2 ;;
  esac
  shift
done

[ -f "$MODEL_CONFIG" ] || die "找不到模型单一源：$MODEL_CONFIG"
# shellcheck disable=SC1090
. "$MODEL_CONFIG" || die "model-config.env 无法 source：$MODEL_CONFIG"
CHIEF_PLAN_MODEL="${CHIEF_PLAN_MODEL:-${WORKER_MODEL:-}}"
WATCHER_GUARD_MODEL="${WATCHER_GUARD_MODEL:-${WORKER_MODEL:-}}"
[ -n "$CHIEF_PLAN_MODEL" ] && [ -n "$WATCHER_GUARD_MODEL" ] || die "model-config.env 缺少 CHIEF_PLAN_MODEL / WATCHER_GUARD_MODEL / WORKER_MODEL"

command -v "$ORCA_CMD" >/dev/null 2>&1 || die "找不到 orca 命令：$ORCA_CMD"

# ---- 前置：chief-butler 必须存在 -------------------------------------------
say '1/6 检查 chief-butler 与全局目录'
if ! "$ORCA_CMD" bot list --json 2>/dev/null | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(1)
name = sys.argv[1]
bots = (d.get("result") or {}).get("bots") or []
sys.exit(0 if any(isinstance(b, dict) and b.get("name") == name for b in bots) else 1)
' chief-butler; then
  die "orca bot list 里没有 chief-butler：先创建它（orca bot create 或 ./scripts/bootstrap.sh）"
fi
ok 'chief-butler 已存在'

if [ "$DRY_RUN" -eq 1 ]; then
  note "（dry-run）会确保目录：$PORTFOLIO_DIR $WT_DIR"
else
  mkdir -p "$PORTFOLIO_DIR" "$WT_DIR" || die "无法创建目录：$PORTFOLIO_DIR / $WT_DIR"
  ok "目录就绪：${PORTFOLIO_DIR}、$WT_DIR"
fi

# ---- automation 工具函数 ---------------------------------------------------
list_names() {
  "$ORCA_CMD" automations list --json 2>/dev/null | python3 -c '
import json, sys
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for a in d.get("result", {}).get("automations", []):
    print(a.get("name", ""))
'
}

automation_id() {
  "$ORCA_CMD" automations list --json 2>/dev/null | python3 -c '
import json, sys
name = sys.argv[1]
try:
    d = json.load(sys.stdin)
except Exception:
    sys.exit(0)
for a in d.get("result", {}).get("automations", []):
    if a.get("name") == name:
        print(a.get("id", ""))
        break
' "$1"
}

EXISTING_NAMES="$(list_names)"
has_automation() { printf '%s\n' "$EXISTING_NAMES" | grep -Fxq "$1"; }

# create_global <name> <runs_in: new|chat> <model|-> <trigger> <precheck|-> <precheck_timeout|-> <prompt>
create_global() {
  local name="$1" runs_in="$2" model="$3" trigger="$4" precheck="$5" timeout="$6" prompt="$7"
  if has_automation "$name"; then
    if [ "$SYNC" -eq 0 ]; then
      note "已存在，跳过：${name}（--sync 可刷新）"
      return 0
    fi
    if [ "$DRY_RUN" -eq 1 ]; then
      note "（dry-run）会更新：${name}（${runs_in}${model:+ · $model}）"
      return 0
    fi
    local aid args=(automations edit)
    aid="$(automation_id "$name")"
    [ -n "$aid" ] || die "找不到已有 automation 的 UUID：$name"
    args+=("$aid" --prompt "$prompt")
    [ "$model" != "-" ] && args+=(--model "$model")
    [ "$precheck" != "-" ] && args+=(--precheck "$precheck")
    [ "$timeout" != "-" ] && args+=(--precheck-timeout "$timeout")
    if ! "$ORCA_CMD" "${args[@]}" >/dev/null 2>&1; then
      die "更新 automation 失败：$name"
    fi
    ok "已更新：${name}"
    return 0
  fi
  if [ "$DRY_RUN" -eq 1 ]; then
    note "（dry-run）会创建：${name}（runsIn=${runs_in}${model:+ · $model} · ${trigger}）"
    [ "$precheck" != "-" ] && note "  precheck: $precheck"
    return 0
  fi
  local args=(automations create --bot chief-butler --agent opencode2 --enabled
    --name "$name" --trigger "$trigger" --runs-in "$runs_in" --results-to chat --prompt "$prompt")
  [ "$model" != "-" ] && args+=(--model "$model")
  [ "$precheck" != "-" ] && args+=(--precheck "$precheck")
  [ "$timeout" != "-" ] && args+=(--precheck-timeout "$timeout")
  if ! "$ORCA_CMD" "${args[@]}" >/dev/null 2>&1; then
    die "创建 automation 失败：$name"
  fi
  ok "已创建：${name}（runsIn=${runs_in}${model:+ · $model}）"
}

# ---- 2. chief 3 条 ---------------------------------------------------------
say '2/6 chief 的 automation（计划摘要 / 停滞观察 / 停滞告警）'

CHIEF_PLAN_PROMPT='按 SOUL 启动自检，跑一轮 SCAN → RANK → PLAN → DIGEST；写完 ~/.orca/portfolio/plan.md 和摘要就停。'

STALL_OBSERVE_PROMPT='停滞观察（只读）：只记录不热修。只读检查：1) tail -n 20 ~/.orca/ticket-watch/stall.log 与 ~/.orca/ticket-watch/*/stall-alerts.tsv；2) tail -n 15 ~/.orca/ticket-watch/*.log（各项目 watcher 日志，有无长 defer / gate-skip / 异常）；3) 当前各已登记项目的票 Status 与活跃 worker（orca orchestration worker-list --json 里 liveness != exited）。只在发现新异常（STALL 未恢复、长 defer > 10 分钟、锁持有 > 15 分钟、票状态停滞）时用中文简要说 1-3 行：票号、卡点、持续时长、证据；一切正常就回一行「无异常」。不要改票、不要抢锁、不要开 item、不要发消息给其它 bot。'

STALL_ALERT_PROMPT='停滞告警（只读）：只做以下读取，不执行其它命令：1) tail -n 30 ~/.orca/ticket-watch/stall.log；2) cat ~/.orca/ticket-watch/stall-alerts.tsv。若 stall-alerts.tsv 有记录（未恢复的 STALL key），用中文 1-3 行报出每条：票号 / 卡点（status + reason）/ 持续时长（stall.log 的 idle）/ 证据（stall.log 原文行）；不要展开。若 stall-alerts.tsv 为空或全部已恢复，只回一行「已恢复」。禁止：改票、改文件、抢锁、开 item、发消息给其它 bot、起 worker、运行其它命令。'

create_global '项目统筹 · 每日计划与摘要' new "$CHIEF_PLAN_MODEL" '0 9,17 * * *' \
  "$BIN_DIR/chief-precheck.sh" 90 "$CHIEF_PLAN_PROMPT"
create_global 'chief 停滞观察 · 每2小时' chat - '0 9-23/2 * * *' - - "$STALL_OBSERVE_PROMPT"
create_global '停滞告警 · chief' chat - '0 4 * * *' - - "$STALL_ALERT_PROMPT"

# ---- 3. watcher 守护 -------------------------------------------------------
say '3/6 watcher 守护 automation'

# precheck：任一 ticket-watch（按 ~/.orca/ticket-watch/*.conf，排除 stall.conf 与 autostart=0）或 stall-watch 缺失 → exit 0 唤醒；
# 全部在跑 → exit 1 跳过本轮。动态遍历 conf，新登记的项目不用改 automation。
GUARD_PRECHECK='/bin/bash -c '\''missing=0; for conf in "$HOME"/.orca/ticket-watch/*.conf; do [ -e "$conf" ] || continue; case "$conf" in */stall.conf) continue;; esac; grep -qE "^autostart=0$" "$conf" 2>/dev/null && continue; /usr/bin/pgrep -f "[t]icket-watch\\.sh --config $conf" >/dev/null || missing=1; done; /usr/bin/pgrep -f "[s]tall-watch\\.sh" >/dev/null || missing=1; [ "$missing" -eq 1 ] && exit 0; exit 1'\'''

WATCHER_GUARD_PROMPT='watcher 守护（自动化补起）：本 run 只在 precheck 发现某个 ticket-watch 或 stall-watch 缺失时被唤醒。只执行下面补齐命令，只补缺失进程，已在跑的一律不动（不 kill、不重启），不改票/锁/其它文件/不发消息：

for conf in "$HOME"/.orca/ticket-watch/*.conf; do
  [ -e "$conf" ] || continue
  case "$conf" in */stall.conf) continue;; esac
  grep -qE "^autostart=0$" "$conf" 2>/dev/null && continue
  pgrep -f "[t]icket-watch\\.sh --config $conf" >/dev/null || env -u ORCA_AGENT_SESSION_ID -u ORCA_SESSION_ID -u OPENCODE_SESSION_ID -u OPENCODE_CONFIG_CONTENT nohup "$HOME/.orca/bin/ticket-watch.sh" --config "$conf" >> "$HOME/.orca/ticket-watch/gate.log" 2>&1 &
done
pgrep -f "[s]tall-watch\\.sh" >/dev/null || env -u ORCA_AGENT_SESSION_ID -u ORCA_SESSION_ID -u OPENCODE_SESSION_ID -u OPENCODE_CONFIG_CONTENT STALL_NOTIFY_CMD="$HOME/.orca/bin/stall-notify.sh" nohup "$HOME/.orca/bin/stall-watch.sh" >> "$HOME/.orca/ticket-watch/stall.out" 2>&1 &
sleep 1
ps -eo pid,lstart,command | grep -E '\''ticket-watch\\.sh|stall-watch\\.sh'\'' | grep -v grep

只回一行结果：补起了哪些进程（名称+PID），或失败原因；正常则列出当前各 watcher 与 stall-watch 的 PID。不要做其它动作。'

create_global 'watcher 守护 · ticket-watch/stall-watch 自动补起' new "$WATCHER_GUARD_MODEL" '*/3 * * *' \
  "$GUARD_PRECHECK" 60 "$WATCHER_GUARD_PROMPT"

# 可选：S3 shadow（默认不进；需要项目侧配合 gate-a-shadow / shadow-watch）
if [ -n "$SHADOW_SLUG" ]; then
  shadow_model="${SHADOW_MODEL_OVERRIDE:-${SHADOW_MODEL:-$WATCHER_GUARD_MODEL}}"
  shadow_name="S3 shadow 检查 · ${SHADOW_SLUG}"
  shadow_prompt="project: ${SHADOW_SLUG}
本会话只在 S3 shadow 检查失败时被唤醒（precheck exit 0）。读 ~/.orca/runtime/${SHADOW_SLUG}/shadow.jsonl 的最后一行，把 failed 里的 title 与 detail 用 Slack DM 发给 owner，然后停止；不要改配置、不要改票、不要重跑门禁。"
  create_global "$shadow_name" new "$shadow_model" '7 * * * *' \
    "$BIN_DIR/shadow-watch.sh $SHADOW_SLUG" 60 "$shadow_prompt"
fi

# ---- 4. stall.conf ---------------------------------------------------------
say '4/6 停滞告警配置（~/.orca/ticket-watch/stall.conf）'
STALL_CONF="$WT_DIR/stall.conf"
if [ "$DRY_RUN" -eq 1 ]; then
  note "（dry-run）会把「停滞告警 · chief」的 UUID 写入 ${STALL_CONF}（保留已有 min_interval 与阈值/冷却键）"
else
  alert_id="$(automation_id '停滞告警 · chief')"
  [ -n "$alert_id" ] || die "拿不到「停滞告警 · chief」的 UUID（automation 是否创建成功？看 orca automations list）"
  min_interval=""
  if [ -f "$STALL_CONF" ]; then
    min_interval="$(sed -n 's/^[[:space:]]*min_interval[[:space:]]*=[[:space:]]*//p' "$STALL_CONF" | head -1)"
  fi
  [ -n "$min_interval" ] || min_interval=60
  tmp="$STALL_CONF.tmp.$$"
  if [ -f "$STALL_CONF" ]; then
    awk -v aid="$alert_id" -v mi="$min_interval" '
      BEGIN { seen_a = 0; seen_m = 0 }
      /^[[:space:]]*automation[[:space:]]*=/ { if (!seen_a) print "automation=" aid; seen_a = 1; next }
      /^[[:space:]]*min_interval[[:space:]]*=/ { if (!seen_m) print "min_interval=" mi; seen_m = 1; next }
      { print }
      END {
        if (!seen_a) print "automation=" aid
        if (!seen_m) print "min_interval=" mi
      }
    ' "$STALL_CONF" > "$tmp" || die "写临时文件失败：$tmp"
  else
    {
      printf '# 停滞告警通知：stall-watch → STALL_NOTIFY_CMD → stall-notify.sh → 本 automation\n'
      printf 'automation=%s\n' "$alert_id"
      printf '# 同一时间窗口内多次 STALL 只触发一次 automation（秒）\n'
      printf 'min_interval=%s\n' "$min_interval"
      printf '# 分状态阈值与冷却窗口由 stall-watch.sh 读取（秒；取消注释可覆盖默认）\n'
      printf '# progress_seconds=600\n# review_seconds=600\n# qa_seconds=900\n# dev_seconds=600\n# merge_seconds=900\n# renotify_seconds=900\n'
    } > "$tmp" || die "写临时文件失败：$tmp"
  fi
  if [ -f "$STALL_CONF" ] && cmp -s "$tmp" "$STALL_CONF"; then
    rm -f "$tmp"
    note "已一致，跳过：$STALL_CONF"
  else
    mv "$tmp" "$STALL_CONF" || die "写 $STALL_CONF 失败"
    ok "已写 ${STALL_CONF}（automation=${alert_id}）"
  fi
fi

# ---- 5. zombie-reap launchd plist -----------------------------------------
say '5/6 zombie-reap launchd plist'
PLIST="$LAUNCH_DIR/$ZOMBIE_LABEL.plist"
REAP_BIN="$BIN_DIR/zombie-reap.sh"
REAP_LOG="${ORCA_RUNTIME_DIR:-$HOME/.orca/runtime}/zombie-reap.launchd.log"

plist_content() {
  cat <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>$ZOMBIE_LABEL</string>
  <key>ProgramArguments</key>
  <array>
    <string>/bin/bash</string>
    <string>$REAP_BIN</string>
  </array>
  <key>StartInterval</key><integer>600</integer>
  <key>RunAtLoad</key><true/>
  <key>ProcessType</key><string>Background</string>
  <key>StandardOutPath</key><string>$REAP_LOG</string>
  <key>StandardErrorPath</key><string>$REAP_LOG</string>
</dict>
</plist>
EOF
}

if [ "$DRY_RUN" -eq 1 ]; then
  note "（dry-run）会写 ${PLIST}（StartInterval=600，执行 ${REAP_BIN}）"
elif [ ! -f "$REAP_BIN" ]; then
  note "跳过 plist：$REAP_BIN 还不存在（先跑 ./scripts/sync-runtime.sh，再重跑本脚本）"
else
  mkdir -p "$LAUNCH_DIR" "${ORCA_RUNTIME_DIR:-$HOME/.orca/runtime}" || die "无法创建 launchd/runtime 目录"
  tmp="$PLIST.tmp.$$"
  plist_content >"$tmp" || die "写临时 plist 失败：$tmp"
  if [ -f "$PLIST" ] && cmp -s "$tmp" "$PLIST"; then
    rm -f "$tmp"
    note "已一致，跳过：$PLIST"
  else
    mv "$tmp" "$PLIST" || die "写 $PLIST 失败"
    ok "已写 $PLIST"
  fi
  if [ "$NO_START" -eq 1 ]; then
    note "--no-start：不加载 launchd"
  elif command -v "$LAUNCHCTL" >/dev/null 2>&1; then
    if "$LAUNCHCTL" list 2>/dev/null | grep -q "$ZOMBIE_LABEL"; then
      note "launchd 已加载：$ZOMBIE_LABEL"
    else
      if "$LAUNCHCTL" load -w "$PLIST" >/dev/null 2>&1; then
        ok "已加载 launchd：$ZOMBIE_LABEL"
      else
        note "launchctl load 失败（可手动执行：launchctl load -w ${PLIST}）"
      fi
    fi
  else
    note "找不到 ${LAUNCHCTL}：跳过加载 plist"
  fi
fi

# ---- 6. stall-watch 常驻 ---------------------------------------------------
say '6/6 stall-watch 常驻'
if [ "$DRY_RUN" -eq 1 ]; then
  note "（dry-run）会拉起 stall-watch（若未在跑）：STALL_NOTIFY_CMD=$BIN_DIR/stall-notify.sh $BIN_DIR/stall-watch.sh"
elif [ "$NO_START" -eq 1 ]; then
  note "--no-start：不拉起 stall-watch（watcher 守护 automation 会在 3 分钟内补起）"
elif [ ! -f "$BIN_DIR/stall-watch.sh" ]; then
  note "跳过：$BIN_DIR/stall-watch.sh 不存在（先跑 ./scripts/sync-runtime.sh）"
elif command -v "$PGREP" >/dev/null 2>&1 && "$PGREP" -f '[s]tall-watch\.sh' >/dev/null 2>&1; then
  note "stall-watch 已在运行"
else
  mkdir -p "$WT_DIR"
  env -u ORCA_AGENT_SESSION_ID -u ORCA_SESSION_ID -u OPENCODE_SESSION_ID -u OPENCODE_CONFIG_CONTENT \
    STALL_NOTIFY_CMD="$BIN_DIR/stall-notify.sh" \
    nohup bash "$BIN_DIR/stall-watch.sh" >>"$WT_DIR/stall.out" 2>&1 &
  sw_pid=$!
  sleep 1
  if kill -0 "$sw_pid" 2>/dev/null; then
    ok "已拉起 stall-watch（PID ${sw_pid}）"
  else
    note "stall-watch 启动后立即退出（看 $WT_DIR/stall.out）；watcher 守护 automation 之后会再补"
  fi
fi

printf '\n\033[1m完成。\033[0m 查看：orca automations list；配置：%s；plist：%s\n' "$STALL_CONF" "$PLIST"
exit 0
