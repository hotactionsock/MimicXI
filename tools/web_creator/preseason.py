"""Pre-season rewards (2026-11-27): the bots kept for season 1.

Tiers, from the Hall of Fame (hall_of_fame.py) and the all-time leaderboards
(bots.py leaderboards):
    gold    a 1st place in the Hall of Fame             "Pre-season Pioneer"
    silver  a 2nd or 3rd place in the Hall of Fame      "Pre-season Contender"
    bronze  top 10 on an all-time leaderboard (not      "Pre-season Veteran"
            "Most defeats")
    raid    led a linkshell to an HNM first-kill place  "Pre-season Raid Leader"
            (the linkshell's place keeps its leader only - user: "dont count
            towards preservation except LS leader")
A bot holding any of these is kept for season 1: static - never sleeps
(server var WB_STATIC_<charid>, read by worldbots_lifecycle.lua), its name
and profile carried through the reset. Website flair: a frame by best tier
and the title (bot profile 'preseason').

    /api/bots/preseason   {'tiers': {...}, 'bots': [{charid, name, tier, title, raid_leader, reasons}]}
"""
import threading
import time

from flask import Blueprint, jsonify

from db import get_connection

preseason = Blueprint('preseason', __name__)

REFRESH_SEC = 600
BRONZE_TOP  = 10
SKIP_BOARDS = {'deaths'}
TIERS = {
    'gold':   {'rank': 1, 'title': 'Pre-season Pioneer'},
    'silver': {'rank': 2, 'title': 'Pre-season Contender'},
    'raid':   {'rank': 3, 'title': 'Pre-season Raid Leader'},
    'bronze': {'rank': 4, 'title': 'Pre-season Veteran'},
}

_lock  = threading.Lock()
_cache = {'at': 0.0, 'bots': {}}

_CREATE = ('CREATE TABLE IF NOT EXISTS world_bot_preseason ('
           ' charid INT UNSIGNED NOT NULL PRIMARY KEY, tier VARCHAR(8) NOT NULL, raid_leader TINYINT NOT NULL DEFAULT 0,'
           ' reasons VARCHAR(255) NOT NULL DEFAULT \'\', updated INT UNSIGNED NOT NULL)')


def compute(cur):
    """{charid: {tier, title, raid_leader, reasons}} - and writes who's static."""
    import hall_of_fame
    import bots as bots_mod
    hall_of_fame.refresh(cur)  # (places up to date first)

    out = {}

    def award(charid, tier, why):
        cur_ = out.setdefault(charid, {'tier': tier, 'raid_leader': False, 'reasons': []})
        if TIERS[tier]['rank'] < TIERS[cur_['tier']]['rank']:
            cur_['tier'] = tier
        if tier == 'raid':
            cur_['raid_leader'] = True
        if why not in cur_['reasons']:
            cur_['reasons'].append(why)

    cur.execute('SELECT milestone, place, charid, detail FROM world_bot_hall_of_fame WHERE season = ?', (hall_of_fame.SEASON,))
    labels = {mk: ml for _, _, ms in hall_of_fame.GROUPS for mk, ml in ms}
    for milestone, place, charid, detail in cur.fetchall():
        label = labels.get(milestone, milestone)
        if milestone.startswith('hnm_'):
            award(int(charid), 'raid', '{} - {} ({})'.format(label, detail or 'its linkshell', place))
        elif int(place) == 1:
            award(int(charid), 'gold', 'Hall of Fame 1st: ' + label)
        else:
            award(int(charid), 'silver', 'Hall of Fame {}: {}'.format('2nd' if int(place) == 2 else '3rd', label))

    boards = bots_mod.leaderboards(cur, period='all', limit=BRONZE_TOP)
    for board in boards.get('boards', []):
        if board.get('key') in SKIP_BOARDS:
            continue
        for e in board.get('entries', []):
            if int(e.get('rank') or 99) <= BRONZE_TOP:
                award(int(e['charid']), 'bronze', 'Top {} - {} (#{})'.format(BRONZE_TOP, board.get('label'), e.get('rank')))

    # Who's kept: the table, and the server var the world reads.
    cur.execute(_CREATE)
    now = int(time.time())
    cur.execute('SELECT charid FROM world_bot_preseason')
    before = {int(r[0]) for r in cur.fetchall()}
    for charid, r in out.items():
        r['title'] = TIERS[r['tier']]['title']
        cur.execute('INSERT INTO world_bot_preseason (charid, tier, raid_leader, reasons, updated) VALUES (?, ?, ?, ?, ?) '
                    'ON DUPLICATE KEY UPDATE tier = VALUES(tier), raid_leader = VALUES(raid_leader), reasons = VALUES(reasons), updated = VALUES(updated)',
                    (charid, r['tier'], 1 if r['raid_leader'] else 0, '; '.join(r['reasons'])[:255], now))
        cur.execute('INSERT INTO server_variables (name, value) VALUES (?, 1) ON DUPLICATE KEY UPDATE value = 1',
                    ('WB_STATIC_{}'.format(charid),))
    for charid in before - set(out):
        cur.execute('DELETE FROM world_bot_preseason WHERE charid = ?', (charid,))
        cur.execute('DELETE FROM server_variables WHERE name = ?', ('WB_STATIC_{}'.format(charid),))
    return out


def _refresh_in_background():
    conn = get_connection()
    cur  = conn.cursor()
    try:
        _cache['bots'] = compute(cur)
        _cache['at'] = time.time()
    finally:
        cur.close()
        conn.close()
        _lock.release()


def current(cur):
    """The last worked-out list - refreshed in the background when it's
    stale (the sums take ~5 s: a profile request paid it every 10 minutes)."""
    if time.time() - _cache['at'] >= REFRESH_SEC and _lock.acquire(blocking=False):
        threading.Thread(target=_refresh_in_background, daemon=True).start()
    return _cache['bots']


def of(cur, charid):
    """Its pre-season reward for its profile, or None."""
    try:
        r = current(cur).get(int(charid))
    except Exception:
        return None
    if not r:
        return None
    return {'tier': r['tier'], 'title': r.get('title') or TIERS[r['tier']]['title'], 'raid_leader': r['raid_leader'],
            'reasons': r['reasons']}


@preseason.route('/api/bots/preseason')
def api_preseason():
    conn = get_connection()
    cur  = conn.cursor()
    try:
        bots = current(cur)
        names = {}
        if bots:
            ids = list(bots)
            cur.execute('SELECT charid, charname FROM chars WHERE charid IN ({})'.format(','.join('?' * len(ids))), ids)
            names = {int(c): n for c, n in cur.fetchall()}
        rows = [{'charid': c, 'name': names.get(c, ''), **{k: v for k, v in r.items()}} for c, r in bots.items()]
        rows.sort(key=lambda r: (TIERS[r['tier']]['rank'], r['name']))
        return jsonify({'tiers': TIERS, 'bots': rows})
    finally:
        cur.close()
        conn.close()
