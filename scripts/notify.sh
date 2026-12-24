#!/usr/bin/env bash
# 通知标记（notify-pending）：manual 节点与「读失败」共用的通知路径。
#
# manual 节点不 claim、不写票；precheck 在提醒到期时写一个 pending 标记并放行一轮
# 通知专用 run。读失败（effective 读不到）同样写 pending（kind=failure）。通知 run
# 的第一步读这里的标记，发 Slack DM、清标记、停止，不进 SCAN。
#
# 用法：
#   notify.sh pending --project <dir> --node <id> --kind <manual|failure> \
#                     [--ticket <id>] [--status <s>] [--mr <url>] \
#                     [--payload <json 或文本>] [--reason <文本>]
#   notify.sh list    --project <dir> [--node <id>]
#   notify.sh gate    --project <dir> --node <id> [--mode notify|scan]
#   notify.sh clear   --project <dir> --node <id> [--kind <manual|failure>]
#   notify.sh drop    --project <dir> --node <id> [--kind <manual|failure>]
#
# pending  到期 → 原子写标记（tmp + mv）并 exit 0；未到期 → exit 1。
#          已经有一条标记时 exit 0（让 run 去消费），不覆盖。
# list     每行一个 JSON 标记；failure 排在 manual 前（failure 优先）。
#          有标记 exit 0，没有 exit 1。
# gate     只读通知闸门（不 clear/drop/不写任何文件）：有 pending 标记时
#          --mode notify → 放行通知 run（exit 0，输出 GATE-PENDING）；--mode scan → 挡 SCAN（exit 1，
#          输出 GATE-BLOCK）。无 pending 时 --mode scan → exit 0（GATE-PASS，正常放行）；
#          --mode notify → exit 1（GATE-NONE）。scan-claim.sh claim 入口内置同一闸门。
# clear    run 发完 DM 后调用：删标记，并按 (project,node,ticket,status) 记一次
#          已通知时间。幂等，永远 exit 0。
# drop     不记已通知、只删标记：读恢复 / 票已离开该状态时清掉过期的 failure /
#          manual 标记（不做成「已通知」）。幂等，永远 exit 0。
#
# 状态路径（与 effective.jsonl 同目录，见 runbook）：
#   $NOTIFY_STATE_DIR/notify.json                去重状态；缺省 $EFFECTIVE_STATE_DIR
#                                                或 ~/.orca/runtime/<项目目录名>
#   $NOTIFY_STATE_DIR/pending/<node>.<kind>.json  标记本体；按 project + node + kind
#                                                分文件，两个 Bot 同 tick 互不覆盖
#
# 去重（notify.json 里按 key = project|node|ticket|status 记 first / last / count）：
#   manual   首次立即；之后距上次通知满 24 小时才再提醒（24 小时一次 → 每天最多一次）
#   failure  按 project + node 去重（ticket / status 不参与），1 小时内最多一条
#
# 环境变量：
#   RUNTIME_NOW        覆盖当前时间（epoch 秒），仅测试用
#   NOTIFY_STATE_DIR   覆盖状态目录（优先于 EFFECTIVE_STATE_DIR）
#   EFFECTIVE_STATE_DIR 与 effective.sh 共用的每项目运行时目录
#
# 退出码：pending 0 到期或已有标记 / 1 未到期；list 0 有 / 1 无；gate 见上（notify 0 有/1 无；
#         scan 0 无/1 有）；clear、drop 幂等（没有标记也 exit 0）；用法或环境错误 2；锁超时 / 写盘失败 1。
set -euo pipefail

usage() {
  sed -n '2,/^set -euo pipefail$/p' "$0" | sed -e 's/^# \{0,1\}//' -e '/^set -euo pipefail$/d'
  exit 2
}

die_usage() {
  printf 'notify.sh: %s\n' "$1" >&2
  exit 2
}

[ $# -ge 1 ] || usage
CMD="$1"
shift

PROJECT=""
NODE=""
KIND=""
TICKET=""
STATUS=""
MR=""
PAYLOAD=""
REASON=""
MODE=""

while [ $# -gt 0 ]; do
  case "$1" in
    --project) [ $# -ge 2 ] || die_usage "--project 缺少参数"; PROJECT="$2"; shift 2 ;;
    --node) [ $# -ge 2 ] || die_usage "--node 缺少参数"; NODE="$2"; shift 2 ;;
    --kind) [ $# -ge 2 ] || die_usage "--kind 缺少参数"; KIND="$2"; shift 2 ;;
    --ticket) [ $# -ge 2 ] || die_usage "--ticket 缺少参数"; TICKET="$2"; shift 2 ;;
    --status) [ $# -ge 2 ] || die_usage "--status 缺少参数"; STATUS="$2"; shift 2 ;;
    --mr) [ $# -ge 2 ] || die_usage "--mr 缺少参数"; MR="$2"; shift 2 ;;
    --payload) [ $# -ge 2 ] || die_usage "--payload 缺少参数"; PAYLOAD="$2"; shift 2 ;;
    --reason) [ $# -ge 2 ] || die_usage "--reason 缺少参数"; REASON="$2"; shift 2 ;;
    --mode) [ $# -ge 2 ] || die_usage "--mode 缺少参数"; MODE="$2"; shift 2 ;;
    -h | --help) usage ;;
    *) die_usage "未知参数：$1" ;;
  esac
done

case "$CMD" in
  pending)
    [ -n "$PROJECT" ] && [ -n "$NODE" ] && [ -n "$KIND" ] ||
      die_usage "pending 需要 --project、--node、--kind"
    ;;
  list)
    [ -n "$PROJECT" ] || die_usage "list 需要 --project"
    ;;
  gate)
    [ -n "$PROJECT" ] && [ -n "$NODE" ] || die_usage "gate 需要 --project、--node"
    ;;
  clear | drop)
    [ -n "$PROJECT" ] && [ -n "$NODE" ] || die_usage "$CMD 需要 --project、--node"
    ;;
  *) die_usage "未知子命令：${CMD}（只支持 pending / list / gate / clear / drop）" ;;
esac

case "${MODE:-}" in
  '' | notify | scan) ;;
  *) die_usage "--mode 只能是 notify 或 scan：$MODE" ;;
esac
if [ "$CMD" != "gate" ] && [ -n "$MODE" ]; then
  die_usage "--mode 只用于 gate"
fi

case "$KIND" in
  '' | manual | failure) ;;
  *) die_usage "--kind 只能是 manual 或 failure：$KIND" ;;
esac

[ -d "$PROJECT" ] || die_usage "项目目录不存在：$PROJECT"
PROJECT="$(cd "$PROJECT" 2>/dev/null && pwd -P)" || die_usage "无法解析项目绝对路径：$PROJECT"

SLUG="$(basename "$(git -C "$PROJECT" rev-parse --show-toplevel 2>/dev/null || printf '%s' "$PROJECT")")"
STATE_DIR="${NOTIFY_STATE_DIR:-${EFFECTIVE_STATE_DIR:-$HOME/.orca/runtime/$SLUG}}"
NOW="${RUNTIME_NOW:-$(date +%s)}"
case "$NOW" in
  '' | *[!0-9]*) die_usage "RUNTIME_NOW 必须是整数 epoch 秒：$NOW" ;;
esac

# 标志位只当路径片段用；非法字符会让标记写到别处，直接拒绝。
check_name() {
  case "$1" in
    '' | *[!a-z0-9_-]*) die_usage "$2 只允许小写字母、数字、下划线和短横线：$1" ;;
  esac
}

if [ -n "$NODE" ]; then check_name "$NODE" "--node"; fi

mkdir -p "$STATE_DIR" || die_usage "无法创建状态目录：$STATE_DIR"

# 一个 python 入口做 JSON 读改写；bash 只负责参数与路径。
exec python3 - "$CMD" "$STATE_DIR" "$PROJECT" "$SLUG" "$NODE" "$KIND" \
  "$TICKET" "$STATUS" "$MR" "$PAYLOAD" "$REASON" "$NOW" "${MODE:-notify}" <<'PY'
import json
import os
import sys
import time

(cmd, state_dir, project, slug, node, kind, ticket, status,
 mr, payload_raw, reason, now_raw, mode) = sys.argv[1:14]
now = int(now_raw)
state_path = os.path.join(state_dir, "notify.json")
pending_dir = os.path.join(state_dir, "pending")
lock_path = os.path.join(state_dir, "notify.json.lock")
MANUAL_INTERVAL = 24 * 3600
FAILURE_INTERVAL = 3600


def load_state():
    try:
        with open(state_path, encoding="utf-8") as handle:
            data = json.load(handle)
    except FileNotFoundError:
        return {"version": 1, "entries": {}}
    except Exception as exc:
        print("notify.sh: notify.json 无法解析，按空状态处理：" + str(exc), file=sys.stderr)
        return {"version": 1, "entries": {}}
    if not isinstance(data, dict) or not isinstance(data.get("entries"), dict):
        return {"version": 1, "entries": {}}
    return data


class StateLock:
    """notify.json 的读改写串行化：mkdir 语义的独占文件 + 30 秒过期回收。"""

    def __enter__(self):
        deadline = time.time() + 10
        while True:
            try:
                fd = os.open(lock_path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o644)
                os.write(fd, str(now).encode())
                os.close(fd)
                return self
            except FileExistsError:
                try:
                    age = time.time() - os.path.getmtime(lock_path)
                except OSError:
                    continue
                if age > 30:
                    try:
                        os.unlink(lock_path)
                    except OSError:
                        pass
                    continue
                if time.time() > deadline:
                    raise SystemExit("notify.sh: 等 notify.json 锁超时")
                time.sleep(0.05)

    def __exit__(self, *exc):
        try:
            os.unlink(lock_path)
        except OSError:
            pass


def save_state(state):
    tmp = "%s.tmp.%d" % (state_path, os.getpid())
    with open(tmp, "w", encoding="utf-8") as handle:
        json.dump(state, handle, ensure_ascii=False, sort_keys=True)
        handle.write("\n")
    os.replace(tmp, state_path)


def marker_path(node_id, marker_kind):
    return os.path.join(pending_dir, "%s.%s.json" % (node_id, marker_kind))


def parse_payload(raw):
    if raw == "":
        return None
    try:
        return json.loads(raw)
    except Exception:
        return raw


def key_of(ticket_id, ticket_status):
    return "|".join([project, node, ticket_id, ticket_status])


def pending():
    ticket_id, ticket_status = ticket, status
    # failure 按 project + node 去重：哪张票触发都算同一条告警。
    if kind == "failure":
        ticket_id, ticket_status = "", ""
    interval = FAILURE_INTERVAL if kind == "failure" else MANUAL_INTERVAL
    marker = marker_path(node, kind)

    existing = None
    if os.path.exists(marker):
        try:
            with open(marker, encoding="utf-8") as handle:
                existing = json.load(handle)
        except Exception:
            existing = None

    if isinstance(existing, dict):
        same = (existing.get("ticket") == ticket_id
                and existing.get("status") == ticket_status)
        tag = "PENDING-EXISTS" if same else "PENDING-BLOCKED"
        print("%s kind=%s node=%s ticket=%s status=%s file=%s"
              % (tag, kind, node, existing.get("ticket") or "-",
                 existing.get("status") or "-", marker))
        return 0

    entry = load_state()["entries"].get(key_of(ticket_id, ticket_status))
    if isinstance(entry, dict) and now - int(entry.get("last", 0) or 0) < interval:
        remaining = interval - (now - int(entry.get("last", 0) or 0))
        print("NOT-DUE kind=%s node=%s ticket=%s status=%s remaining_seconds=%d"
              % (kind, node, ticket_id or "-", ticket_status or "-", remaining))
        return 1

    os.makedirs(pending_dir, exist_ok=True)
    body = {
        "project": project,
        "project_slug": slug,
        "node": node,
        "kind": kind,
        "ticket": ticket_id,
        "status": ticket_status,
        "mr": mr,
        "reason": reason,
        "payload": parse_payload(payload_raw),
        "created_at": now,
        "updated_at": now,
    }
    tmp = os.path.join(pending_dir, ".%s.%s.json.tmp.%d" % (node, kind, os.getpid()))
    with open(tmp, "w", encoding="utf-8") as handle:
        json.dump(body, handle, ensure_ascii=False, sort_keys=True)
        handle.write("\n")
    os.replace(tmp, marker)
    print("PENDING kind=%s node=%s ticket=%s status=%s file=%s"
          % (kind, node, ticket_id or "-", ticket_status or "-", marker))
    return 0


def pending_rows():
    rows = []
    names = []
    if os.path.isdir(pending_dir):
        names = sorted(name for name in os.listdir(pending_dir) if name.endswith(".json"))
    for name in names:
        if node and not name.startswith(node + "."):
            continue
        path = os.path.join(pending_dir, name)
        try:
            with open(path, encoding="utf-8") as handle:
                row = json.load(handle)
        except Exception:
            continue
        if not isinstance(row, dict):
            continue
        row["file"] = path
        rows.append(row)
    # failure 优先：同一轮同时有 failure 与 manual 时先报 failure。
    rows.sort(key=lambda row: (0 if row.get("kind") == "failure" else 1,
                               row.get("created_at") or 0,
                               row.get("node") or ""))
    return rows


def list_pending():
    rows = pending_rows()
    for row in rows:
        print(json.dumps(row, ensure_ascii=False, sort_keys=True))
    return 0 if rows else 1


def gate():
    # 只读检查：不 clear、不 drop、不写任何文件（通知 run 消费标记前必须保留）。
    rows = pending_rows()
    if mode == "scan":
        if rows:
            print("GATE-BLOCK node=%s pending=%d" % (node, len(rows)))
            return 1
        print("GATE-PASS node=%s" % node)
        return 0
    if rows:
        print("GATE-PENDING node=%s pending=%d" % (node, len(rows)))
        for row in rows:
            print("PENDING kind=%s node=%s ticket=%s status=%s file=%s" % (
                row.get("kind") or "?", row.get("node") or node,
                row.get("ticket") or "-", row.get("status") or "-", row.get("file") or "-"))
        return 0
    print("GATE-NONE node=%s" % node)
    return 1


def consume(record):
    """record=True 记一次已通知；record=False 只删（drop）。"""
    names = []
    if os.path.isdir(pending_dir):
        names = sorted(name for name in os.listdir(pending_dir) if name.endswith(".json"))
    targets = []
    for name in names:
        if not name.startswith(node + "."):
            continue
        marker = os.path.join(pending_dir, name)
        if kind and name != "%s.%s.json" % (node, kind):
            try:
                with open(marker, encoding="utf-8") as handle:
                    row = json.load(handle)
            except Exception:
                row = {}
            if not isinstance(row, dict) or row.get("kind") != kind:
                continue
        targets.append((name, marker))

    cleared = []
    if record and targets:
        with StateLock():
            state = load_state()
            entries = state["entries"]
            for name, marker in targets:
                try:
                    with open(marker, encoding="utf-8") as handle:
                        row = json.load(handle)
                except Exception:
                    row = {}
                if not isinstance(row, dict):
                    row = {}
                key = key_of(row.get("ticket") or "", row.get("status") or "")
                entry = entries.get(key)
                if isinstance(entry, dict):
                    entry["first"] = int(entry.get("first", now) or now)
                    entry["last"] = now
                    entry["count"] = int(entry.get("count", 0) or 0) + 1
                else:
                    entry = {"first": now, "last": now, "count": 1}
                entry["kind"] = row.get("kind") or kind or ""
                entries[key] = entry
            save_state(state)
    for name, marker in targets:
        try:
            os.unlink(marker)
        except OSError:
            continue
        cleared.append(name)
    print("CLEARED %d node=%s kind=%s %s"
          % (len(cleared), node, kind or "*", " ".join(cleared) if cleared else "-"))
    return 0


if cmd == "pending":
    sys.exit(pending())
if cmd == "list":
    sys.exit(list_pending())
if cmd == "gate":
    sys.exit(gate())
if cmd == "clear":
    sys.exit(consume(record=True))
if cmd == "drop":
    sys.exit(consume(record=False))
print("notify.sh: 未知子命令 " + cmd, file=sys.stderr)
sys.exit(2)
PY
