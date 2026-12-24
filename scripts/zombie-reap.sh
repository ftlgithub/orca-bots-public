#!/usr/bin/env bash
# zombie-reap.sh —— 清理「turn 已结束、进程还活着并继续续租约」的僵尸会话。
#
# 背景（agent-runbook §8.1）：agent 进程归 daemon 管、turn 结束后不退出，会继续给自己
# 续 lease，UI 就一直显示「工作中」。锁与 worker 都是干净的，坏的是可观测性。
#
# 判定（全部满足才动手）：
#   lease.claimStatus = live
#   lastTurn.state = settled 且 settled 已超过 ZOMBIE_SETTLED_SECONDS（默认 1800）
#   ownerProcess.pid 存活，且命令行含 opencode
#   连续两次检查都命中（状态文件里上一次也在）——避免误杀刚收尾的会话
#
# 用法：zombie-reap.sh [--dry-run]
#   ZOMBIE_SETTLED_SECONDS  多久算僵尸，默认 1800
#   日志：~/.orca/runtime/zombie-reap.log    状态：~/.orca/runtime/zombie-reap.state
set -uo pipefail

DRY=0
[ "${1:-}" = "--dry-run" ] && DRY=1

python3 - "$DRY" <<'PY'
import json, os, signal, sqlite3, subprocess, sys, time

dry = sys.argv[1] == '1'
home = os.path.expanduser('~')
db_path = os.path.join(home, 'Library/Application Support/orca/agent-session-domain.db')
state_path = os.path.join(home, '.orca/runtime/zombie-reap.state')
log_path = os.path.join(home, '.orca/runtime/zombie-reap.log')
settled_seconds = int(os.environ.get('ZOMBIE_SETTLED_SECONDS', '1800'))

os.makedirs(os.path.dirname(log_path), exist_ok=True)

def log(line):
    stamp = time.strftime('%Y-%m-%d %H:%M:%S')
    with open(log_path, 'a', encoding='utf-8') as fh:
        fh.write(f'{stamp} {line}\n')

if not os.path.exists(db_path):
    log('skip: agent-session-domain.db 不存在')
    sys.exit(0)

try:
    con = sqlite3.connect('file:' + db_path + '?mode=ro', uri=True)
    rows = con.execute('select session_id, record_json from agent_session_records').fetchall()
except Exception as exc:
    log(f'skip: 读库失败 {exc}')
    sys.exit(0)

now_ms = time.time() * 1000
candidates = []
for sid, raw in rows:
    try:
        rec = json.loads(raw)
    except Exception:
        continue
    lease = rec.get('lease') or {}
    if lease.get('claimStatus') != 'live':
        continue
    turn = rec.get('lastTurn') or {}
    if turn.get('state') != 'settled':
        continue
    settled_at = turn.get('at')
    if not settled_at or now_ms - float(settled_at) < settled_seconds * 1000:
        continue
    pid = (lease.get('ownerProcess') or {}).get('pid')
    if not pid:
        continue
    try:
        os.kill(int(pid), 0)
    except OSError:
        continue
    try:
        cmd = subprocess.run(['ps', '-o', 'command=', '-p', str(pid)],
                             capture_output=True, text=True, timeout=5).stdout
    except Exception:
        cmd = ''
    if 'opencode' not in cmd:
        continue
    age = int((now_ms - float(settled_at)) / 1000 / 60)
    candidates.append({'session': sid, 'pid': int(pid), 'settled_minutes': age})

previous = set()
try:
    with open(state_path, encoding='utf-8') as fh:
        previous = set(json.load(fh).get('pids') or [])
except Exception:
    pass

confirmed = [c for c in candidates if c['pid'] in previous]
fresh = [c for c in candidates if c['pid'] not in previous]

if not candidates:
    log('no candidates')
else:
    log('candidates: ' + ', '.join(f"{c['session'][:8]} pid={c['pid']} {c['settled_minutes']}m" for c in candidates))
if fresh:
    log('defer (first sighting): ' + ', '.join(f"{c['session'][:8]} pid={c['pid']}" for c in fresh))

killed = []
for c in confirmed:
    if dry:
        log(f'dry-run would TERM {c["session"][:8]} pid={c["pid"]}')
        killed.append(c['pid'])
        continue
    try:
        os.kill(c['pid'], signal.SIGTERM)
        killed.append(c['pid'])
        log(f'TERM {c["session"][:8]} pid={c["pid"]} settled={c["settled_minutes"]}m')
    except OSError as exc:
        log(f'TERM failed {c["session"][:8]} pid={c["pid"]}: {exc}')

if killed and not dry:
    time.sleep(3)
    still = []
    for pid in killed:
        try:
            os.kill(pid, 0)
            still.append(pid)
        except OSError:
            pass
    if still:
        log('still alive after TERM: ' + ', '.join(str(p) for p in still))

try:
    with open(state_path, 'w', encoding='utf-8') as fh:
        json.dump({'checked_at': int(time.time()), 'pids': [c['pid'] for c in candidates]}, fh)
except Exception as exc:
    log(f'state write failed: {exc}')

sys.exit(0)
PY
