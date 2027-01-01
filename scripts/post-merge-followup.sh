#!/usr/bin/env bash
# post-merge-followup.sh — 合并后回流评估器与通知单点（只读评估 / 去重账本 / handoff 发送 / pending 重试）
#
# 用法：
#   post-merge-followup.sh evaluate --project <path|slug> (--ticket <NN> | --ticket-file <path>) [选项]
#   post-merge-followup.sh notify --project <path|slug> (--ticket <NN> | --ticket-file <path>) [选项]
#   post-merge-followup.sh retry-pending --project <path|slug> [--from <handle>] [--json]
#
# 选项：
#   --project <path|slug>   项目路径或注册表 slug（注册表 ORCA_BOT_PROJECTS，默认 ~/.orca/bot-projects.md）
#   --ticket <NN>           票号；票文件在 <project>/.scratch/*/issues/<NN>-*.md 查找
#   --ticket-file <path>    票文件路径（与 --ticket 二选一；同时给时以文件为准）
#   --mr <iid|url>          MR/PR 编号或链接（缺省从票面 **MR:** 链接归一）
#   --commit <sha>          merge/squash commit；未给 --files 时按第一父 diff（<sha>^1 <sha>）推导改动文件
#   --files <path|->        改动文件列表，一行一个；- 读 stdin
#   --trigger merge|watch   notify 触发来源（默认 merge）
#   --from <handle>         显式发送者身份，透传 orca orchestration send --from
#   --json                  输出 JSON（默认每行一个 key=val）
#   -h, --help              打印本帮助（头注释即 --help）
#
# 子命令：
#   evaluate       只读评估判据 A/B/C，打印命中判据、理由、动作清单与 sync-runtime --check 证据；不写任何文件
#   notify         评估 + 去重账本 + 发送 handoff 到 dev-butler Home（C 命中带 --item），失败留 pending
#   retry-pending  扫本项目账本里到期（60s 退避）的 pending 行，重新完整评估后按状态机重试
#
# 环境变量：
#   POST_MERGE_STATE_DIR      覆盖账本目录（默认 ~/.orca/runtime/<项目目录名>；测试用）
#   POST_MERGE_NOW            epoch 秒，覆盖「现在」（测试用）
#   POST_MERGE_ORCA_BIN       桩 orca 路径（测试用；缺省 orca）
#   POST_MERGE_CHECK_TIMEOUT  sync-runtime.sh --check 有界超时秒数（默认 15）
#   POST_MERGE_REPO_ROOT      仓库根目录（项目内无 scripts/sync-runtime.sh 时回落到 <root>/scripts/sync-runtime.sh，
#                             并从 <root>/*/SOUL.md 发现 Bot 目录）
#   POST_MERGE_SYNC_RUNTIME   显式指定 sync-runtime.sh 路径（覆盖项目/仓库发现）
#   ORCA_BOTS_DIR             透传给 sync-runtime.sh --check 的运行版 Bot 目录（默认 ~/.orca/bots）
#   ORCA_BOT_PROJECTS         项目注册表路径（默认 ~/.orca/bot-projects.md）
#
# 说明：只通知不执行、不改票、不改 any item、不碰 ~/.orca/scan-locks；只写自己的账本与锁。
#       退出码：0 评估成功/通知成功/重复跳过/无命中；2 用法或环境错误；评估或发送失败用输出与账本状态表达。
# ---
set -uo pipefail

usage() {
  sed -n '2,/^# ---$/p' "$0" | sed -e 's/^# \{0,1\}//' -e '/^# ---$/d'
}

for _arg in "$@"; do
  case "$_arg" in
    -h|--help) usage; exit 0 ;;
  esac
done

export POST_MERGE_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
exec 3<&0
python3 - "$@" <<'PY'
import glob
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time

PLACEHOLDER_POST_MERGE = {"", "n/a", "na", "none", "无", "-", "—", "--", "null"}
TEMPLATE_POST_MERGE = "合入后要做的动作，没有写 n/a"
B_KEYWORDS = ["部署", "重启", "sync-runtime", "sync-project", "真机", "运行版", "观察窗口", "上线观察"]
NEGATIONS = ["不需要", "无需", "不用", "不必", "无须", "不"]
SYNC_PROJECT_SOURCES = {
    "scripts/model-config.env",
    "scripts/init-project.sh",
    "scripts/sync-project.sh",
    "scripts/ticket.sh",
    "scripts/predicates.sh",
    "handoff.md",
}
SUBCOMMANDS = ("evaluate", "notify", "retry-pending")


def die(msg, code=2):
    sys.stderr.write("post-merge-followup.sh: %s\n" % msg)
    sys.exit(code)


def parse_args(argv):
    if not argv:
        die("需要子命令：evaluate | notify | retry-pending（--help 看用法）")
    cmd = None
    rest = argv
    first = argv[0]
    if first in SUBCOMMANDS:
        cmd = first
        rest = argv[1:]
    elif first.startswith("-"):
        cmd = "evaluate"
    else:
        die("未知子命令：%s（只支持 evaluate / notify / retry-pending）" % first)

    opts = {
        "project": "",
        "ticket": "",
        "ticket_file": "",
        "mr": "",
        "commit": "",
        "files": None,
        "trigger": "merge",
        "from": "",
        "json": False,
    }
    i = 0
    while i < len(rest):
        a = rest[i]
        if a in ("--json",):
            opts["json"] = True
            i += 1
        elif a in ("--project", "--ticket", "--ticket-file", "--mr", "--commit", "--files", "--trigger", "--from"):
            if i + 1 >= len(rest):
                die("%s 缺值" % a)
            key = a[2:].replace("-", "_")
            opts[key] = rest[i + 1]
            i += 2
        else:
            die("未知参数：%s" % a)

    if not opts["project"]:
        die("缺少 --project <path|slug>")
    if cmd in ("evaluate", "notify"):
        if not opts["ticket"] and not opts["ticket_file"]:
            die("需要 --ticket <NN> 或 --ticket-file <path>")
    if cmd == "notify":
        if opts["trigger"] not in ("merge", "watch"):
            die("--trigger 只接受 merge|watch：%s" % opts["trigger"])
    if opts["ticket"]:
        if not re.match(r"^\d+$", opts["ticket"]):
            die("--ticket 必须是数字票号：%s" % opts["ticket"])
        opts["ticket"] = opts["ticket"].zfill(2)
    return cmd, opts


def now_epoch():
    raw = os.environ.get("POST_MERGE_NOW")
    if raw is None or raw == "":
        return int(time.time())
    if not re.match(r"^\d+$", raw):
        die("POST_MERGE_NOW 必须是 epoch 秒：%s" % raw)
    return int(raw)


def parse_registry():
    path = os.environ.get("ORCA_BOT_PROJECTS") or os.path.expanduser("~/.orca/bot-projects.md")
    rows = []
    if not os.path.isfile(path):
        return rows
    try:
        text = open(path, encoding="utf-8", errors="replace").read()
    except OSError:
        return rows
    for line in text.splitlines():
        if not line.strip().startswith("|"):
            continue
        parts = [p.strip() for p in line.strip().strip("|").split("|")]
        if len(parts) < 3:
            continue
        slug, ppath, remote = parts[0], parts[1], parts[2]
        branch = parts[3] if len(parts) > 3 else ""
        if not slug or slug.lower() in ("slug", "--------") or set(slug) <= set("-: "):
            continue
        if not ppath or not ppath.startswith("/"):
            continue
        if slug.startswith("<") or slug == "slug":
            continue
        rows.append({"slug": slug, "path": ppath, "remote": remote, "branch": branch})
    return rows


def resolve_project(arg):
    rows = parse_registry()
    if os.path.isdir(arg):
        path = os.path.abspath(arg)
        slug = os.path.basename(path.rstrip("/")) or "project"
        row_hit = None
        try:
            rp = os.path.realpath(path)
        except OSError:
            rp = path
        for r in rows:
            try:
                rpr = os.path.realpath(r["path"])
            except OSError:
                rpr = r["path"]
            if rpr == rp:
                row_hit = r
                slug = r["slug"]
                break
        if row_hit is None:
            for r in rows:
                if r["slug"] == slug:
                    row_hit = r
                    break
        return path, slug, row_hit
    for r in rows:
        if r["slug"] == arg:
            if not os.path.isdir(r["path"]):
                die("项目路径不存在：%s（slug=%s）" % (r["path"], arg))
            return os.path.abspath(r["path"]), r["slug"], r
    die("项目不存在或未登记：%s（用 --project <存在目录> 或注册表中 slug）" % arg)


def normalize_repo_ref(s):
    if not s:
        return ""
    s = s.strip()
    if s.startswith("pr:"):
        s = s[3:]
    if "@" in s and ":" in s and "://" not in s and not s.startswith("/"):
        s = s.split(":", 1)[1]
    elif "://" in s:
        m = re.match(r"^[a-zA-Z][a-zA-Z0-9+.-]*://[^/]+/(.*)$", s)
        s = m.group(1) if m else s
    s = s.lstrip("/")
    s = re.sub(r"\.git$", "", s)
    s = s.strip("/")
    return s


def parse_mr_ref(val):
    """Return (iid, repo, url) from an MR iid/ref/URL, or (None, None, None)."""
    if val is None:
        return None, None, None
    s = str(val).strip()
    if not s or s in ("-", "n/a", "none"):
        return None, None, None
    if s.startswith("pr:"):
        s2 = s[3:]
    else:
        s2 = s
    m = re.search(r"/(?:pull|merge_requests)/(\d+)", s2)
    if m:
        iid = m.group(1)
        mr = re.match(r"^(https?://[^/]+)/(.*?)/(?:-/)?(?:pull|merge_requests)/\d+", s2)
        repo = normalize_repo_ref(mr.group(2)) if mr and mr.group(2) else None
        return iid, repo, s
    m = re.match(r"^(?:!|#)(\d+)$", s2)
    if m:
        return m.group(1), None, s
    m = re.match(r"^(\d+)$", s2)
    if m:
        return m.group(1), None, s
    m = re.match(r"^([^\s#]+)#(\d+)$", s2)
    if m:
        return m.group(2), normalize_repo_ref(m.group(1)), s
    m = re.search(r"(?:!|#)(\d+)\b", s2)
    if m and re.match(r"^[^\s]+(?:!|#)\d+", s2):
        return m.group(1), None, s
    return None, None, None


def git_out(project_path, args):
    try:
        p = subprocess.run(["git", "-C", project_path] + args, capture_output=True, text=True, timeout=15)
    except Exception:
        return None
    if p.returncode != 0:
        return None
    return p.stdout.strip()


def project_repo(project_path, row):
    url = git_out(project_path, ["remote", "get-url", "origin"])
    if not url:
        # fall back to first remote
        remotes = git_out(project_path, ["remote"])
        if remotes:
            first = remotes.splitlines()[0].strip()
            if first:
                url = git_out(project_path, ["remote", "get-url", first])
    if not url and row and row.get("remote") and row["remote"] not in ("-", "none"):
        url = row["remote"]
    if url:
        repo = normalize_repo_ref(url)
        if repo:
            return repo, False
    return os.path.basename(project_path.rstrip("/")), True


def find_ticket_file(project_path, ticket_no, mr_iid=None):
    nums = [ticket_no]
    raw = ticket_no.lstrip("0") or "0"
    if raw not in nums:
        nums.append(raw)
    hits = []
    for num in nums:
        hits += glob.glob(os.path.join(project_path, ".scratch", "*", "issues", "%s-*.md" % num))
        hits += glob.glob(os.path.join(project_path, ".scratch", "*", "issues", "%s.md" % num))
    # dedupe preserve order
    uniq = []
    seen = set()
    for h in hits:
        if h not in seen:
            seen.add(h)
            uniq.append(h)
    if len(uniq) > 1 and mr_iid:
        preferred = []
        for h in uniq:
            try:
                t = open(h, encoding="utf-8", errors="replace").read()
            except OSError:
                continue
            m = re.search(r"^\*\*MR:\*\*\s*(.*)$", t, re.MULTILINE)
            if m and mr_iid in m.group(1):
                preferred.append(h)
        if preferred:
            uniq = preferred
    if len(uniq) > 1:
        uniq.sort(key=lambda p: os.path.getmtime(p) if os.path.exists(p) else 0, reverse=True)
    return uniq[0] if uniq else ""


def feature_slug_of(ticket_path):
    if not ticket_path:
        return ""
    parts = ticket_path.replace("\\", "/").split("/")
    if ".scratch" in parts:
        idx = parts.index(".scratch")
        if idx + 2 < len(parts):
            return parts[idx + 1]
    return ""


def read_changed_files(opts, project_path, warnings):
    files = []
    if opts.get("files") is not None:
        src = opts["files"]
        text = ""
        if src == "-":
            try:
                with os.fdopen(os.dup(3), "r", encoding="utf-8", errors="replace") as fh:
                    text = fh.read()
            except Exception:
                text = ""
        else:
            if not os.path.isfile(src):
                die("--files 文件不存在：%s" % src)
            try:
                text = open(src, encoding="utf-8", errors="replace").read()
            except OSError as exc:
                die("--files 读取失败：%s" % exc)
        for line in text.splitlines():
            p = re.sub(r"^(?:\./)+", "", line.strip()).lstrip("/")
            if p and p != ".":
                files.append(p)
        return files, "files"
    sha = opts.get("commit") or ""
    if sha:
        out = git_out(project_path, ["diff", "--name-only", "%s^1" % sha, sha])
        if out is None:
            warnings.append("commit diff failed: git diff --name-only %s^1 %s" % (sha, sha))
            return [], "commit-diff-failed"
        for line in out.splitlines():
            p = line.strip()
            if p:
                files.append(p)
        return files, "commit"
    warnings.append("no changed files source (--files/--commit not given); A not evaluated")
    return [], "none"


def find_sync_runtime(project_path):
    override = os.environ.get("POST_MERGE_SYNC_RUNTIME")
    if override and os.path.isfile(override):
        return override
    cand = os.path.join(project_path, "scripts", "sync-runtime.sh")
    if os.path.isfile(cand):
        return cand
    root = os.environ.get("POST_MERGE_REPO_ROOT") or os.path.dirname(os.environ.get("POST_MERGE_SCRIPT_DIR", ""))
    cand2 = os.path.join(root, "scripts", "sync-runtime.sh")
    if os.path.isfile(cand2):
        return cand2
    return ""


def parse_runtime_tools(sync_script):
    if not sync_script or not os.path.isfile(sync_script):
        return []
    try:
        text = open(sync_script, encoding="utf-8", errors="replace").read()
    except OSError:
        return []
    m = re.search(r"^\s*RUNTIME_TOOLS=(.*)$", text, re.MULTILINE)
    if not m:
        return []
    rest = m.group(1).strip()
    # support line continuations
    if rest.endswith("\\"):
        idx = text.find("\n", m.end())
        # unlikely; single-line in sync-runtime.sh
    rest = rest.split("#", 1)[0].strip()
    if (rest.startswith('"') and rest.rfind('"') > 0) or (rest.startswith("'") and rest.rfind("'") > 0):
        q = rest[0]
        rest = rest[1:rest.rfind(q)]
    tools = [t for t in re.split(r"\s+", rest.strip()) if t]
    return tools


def parse_bot_dirs(sync_script):
    names = set()
    if sync_script and os.path.isfile(sync_script):
        try:
            text = open(sync_script, encoding="utf-8", errors="replace").read()
        except OSError:
            text = ""
        for var in ("ALL_BOTS", "OPTIONAL_BOTS"):
            m = re.search(r"^\s*%s=\"([^\"]*)\"" % var, text, re.MULTILINE)
            if m:
                names.update(m.group(1).split())
                continue
            m = re.search(r"^\s*%s='([^']*)'" % var, text, re.MULTILINE)
            if m:
                names.update(m.group(1).split())
    return names


def evaluate_a(changed_files, sync_script, script_dir, warnings):
    tools = parse_runtime_tools(sync_script)
    bot_dirs = parse_bot_dirs(sync_script)
    # also discover bot dirs containing SOUL.md next to this repo or project
    roots = []
    if os.environ.get("POST_MERGE_REPO_ROOT"):
        roots.append(os.environ["POST_MERGE_REPO_ROOT"])
    if script_dir:
        roots.append(os.path.dirname(script_dir))
    for root in roots:
        try:
            for name in os.listdir(root):
                if os.path.isfile(os.path.join(root, name, "SOUL.md")):
                    bot_dirs.add(name)
        except OSError:
            pass
    tool_set = set(tools)
    hits = []
    for raw in changed_files:
        f = re.sub(r"^(?:\./)+", "", raw.replace("\\", "/")).lstrip("/")
        cats = []
        detail = ""
        if f.startswith("scripts/") and f[len("scripts/"):] in tool_set:
            cats.append("sync-runtime")
            detail = "sync-runtime(runtime-tool)"
        if f == "scripts/sync-runtime.sh":
            if "sync-runtime" not in cats:
                cats.append("sync-runtime")
            detail = detail or "sync-runtime(script)"
        m = re.match(r"^([^/]+)/(SOUL\.md|phases/.+|refs/.+|scripts/.+)$", f)
        if m and (m.group(1) in bot_dirs or m.group(1).endswith("-butler")):
            if "sync-runtime" not in cats:
                cats.append("sync-runtime")
            detail = detail or "sync-runtime(bot)"
        if f.startswith("shared/"):
            if "sync-runtime" not in cats:
                cats.append("sync-runtime")
            detail = detail or "sync-runtime(shared)"
        if f in SYNC_PROJECT_SOURCES:
            cats.append("sync-project")
            detail = detail + (";" if detail else "") + "sync-project(source)"
        if cats:
            hits.append({"file": f, "categories": cats, "detail": detail})
    return hits, tools


def b_line_hits(line):
    """Return list of keyword hits in line, excluding negated clauses."""
    hits = []
    clauses = re.split(r"[，。；、,;]", line)
    for clause in clauses:
        low = clause.lower()
        for kw in B_KEYWORDS:
            k = kw.lower()
            pos = 0
            while True:
                idx = low.find(k, pos)
                if idx < 0:
                    break
                prefix = clause[:idx]
                negated = False
                for neg in NEGATIONS:
                    if neg in prefix:
                        negated = True
                        break
                if not negated:
                    hits.append(kw)
                    break
                pos = idx + len(k)
    return hits


def is_placeholder_post_merge(val):
    norm = re.sub(r"[。．.]+$", "", val).strip().lower()
    if norm in PLACEHOLDER_POST_MERGE:
        return True
    if norm.startswith("<") and norm.endswith(">"):
        return True
    if TEMPLATE_POST_MERGE.lower() in norm:
        return True
    return False


def evaluate_b(ticket_text):
    lines = ticket_text.splitlines()
    explicit_line = None
    explicit_val = None
    for line in lines:
        m = re.match(r"^\s*(?:[-*]\s*)?\*\*Post-merge:\*\*\s*(.*?)\s*$", line)
        if m:
            explicit_line = line.strip()
            explicit_val = m.group(1).strip()
            break
    if explicit_line is not None:
        if not is_placeholder_post_merge(explicit_val):
            return True, [explicit_line], "explicit"

    candidates = []
    # 1. ## 验收 section
    sec_start = None
    for i, line in enumerate(lines):
        if re.match(r"^##\s+验收\s*$", line.strip()):
            sec_start = i + 1
            break
    if sec_start is not None:
        for line in lines[sec_start:]:
            if re.match(r"^##\s+", line):
                break
            if re.match(r"^\s*[-*]\s*\[[ xX]\]", line):
                candidates.append(line.strip())
    else:
        for line in lines:
            if re.match(r"^##\s+", line):
                break
            if re.match(r"^\s*[-*]\s*\[[ xX]\]", line):
                candidates.append(line.strip())
    # 2. Done means line (anywhere except excluded post-hoc sections)
    EXCLUDED = ("Outcome", "QA Evidence", "Worker Report", "交接", "Review Digest")
    cur_section = ""
    for line in lines:
        hm = re.match(r"^##\s+(.*?)\s*$", line)
        if hm:
            cur_section = hm.group(1).strip()
            continue
        if cur_section in EXCLUDED:
            continue
        if re.match(r"^\s*(?:[-*]\s*)?(?:\*\*Done means:\*\*|Done means:)", line.strip()):
            candidates.append(line.strip())

    matched = []
    for line in candidates:
        if b_line_hits(line):
            if line not in matched:
                matched.append(line)
    if matched:
        return True, matched, "keyword"
    return False, [], ""


def fetch_waiting_items():
    orca_bin = os.environ.get("POST_MERGE_ORCA_BIN") or "orca"
    cmd = [orca_bin, "bot", "item", "list", "--bot", "dev-butler", "--status", "waiting", "--json"]
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=20)
    except FileNotFoundError:
        return None, "orca not found: %s" % orca_bin
    except subprocess.TimeoutExpired:
        return None, "orca bot item list timeout"
    except Exception as exc:
        return None, str(exc)
    if p.returncode != 0:
        err = (p.stderr or p.stdout or "").strip().splitlines()
        return None, "orca bot item list rc=%s %s" % (p.returncode, err[0] if err else "")
    text = p.stdout or ""
    data = None
    try:
        data = json.loads(text)
    except Exception:
        # tolerate leading noise
        i = text.find("{")
        j = text.rfind("}")
        if i >= 0 and j > i:
            try:
                data = json.loads(text[i:j + 1])
            except Exception:
                data = None
    if data is None:
        return None, "orca bot item list invalid json"
    if isinstance(data, dict) and data.get("ok") is False:
        return None, "orca bot item list ok=false"
    items = None
    if isinstance(data, dict):
        res = data.get("result")
        if isinstance(res, dict) and isinstance(res.get("items"), list):
            items = res["items"]
        elif isinstance(data.get("items"), list):
            items = data["items"]
    elif isinstance(data, list):
        items = data
    if items is None:
        return None, "orca bot item list missing items"
    return items, ""


def wait_note_of(item):
    w = item.get("wait")
    if isinstance(w, dict):
        for k in ("text", "note", "reason", "what"):
            v = w.get(k)
            if isinstance(v, str) and v.strip():
                return v
        for v in w.values():
            if isinstance(v, str) and v.strip():
                return v
    elif isinstance(w, str):
        return w
    for k in ("waitNote", "wait_note"):
        v = item.get(k)
        if isinstance(v, str):
            return v
    return ""


def repo_matches(link_repo, project_repo_val, repo_fallback):
    if not link_repo:
        return False
    lr = normalize_repo_ref(link_repo).lower()
    pr = project_repo_val.lower().strip("/")
    if lr == pr:
        return True
    if "/" not in lr and lr == pr.split("/")[-1]:
        return True
    if repo_fallback and lr.split("/")[-1] == pr.split("/")[-1]:
        return True
    return False


def evaluate_c(items, ctx, c_parse_error):
    if c_parse_error:
        return [], True
    if items is None:
        return [], True
    slug = ctx["slug"]
    repo = ctx["repo"]
    repo_fallback = ctx["repo_fallback"]
    repo_name = repo.split("/")[-1]
    project_path = ctx["path"]
    real_project_path = os.path.realpath(project_path)
    ticket_no = ctx["ticket_no"]
    ticket_abs = ctx["ticket_abs"]
    ticket_basename = os.path.basename(ticket_abs) if ticket_abs else ""
    feature_slug = ctx["feature_slug"]
    mr_iid = ctx["mr_iid"]
    ticket_rel = ctx["ticket_rel"]
    ticket_stem = ""
    if ticket_basename:
        ticket_stem = re.sub(r"\.md$", "", ticket_basename, flags=re.IGNORECASE)
        # avoid matching a bare number-like filename
        if ticket_stem == ticket_no or re.match(r"^\d+$", ticket_stem) or len(ticket_stem) <= len(ticket_no) + 1:
            ticket_stem = ""
    ticket_ident_patterns = []
    if feature_slug:
        ticket_ident_patterns.append("%s/%s" % (feature_slug, ticket_no))
        raw_no = ticket_no.lstrip("0") or "0"
        if raw_no != ticket_no:
            ticket_ident_patterns.append("%s/%s" % (feature_slug, raw_no))
        ticket_ident_patterns.append(".scratch/%s/issues/%s" % (feature_slug, ticket_no))
        if ticket_basename:
            ticket_ident_patterns.append(".scratch/%s/issues/%s" % (feature_slug, ticket_basename))
    if ticket_stem:
        ticket_ident_patterns.append(ticket_stem)
    if ticket_basename and ticket_basename != ticket_stem and len(ticket_basename) > len(ticket_no) + 5:
        ticket_ident_patterns.append(ticket_basename)
    if ticket_rel and not ticket_rel.startswith(".."):
        ticket_ident_patterns.append(ticket_rel)

    matched = []
    for item in items:
        if not isinstance(item, dict):
            continue
        status = item.get("status")
        if isinstance(status, str) and status and status.lower() != "waiting":
            continue
        num = item.get("number")
        try:
            num_i = int(num)
        except Exception:
            continue
        title = item.get("title") or ""
        desc = item.get("description") or ""
        wait_note = wait_note_of(item)
        links = item.get("links") or []
        link_refs = []
        link_texts = []
        pr_urls = []
        if isinstance(links, list):
            for l in links:
                if isinstance(l, dict):
                    ref = l.get("ref") or ""
                    if ref:
                        link_refs.append(str(ref))
                    lt = l.get("title")
                    if lt:
                        link_texts.append(str(lt))
                    if l.get("url"):
                        link_refs.append(str(l.get("url")))
                    pr = l.get("pr")
                    if isinstance(pr, dict):
                        if pr.get("url"):
                            pr_urls.append(str(pr["url"]))
                        if pr.get("ref"):
                            link_refs.append(str(pr["ref"]))
                elif isinstance(l, str):
                    link_refs.append(l)
        all_text = "\n".join([title, desc, wait_note] + link_refs + link_texts + pr_urls)
        scan_text = title + "\n" + wait_note
        reasons = []

        # rule 1: MR/PR link
        if mr_iid:
            cand_links = link_refs + pr_urls
            for ref in cand_links:
                liid, lrepo, _ = parse_mr_ref(ref)
                if liid and str(liid) == str(mr_iid):
                    if lrepo and repo_matches(lrepo, repo, repo_fallback):
                        reasons.append("link:%s" % ref)
                        break
                    if not lrepo and re.search(r"/(?:pull|merge_requests)/%s(?:$|[^0-9])" % re.escape(str(mr_iid)), ref):
                        # in-repo link without extractable repo; require project identifier in item
                        low_all = all_text.lower()
                        if (slug.lower() in low_all) or (repo_name.lower() in low_all) or (project_path in all_text) or (real_project_path in all_text):
                            reasons.append("link:%s" % ref)
                            break
        # rule 2: ticket file link
        if ticket_abs and not reasons:
            for ref in link_refs:
                r = str(ref).strip()
                matched_link = False
                if r == ticket_abs:
                    matched_link = True
                elif ticket_rel and not ticket_rel.startswith(".."):
                    rf = re.sub(r"^(?:\./)+", "", r)
                    if rf == ticket_rel or r.endswith("/" + ticket_rel):
                        matched_link = True
                if not matched_link and feature_slug and ticket_basename:
                    if r.endswith(".scratch/%s/issues/%s" % (feature_slug, ticket_basename)):
                        matched_link = True
                if not matched_link and r and not r.startswith(("http://", "https://")):
                    rp = r if os.path.isabs(r) else os.path.join(project_path, r)
                    try:
                        if os.path.realpath(rp) == os.path.realpath(ticket_abs):
                            matched_link = True
                    except OSError:
                        pass
                if matched_link:
                    reasons.append("link:%s" % r)
                    break
        # rule 3: wait note / title text
        if mr_iid:
            low_scan = scan_text
            low_all = all_text.lower()
            project_present = (
                (slug.lower() in low_all)
                or (repo_name.lower() in low_all)
                or (project_path in all_text)
                or (real_project_path in all_text)
                or (repo.lower() in low_all)
            )
            # MR URL in scan_text
            for url in re.findall(r"https?://[^\s)>\]]+", scan_text):
                uiid, urepo, _ = parse_mr_ref(url)
                if uiid and str(uiid) == str(mr_iid):
                    if urepo and repo_matches(urepo, repo, repo_fallback):
                        reasons.append("text:%s" % url)
                        break
                    if not urepo and project_present:
                        reasons.append("text:%s" % url)
                        break
            # !iid / #iid with project identifier
            if not any(r.startswith("text:") for r in reasons):
                for m in re.finditer(r"(?:!|#)(\d+)(?![0-9])", scan_text):
                    if str(m.group(1)) == str(mr_iid) and project_present:
                        reasons.append("text:%s" % m.group(0))
                        break
        if not any(r.startswith("text:") for r in reasons) and ticket_ident_patterns:
            low_scan = scan_text.lower()
            for pat in ticket_ident_patterns:
                if pat and pat.lower() in low_scan:
                    reasons.append("text:%s" % pat)
                    break
        if reasons:
            matched.append({"number": num_i, "title": title, "reasons": reasons})
    matched.sort(key=lambda x: x["number"])
    return matched, False


def evaluate_all(ctx, warnings):
    sync_script = find_sync_runtime(ctx["path"])
    a_hits, tools = evaluate_a(ctx["changed_files"], sync_script, os.environ.get("POST_MERGE_SCRIPT_DIR", ""), warnings)
    hit_a = bool(a_hits)
    ticket_error = ctx["ticket_error"]
    ticket_text = ctx["ticket_text"]
    if ticket_error:
        hit_b, b_lines, b_kind = False, [], ""
    else:
        hit_b, b_lines, b_kind = evaluate_b(ticket_text)
    items, c_err_detail = fetch_waiting_items()
    c_error = bool(c_err_detail)
    if c_error:
        warnings.append("C 未评估（item 列表读取失败）：%s" % c_err_detail)
        c_items = []
    else:
        c_items, c_parse_err = evaluate_c(items, ctx, False)
        if c_parse_err:
            c_error = True
            warnings.append("C 未评估（item 列表读取失败）：parse")
            c_items = []
    hit_c = bool(c_items)
    actions = []
    if hit_a:
        runtime_hit = any("sync-runtime" in h["categories"] for h in a_hits)
        project_hit = any("sync-project" in h["categories"] for h in a_hits)
        if runtime_hit:
            actions.append("在仓库根目录跑 bash scripts/sync-runtime.sh")
            actions.append("按脚本提示重启被标记的常驻 watcher（ticket-watch.sh / stall-watch.sh）")
            actions.append("做隔离验证，并回读 bash scripts/sync-runtime.sh --check 一致")
        if project_hit:
            slugs = [r["slug"] for r in parse_registry() if r["slug"] != ctx["slug"]]
            extra = ("（已登记：%s）" % ", ".join(slugs)) if slugs else "（按注册表 ~/.orca/bot-projects.md 的已登记项目）"
            actions.append("对受影响已登记项目跑 bash scripts/sync-project.sh <slug> 并回读一致%s" % extra)
    if hit_b:
        for line in b_lines:
            actions.append("按票面要求执行：%s" % line)
        actions.append("按票面清单执行并回读证据")
    if hit_c:
        for it in c_items:
            actions.append("确认等待条件已满足后在 item #%d《%s》上写证据并收口，或更新等待条件" % (it["number"], it["title"]))
    hit = hit_a or hit_b or hit_c
    result = {
        "hit_a": hit_a,
        "a_hits": a_hits,
        "hit_b": hit_b,
        "b_lines": b_lines,
        "b_kind": b_kind,
        "hit_c": hit_c,
        "c_items": c_items,
        "c_error": c_error,
        "c_error_detail": c_err_detail,
        "ticket_error": ticket_error,
        "actions": actions,
        "hit": hit,
        "runtime_tools": tools,
    }
    return result


def error_step_for(result):
    if result.get("ticket_error"):
        return "ticket"
    if result.get("c_error") and not (result.get("hit_a") or result.get("hit_b")):
        return "item-list"
    return ""


def find_sync_and_run_check(project_path):
    sync_script = find_sync_runtime(project_path)
    out = {
        "script": sync_script,
        "status": "failed",
        "drift": 0,
        "missing": 0,
        "watchers": [],
        "summary": "",
        "lines": [],
    }
    if not sync_script:
        out["summary"] = "漂移检查失败：找不到 sync-runtime.sh"
        return out
    try:
        timeout = int(os.environ.get("POST_MERGE_CHECK_TIMEOUT", "15"))
    except ValueError:
        timeout = 15
    if timeout <= 0:
        timeout = 15
    try:
        p = subprocess.run(["bash", sync_script, "--check"], capture_output=True, text=True, timeout=timeout)
        text = (p.stdout or "") + ("\n" + p.stderr if p.stderr else "")
        rc = p.returncode
    except subprocess.TimeoutExpired:
        out["status"] = "timeout"
        out["summary"] = "漂移检查失败/超时：sync-runtime.sh --check 超时（>%ss）" % timeout
        return out
    except Exception as exc:
        out["status"] = "failed"
        out["summary"] = "漂移检查失败/超时：%s" % exc
        return out
    lines = [ln.rstrip() for ln in text.splitlines() if ln.strip()]
    out["lines"] = lines
    m = re.search(r"汇总：更新\s*(\d+)，一致\s*(\d+)，缺失\s*(\d+)，不一致\s*(\d+)", text)
    watchers = []
    for ln in lines:
        wm = re.search(r"([A-Za-z0-9_.-]+\.sh)\s+有更新/不一致", ln)
        if wm and wm.group(1) not in watchers:
            watchers.append(wm.group(1))
    out["watchers"] = watchers
    if m:
        missing = int(m.group(3))
        differ = int(m.group(4))
        out["missing"] = missing
        out["drift"] = differ
        if missing == 0 and differ == 0 and rc == 0:
            out["status"] = "ok"
            out["summary"] = "一致（缺失 0，不一致 0）"
        else:
            out["status"] = "drift"
            if missing == 0 and differ == 0 and rc != 0:
                out["status"] = "failed"
                out["summary"] = "漂移检查失败/超时：sync-runtime.sh --check 退出码 %s" % rc
            else:
                wsum = ("；待重启 watcher：%s" % ", ".join(watchers)) if watchers else "；待重启 watcher：无"
                out["summary"] = "不一致 %d，缺失 %d%s" % (differ, missing, wsum)
    else:
        if rc == 0:
            out["status"] = "ok"
            out["summary"] = "一致（sync-runtime.sh --check 退出 0）"
        else:
            out["status"] = "failed"
            first = lines[-1] if lines else "无输出"
            out["summary"] = "漂移检查失败/超时：rc=%s %s" % (rc, first[:160])
    return out


def build_subject(ctx, result):
    combo = "+".join([
        c for c, ok in (("A", result["hit_a"]), ("B", result["hit_b"]), ("C", result["hit_c"])) if ok
    ])
    mr_label = ctx["mr_token"] or "unknown"
    return "合入后回流 · %s %s %s · %s" % (ctx["slug"], ctx["ticket_no"], mr_label, combo or "?")


def build_body(ctx, result, check, key, trigger):
    lines = []
    lines.append("【合入后回流 · %s %s %s】" % (ctx["slug"], ctx["ticket_no"], ctx["mr_token"] or "unknown"))
    lines.append("")
    lines.append("## 判据与证据")
    if result["hit_a"]:
        lines.append("- A（部署面变更）命中：")
        for h in result["a_hits"]:
            lines.append("  - %s [%s；%s]" % (h["file"], ",".join(h["categories"]), h["detail"]))
    else:
        lines.append("- A：未命中")
    if result["ticket_error"]:
        lines.append("- B：未评估（票文件读取失败）")
    elif result["hit_b"]:
        lines.append("- B（票面要求合入后动作，%s）命中：" % (result["b_kind"] or "explicit"))
        for bl in result["b_lines"]:
            lines.append("  - 原文：%s" % bl)
    else:
        lines.append("- B：未命中")
    if result["c_error"]:
        if result["hit_a"] or result["hit_b"]:
            lines.append("- C 未评估（item 列表读取失败），请顺手看是否有在等本票的 Waiting item")
        else:
            lines.append("- C：未评估（item 列表读取失败）")
    elif result["hit_c"]:
        lines.append("- C（dev Waiting item）命中：")
        for it in result["c_items"]:
            lines.append("  - item #%d《%s》（%s）" % (it["number"], it["title"], "; ".join(it["reasons"])))
    else:
        lines.append("- C：未命中")
    lines.append("")
    lines.append("## 合并信息")
    lines.append("- 项目：%s（%s）" % (ctx["slug"], ctx["path"]))
    lines.append("- 票号：%s" % ctx["ticket_no"])
    mr_info = ctx["mr_url"] or (ctx["mr_token"] if ctx["mr_iid"] else "未知")
    if ctx["mr_iid"] and ctx["mr_url"] and str(ctx["mr_iid"]) not in ctx["mr_url"]:
        mr_info = "%s（iid %s）" % (mr_info, ctx["mr_iid"])
    lines.append("- MR：%s" % mr_info)
    lines.append("- merge commit：%s" % (ctx["commit"] or "未知"))
    lines.append("- 触发：%s" % trigger)
    lines.append("")
    lines.append("## 需执行项")
    if result["actions"]:
        for act in result["actions"]:
            lines.append("- [ ] %s" % act)
    else:
        lines.append("- [ ] （无具体动作）")
    lines.append("")
    lines.append("## 回读与证据要求")
    lines.append("- 执行完把命令输出/回读结果贴回对应 tracking item 或回报 dev-butler。")
    if result["hit_a"]:
        if any("sync-runtime" in h["categories"] for h in result["a_hits"]):
            lines.append("- A：回读 bash scripts/sync-runtime.sh --check 一致。")
        if any("sync-project" in h["categories"] for h in result["a_hits"]):
            lines.append("- A：对受影响已登记项目跑 bash scripts/sync-project.sh <slug> 后核对刷新结果。")
    if result["hit_c"]:
        lines.append("- C：确认等待条件满足后在对应 item 上贴证据并收口，或更新等待条件；不要自动关闭。")
    lines.append("")
    lines.append("## 当前 sync-runtime.sh --check 漂移快照")
    lines.append("- %s" % check["summary"])
    if check.get("lines"):
        interesting = [ln for ln in check["lines"] if ("≠" in ln or "✗" in ln or "待重启" in ln or "有更新/不一致" in ln)]
        for ln in interesting[:10]:
            lines.append("  - %s" % ln)
    lines.append("")
    lines.append("## 去重声明")
    lines.append("- 同一事件（%s）只通知一次，无需回复本条。" % key)
    return "\n".join(lines) + "\n"


def get_state_dir(project_path):
    override = os.environ.get("POST_MERGE_STATE_DIR")
    if override:
        return os.path.abspath(override)
    return os.path.join(os.path.expanduser("~"), ".orca", "runtime", os.path.basename(project_path.rstrip("/")))


def ledger_path(state_dir):
    return os.path.join(state_dir, "post-merge-followup.tsv")


def ledger_read(path, warnings):
    rows = []
    if not os.path.isfile(path):
        return rows
    try:
        text = open(path, encoding="utf-8", errors="replace").read()
    except OSError as exc:
        warnings.append("ledger read failed: %s" % exc)
        return rows
    for lineno, raw in enumerate(text.splitlines(), 1):
        if not raw.strip():
            continue
        parts = raw.split("\t")
        valid = (
            len(parts) == 8
            and parts[0] != ""
            and parts[1] in ("sending", "sent", "pending")
            and re.match(r"^\d+$", parts[2] or "")
            and re.match(r"^\d+$", parts[3] or "")
            and re.match(r"^\d+$", parts[4] or "")
            and parts[5] in ("0", "1")
        )
        if not valid:
            warnings.append("ledger invalid line ignored (line %d)" % lineno)
            continue
        rows.append({
            "key": parts[0],
            "state": parts[1],
            "first_seen": int(parts[2]),
            "last_attempt": int(parts[3]),
            "attempts": int(parts[4]),
            "alerted": parts[5],
            "msg_id": parts[6],
            "reason": parts[7],
        })
    return rows


def ledger_find(rows, key):
    for r in rows:
        if r["key"] == key:
            return r
    return None


def sanitize_field(v):
    if v is None:
        return "-"
    s = str(v).replace("\t", " ").replace("\n", " ").replace("\r", " ").strip()
    return s if s else "-"


def ledger_write(path, rows):
    d = os.path.dirname(path)
    os.makedirs(d, exist_ok=True)
    tmp = "%s.tmp.%d" % (path, os.getpid())
    lines = []
    for r in rows:
        lines.append("\t".join([
            sanitize_field(r["key"]),
            r["state"],
            str(r["first_seen"]),
            str(r["last_attempt"]),
            str(r["attempts"]),
            str(r["alerted"]),
            sanitize_field(r.get("msg_id", "-")),
            sanitize_field(r.get("reason", "-")),
        ]))
    with open(tmp, "w", encoding="utf-8") as fh:
        fh.write("\n".join(lines) + ("\n" if lines else ""))
    os.replace(tmp, path)


def ledger_upsert(state_dir, row, warnings):
    path = ledger_path(state_dir)
    rows = ledger_read(path, warnings)
    out = []
    replaced = False
    for r in rows:
        if r["key"] == row["key"]:
            out.append(row)
            replaced = True
        else:
            out.append(r)
    if not replaced:
        out.append(row)
    ledger_write(path, out)


def context_path(state_dir):
    return os.path.join(state_dir, "post-merge-followup.context.json")


def context_load(state_dir):
    p = context_path(state_dir)
    if not os.path.isfile(p):
        return {}
    try:
        data = json.load(open(p, encoding="utf-8"))
        return data if isinstance(data, dict) else {}
    except Exception:
        return {}


def context_save(state_dir, key, commit, files, files_source, ticket_file="", trigger=""):
    if not key:
        return
    if files_source not in ("files", "commit") and not commit and not ticket_file and not trigger:
        return
    data = context_load(state_dir)
    entry = {}
    if commit:
        entry["commit"] = commit
    if files_source == "files":
        entry["files"] = list(files)
        entry["files_source"] = "files"
    if ticket_file:
        entry["ticket_file"] = ticket_file
    if trigger:
        entry["trigger"] = trigger
    data[key] = entry
    try:
        os.makedirs(state_dir, exist_ok=True)
        p = context_path(state_dir)
        tmp = "%s.tmp.%d" % (p, os.getpid())
        with open(tmp, "w", encoding="utf-8") as fh:
            json.dump(data, fh, ensure_ascii=False)
        os.replace(tmp, p)
    except OSError:
        pass


def lock_path(state_dir):
    return os.path.join(state_dir, ".post-merge-followup.lock")


def lock_started(lp):
    try:
        if os.path.isdir(lp):
            sf = os.path.join(lp, "started")
            if os.path.isfile(sf):
                try:
                    return int(open(sf, encoding="utf-8").read().strip())
                except Exception:
                    return int(os.path.getmtime(sf))
            return int(os.path.getmtime(lp))
        if os.path.isfile(lp):
            try:
                return int(open(lp, encoding="utf-8").read().strip())
            except Exception:
                return int(os.path.getmtime(lp))
    except OSError:
        return None
    return None


def acquire_lock(state_dir, now, warnings):
    try:
        os.makedirs(state_dir, exist_ok=True)
    except OSError as exc:
        warnings.append("state dir unwritable: %s" % exc)
        return False
    lp = lock_path(state_dir)
    ttl = 600
    wait_seconds = 15.0
    start_wall = time.time()
    while True:
        if not os.path.exists(lp):
            try:
                os.mkdir(lp)
                with open(os.path.join(lp, "started"), "w", encoding="utf-8") as fh:
                    fh.write(str(now) + "\n")
                return True
            except FileExistsError:
                pass
            except OSError:
                time.sleep(0.05)
                continue
        started = lock_started(lp)
        if started is not None and now - started >= ttl:
            try:
                if os.path.isdir(lp):
                    shutil.rmtree(lp, ignore_errors=True)
                else:
                    os.remove(lp)
            except OSError:
                pass
            warnings.append("stale lock recovered")
            continue
        if time.time() - start_wall > wait_seconds:
            return False
        time.sleep(0.05)


def release_lock(state_dir):
    lp = lock_path(state_dir)
    try:
        if os.path.isdir(lp):
            shutil.rmtree(lp, ignore_errors=True)
        elif os.path.isfile(lp):
            os.remove(lp)
    except OSError:
        pass


def send_handoff(ctx, result, check, key, trigger, from_arg, now, warnings):
    subject = build_subject(ctx, result)
    body = build_body(ctx, result, check, key, trigger)
    body_fd, body_path = tempfile.mkstemp(prefix="post-merge-followup-", suffix=".md")
    os.close(body_fd)
    try:
        with open(body_path, "w", encoding="utf-8") as fh:
            fh.write(body)
        orca_bin = os.environ.get("POST_MERGE_ORCA_BIN") or "orca"
        cmd = [
            orca_bin, "orchestration", "send",
            "--to", "bot:dev-butler",
            "--type", "handoff",
            "--subject", subject,
            "--body-file", body_path,
        ]
        if result["hit_c"] and result["c_items"]:
            cmd += ["--item", str(result["c_items"][0]["number"])]
        eff_from = from_arg
        if not eff_from and not os.environ.get("ORCA_AGENT_SESSION_ID") and not os.environ.get("ORCA_TERMINAL_HANDLE"):
            eff_from = "bot:ticket-watch"
        if eff_from:
            cmd += ["--from", eff_from]
        cmd += ["--json"]
        try:
            p = subprocess.run(cmd, capture_output=True, text=True, timeout=20)
        except FileNotFoundError:
            msg = "orca not found: %s" % orca_bin
            warnings.append("send failed: %s" % msg)
            return False, "-", "send-failed:orca-not-found"
        except subprocess.TimeoutExpired:
            warnings.append("send failed: timeout")
            return False, "-", "send-failed:timeout"
        except Exception as exc:
            warnings.append("send failed: %s" % exc)
            return False, "-", "send-failed:error"
        if p.returncode != 0:
            err = (p.stderr or p.stdout or "").strip().splitlines()
            detail = err[0][:120] if err else ""
            warnings.append("send failed rc=%s %s" % (p.returncode, detail))
            return False, "-", "send-failed:rc=%s" % p.returncode
        out_text = p.stdout or ""
        msg_id = ""
        ok = True
        try:
            data = json.loads(out_text)
        except Exception:
            data = None
            i = out_text.find("{")
            j = out_text.rfind("}")
            if i >= 0 and j > i:
                try:
                    data = json.loads(out_text[i:j + 1])
                except Exception:
                    data = None
        if isinstance(data, dict):
            if data.get("ok") is False:
                ok = False
                warnings.append("send failed: ok=false")
            for container in (data, data.get("result") if isinstance(data.get("result"), dict) else {}):
                if not isinstance(container, dict):
                    continue
                for k in ("messageId", "message_id", "id", "msg_id"):
                    v = container.get(k)
                    if isinstance(v, str) and v.startswith("msg_"):
                        msg_id = v
                        break
                if msg_id:
                    break
        if not msg_id:
            m = re.search(r"msg_[A-Za-z0-9_-]+", out_text)
            if m:
                msg_id = m.group(0)
        if not ok:
            return False, "-", "send-failed:rejected"
        if not msg_id:
            msg_id = "msg-local-%s" % now
        return True, msg_id, "-"
    finally:
        try:
            os.remove(body_path)
        except OSError:
            pass


def emit_text(fields, actions=None, warnings=None, alert_line=None):
    for k, v in fields:
        if isinstance(v, bool):
            s = "true" if v else "false"
        elif v is None:
            s = "-"
        elif isinstance(v, (list, tuple)):
            s = ",".join(str(x) for x in v)
        else:
            s = str(v)
        s = s.replace("\n", " ").replace("\t", " ")
        sys.stdout.write("%s=%s\n" % (k, s))
    if actions:
        for a in actions:
            sys.stdout.write("action=%s\n" % str(a).replace("\n", " "))
    if warnings:
        for w in warnings:
            sys.stdout.write("warn=WARN: %s\n" % str(w).replace("\n", " ").replace("\t", " "))
    if alert_line:
        sys.stdout.write("%s\n" % alert_line)
    if warnings:
        for w in warnings:
            sys.stderr.write("WARN: %s\n" % w)


def build_ctx(opts, project_path, slug, row, ticket_no_override="", ticket_file_override=""):
    warnings = []
    ticket_no = ticket_no_override or opts["ticket"]
    ticket_file = ticket_file_override or opts["ticket_file"]
    if ticket_file:
        ticket_abs = os.path.abspath(ticket_file)
        if not opts["ticket"] and not ticket_no:
            m = re.match(r"^(\d+)", os.path.basename(ticket_abs))
            if m:
                ticket_no = m.group(1).zfill(2)
        if not ticket_no:
            base = os.path.basename(ticket_abs)
            m = re.match(r"^(\d+)", base)
            if m:
                ticket_no = m.group(1).zfill(2)
            else:
                die("无法从 --ticket-file 文件名推出票号，请同时给 --ticket <NN>")
        ticket_error = not os.path.isfile(ticket_abs)
        ticket_text = ""
        if not ticket_error:
            try:
                ticket_text = open(ticket_abs, encoding="utf-8", errors="replace").read()
            except OSError:
                ticket_error = True
    else:
        ticket_abs = ""
        ticket_error = False
        ticket_text = ""
        found = find_ticket_file(project_path, ticket_no, None)
        if found:
            ticket_abs = os.path.abspath(found)
            try:
                ticket_text = open(ticket_abs, encoding="utf-8", errors="replace").read()
            except OSError:
                ticket_error = True
        else:
            ticket_error = True
    repo, repo_fallback = project_repo(project_path, row)

    # MR resolve
    mr_val = opts.get("mr") or ""
    mr_iid, mr_repo, mr_url = parse_mr_ref(mr_val)
    # ticket MR fallback
    ticket_mr_line = ""
    if ticket_text:
        mm = re.search(r"^\*\*MR:\*\*\s*(.*)$", ticket_text, re.MULTILINE)
        if mm:
            ticket_mr_line = mm.group(1).strip()
    if not mr_iid and ticket_mr_line:
        tiid, trepo, turl = parse_mr_ref(ticket_mr_line)
        if tiid:
            mr_iid, mr_repo, mr_url = tiid, trepo, turl
    if mr_iid:
        if not mr_repo:
            mr_repo = repo
        mr_token = "%s#%s" % (mr_repo, mr_iid)
    else:
        mr_token = ""

    if not ticket_file and mr_iid:
        found2 = find_ticket_file(project_path, ticket_no, mr_iid)
        if found2 and os.path.abspath(found2) != ticket_abs:
            ticket_abs = os.path.abspath(found2)
            try:
                ticket_text = open(ticket_abs, encoding="utf-8", errors="replace").read()
                ticket_error = False
            except OSError:
                ticket_error = True

    # commit resolve
    commit = opts.get("commit") or ""
    if commit:
        resolved = git_out(project_path, ["rev-parse", "--verify", "%s^{commit}" % commit])
        if resolved:
            commit = resolved
    if not mr_token and commit:
        mr_token = "commit:%s" % commit

    ticket_rel = ""
    if ticket_abs:
        try:
            rel = os.path.relpath(ticket_abs, project_path)
            if not rel.startswith(".."):
                ticket_rel = rel.replace("\\", "/")
        except ValueError:
            pass
    feature_slug = feature_slug_of(ticket_abs)
    if not feature_slug and ticket_text:
        mslug = re.search(r"\*\*Part of:\*\*\s*\.scratch/([^/\s]+)/", ticket_text)
        if not mslug:
            mslug = re.search(r"\.scratch/([^/\s]+)/issues/", ticket_text)
        if mslug:
            feature_slug = mslug.group(1)
    key = "%s|%s|%s" % (slug, ticket_no, mr_token) if mr_token and ticket_no else ""

    changed_files, files_source = read_changed_files(opts, project_path, warnings)
    ctx = {
        "path": project_path,
        "slug": slug,
        "row": row,
        "repo": repo,
        "repo_fallback": repo_fallback,
        "ticket_no": ticket_no,
        "ticket_abs": ticket_abs,
        "ticket_rel": ticket_rel,
        "ticket_text": ticket_text,
        "ticket_error": ticket_error,
        "feature_slug": feature_slug,
        "mr_iid": mr_iid,
        "mr_repo": mr_repo,
        "mr_url": mr_url,
        "mr_token": mr_token,
        "commit": commit,
        "changed_files": changed_files,
        "files_source": files_source,
        "key": key,
        "warnings": warnings,
    }
    return ctx


def common_eval_fields(ctx, result, followup, reason):
    hits = []
    if result["hit_a"]:
        hits.append("A")
    if result["hit_b"]:
        hits.append("B")
    if result["hit_c"]:
        hits.append("C")
    a_files = [h["file"] for h in result["a_hits"]]
    a_cats = []
    for h in result["a_hits"]:
        for c in h["categories"]:
            if c not in a_cats:
                a_cats.append(c)
    reason_a = "; ".join("%s(%s)" % (h["file"], ",".join(h["categories"])) for h in result["a_hits"]) if result["hit_a"] else "-"
    reason_b = " | ".join(result["b_lines"]) if result["hit_b"] else ("ticket-read-failed" if result.get("ticket_error") else "-")
    if result["hit_c"]:
        reason_c = "; ".join("#%d %s" % (it["number"], it["title"]) for it in result["c_items"])
    elif result["c_error"]:
        reason_c = "eval-error:item-list"
    else:
        reason_c = "-"
    c_items = [it["number"] for it in result["c_items"]]
    fields = [
        ("followup", followup),
        ("reason", reason or "-"),
        ("project", ctx["slug"]),
        ("project_path", ctx["path"]),
        ("ticket", ctx["ticket_no"]),
        ("ticket_file", ctx["ticket_abs"] or "-"),
        ("mr_token", ctx["mr_token"] or "-"),
        ("mr", ctx["mr_iid"] or "-"),
        ("commit", ctx["commit"] or "-"),
        ("changed_files", len(ctx["changed_files"])),
        ("key", ctx["key"] or "-"),
        ("hit_a", result["hit_a"]),
        ("hit_b", result["hit_b"]),
        ("hit_c", result["hit_c"]),
        ("hit", result["hit"]),
        ("hits", hits),
        ("reason_a", reason_a),
        ("reason_b", reason_b),
        ("reason_c", reason_c),
        ("a_files", a_files),
        ("a_categories", a_cats),
        ("b_lines", result["b_lines"]),
        ("c_items", c_items),
        ("item", c_items[0] if c_items else "-"),
        ("c_status", "error" if result["c_error"] else "ok"),
        ("c_error", ("eval-error:item-list" if result["c_error"] else "-")),
    ]
    return fields, hits, c_items


def check_fields(check):
    return [
        ("check_status", check["status"]),
        ("check_summary", check["summary"]),
        ("check_drift", check["drift"]),
        ("check_missing", check["missing"]),
        ("check_watchers", check["watchers"]),
    ]


def json_payload(ctx, result, fields, check=None, extra=None):
    d = {k: v for k, v in fields}
    d["hit"] = bool(result["hit"]) if result else False
    d["a_hits"] = result["a_hits"] if result else []
    d["b_lines"] = result["b_lines"] if result else []
    d["c_items"] = result["c_items"] if result else []
    d["actions"] = result["actions"] if result else []
    if check:
        d["check"] = check
    if extra:
        d.update(extra)
    return d


def cmd_evaluate(ctx, opts, warnings):
    result = evaluate_all(ctx, warnings)
    warning_list = ctx["warnings"]
    es = error_step_for(result)
    check = None
    if result["hit"] or (result["c_error"] and (result["hit_a"] or result["hit_b"])):
        check = find_sync_and_run_check(ctx["path"])
    if es:
        followup = "error"
        reason = "eval-error:%s" % es
    elif result["hit"]:
        followup = "hit"
        reason = "-"
    else:
        followup = "noop"
        reason = "no-hit"
    fields, hits, c_items = common_eval_fields(ctx, result, followup, reason)
    if check:
        fields += check_fields(check)
    else:
        fields += [("check_status", "skipped"), ("check_summary", "-"), ("check_drift", 0), ("check_missing", 0), ("check_watchers", [])]
    if opts["json"]:
        d = json_payload(ctx, result, fields, check)
        d["actions"] = result["actions"]
        if warning_list:
            d["warnings"] = warning_list
        print(json.dumps(d, ensure_ascii=False, indent=2))
    else:
        emit_text(fields, actions=result["actions"], warnings=warning_list)
    return 0


def try_finish_resolved(state_dir, key, existing, now, warnings, alert_state=None):
    row = dict(existing)
    row["state"] = "sent"
    row["reason"] = "resolved-on-retry"
    row["last_attempt"] = now
    row["attempts"] = int(existing["attempts"]) + 1
    row["msg_id"] = existing.get("msg_id") or "-"
    ledger_upsert(state_dir, row, warnings)
    return row


def alert_if_needed(first_seen, alerted, now, key, attempts, reason, extra_fields=None):
    age = now - int(first_seen)
    if age >= 900 and str(alerted) != "1":
        return "ALERT post-merge-followup pending key=%s age=%ss attempts=%s reason=%s" % (key, age, attempts, reason), "1"
    return None, str(alerted)


def process_hit_send(state_dir, ctx, result, existing, now, trigger, from_arg, warnings):
    key = ctx["key"]
    first_seen = int(existing["first_seen"]) if existing else now
    prev_attempts = int(existing["attempts"]) if existing else 0
    attempts = prev_attempts + 1
    alerted = existing["alerted"] if existing else "0"
    # write sending row before sending
    sending_row = {
        "key": key,
        "state": "sending",
        "first_seen": first_seen,
        "last_attempt": now,
        "attempts": attempts,
        "alerted": alerted,
        "msg_id": "-",
        "reason": "-",
    }
    ledger_upsert(state_dir, sending_row, warnings)
    check = find_sync_and_run_check(ctx["path"])
    ok, msg_id, fail_reason = send_handoff(ctx, result, check, key, trigger, from_arg, now, warnings)
    if ok:
        row = dict(sending_row)
        row["state"] = "sent"
        row["msg_id"] = msg_id
        row["reason"] = "-"
        row["last_attempt"] = now
        ledger_upsert(state_dir, row, warnings)
        return "sent", row, fail_reason, check
    ticket_file_val = ctx.get("ticket_rel") or ctx.get("ticket_abs") or ""
    context_save(state_dir, key, ctx["commit"], ctx["changed_files"], ctx["files_source"], ticket_file_val, trigger)
    row = dict(sending_row)
    row["state"] = "pending"
    row["msg_id"] = "-"
    row["reason"] = fail_reason
    row["last_attempt"] = now
    alert_line, new_alerted = alert_if_needed(first_seen, alerted, now, key, attempts, fail_reason)
    row["alerted"] = new_alerted
    ledger_upsert(state_dir, row, warnings)
    return "pending", row, alert_line, check


def cmd_notify(ctx, opts, warnings):
    now = now_epoch()
    key = ctx["key"]
    state_dir = get_state_dir(ctx["path"])
    # fast path: sent -> duplicate, no evaluation needed
    if key and os.path.isfile(ledger_path(state_dir)):
        pre_rows = ledger_read(ledger_path(state_dir), warnings)
        pre = ledger_find(pre_rows, key)
        if pre and pre["state"] == "sent":
            result = {"hit_a": False, "a_hits": [], "hit_b": False, "b_lines": [], "hit_c": False,
                      "c_items": [], "c_error": False, "ticket_error": False, "actions": [], "hit": False}
            fields, _, _ = common_eval_fields(ctx, result, "duplicate", "already-sent")
            fields += [("state", "sent"), ("attempts", pre["attempts"]), ("msg_id", pre["msg_id"]), ("key", key)]
            if opts["json"]:
                print(json.dumps(json_payload(ctx, result, fields, extra={"state": "sent", "msg_id": pre["msg_id"]}), ensure_ascii=False, indent=2))
            else:
                emit_text(fields, warnings=ctx["warnings"])
            return 0

    result = evaluate_all(ctx, warnings)
    # if no key: cannot dedupe; evaluate only
    if not key:
        es = error_step_for(result)
        if es:
            fields, _, _ = common_eval_fields(ctx, result, "error", "eval-error:%s" % es)
            if opts["json"]:
                print(json.dumps(json_payload(ctx, result, fields), ensure_ascii=False, indent=2))
            else:
                emit_text(fields, actions=result["actions"], warnings=ctx["warnings"])
            return 0
        if not result["hit"]:
            fields, _, _ = common_eval_fields(ctx, result, "noop", "no-hit")
            if opts["json"]:
                print(json.dumps(json_payload(ctx, result, fields), ensure_ascii=False, indent=2))
            else:
                emit_text(fields, actions=result["actions"], warnings=ctx["warnings"])
            return 0
        ctx["warnings"].append("cannot derive dedup key (no MR and no commit)")
        fields, _, _ = common_eval_fields(ctx, result, "error", "no-dedup-key")
        if opts["json"]:
            print(json.dumps(json_payload(ctx, result, fields), ensure_ascii=False, indent=2))
        else:
            emit_text(fields, actions=result["actions"], warnings=ctx["warnings"])
        return 0

    es = error_step_for(result)
    hit = result["hit"]

    # Evaluate quick-skip states without lock
    if os.path.isfile(ledger_path(state_dir)):
        pre_rows = ledger_read(ledger_path(state_dir), warnings)
        pre = ledger_find(pre_rows, key)
        if pre:
            if pre["state"] == "sending" and now - pre["last_attempt"] < 600:
                fields, _, _ = common_eval_fields(ctx, result, "duplicate", "sending-in-flight")
                fields += [("state", "sending"), ("attempts", pre["attempts"]), ("msg_id", pre["msg_id"])]
                if opts["json"]:
                    print(json.dumps(json_payload(ctx, result, fields, extra={"state": "sending"}), ensure_ascii=False, indent=2))
                else:
                    emit_text(fields, warnings=ctx["warnings"])
                return 0
            if pre["state"] == "pending" and now - pre["last_attempt"] < 60:
                fields, _, _ = common_eval_fields(ctx, result, "pending", "backoff")
                fields += [("state", "pending"), ("attempts", pre["attempts"]), ("msg_id", pre["msg_id"])]
                if opts["json"]:
                    print(json.dumps(json_payload(ctx, result, fields, extra={"state": "pending"}), ensure_ascii=False, indent=2))
                else:
                    emit_text(fields, warnings=ctx["warnings"])
                return 0

    if not es and not hit:
        pre = None
        if os.path.isfile(ledger_path(state_dir)):
            pre = ledger_find(ledger_read(ledger_path(state_dir), warnings), key)
        if not pre or pre["state"] not in ("pending", "sending"):
            fields, _, _ = common_eval_fields(ctx, result, "noop", "no-hit")
            if opts["json"]:
                print(json.dumps(json_payload(ctx, result, fields), ensure_ascii=False, indent=2))
            else:
                emit_text(fields, actions=result["actions"], warnings=ctx["warnings"])
            return 0

    # need lock for state transitions/send
    if not acquire_lock(state_dir, now, ctx["warnings"]):
        fields, _, _ = common_eval_fields(ctx, result, "duplicate", "lock-busy")
        if opts["json"]:
            print(json.dumps(json_payload(ctx, result, fields), ensure_ascii=False, indent=2))
        else:
            emit_text(fields, warnings=ctx["warnings"])
        return 0
    try:
        rows = ledger_read(ledger_path(state_dir), warnings)
        existing = ledger_find(rows, key)
        if existing and existing["state"] == "sent":
            fields, _, _ = common_eval_fields(ctx, result, "duplicate", "already-sent")
            fields += [("state", "sent"), ("attempts", existing["attempts"]), ("msg_id", existing["msg_id"])]
            if opts["json"]:
                print(json.dumps(json_payload(ctx, result, fields, extra={"state": "sent"}), ensure_ascii=False, indent=2))
            else:
                emit_text(fields, warnings=ctx["warnings"])
            return 0
        if existing and existing["state"] == "sending" and now - existing["last_attempt"] < 600:
            fields, _, _ = common_eval_fields(ctx, result, "duplicate", "sending-in-flight")
            fields += [("state", "sending"), ("attempts", existing["attempts"]), ("msg_id", existing["msg_id"])]
            if opts["json"]:
                print(json.dumps(json_payload(ctx, result, fields, extra={"state": "sending"}), ensure_ascii=False, indent=2))
            else:
                emit_text(fields, warnings=ctx["warnings"])
            return 0
        if existing and existing["state"] == "pending" and now - existing["last_attempt"] < 60:
            fields, _, _ = common_eval_fields(ctx, result, "pending", "backoff")
            fields += [("state", "pending"), ("attempts", existing["attempts"]), ("msg_id", existing["msg_id"])]
            if opts["json"]:
                print(json.dumps(json_payload(ctx, result, fields, extra={"state": "pending"}), ensure_ascii=False, indent=2))
            else:
                emit_text(fields, warnings=ctx["warnings"])
            return 0

        # eval-error path
        if es:
            reason = "eval-error:%s" % es
            first_seen = int(existing["first_seen"]) if existing else now
            attempts = (int(existing["attempts"]) if existing else 0) + 1
            alerted = existing["alerted"] if existing else "0"
            alert_line, new_alerted = alert_if_needed(first_seen, alerted, now, key, attempts, reason)
            row = {
                "key": key,
                "state": "pending",
                "first_seen": first_seen,
                "last_attempt": now,
                "attempts": attempts,
                "alerted": new_alerted,
                "msg_id": existing.get("msg_id", "-") if existing else "-",
                "reason": reason,
            }
            ledger_upsert(state_dir, row, ctx["warnings"])
            ticket_file_val = ctx.get("ticket_rel") or ctx.get("ticket_abs") or ""
            context_save(state_dir, key, ctx["commit"], ctx["changed_files"], ctx["files_source"], ticket_file_val, opts["trigger"])
            if reason:
                ctx["warnings"].append("evaluation failed: %s" % reason)
            fields, _, _ = common_eval_fields(ctx, result, "pending", reason)
            fields += [("state", "pending"), ("attempts", attempts), ("msg_id", row["msg_id"]), ("ledger", ledger_path(state_dir))]
            if opts["json"]:
                d = json_payload(ctx, result, fields, extra={"state": "pending", "msg_id": row["msg_id"], "alert": alert_line})
                print(json.dumps(d, ensure_ascii=False, indent=2))
            else:
                emit_text(fields, actions=result["actions"], warnings=ctx["warnings"], alert_line=alert_line)
            return 0

        # no hit but existing pending/stale sending -> resolved-on-retry
        if not hit:
            if existing and existing["state"] in ("pending", "sending"):
                row = try_finish_resolved(state_dir, key, existing, now, ctx["warnings"])
                fields, _, _ = common_eval_fields(ctx, result, "resolved", "resolved-on-retry")
                fields += [("state", "sent"), ("attempts", row["attempts"]), ("msg_id", row["msg_id"])]
                if opts["json"]:
                    print(json.dumps(json_payload(ctx, result, fields, extra={"state": "sent"}), ensure_ascii=False, indent=2))
                else:
                    emit_text(fields, actions=result["actions"], warnings=ctx["warnings"])
                return 0
            fields, _, _ = common_eval_fields(ctx, result, "noop", "no-hit")
            if opts["json"]:
                print(json.dumps(json_payload(ctx, result, fields), ensure_ascii=False, indent=2))
            else:
                emit_text(fields, actions=result["actions"], warnings=ctx["warnings"])
            return 0

        # hit -> send
        status, row, extra, check = process_hit_send(state_dir, ctx, result, existing, now, opts["trigger"], opts["from"], ctx["warnings"])
        fields, _, _ = common_eval_fields(ctx, result, status, row.get("reason") if status == "pending" else "-")
        fields += [("state", row["state"]), ("attempts", row["attempts"]), ("msg_id", row["msg_id"])]
        fields += check_fields(check)
        alert_line = extra if status == "pending" else None
        if opts["json"]:
            d = json_payload(ctx, result, fields, check, extra={"state": row["state"], "msg_id": row["msg_id"], "attempts": row["attempts"], "alert": alert_line})
            print(json.dumps(d, ensure_ascii=False, indent=2))
        else:
            emit_text(fields, actions=result["actions"], warnings=ctx["warnings"], alert_line=alert_line)
        return 0
    finally:
        release_lock(state_dir)


def parse_retry_key(key):
    parts = key.split("|")
    if len(parts) < 3:
        return None
    slug = parts[0]
    ticket_no = parts[1]
    token = "|".join(parts[2:])
    if not re.match(r"^\d+$", ticket_no):
        return None
    if not token:
        return None
    return slug, ticket_no, token


def parse_token(token):
    if token.startswith("commit:"):
        return None, token[len("commit:"):]
    if "#" in token:
        return token.rsplit("#", 1)[1], ""
    return None, ""


def build_retry_ctx(project_path, slug, row, ticket_no, token, state_dir, warnings):
    mr_iid, commit = parse_token(token)
    ctxdata = context_load(state_dir).get(row["key"], {}) or {}
    if not commit and isinstance(ctxdata.get("commit"), str):
        commit = ctxdata["commit"]
    ticket_file_arg = ""
    saved_ticket = ctxdata.get("ticket_file")
    if isinstance(saved_ticket, str) and saved_ticket:
        cand = saved_ticket if os.path.isabs(saved_ticket) else os.path.join(project_path, saved_ticket)
        if os.path.isfile(cand):
            ticket_file_arg = os.path.abspath(cand)
    trigger = ctxdata.get("trigger")
    if trigger not in ("merge", "watch"):
        trigger = "watch"
    opts = {
        "project": project_path,
        "ticket": ticket_no,
        "ticket_file": ticket_file_arg,
        "mr": mr_iid or "",
        "commit": commit or "",
        "files": None,
        "trigger": trigger,
        "from": "",
        "json": False,
    }
    ctx = build_ctx(opts, project_path, slug, None, ticket_no_override=ticket_no, ticket_file_override=ticket_file_arg)
    ctx["trigger"] = trigger
    ctx["key"] = row["key"]
    ctx["mr_token"] = token
    if not ctx["mr_iid"] and mr_iid:
        ctx["mr_iid"] = mr_iid
    if not ctx["mr_url"]:
        ctx["mr_url"] = ctx.get("mr_url") or ""
    if isinstance(ctxdata.get("files"), list):
        ctx["changed_files"] = [str(x) for x in ctxdata["files"]]
        ctx["files_source"] = "files"
        ctx["warnings"] = [w for w in ctx["warnings"] if not w.startswith("no changed files source")]
    return ctx


def cmd_retry_pending(opts, project_path, slug, row, warnings):
    now = now_epoch()
    state_dir = get_state_dir(project_path)
    path = ledger_path(state_dir)
    rows = ledger_read(path, warnings)
    due = []
    for r in rows:
        if r["state"] == "pending" and now - r["last_attempt"] >= 60:
            due.append(r)
        elif r["state"] == "sending" and now - r["last_attempt"] >= 600:
            due.append(r)
    if not due:
        fields = [("followup", "noop"), ("reason", "no-due"), ("project", slug), ("project_path", project_path), ("processed", 0)]
        if opts["json"]:
            print(json.dumps({"followup": "noop", "reason": "no-due", "project": slug, "processed": 0}, ensure_ascii=False, indent=2))
        else:
            emit_text(fields, warnings=warnings)
        return 0
    if not acquire_lock(state_dir, now, warnings):
        fields = [("followup", "duplicate"), ("reason", "lock-busy"), ("project", slug), ("project_path", project_path), ("processed", 0)]
        if opts["json"]:
            print(json.dumps({"followup": "duplicate", "reason": "lock-busy", "project": slug}, ensure_ascii=False, indent=2))
        else:
            emit_text(fields, warnings=warnings)
        return 0
    results_json = []
    try:
        rows = ledger_read(path, warnings)
        # process due keys
        seen_keys = []
        for r in rows:
            if r["state"] == "pending" and now - r["last_attempt"] >= 60:
                if r["key"] not in seen_keys:
                    seen_keys.append(r["key"])
            elif r["state"] == "sending" and now - r["last_attempt"] >= 600:
                if r["key"] not in seen_keys:
                    seen_keys.append(r["key"])
        for key in seen_keys:
            rows = ledger_read(path, warnings)
            existing = ledger_find(rows, key)
            if not existing:
                continue
            if existing["state"] == "pending" and now - existing["last_attempt"] < 60:
                continue
            if existing["state"] == "sending" and now - existing["last_attempt"] < 600:
                continue
            parsed = parse_retry_key(key)
            if not parsed:
                warnings.append("ledger key malformed, skipped: %s" % key)
                continue
            kslug, ticket_no, token = parsed
            ctx = build_retry_ctx(project_path, slug, existing, ticket_no, token, state_dir, warnings)
            ctx_warnings = ctx["warnings"]
            result = evaluate_all(ctx, ctx_warnings)
            es = error_step_for(result)
            if es:
                reason = "eval-error:%s" % es
                first_seen = existing["first_seen"]
                attempts = int(existing["attempts"]) + 1
                alerted = existing["alerted"]
                alert_line, new_alerted = alert_if_needed(first_seen, alerted, now, key, attempts, reason)
                newrow = dict(existing)
                newrow.update({"state": "pending", "last_attempt": now, "attempts": attempts, "alerted": new_alerted, "reason": reason})
                ledger_upsert(state_dir, newrow, warnings)
                if reason:
                    warnings.append("evaluation failed: %s" % reason)
                fields, _, _ = common_eval_fields(ctx, result, "pending", reason)
                fields += [("state", "pending"), ("attempts", attempts), ("msg_id", newrow.get("msg_id") or "-"), ("key", key)]
                if opts["json"]:
                    results_json.append(json_payload(ctx, result, fields, extra={"state": "pending", "msg_id": newrow.get("msg_id"), "alert": alert_line}))
                else:
                    emit_text(fields, actions=result["actions"], warnings=ctx_warnings, alert_line=alert_line)
                continue
            if not result["hit"]:
                newrow = try_finish_resolved(state_dir, key, existing, now, warnings)
                fields, _, _ = common_eval_fields(ctx, result, "resolved", "resolved-on-retry")
                fields += [("state", "sent"), ("attempts", newrow["attempts"]), ("msg_id", newrow["msg_id"]), ("key", key)]
                if opts["json"]:
                    results_json.append(json_payload(ctx, result, fields, extra={"state": "sent"}))
                else:
                    emit_text(fields, actions=result["actions"], warnings=ctx_warnings)
                continue
            status, newrow, extra, check = process_hit_send(state_dir, ctx, result, existing, now, ctx.get("trigger") or opts["trigger"], opts["from"], warnings)
            fields, _, _ = common_eval_fields(ctx, result, status, newrow.get("reason") if status == "pending" else "-")
            fields += [("state", newrow["state"]), ("attempts", newrow["attempts"]), ("msg_id", newrow["msg_id"]), ("key", key)]
            fields += check_fields(check)
            alert_line = extra if status == "pending" else None
            if opts["json"]:
                results_json.append(json_payload(ctx, result, fields, check, extra={"state": newrow["state"], "msg_id": newrow["msg_id"], "alert": alert_line}))
            else:
                emit_text(fields, actions=result["actions"], warnings=ctx_warnings, alert_line=alert_line)
        if opts["json"] and not results_json:
            print(json.dumps({"followup": "noop", "reason": "no-due", "project": slug}, ensure_ascii=False, indent=2))
        elif opts["json"] and len(results_json) == 1:
            flat = dict(results_json[0])
            flat["results"] = results_json
            print(json.dumps(flat, ensure_ascii=False, indent=2))
        elif opts["json"]:
            print(json.dumps({"followup": "retry", "project": slug, "results": results_json}, ensure_ascii=False, indent=2))
        return 0
    finally:
        release_lock(state_dir)


def main():
    cmd, opts = parse_args(sys.argv[1:])
    now_epoch()  # validate POST_MERGE_NOW early
    project_path, slug, row = resolve_project(opts["project"])
    warnings = []

    if cmd == "retry-pending":
        return cmd_retry_pending(opts, project_path, slug, row, warnings)

    ctx = build_ctx(opts, project_path, slug, row)
    warnings = ctx["warnings"]
    if cmd == "evaluate":
        return cmd_evaluate(ctx, opts, warnings)
    if cmd == "notify":
        return cmd_notify(ctx, opts, warnings)
    die("未知子命令：%s" % cmd)


if __name__ == "__main__":
    try:
        rc = main()
        sys.exit(0 if rc is None else rc)
    except SystemExit:
        raise
    except BrokenPipeError:
        sys.exit(0)
    except Exception as exc:
        # Unexpected internal error: report without changing caller flow (exit 0 per contract? use 2 only for env)
        sys.stderr.write("post-merge-followup.sh: internal error: %s\n" % exc)
        sys.exit(2)
PY
