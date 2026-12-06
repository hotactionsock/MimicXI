"""Hall of Fame: the first three bots to reach each milestone - first to level
75, first level 75 of every job, first to 100 in a craft, first to beat 50
notorious monsters...

The places are kept for good in world_bot_hall_of_fame (with the bot's name
and look, so they survive a bot retiring - its log goes with it). They're
filled from the bots' activity log (world_bot_log), read incrementally from
where the last read stopped (world_bot_hall_meta 'last_id'); the first read
backfills everything still in the log. A place, once taken, never changes.

JSON (public, read-only):
    /api/bots/hall-of-fame      {'season', 'groups': [{key, label, milestones: [{key, label, entries}]}]}

SEASON tags every place: a new season starts its own Hall (the old one stays
in the table).
"""

import json
import threading
import time

from flask import Blueprint, jsonify

from db import get_connection

hall = Blueprint('hall_of_fame', __name__)

SEASON      = 1
PLACES      = 3
REFRESH_SEC = 30
CHUNK       = 50000  # log rows read per query

JOB_NAMES = [
    '', 'Warrior', 'Monk', 'White Mage', 'Black Mage', 'Red Mage', 'Thief', 'Paladin', 'Dark Knight',
    'Beastmaster', 'Bard', 'Ranger', 'Samurai', 'Ninja', 'Dragoon', 'Summoner', 'Blue Mage', 'Corsair',
    'Puppetmaster', 'Dancer', 'Scholar',
]
CRAFTS = [(49, 'Woodworking'), (50, 'Smithing'), (51, 'Goldsmithing'), (52, 'Clothcraft'),
          (53, 'Leathercraft'), (54, 'Bonecraft'), (55, 'Alchemy'), (56, 'Cooking')]
CRAFT_NAMES = dict(CRAFTS)

LEVELS     = (10, 30, 50, 60, 75)
ALL_JOBS   = len(JOB_NAMES) - 1  # every job, WAR to SCH
NM_COUNTS  = (1, 10, 50, 100)
CASKET_COUNTS = (1, 10, 100)
GOLD_CHEST = 4  # treasure casket data.chest: gold
CRAFT_GOAL = (60, 100)  # Craftsman; the cap

# HNMs a linkshell can be first to take (worldbots_endgame.lua NMS keys).
HNMS = [('king_arthro', 'King Arthro'), ('charybdis', 'Charybdis'), ('simurgh', 'Simurgh'), ('roc', 'Roc'),
        ('serket', 'Serket'), ('guivre', 'Guivre'), ('king_vinegarroon', 'King Vinegarroon'),
        ('adamantoise', 'Adamantoise'), ('behemoth', 'Behemoth'), ('fafnir', 'Fafnir'),
        ('byakko', 'Byakko'), ('genbu', 'Genbu'), ('seiryu', 'Seiryu'), ('suzaku', 'Suzaku'), ('kirin', 'Kirin')]
HNM_KEYS = {k for k, _ in HNMS}

# Lv 75 Relic shield, instrument, and weapons: (item_id, milestone_key, display_name).
RELICS = [
    (15070, 'aegis',         'Aegis (Shield)'),
    (18342, 'gjallarhorn',   'Gjallarhorn'),
    (18264, 'spharai',       'Spharai'),
    (18270, 'mandau',        'Mandau'),
    (18276, 'excalibur',     'Excalibur'),
    (18282, 'ragnarok',      'Ragnarok'),
    (18288, 'guttler',       'Guttler'),
    (18294, 'bravura',       'Bravura'),
    (18300, 'gungnir',       'Gungnir'),
    (18306, 'apocalypse',    'Apocalypse'),
    (18312, 'kikoku',        'Kikoku'),
    (18318, 'amanomurakumo', 'Amanomurakumo'),
    (18324, 'mjollnir',      'Mjollnir'),
    (18330, 'claustrum',     'Claustrum'),
    (18336, 'annihilator',   'Annihilator'),
    (18348, 'yoichinoyumi',  'Yoichinoyumi'),
]
RELIC_BY_ITEM = {iid: (key, name) for iid, key, name in RELICS}

# Shown in this order: (group key, group label, [(milestone key, label)]).
GROUPS = [
    ('levels', 'Levels', [('level_{}'.format(l), 'First to level {}'.format(l)) for l in LEVELS] +
                         [('all_75', 'First with every job at 75')]),
    ('crafting', 'Crafting', [('craft_60', 'First Craftsman (60 in a craft)'), ('craft_100', 'First to 100 in a craft')] +
                             [('craft_100_{}'.format(sid), 'First {} 100'.format(name)) for sid, name in CRAFTS]),
    ('jobs', 'First level 75 of each job', [('level_75_{}'.format(j), JOB_NAMES[j]) for j in range(1, len(JOB_NAMES))]),
    ('hunting', 'Notorious monsters', [('nm_1', 'First notorious monster beaten')] +
                                      [('nm_{}'.format(n), 'First to beat {} notorious monsters'.format(n)) for n in NM_COUNTS[1:]]),
    ('caskets', 'Gold treasure caskets', [('casket_1', 'First gold casket opened')] +
                                         [('casket_{}'.format(n), 'First to open {} gold caskets'.format(n)) for n in CASKET_COUNTS[1:]]),
    ('other', 'Firsts', [('merit', 'First merit raised'), ('linkshell', 'First linkshell founded')]),
    # (linkshells, 2026-11-27: the place goes to the linkshell - the leader who
    # called it is the one recorded, the shell's name the detail)
    ('hnm', 'HNM first kills (linkshells)', [('hnm_{}'.format(k), 'First to take {}'.format(n)) for k, n in HNMS]),
    ('relics', 'Relic weapons & shield', [('relic_any', 'First Relic completed')] +
                                         [('relic_{}'.format(k), 'First {}'.format(n)) for _, k, n in RELICS]),
]

_CREATE_TABLES = [
    'CREATE TABLE IF NOT EXISTS world_bot_hall_of_fame ('
    ' season SMALLINT UNSIGNED NOT NULL, milestone VARCHAR(32) NOT NULL, place TINYINT UNSIGNED NOT NULL,'
    ' charid INT UNSIGNED NOT NULL, charname VARCHAR(32) NOT NULL, race TINYINT UNSIGNED NOT NULL DEFAULT 0,'
    ' face TINYINT UNSIGNED NOT NULL DEFAULT 0, ts INT UNSIGNED NOT NULL, detail VARCHAR(64) NOT NULL DEFAULT \'\','
    ' PRIMARY KEY (season, milestone, place), UNIQUE KEY one_place (season, milestone, charid))',
    # Running counts the milestones need (NMs beaten, jobs at 75) and the read position.
    'CREATE TABLE IF NOT EXISTS world_bot_hall_counts ('
    ' season SMALLINT UNSIGNED NOT NULL, charid INT UNSIGNED NOT NULL, k VARCHAR(32) NOT NULL, n INT UNSIGNED NOT NULL,'
    ' PRIMARY KEY (season, charid, k))',
    'CREATE TABLE IF NOT EXISTS world_bot_hall_meta (k VARCHAR(32) NOT NULL PRIMARY KEY, v BIGINT NOT NULL)',
]

_lock       = threading.Lock()
_ready      = False
_last_check = 0.0


def _ensure(cur):
    global _ready
    if not _ready:
        for sql in _CREATE_TABLES:
            cur.execute(sql)
        _ready = True


class _Filler:
    """Takes places as the log is read, oldest first."""

    def __init__(self, cur):
        self.cur = cur
        cur.execute('SELECT milestone, charid FROM world_bot_hall_of_fame WHERE season = ?', (SEASON,))
        self.taken = {}
        for milestone, charid in cur.fetchall():
            self.taken.setdefault(milestone, set()).add(charid)
        self.who = {}
        import testers
        self.testers = testers.tester_ids(cur)  # (never in the Hall of Fame)

    def _identity(self, charid):
        if charid not in self.who:
            self.cur.execute('SELECT c.charname, COALESCE(l.race, 0), COALESCE(l.face, 0) FROM chars c '
                             'LEFT JOIN char_look l ON l.charid = c.charid WHERE c.charid = ?', (charid,))
            row = self.cur.fetchone()
            self.who[charid] = row if row else None
        return self.who[charid]

    def shell_name(self, lsid):
        self.cur.execute('SELECT name FROM linkshells WHERE linkshellid = ?', (lsid,))
        row = self.cur.fetchone()
        return row[0] if row else ''

    def full(self, milestone):
        return len(self.taken.get(milestone, ())) >= PLACES

    def take(self, milestone, charid, ts, detail=''):
        holders = self.taken.setdefault(milestone, set())
        if len(holders) >= PLACES or charid in holders or charid in self.testers:
            return
        who = self._identity(charid)
        if who is None:
            return
        self.cur.execute(
            'INSERT IGNORE INTO world_bot_hall_of_fame (season, milestone, place, charid, charname, race, face, ts, detail) '
            'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
            (SEASON, milestone, len(holders) + 1, charid, who[0], int(who[1] or 0), int(who[2] or 0), ts, detail[:64]))
        holders.add(charid)

    def bump(self, charid, key, by=1):
        """Adds to a running count; returns the new total."""
        if charid in self.testers:
            return 0
        self.cur.execute(
            'INSERT INTO world_bot_hall_counts (season, charid, k, n) VALUES (?, ?, ?, ?) '
            'ON DUPLICATE KEY UPDATE n = n + VALUES(n)', (SEASON, charid, key, by))
        self.cur.execute('SELECT n FROM world_bot_hall_counts WHERE season = ? AND charid = ? AND k = ?', (SEASON, charid, key))
        return int(self.cur.fetchone()[0])

    def has(self, charid, key):
        self.cur.execute('SELECT 1 FROM world_bot_hall_counts WHERE season = ? AND charid = ? AND k = ?', (SEASON, charid, key))
        return self.cur.fetchone() is not None


def _on_event(f, charid, ts, event, data):
    if event == 'level_up':
        level, job = int(data.get('level') or 0), int(data.get('job') or 0)
        job_name = JOB_NAMES[job] if 0 < job < len(JOB_NAMES) else ''
        for goal in LEVELS:
            if level == goal:
                f.take('level_{}'.format(goal), charid, ts, job_name)
        if level == 75 and job_name:
            f.take('level_75_{}'.format(job), charid, ts, job_name)
            key = 'j75_{}'.format(job)
            if not f.has(charid, key):
                f.bump(charid, key)
                if f.bump(charid, 'jobs75') == ALL_JOBS:
                    f.take('all_75', charid, ts)
    elif event == 'craft_skill':
        level, sid = int(data.get('level') or 0), int(data.get('skill_id') or 0)
        craft = CRAFT_NAMES.get(sid, data.get('craft') or '')
        for goal in CRAFT_GOAL:
            if level == goal:
                f.take('craft_{}'.format(goal), charid, ts, craft)
        if level == 100 and sid in CRAFT_NAMES:
            f.take('craft_100_{}'.format(sid), charid, ts, craft)
    elif event == 'nm_defeated':
        n = f.bump(charid, 'nm')
        if n in NM_COUNTS:
            f.take('nm_{}'.format(n), charid, ts, (data.get('nm') or '') if n == 1 else '')
    elif event == 'merit':
        f.take('merit', charid, ts)
    elif event == 'founded':
        f.take('linkshell', charid, ts)
    elif event == 'ls_event_ended':
        key = data.get('key') or ''
        if key in HNM_KEYS and str(data.get('outcome') or '').startswith('took'):
            # (one place per linkshell, whoever led that night)
            milestone, shell = 'hnm_{}'.format(key), f.shell_name(int(data.get('ls') or 0))
            f.cur.execute('SELECT 1 FROM world_bot_hall_of_fame WHERE season = ? AND milestone = ? AND detail = ?',
                          (SEASON, milestone, shell[:64]))
            if f.cur.fetchone() is None:
                f.take(milestone, charid, ts, shell)
    elif event == 'ls_relic_complete' or (event == 'ls_relic_stage' and int(data.get('stage') or 0) == 5):
        owner_id = int(data.get('charid') or charid)
        item_id  = int(data.get('item') or 0)
        shell    = f.shell_name(int(data.get('ls') or 0))
        relic    = RELIC_BY_ITEM.get(item_id)
        rname    = relic[1] if relic else 'Relic'
        detail   = '{} ({})'.format(rname, shell) if shell else rname
        f.take('relic_any', owner_id, ts, detail)
        if relic:
            f.take('relic_{}'.format(relic[0]), owner_id, ts, shell)
    elif event == 'casket':
        if int(data.get('chest') or 0) == GOLD_CHEST:
            n = f.bump(charid, 'gold_casket')
            if n in CASKET_COUNTS:
                f.take('casket_{}'.format(n), charid, ts, (data.get('zone') or '') if n == 1 else '')


# Tracks: (category, event) pairs read from the log, each from its own read
# position - a track added later backfills from the start of the log.
_TRACKS = {
    'last_id': {('craft', 'craft_skill'), ('combat', 'nm_defeated'), ('job', 'merit'),
                ('linkshell', 'founded')},
    'caskets': {('item', 'casket')},
    'levels':  {('level', 'level_up')},  # its own track since level 10 was added (backfilled)
    'hnm':     {('endgame', 'ls_event_ended')},  # (2026-11-27, backfilled)
    'relics':  {('endgame', 'ls_relic_complete'), ('endgame', 'ls_relic_stage')},
}


def refresh(cur):
    """Reads the log since the last read and takes any new places."""
    _ensure(cur)
    cur.execute('SELECT COALESCE(MAX(id), 0) FROM world_bot_log')
    top = int(cur.fetchone()[0])
    f   = None
    for track, events in _TRACKS.items():
        key = '{}_s{}'.format(track, SEASON)
        cur.execute('SELECT v FROM world_bot_hall_meta WHERE k = ?', (key,))
        row     = cur.fetchone()
        last_id = int(row[0]) if row else 0
        if top > last_id:
            f = f or _Filler(cur)
            _scan(cur, f, key, events, last_id, top)


def _scan(cur, f, key, pairs, last_id, top):
    categories = sorted({c for c, _ in pairs})
    events     = sorted({e for _, e in pairs})
    while last_id < top:
        upto = min(top, last_id + CHUNK)
        cur.execute(
            'SELECT id, charid, ts, category, event, data FROM world_bot_log WHERE id > ? AND id <= ? '
            'AND category IN ({}) AND event IN ({}) ORDER BY id'.format(','.join('?' * len(categories)), ','.join('?' * len(events))),
            (last_id, upto, *categories, *events))
        for _, charid, ts, category, event, data in cur.fetchall():
            if (category, event) not in pairs:
                continue
            try:
                parsed = json.loads(data) if data else {}
            except ValueError:
                parsed = {}
            _on_event(f, int(charid), int(ts), event, parsed if isinstance(parsed, dict) else {})
        last_id = upto
        cur.execute('INSERT INTO world_bot_hall_meta (k, v) VALUES (?, ?) ON DUPLICATE KEY UPDATE v = VALUES(v)',
                    (key, last_id))


def hall_of_fame(cur):
    cur.execute('SELECT h.milestone, h.place, h.charid, h.charname, h.race, h.face, h.ts, h.detail, '
                '(w.charid IS NOT NULL) FROM world_bot_hall_of_fame h LEFT JOIN world_bots w ON w.charid = h.charid '
                'WHERE h.season = ? ORDER BY h.milestone, h.place', (SEASON,))
    places = {}
    for milestone, place, charid, name, race, face, ts, detail, active in cur.fetchall():
        places.setdefault(milestone, []).append({
            'place': int(place), 'charid': int(charid), 'name': name, 'race': int(race), 'face': int(face),
            'ts': int(ts), 'detail': detail, 'retired': not active,
        })

    groups = []
    for key, label, milestones in GROUPS:
        groups.append({'key': key, 'label': label, 'milestones': [
            {'key': mkey, 'label': mlabel, 'entries': places.get(mkey, [])} for mkey, mlabel in milestones]})
    return {'season': SEASON, 'places': PLACES, 'groups': groups}


_LABELS = {mkey: (glabel, mlabel) for _, glabel, ms in GROUPS for mkey, mlabel in ms}


def honours_of(cur, charid):
    """The places one bot holds this season, best first - for its profile."""
    try:
        cur.execute('SELECT milestone, place, ts, detail FROM world_bot_hall_of_fame '
                    'WHERE season = ? AND charid = ? ORDER BY place, ts', (SEASON, charid))
        rows = cur.fetchall()
    except Exception:  # table not made yet (Hall of Fame never opened)
        return []
    out = []
    for milestone, place, ts, detail in rows:
        group, label = _LABELS.get(milestone, ('', milestone))
        if group == 'First level 75 of each job':
            label = 'First {} to 75'.format(label)
        out.append({'milestone': milestone, 'place': int(place), 'label': label, 'ts': int(ts), 'detail': detail})
    return out


def medals_of(cur, charids):
    """{charid: [golds, silvers, bronzes]} for the ones in the Hall of Fame - party flair."""
    charids = list(charids)
    if not charids:
        return {}
    try:
        cur.execute('SELECT charid, place, COUNT(*) FROM world_bot_hall_of_fame WHERE season = ? AND charid IN ({}) '
                    'GROUP BY charid, place'.format(','.join('?' * len(charids))), (SEASON, *charids))
        rows = cur.fetchall()
    except Exception:
        return {}
    out = {}
    for c, place, n in rows:
        if 1 <= place <= PLACES:
            out.setdefault(int(c), [0] * PLACES)[int(place) - 1] = int(n)
    return out


@hall.route('/api/bots/hall-of-fame')
def api_hall_of_fame():
    global _last_check
    conn = get_connection()
    cur  = conn.cursor()
    try:
        _ensure(cur)
        now = time.time()
        if now - _last_check >= REFRESH_SEC and _lock.acquire(blocking=False):
            try:
                _last_check = now
                refresh(cur)
            finally:
                _lock.release()
        return jsonify(hall_of_fame(cur))
    finally:
        cur.close()
        conn.close()
