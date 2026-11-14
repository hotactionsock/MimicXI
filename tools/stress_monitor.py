"""Stress-test monitor: every 30s, how many bots are online (and the target),
xi_map's memory and CPU, slow SQL warnings since the last sample, and whether
xi_map restarted (map_supervisor.ps1). Prints a line and appends it to
log/stress-monitor.csv.

    tools/web_creator/.venv/Scripts/python tools/stress_monitor.py [seconds between samples]
"""
import csv
import os
import re
import subprocess
import sys
import time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, 'tools', 'web_creator'))
from db import get_connection  # noqa: E402

EVERY = int(sys.argv[1]) if len(sys.argv) > 1 else 30
MAP_LOG = os.path.join(ROOT, 'log', 'map-server.log')
OUT = os.path.join(ROOT, 'log', 'stress-monitor.csv')
SLOW = re.compile(rb'SQL query took (\d+)ms')


def xi_map():
    """(pid, working set MB, CPU seconds) or None."""
    ps = ('$p = Get-Process xi_map -ErrorAction SilentlyContinue | Select-Object -First 1; '
          'if ($p) { "{0} {1} {2}" -f $p.Id, [int]($p.WorkingSet64/1MB), [int]$p.CPU }')
    for _ in range(3):  # a probe can fail on a busy machine: only "down" if it's really gone
        out = subprocess.run(['powershell', '-NoProfile', '-Command', ps], capture_output=True, text=True).stdout.split()
        if len(out) == 3:
            return tuple(int(x) for x in out)
        listed = subprocess.run(['tasklist', '/FI', 'IMAGENAME eq xi_map.exe'], capture_output=True, text=True).stdout
        if 'xi_map.exe' not in listed:
            return None
    return None


def main():
    conn = get_connection()
    cur = conn.cursor()
    pos = os.path.getsize(MAP_LOG) if os.path.exists(MAP_LOG) else 0
    last = None
    new_file = not os.path.exists(OUT)
    with open(OUT, 'a', newline='') as f:
        w = csv.writer(f)
        if new_file:
            w.writerow(['time', 'online', 'target', 'total_bots', 'map_pid', 'map_mb', 'cpu_pct', 'slow_sql', 'worst_sql_ms', 'note'])
        print('time      online/target  bots  map MB  CPU%  slow SQL (worst)')
        while True:
            cur.execute('SELECT COUNT(*) FROM accounts_sessions s JOIN world_bots w ON w.charid = s.charid')
            online = cur.fetchone()[0]
            cur.execute('SELECT COUNT(*) FROM world_bots')
            total = cur.fetchone()[0]
            cur.execute("SELECT value FROM server_variables WHERE name = 'WB_POP_TARGET'")
            row = cur.fetchone()
            target = row[0] if row and row[0] else 'setting'

            slow, worst = 0, 0
            if os.path.exists(MAP_LOG):
                size = os.path.getsize(MAP_LOG)
                if size < pos:
                    pos = 0  # log rotated
                with open(MAP_LOG, 'rb') as log:
                    log.seek(pos)
                    for line in log:
                        m = SLOW.search(line)
                        if m:
                            slow += 1
                            worst = max(worst, int(m.group(1)))
                    pos = log.tell()

            proc, note, cpu = xi_map(), '', ''
            now = time.time()
            if proc is None:
                note = 'xi_map DOWN'
            elif last and last[0] == proc[0]:
                cpu = round((proc[2] - last[1]) / (now - last[2]) * 100 / os.cpu_count() * 1, 1)
            elif last:
                note = 'xi_map RESTARTED'
            if proc:
                last = (proc[0], proc[2], now)

            stamp = time.strftime('%H:%M:%S')
            w.writerow([stamp, online, target, total, proc[0] if proc else '', proc[1] if proc else '', cpu, slow, worst, note])
            f.flush()
            print('%s  %4d/%-7s %5d  %6s  %4s  %4d (%dms) %s' % (
                stamp, online, target, total, proc[1] if proc else '-', cpu, slow, worst, note), flush=True)
            time.sleep(EVERY)


if __name__ == '__main__':
    main()
