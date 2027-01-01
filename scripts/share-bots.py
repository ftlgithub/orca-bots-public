#!/usr/bin/env python3
"""Refresh existing Orca bot share links in place (URL stays the same).

Talks to the local Orca runtime (unix socket from orca-runtime.json) and uses
`bots.list` / `bots.share.status` / `bots.share.prepare` / `bots.share.publish`.
Per-bot share selections live in ~/.orca/bot-share.local.json:

    {
      "bots": {
        "chief-butler": {
          "selection": {"skills": ["bot-runtime-ops"], "schedules": ["<automationId>", ...]}
        }
      }
    }

If a bot has no config entry, Orca's default selection is used (all skills and
schedules, never memory). Important: `bots.share.prepare` must NOT be called
with localOnly for an existing share - localOnly generates a random packageId,
which `bots.share.publish` rejects with `bot_share_prepare_again`.

Usage:
    share-bots.py list
    share-bots.py check [BOT ...] [--all]
    share-bots.py refresh [BOT ...] [--all] [--dry-run]

Without bot names, check/refresh operate on the bots configured in
~/.orca/bot-share.local.json. `--all` includes every local bot.
"""
import argparse
import json
import os
import socket
import sys
import urllib.request
import uuid
from pathlib import Path

RUNTIME_JSON = Path.home() / "Library" / "Application Support" / "orca" / "orca-runtime.json"
CONFIG_PATH = Path.home() / ".orca" / "bot-share.local.json"
SHARE_BASE_URL = os.environ.get("ORCA_SHARE_BASE_URL", "https://share.orca.dev").rstrip("/")


def die(msg):
    print(f"error: {msg}", file=sys.stderr)
    sys.exit(1)


def load_runtime():
    try:
        meta = json.loads(RUNTIME_JSON.read_text())
    except Exception as e:
        die(f"cannot read {RUNTIME_JSON}: {e}")
    unix = [t["endpoint"] for t in meta.get("transports", []) if t.get("kind") == "unix"]
    if not unix:
        die("no unix transport in orca-runtime.json")
    return unix[0], meta["authToken"]


def rpc(method, params=None):
    endpoint, token = load_runtime()
    req = {"id": str(uuid.uuid4()), "authToken": token, "method": method}
    if params is not None:
        req["params"] = params
    try:
        s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        s.connect(endpoint)
        s.sendall((json.dumps(req) + "\n").encode())
        buf = b""
        while b"\n" not in buf:
            chunk = s.recv(65536)
            if not chunk:
                break
            buf += chunk
        s.close()
    except Exception as e:
        die(f"runtime rpc {method} failed: {e}")
    if not buf:
        die(f"runtime rpc {method}: empty response")
    resp = json.loads(buf.decode().split("\n")[0])
    if not resp.get("ok"):
        err = resp.get("error", {})
        die(f"{method}: {err.get('message') or err}")
    return resp.get("result")


def load_config():
    if not CONFIG_PATH.exists():
        return {"bots": {}}
    try:
        return json.loads(CONFIG_PATH.read_text())
    except Exception as e:
        die(f"cannot read {CONFIG_PATH}: {e}")


def bot_records():
    return rpc("bots.list").get("bots", [])


def find_bot(name_or_id, bots):
    key = name_or_id.lower()
    for b in bots:
        if b["id"] == name_or_id or b.get("name", "").lower() == key:
            return b
    return None


def share_name(bot_id):
    return "bot-" + bot_id.replace("-", "").lower()


def share_status():
    res = rpc("bots.share.status", {})
    if res.get("status") != "ok":
        die(f"bots.share.status: {res}")
    return res.get("value", [])


def find_share(share_list, bot_id):
    want = share_name(bot_id)
    matches = [s for s in share_list if s.get("name") == want]
    canonical = next((s for s in matches if s.get("canonical") and s.get("pinnedVersionId")), None)
    return canonical or (matches[0] if matches else None)


def prepare(bot_id, selection):
    params = {"botId": bot_id}
    params.update(selection or {})
    res = rpc("bots.share.prepare", params)
    return res["candidate"]


def candidate_summary(cand):
    bot = cand.get("bot", {})
    files = [(f["path"], f["size"]) for f in cand.get("files", [])]
    schedules = [(s.get("name"), s.get("rrule")) for s in bot.get("schedules", [])]
    skills = [s.get("name") for s in bot.get("skills", [])]
    refs = [f.get("topic") for f in bot.get("memory", [])]
    return files, schedules, skills, refs


def public_digest(share_id):
    url = f"{SHARE_BASE_URL}/v1/bot-shares/{share_id}"
    try:
        with urllib.request.urlopen(url, timeout=15) as r:
            data = json.load(r)
        return data["share"]["version"].get("packageDigest")
    except Exception as e:
        die(f"cannot fetch public share {share_id}: {e}")


def resolve_targets(args, bots, cfg):
    names = list(args.bots or [])
    if args.all:
        return [b.get("name") or b["id"] for b in bots]
    if not names:
        names = list(cfg.get("bots", {}).keys())
    if not names:
        die("no bots given and ~/.orca/bot-share.local.json has no bots")
    return names


def cmd_list(args):
    bots = bot_records()
    shares = share_status()
    print(f"{'BOT':<18} {'SHARE ID':<34} {'PINNED VERSION':<38} URL")
    for b in bots:
        s = find_share(shares, b["id"])
        if not s:
            print(f"{b.get('name', b['id']):<18} {'-':<34} {'(not shared)':<38}")
            continue
        print(f"{b.get('name', b['id']):<18} {s['id']:<34} {s.get('pinnedVersionId', '-'):<38} {s['url']}")
    return 0


def cmd_check(args):
    bots = bot_records()
    shares = share_status()
    cfg = load_config()
    names = resolve_targets(args, bots, cfg)
    cfg_bots = cfg.get("bots", {})
    rc = 0
    for name in names:
        b = find_bot(name, bots)
        if not b:
            print(f"{name}: not found")
            rc = 1
            continue
        s = find_share(shares, b["id"])
        if not s:
            print(f"{b['name']}: no existing share")
            rc = 1
            continue
        sel = cfg_bots.get(b["name"], {}).get("selection", {})
        cand = prepare(b["id"], sel)
        remote = public_digest(s["id"])
        state = "SAME" if cand.get("botDigest") == remote else "CHANGED"
        files, schedules, skills, refs = candidate_summary(cand)
        print(f"{b['name']}: {state}  share={s['id']}  pinned={s.get('pinnedVersionId')}")
        print(f"  files={[p for p, _ in files]} skills={skills} schedules={len(schedules)} memory={len(refs)}")
        if cand.get("flags"):
            print(f"  flags={cand['flags']}")
    return rc


def cmd_refresh(args):
    bots = bot_records()
    shares = share_status()
    cfg = load_config()
    names = resolve_targets(args, bots, cfg)
    cfg_bots = cfg.get("bots", {})
    for name in names:
        b = find_bot(name, bots)
        if not b:
            die(f"bot not found: {name}")
        s = find_share(shares, b["id"])
        if not s:
            die(f"{b['name']} has no existing share; create a first share in Orca")
        old_version = s.get("pinnedVersionId")
        sel = cfg_bots.get(b["name"], {}).get("selection", {})
        cand = prepare(b["id"], sel)
        if cand.get("blocked"):
            die(f"{b['name']}: candidate blocked (secret flags: {cand.get('flags')})")
        if cand.get("flags"):
            die(f"{b['name']}: candidate flags non-empty: {cand.get('flags')}")
        files, schedules, skills, refs = candidate_summary(cand)
        print(f"{b['name']}: prepared {cand['candidateId']}")
        print(f"  files={files}")
        print(f"  skills={skills} schedules={len(schedules)} memory={len(refs)} rewritten={cand.get('rewritten')}")
        if args.dry_run:
            print("  dry-run: not published")
            continue
        res = rpc("bots.share.publish", {
            "botId": b["id"],
            "candidateId": cand["candidateId"],
            "setupNote": "",
            "link": {"shareId": s["id"], "expectedVersionId": old_version},
        })
        val = res.get("value", {})
        share = val.get("share", {})
        version = val.get("version", {})
        if share.get("url") != s["url"]:
            die(f"{b['name']}: URL changed unexpectedly: {share.get('url')}")
        if share.get("pinnedVersionId") != version.get("versionId"):
            die(f"{b['name']}: pinned version mismatch: {share.get('pinnedVersionId')} vs {version.get('versionId')}")
        print(f"  updated {s['url']}  version {old_version} -> {share['pinnedVersionId']}  created {version.get('createdAt')}")
    return 0


def main():
    ap = argparse.ArgumentParser(description="Refresh existing Orca bot share links in place")
    sub = ap.add_subparsers(dest="cmd", required=True)
    sub.add_parser("list", help="list bots and their existing share links")
    pc = sub.add_parser("check", help="compare local prepared content digest with existing public share")
    pc.add_argument("bots", nargs="*")
    pc.add_argument("--all", action="store_true")
    pr = sub.add_parser("refresh", help="prepare and publish a new version onto the existing share link")
    pr.add_argument("bots", nargs="*")
    pr.add_argument("--all", action="store_true")
    pr.add_argument("--dry-run", action="store_true")
    args = ap.parse_args()
    return {"list": cmd_list, "check": cmd_check, "refresh": cmd_refresh}[args.cmd](args)


if __name__ == "__main__":
    sys.exit(main())
