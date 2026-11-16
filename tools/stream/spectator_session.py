"""Does the server still have a session for this character? (spectator.ps1)

    python spectator_session.py <character name>

Prints "online" (accounts_sessions has a row for it - logged in, or a session
the server hasn't dropped yet), "offline", or "error: ..." - one word for the
watchdog to read. Uses the website's database settings (tools/web_creator/db.py).
"""
import os
import sys

sys.path.insert(0, os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'web_creator'))

try:
    from db import get_connection

    conn = get_connection()
    cur = conn.cursor()
    cur.execute('SELECT 1 FROM accounts_sessions s INNER JOIN chars c ON c.charid = s.charid WHERE c.charname = ? LIMIT 1',
                (sys.argv[1],))
    print('online' if cur.fetchone() else 'offline')
    conn.close()
except Exception as e:  # (the watchdog treats this as "don't know": it waits)
    print('error: %s' % e)
