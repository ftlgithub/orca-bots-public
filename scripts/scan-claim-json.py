#!/usr/bin/env python3
"""JSON / snapshot helpers for scan-claim.sh (item 85 Step1).

Subcommands (argv/stdout/stderr/exit match the former inline heredocs byte-for-byte):
  snapshot_value, node_state, log_disabled_once, log_event, write_round_snapshot, bump_heartbeat
"""
import sys


def cmd_snapshot_value():
    import json
    import sys

    path, key = sys.argv[1], sys.argv[2]
    try:
        with open(path, encoding="utf-8") as handle:
            data = json.load(handle)
    except Exception:
        sys.exit(65)
    value = data.get(key) if isinstance(data, dict) else None
    if isinstance(value, bool) or not isinstance(value, (int, str)):
        sys.exit(65)
    print(value)

def cmd_node_state():
    import json
    import sys

    path, bot = sys.argv[1], sys.argv[2]
    try:
        with open(path, encoding="utf-8") as handle:
            doc = json.load(handle)
    except Exception as exc:
        print("读取器输出不是合法 JSON：" + str(exc), file=sys.stderr)
        sys.exit(1)
    if not isinstance(doc, dict):
        print("读取器输出不是对象", file=sys.stderr)
        sys.exit(1)
    source = doc.get("source")
    if source == "hardcoded":
        # 未配置项目没有 mode：保持今天的自动行为，manual 只来自 effective。
        print("enabled")
        sys.exit(0)
    if source != "effective":
        print("读取器来源不合法：" + repr(source), file=sys.stderr)
        sys.exit(1)
    node = doc.get("node")
    if not isinstance(node, dict):
        print("effective 图里没有节点 " + bot, file=sys.stderr)
        sys.exit(1)
    if node.get("enabled") is not True:
        print("disabled")
        sys.exit(0)
    print("manual" if node.get("mode") == "manual" else "enabled")

def cmd_log_disabled_once():
    import json
    import sys

    resolve_path, log_path, bot, ts = sys.argv[1:5]
    try:
        with open(resolve_path, encoding="utf-8") as handle:
            doc = json.load(handle)
    except Exception as exc:
        print("禁用日志跳过：读取器输出无法解析：" + str(exc), file=sys.stderr)
        sys.exit(1)

    source_hash = doc.get("source_hash")
    if not isinstance(source_hash, str) or not source_hash:
        print("禁用日志跳过：source_hash 缺失", file=sys.stderr)
        sys.exit(1)

    last = None
    try:
        with open(log_path, encoding="utf-8") as handle:
            for line in handle:
                line = line.strip()
                if not line:
                    continue
                try:
                    row = json.loads(line)
                except Exception:
                    continue
                # 05/06 会往同一文件写 claim / 告警 / 读失败行；只拿禁用行做基线，
                # 否则同 hash 的先一条 claim 会遮住这一版图的第一条禁用记录。
                if (isinstance(row, dict) and row.get("node") == bot
                        and row.get("action") == "disabled"):
                    last = row.get("source_hash")
    except FileNotFoundError:
        pass
    except Exception as exc:
        print("禁用日志跳过：读取 " + log_path + " 失败：" + str(exc), file=sys.stderr)
        sys.exit(1)

    if last == source_hash:
        sys.exit(3)

    row = {
        "ts": ts,
        "bot": bot,
        "node": bot,
        "source": doc.get("source"),
        "source_hash": source_hash,
        "ref": doc.get("ref"),
        "ref_commit": doc.get("ref_commit"),
        "action": "disabled",
        "result": "skipped",
    }
    try:
        with open(log_path, "a", encoding="utf-8") as handle:
            handle.write(json.dumps(row, ensure_ascii=False) + "\n")
    except Exception as exc:
        print("禁用日志写入失败：" + str(exc), file=sys.stderr)
        sys.exit(1)

def cmd_log_event():
    import json
    import sys

    resolve_path, log_path, bot, ts, action, result, detail = sys.argv[1:8]
    doc = {}
    if resolve_path:
        try:
            with open(resolve_path, encoding="utf-8") as handle:
                loaded = json.load(handle)
            if isinstance(loaded, dict):
                doc = loaded
        except Exception:
            doc = {}

    row = {
        "ts": ts,
        "bot": bot,
        "node": bot,
        "source": doc.get("source"),
        "source_hash": doc.get("source_hash"),
        "ref": doc.get("ref"),
        "ref_commit": doc.get("ref_commit"),
        "action": action,
        "result": result,
    }
    if detail:
        row["detail"] = detail
    try:
        with open(log_path, "a", encoding="utf-8") as handle:
            handle.write(json.dumps(row, ensure_ascii=False) + "\n")
    except Exception as exc:
        print("决策日志写入失败：" + str(exc), file=sys.stderr)
        sys.exit(1)

def load_hardcoded_from_predicates():
    import json
    import os
    import subprocess
    path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "predicates.sh")
    if not os.path.isfile(path):
        print("缺少同目录 predicates.sh：" + path, file=sys.stderr)
        sys.exit(1)
    try:
        out = subprocess.check_output(
            ["bash", "--noprofile", "--norc", "-c", '. "$1"; predicate_hardcoded_json', "_", path],
            text=True,
        )
        data = json.loads(out)
    except Exception as exc:
        print("读取共享 predicates.sh 失败：" + str(exc), file=sys.stderr)
        sys.exit(1)
    if not isinstance(data, dict):
        print("共享 predicates.sh 的 hardcoded 表不是对象", file=sys.stderr)
        sys.exit(1)
    return data


def cmd_write_round_snapshot():
    import json
    import sys

    path, bot, claimed = sys.argv[1], sys.argv[2], sys.argv[3]
    try:
        claimed = int(claimed)
    except ValueError:
        print("轮次起始时间不是整数：" + claimed, file=sys.stderr)
        sys.exit(1)

    try:
        with open(path, encoding="utf-8") as handle:
            doc = json.load(handle)
    except Exception as exc:
        print("读取器输出不是合法 JSON：" + str(exc), file=sys.stderr)
        sys.exit(1)
    if not isinstance(doc, dict):
        print("读取器输出不是对象", file=sys.stderr)
        sys.exit(1)

    # 共享 predicate 单一源（predicates.sh），与 ticket.sh 的 hardcoded_* 同口径。
    HARDCODED = load_hardcoded_from_predicates()

    source = doc.get("source")
    if source == "hardcoded":
        entry = HARDCODED.get(bot)
        if entry is None:
            print("未配置项目没有节点 " + bot + " 的硬编码图", file=sys.stderr)
            sys.exit(1)
        scan, write, working = entry["scan"], entry["write"], entry.get("working")
    elif source == "effective":
        node = doc.get("node")
        if not isinstance(node, dict):
            print("effective 图里没有节点 " + bot, file=sys.stderr)
            sys.exit(1)
        scan, write = node.get("scan"), node.get("write")
        # effective.sh 的 node 摘要不带 working，完整节点表里有；两处都认。
        working = None
        nodes = doc.get("nodes")
        if isinstance(nodes, dict) and isinstance(nodes.get(bot), dict):
            working = nodes[bot].get("working")
        if working is None and isinstance(node.get("working"), str):
            working = node["working"]
    else:
        print("读取器来源不合法：" + repr(source), file=sys.stderr)
        sys.exit(1)

    if not isinstance(scan, list) or not all(isinstance(item, str) for item in scan):
        print("节点 " + bot + " 的 scan 不是字符串数组", file=sys.stderr)
        sys.exit(1)
    if not isinstance(write, dict) or not all(
        isinstance(key, str) and isinstance(value, str) for key, value in write.items()
    ):
        print("节点 " + bot + " 的 write 不是端口到状态的映射", file=sys.stderr)
        sys.exit(1)

    def clean(value):
        return value if isinstance(value, str) and value != "" else None

    snapshot = {
        "source": source,
        "source_hash": clean(doc.get("source_hash")),
        "ref": clean(doc.get("ref")),
        "ref_commit": clean(doc.get("ref_commit")),
        "read_at": clean(doc.get("read_at")),
        "claimed_at": claimed,
        "heartbeat": claimed,
        "scan": scan,
        "write": write,
    }
    if isinstance(working, str) and working:
        snapshot["working"] = working
    json.dump(snapshot, sys.stdout, ensure_ascii=False)
    sys.stdout.write("\n")

def cmd_bump_heartbeat():
    import json, sys
    path, beat, out = sys.argv[1], int(sys.argv[2]), sys.argv[3]
    try: data = json.load(open(path, encoding="utf-8"))
    except Exception as exc: print("快照无法解析：" + str(exc), file=sys.stderr); sys.exit(1)
    if not isinstance(data, dict): print("快照不是对象", file=sys.stderr); sys.exit(1)
    data["heartbeat"] = beat
    try:
        with open(out, "w", encoding="utf-8") as handle: json.dump(data, handle, ensure_ascii=False); handle.write("\n")
    except Exception as exc: print("写心跳失败：" + str(exc), file=sys.stderr); sys.exit(1)


HANDLERS = {
    "snapshot_value": cmd_snapshot_value,
    "node_state": cmd_node_state,
    "log_disabled_once": cmd_log_disabled_once,
    "log_event": cmd_log_event,
    "write_round_snapshot": cmd_write_round_snapshot,
    "bump_heartbeat": cmd_bump_heartbeat,
}


def main():
    if len(sys.argv) < 2:
        print("用法：scan-claim-json.py <" + "|".join(HANDLERS) + "> ...", file=sys.stderr)
        sys.exit(2)
    sub = sys.argv[1]
    handler = HANDLERS.get(sub)
    if handler is None:
        print("未知子命令：" + sub, file=sys.stderr)
        sys.exit(2)
    sys.argv = [sys.argv[0]] + sys.argv[2:]
    handler()


if __name__ == "__main__":
    main()
