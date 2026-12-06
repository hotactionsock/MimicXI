"""Sponsors: accounts an admin trusts to direct one world bot each.

An admin assigns a sponsor to a bot, or an account creates its own bot
(bot_create.py) - up to BOTS_PER_ACCOUNT bots per account, one sponsor per bot. The sponsor can then, from the bot's page:
  * set its campaign - its "big goal" until done or 48 hours online: level a
    job, raise a craft, hunt notorious monsters, or train in a zone
  * make it play particular jobs
  * bring it online, send it to rest, keep it online
  * put it in a party with another bot, or ban it from partying with one
Every action is recorded (world_bot_sponsor_actions) and shown to the sponsor
and to admins, with what the server said back.

How actions reach the game: they're queued as "!worldbot sponsor ..." commands
in world_bot_commands, which the map server runs (console.py,
src/map/utils/botconsole.h, scripts/commands/worldbot.lua). A resting bot's
settings are char vars, written straight to the database here so they apply
when it logs in (scripts/globals/worldbots_campaign.lua documents them).

    GET    /api/bots/<charid>/sponsor            sponsor, campaign, controls (+ history for its sponsor / admins)
    POST   /api/bots/<charid>/sponsor/actions    {"action": ...} - its sponsor or an admin
    GET    /api/sponsor/options                  jobs, crafts, zones and bots for the sponsor forms
    GET    /api/sponsor/nms?q=leaping            NMs to hunt, matched by name ignoring case (nm_index.py)
    GET    /api/sponsor/nmdrops?q=bounding       items NMs drop, with the NMs that drop them (nm_index.py)
    GET    /api/me/sponsorship                   the bot the signed-in account sponsors (or null)
    GET    /api/console/sponsors                 admin: every sponsorship
    POST   /api/console/sponsors                 admin: {"account": login, "charid": n}
    DELETE /api/console/sponsors/<charid>        admin: end a sponsorship
"""
import os
import re
import time

from flask import Blueprint, jsonify, request, session

from db import get_connection
import console as console_module
import nm_index

sponsors = Blueprint('sponsors', __name__)

BAZAAR_MAX = 3
BUY_ORDERS = 3   # worldbots_ah.lua BUY_ORDERS  # bazaar requests a bot holds at once (worldbots_bazaar.lua REQUESTS)

JOB_ABBR = [
    '', 'WAR', 'MNK', 'WHM', 'BLM', 'RDM', 'THF', 'PLD', 'DRK', 'BST', 'BRD', 'RNG', 'SAM', 'NIN', 'DRG',
    'SMN', 'BLU', 'COR', 'PUP', 'DNC', 'SCH', 'GEO', 'RUN',
]
JOB_COLUMNS = [c.lower() for c in JOB_ABBR[1:]]
# Jobs the bot AI can play (worldbots_jobs.lua CAREER_WEIGHTS > 0) - pet jobs
# included (worldbots_pets.lua), GEO too (worldbots_geo.lua).
PLAYABLE_JOBS = ['WAR', 'MNK', 'WHM', 'BLM', 'RDM', 'THF', 'PLD', 'DRK', 'BST', 'BRD', 'RNG', 'SAM', 'NIN', 'DRG',
                 'SMN', 'BLU', 'COR', 'PUP', 'DNC', 'SCH', 'GEO', 'RUN']
CRAFTS = {49: 'Woodworking', 50: 'Smithing', 51: 'Goldsmithing', 52: 'Clothcraft',
          53: 'Leathercraft', 54: 'Bonecraft', 55: 'Alchemy', 56: 'Cooking'}

# Must match worldbots_campaign.lua.
KINDS = {1: 'level', 2: 'craft', 3: 'nm', 4: 'zone', 5: 'treasure', 6: 'farm', 7: 'story',
         8: 'merits', 9: 'gather', 10: 'fish', 11: 'gil'}
# A gathering campaign's HELM type (WB_C_A = xi.helmType, 0 = any, digging too).
HELM_TYPES = {0: 'any', 1: 'harvesting', 2: 'excavation', 3: 'logging', 4: 'mining'}
HELM_IDS = {token: hid for hid, token in HELM_TYPES.items()}
MAX_MERITS = 30
MAX_GATHER = 99
MAX_FISH = 99
MIN_GIL, MAX_GIL = 1000, 10000000
MERIT_LEVEL = 75
# A story campaign's category (WB_C_A; worldbots_quests.lua quests.CATEGORIES):
# token, what it's called, the nation rank it needs.
STORY_CATS = {1: ('nation', 'nation missions', 1), 2: ('zilart', 'Rise of the Zilart missions', 6),
              3: ('cop', 'Chains of Promathia missions', 3), 4: ('toau', 'Treasures of Aht Urhgan missions', 1),
              5: ('quests', 'quests', 1)}
STORY_CAT_IDS = {token: cid for cid, (token, _, _) in STORY_CATS.items()}
MAX_STORY = 10
KIND_IDS = {v: k for k, v in KINDS.items()}
CAP_ONLINE_SEC = 48 * 3600
MAX_JOB_LEVEL = 75
CRAFT_MAX_LEVEL = 100  # a campaign's craft becomes its main craft (worldbots_craft.lua: main up to 100)
MAX_NM_COUNT = 20
MAX_ZONE_HOURS = 24
MAX_CASKETS = 30
# A treasure hunt's casket grade (WB_C_A): token, what it's called.
GRADES = {1: ('any', 'treasure casket'), 2: ('locked', 'locked casket'), 3: ('gold', 'Gold casket')}
GRADE_IDS = {token: gid for gid, (token, _) in GRADES.items()}
SRC_SPONSOR = 1
CAMPAIGN_VARS = ['WB_C_KIND', 'WB_C_A', 'WB_C_B', 'WB_C_START', 'WB_C_TIME', 'WB_C_PROG', 'WB_C_SRC',
                 'WB_C_ITEM', 'WB_C_ITEM0',  # an NM hunt for an item: the item, and how many it owned at the start
                 'WB_C_NMAT', 'WB_C_NMSTATE', 'WB_C_NMDUE', 'WB_C_NMPID', 'WB_C_NMPSTATE', 'WB_C_NMPDUE',  # its live NM status
                 'WB_C_LP', 'WB_C_GOLD']  # a treasure hunt's limit points and Gold caskets

HISTORY_SHOWN = 40
QUEUE_MAX = 3   # worldbots_campaign.lua QUEUE_MAX: WB_CQ<i>_KIND/_A/_B/_ITEM/_SRC
WISH_MAX = 5    # ...WISH_MAX: WB_W<i>_ITEM/_MOB
Q_FIELDS = ('KIND', 'A', 'B', 'ITEM', 'SRC')
OWNED_AT_START = -1  # placeholder in an NM item hunt's offline vars: what it owns, counted when saved
NO_SECOND_CAREER = 99          # worldbots_jobs.lua NO_SECOND
CAREER_DB_KEY = 'world_bots.career_job'  # offline write: a column, not a char var
_NAME_SAFE = re.compile(r'[^A-Za-z0-9_-]')

_CREATE_TABLES = [
    'CREATE TABLE IF NOT EXISTS world_bot_sponsors ('
    '  accid      int(10) unsigned NOT NULL,'
    '  charid     int(10) unsigned NOT NULL,'
    "  granted_by varchar(32)      NOT NULL DEFAULT '',"
    '  granted_at int(10) unsigned NOT NULL,'
    "  kind       varchar(8)       NOT NULL DEFAULT 'granted',"
    '  PRIMARY KEY (charid),'
    '  KEY accid (accid)'
    ') ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci',
    'CREATE TABLE IF NOT EXISTS world_bot_sponsor_actions ('
    '  id         int(10) unsigned NOT NULL AUTO_INCREMENT,'
    '  ts         int(10) unsigned NOT NULL,'
    '  accid      int(10) unsigned NOT NULL,'
    "  account    varchar(32)      NOT NULL DEFAULT '',"
    '  charid     int(10) unsigned NOT NULL,'
    '  action     varchar(16)      NOT NULL,'
    "  detail     varchar(255)     NOT NULL DEFAULT '',"
    '  command_id int(10) unsigned NOT NULL DEFAULT 0,'
    '  PRIMARY KEY (id),'
    '  KEY charid (charid, id)'
    ') ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci',
    'CREATE TABLE IF NOT EXISTS account_bot_slots ('
    '  accid int(10) unsigned NOT NULL,'
    '  extra tinyint(3) unsigned NOT NULL DEFAULT 0,'
    '  PRIMARY KEY (accid)'
    ') ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci',
]
_tables_ready = False

# How many bots one account may sponsor - the ones it created and any an admin
# granted, together (asked for 2026-11-25: 3 per account).
BOTS_PER_ACCOUNT = 3
# Extra slots bought in the Shard shop (shop.py, 2026-12-03) - never past 6.
BOTS_HARD_CAP = 6
KIND_GRANTED = 'granted'  # an admin assigned the account an existing bot
KIND_CREATED = 'created'  # the account made the bot itself (bot_create.py)


def _migrate(cur):
    """The table before 2026-11-25 was one bot per account (PRIMARY KEY accid):
    re-key it to one row per bot, add `kind`. Safe to run every start."""
    cur.execute("SHOW COLUMNS FROM world_bot_sponsors LIKE 'kind'")
    if cur.fetchone() is None:
        cur.execute("ALTER TABLE world_bot_sponsors ADD COLUMN kind varchar(8) NOT NULL DEFAULT 'granted'")
    cur.execute("SHOW KEYS FROM world_bot_sponsors WHERE Key_name = 'PRIMARY'")
    if [r[4] for r in cur.fetchall()] == ['accid']:
        cur.execute('ALTER TABLE world_bot_sponsors DROP PRIMARY KEY, DROP INDEX charid,'
                    ' ADD PRIMARY KEY (charid), ADD KEY accid (accid)')


def _with_cursor(fn):
    global _tables_ready
    conn = get_connection()
    cur = conn.cursor()
    try:
        if not _tables_ready:
            for sql in _CREATE_TABLES + [console_module._CREATE_TABLE]:
                cur.execute(sql)
            _migrate(cur)
            _tables_ready = True
        return fn(cur)  # the connection autocommits (db.py)
    finally:
        cur.close()
        conn.close()


def _account_name():
    return _NAME_SAFE.sub('', str(session.get('username') or session.get('accid') or ''))[:32] or 'sponsor'


def _signed_in():
    return 'accid' in session


def _is_admin():
    return bool(session.get('is_admin', False))


def _sponsor_of(cur, charid):
    cur.execute('SELECT s.accid, a.login, s.granted_at, s.kind FROM world_bot_sponsors s'
                ' LEFT JOIN accounts a ON a.id = s.accid WHERE s.charid = ?', (charid,))
    row = cur.fetchone()
    return ({'accid': row[0], 'account': row[1] or 'account %d' % row[0], 'since': row[2], 'kind': row[3]}
            if row else None)


def sponsored_bots(cur, accid):
    """The bots an account sponsors, oldest sponsorship first."""
    cur.execute('SELECT s.charid, c.charname, s.kind, s.granted_at, st.mjob, st.mlvl,'
                ' (SELECT COUNT(*) FROM accounts_sessions x WHERE x.charid = s.charid),'
                ' st.sjob, st.slvl, cl.race, cl.face'
                ' FROM world_bot_sponsors s INNER JOIN chars c ON c.charid = s.charid'
                ' LEFT JOIN char_stats st ON st.charid = s.charid'
                ' LEFT JOIN char_look cl ON cl.charid = s.charid'
                ' WHERE s.accid = ? ORDER BY s.granted_at, s.charid', (accid,))
    abbr = lambda j: JOB_ABBR[j] if j and 0 < j < len(JOB_ABBR) else None
    return [{'charid': cid, 'name': name, 'kind': kind, 'since': since,
             'job': abbr(mjob), 'level': mlvl or 0, 'online': bool(online),
             'sub': abbr(sjob), 'sub_level': slvl or 0, 'race': race, 'face': face}
            for cid, name, kind, since, mjob, mlvl, online, sjob, slvl, race, face in cur.fetchall()]


def bot_limit(cur, accid):
    """How many bots this account may have: 3, plus slots bought, at most 6."""
    try:
        cur.execute('SELECT extra FROM account_bot_slots WHERE accid = ?', (accid,))
        row = cur.fetchone()
    except Exception:
        row = None  # (no table until the first page that creates it)
    return min(BOTS_HARD_CAP, BOTS_PER_ACCOUNT + (row[0] if row else 0))


def add_bot_slot(cur, accid):
    """One more slot; returns the new limit, or None at the hard cap."""
    if bot_limit(cur, accid) >= BOTS_HARD_CAP:
        return None
    cur.execute('INSERT INTO account_bot_slots (accid, extra) VALUES (?, 1)'
                ' ON DUPLICATE KEY UPDATE extra = extra + 1', (accid,))
    return bot_limit(cur, accid)


def sponsor_count(cur, accid):
    cur.execute('SELECT COUNT(*) FROM world_bot_sponsors WHERE accid = ?', (accid,))
    return cur.fetchone()[0]


def _is_bot(cur, charid):
    cur.execute('SELECT 1 FROM world_bots WHERE charid = ?', (charid,))
    return cur.fetchone() is not None


def _online(cur, charid):
    cur.execute('SELECT 1 FROM accounts_sessions WHERE charid = ?', (charid,))
    return cur.fetchone() is not None


def _vars(cur, charid, prefix):
    cur.execute("SELECT varname, value FROM char_vars WHERE charid = ? AND varname LIKE ?", (charid, prefix + '%'))
    return dict(cur.fetchall())


def _set_var(cur, charid, name, value):
    if value:
        cur.execute('INSERT INTO char_vars (charid, varname, value) VALUES (?, ?, ?)'
                    ' ON DUPLICATE KEY UPDATE value = VALUES(value)', (charid, name, int(value)))
    else:
        cur.execute('DELETE FROM char_vars WHERE charid = ? AND varname = ?', (charid, name))


def _zone_names(cur):
    cur.execute('SELECT zoneid, name FROM zone_settings')
    return {zid: (name or '').replace('_', ' ') for zid, name in cur.fetchall()}


# ── Campaign as stored (char vars) -> for display ────────────────────────────

def _main_level(cur, charid):
    cur.execute('SELECT mlvl FROM char_stats WHERE charid = ?', (charid,))
    row = cur.fetchone()
    return int(row[0] or 0) if row else None


def _nation_rank(cur, charid):
    cur.execute('SELECT c.nation, p.rank_sandoria, p.rank_bastok, p.rank_windurst FROM chars c '
                'LEFT JOIN char_profile p ON p.charid = c.charid WHERE c.charid = ?', (charid,))
    row = cur.fetchone()
    if not row or row[0] is None or row[0] > 2:
        return None
    return int(row[1 + row[0]] or 1)


def describe_campaign(kind, a, b, zone_names=None, nm_name=None, item_name=None):
    if kind == 6:
        what = item_name or 'an item'
        return 'Get %s from %s' % (what if b == 1 else '%d %s' % (b, what), nm_name or 'a chosen monster')
    if kind == 3 and item_name:
        what = item_name if b == 1 else '%d %s' % (b, item_name)
        return 'Get %s from %s' % (what, nm_name or 'a chosen NM')
    if kind == 1:
        return 'Level %s to %d' % (JOB_ABBR[a] if 0 < a < len(JOB_ABBR) else 'a job', b)
    if kind == 2:
        return 'Raise %s to %d' % (CRAFTS.get(a, 'a craft'), b)
    if kind == 3:
        if a > 0:
            name = nm_name or 'a chosen NM'
            return 'Beat %s' % name if b == 1 else 'Beat %s %d times' % (name, b)
        return 'Beat %d notorious monster%s' % (b, '' if b == 1 else 's')
    if kind == 5:
        what = GRADES.get(a, GRADES[1])[1]
        return 'Open %d %s%s' % (b, what, '' if b == 1 else 's')
    if kind == 7:
        what = STORY_CATS.get(a, STORY_CATS[1])[1]
        if b == 1:
            what = 'quest' if a == 5 else what.replace('missions', 'mission')
        return 'Complete %d %s' % (b, what)
    if kind == 4:
        zone = (zone_names or {}).get(a) or 'zone %d' % a
        return 'Train in %s for %d hour%s' % (zone, b, '' if b == 1 else 's')
    if kind == 8:
        return 'Earn %d merit point%s' % (b, '' if b == 1 else 's')
    if kind == 9:
        how = HELM_TYPES.get(a, 'any')
        return 'Gather %d item%s%s' % (b, '' if b == 1 else 's', '' if how == 'any' else ' by ' + how)
    if kind == 10:
        return 'Catch %d fish' % b
    if kind == 11:
        return 'Earn {:,} gil'.format(b)
    return ''


def _campaign(cur, charid):
    v = _vars(cur, charid, 'WB_C_')
    kind = v.get('WB_C_KIND', 0)
    if kind not in KINDS:
        return None

    a, b, prog = v.get('WB_C_A', 0), v.get('WB_C_B', 0), v.get('WB_C_PROG', 0)
    current = 0
    if kind == 1 and 0 < a < len(JOB_ABBR):
        cur.execute('SELECT ' + JOB_COLUMNS[a - 1] + ' FROM char_jobs WHERE charid = ?', (charid,))
        row = cur.fetchone()
        current = int(row[0] or 0) if row else 0
    elif kind == 2:
        cur.execute('SELECT value FROM char_skills WHERE charid = ? AND skillid = ?', (charid, a))
        row = cur.fetchone()
        current = int((row[0] or 0) // 10) if row else 0
    elif kind in (3, 5, 6, 7, 8, 9, 10, 11):
        current = prog
    else:
        current = prog // 3600

    item_name = None
    if kind in (3, 6) and v.get('WB_C_ITEM', 0) > 0:
        cur.execute('SELECT name FROM item_basic WHERE itemid = ?', (v.get('WB_C_ITEM'),))
        row = cur.fetchone()
        item_name = nm_index._item_label(row[0]) if row else 'an item'

    return {
        'kind':        KINDS[kind],
        'item':        v.get('WB_C_ITEM', 0) or None,
        'nm':          _nm_status(cur, v) if kind == 3 and a > 0 else None,
        'nm_name':     _nm_name(cur, a) if kind == 3 and a > 0 else None,
        'text':        describe_campaign(kind, a, b, _zone_names(cur) if kind == 4 else None,
                                         _nm_name(cur, a) if kind in (3, 6) and a > 0 else None, item_name),
        'current':     current,
        'target':      b,
        'started':     v.get('WB_C_START', 0),
        'online_sec':  v.get('WB_C_TIME', 0),
        'cap_sec':     CAP_ONLINE_SEC,
        'source':      {1: 'sponsor', 2: 'vote', 3: 'gm', 4: 'self'}.get(v.get('WB_C_SRC', 0), 'gm'),
        'treasure':    {'grade': GRADES.get(a, GRADES[1])[0], 'limit_points': v.get('WB_C_LP', 0),
                        'gold': v.get('WB_C_GOLD', 0)} if kind == 5 else None,
    }


def _item_name_cache(item_id):
    conn = get_connection()
    cur = conn.cursor()
    try:
        return _item_name(cur, item_id)
    finally:
        cur.close()
        conn.close()


def _item_name(cur, item_id):
    cur.execute('SELECT name FROM item_basic WHERE itemid = ?', (item_id,))
    row = cur.fetchone()
    return nm_index._item_label(row[0]) if row else 'item %d' % item_id


def _queue_rows(v):
    out = []
    for i in range(1, QUEUE_MAX + 1):
        kind = v.get('WB_CQ%d_KIND' % i, 0)
        if kind in KINDS:
            out.append({f.lower(): v.get('WB_CQ%d_%s' % (i, f), 0) for f in Q_FIELDS})
    return out


def _wish_rows(v):
    out = []
    for i in range(1, WISH_MAX + 1):
        item = v.get('WB_W%d_ITEM' % i, 0)
        if item > 0:
            out.append({'item': item, 'mob': v.get('WB_W%d_MOB' % i, 0)})
    return out


def _queue(cur, charid):
    """Campaigns queued after the current one, in order."""
    rows = _queue_rows(_vars(cur, charid, 'WB_CQ'))
    zones = _zone_names(cur) if any(r['kind'] == 4 for r in rows) else None
    return [{'n': i + 1, 'kind': KINDS[r['kind']],
             'text': describe_campaign(r['kind'], r['a'], r['b'], zones,
                                       _nm_name(cur, r['a']) if r['kind'] in (3, 6) and r['a'] > 0 else None,
                                       _item_name(cur, r['item']) if r['kind'] in (3, 6) and r['item'] > 0 else None)}
            for i, r in enumerate(rows)]


def _wishlist(cur, charid):
    """Gear it hunts for in turn (each from its NM) when it has no campaign."""
    out = []
    for w in _wish_rows(_vars(cur, charid, 'WB_W')):
        mob = nm_index.find_any(cur, w['mob'])
        out.append({'item': w['item'], 'name': _item_name(cur, w['item']), 'nm': (mob or {}).get('name') or _nm_name(cur, w['mob']) or 'its monster',
                    'zone': (mob or {}).get('zone'), 'is_nm': bool(mob and mob.get('nm'))})
    return out


def _nm_name(cur, mob_id):
    nm = nm_index.find(cur, mob_id) or nm_index.find_any(cur, mob_id)
    if nm:
        return nm['name']
    cur.execute('SELECT mobname FROM mob_spawn_points WHERE mobid = ?', (mob_id,))
    row = cur.fetchone()
    return row[0].replace('_', ' ') if row and row[0] else None


NM_STATES = {1: 'up', 2: 'claimed', 3: 'timer', 4: 'no_timer'}


def _nm_status(cur, v):
    """An NM hunt's live status, as the bot last saw it (worldbots_campaign.lua
    campaign.nmStatus): the NM up / someone else's / on its timer (due) / not
    on one - and the partner nearest to coming up, if it has partners."""
    if not v.get('WB_C_NMAT'):
        return None
    out = {'at': v.get('WB_C_NMAT'), 'state': NM_STATES.get(v.get('WB_C_NMSTATE', 0), 'unknown'),
           'due': v.get('WB_C_NMDUE') or None}
    if v.get('WB_C_NMPID'):
        out['partner'] = {'name': _nm_name(cur, v['WB_C_NMPID']) or 'its partner',
                          'state': NM_STATES.get(v.get('WB_C_NMPSTATE', 0), 'unknown'),
                          'due': v.get('WB_C_NMPDUE') or None}
    return out


def _controls(cur, charid):
    v = _vars(cur, charid, 'WB_S_')
    bans = sorted(int(k[9:]) for k, val in v.items() if k.startswith('WB_S_BAN_') and val == 1 and k[9:].isdigit())
    names = {}
    if bans:
        marks = ', '.join('?' for _ in bans)
        cur.execute('SELECT charid, charname FROM chars WHERE charid IN (' + marks + ')', tuple(bans))
        names = dict(cur.fetchall())
    main, sub = v.get('WB_S_MAIN', 0), v.get('WB_S_SUB', 0)
    cur.execute('SELECT career_job FROM world_bots WHERE charid = ?', (charid,))
    row = cur.fetchone()
    career = row[0] if row else 0
    cur.execute("SELECT value FROM char_vars WHERE charid = ? AND varname = '[WB]Career2'", (charid,))
    row = cur.fetchone()
    second = row[0] if row else 0
    cur.execute("SELECT varname, value FROM char_vars WHERE charid = ? AND varname IN ('[WB]Mains', '[WB]Subs')", (charid,))
    packed = dict(cur.fetchall())
    mains = packed.get('[WB]Mains', 0)
    cur.execute("SELECT varname, value FROM char_vars WHERE charid = ? AND varname LIKE '[WB]SAuto%%'", (charid,))
    auto = dict(cur.fetchall())
    return {
        # Its sponsor's automaton (0 / [] = its own choice) - worldbots_pets.lua SPON.
        'automaton': {'role': AUTO_ROLES[auto['[WB]SAutoRole'] - 1] if 0 < auto.get('[WB]SAutoRole', 0) <= 5 else None,
                      'head': auto.get('[WB]SAutoHead', 0) or None, 'frame': auto.get('[WB]SAutoFrame', 0) or None,
                      'maneuvers': [auto.get('[WB]SAutoMan%d' % n, 0) for n in range(1, 4) if auto.get('[WB]SAutoMan%d' % n, 0)],
                      'attachments': [auto.get('[WB]SAutoAtt%d' % n, 0) for n in range(1, 13) if auto.get('[WB]SAutoAtt%d' % n, 0)]},
        # Its other mains (None = its own choice, [] = none) and the subjobs it
        # levels to 37 (worldbots_jobs.lua MAINS_VAR / SPONSOR_SUBS_VAR).
        'mains': None if mains == 0 else [JOB_ABBR[j] for j in _unpack(mains) if 0 < j < len(JOB_ABBR)],
        'subs': [JOB_ABBR[j] for j in _unpack(packed.get('[WB]Subs', 0)) if 0 < j < len(JOB_ABBR)],
        'career': JOB_ABBR[career] if 0 < career < len(JOB_ABBR) else None,
        'second': 'none' if second == NO_SECOND_CAREER else (JOB_ABBR[second] if 0 < second < len(JOB_ABBR) else None),
        'main': JOB_ABBR[main] if 0 < main < len(JOB_ABBR) else None,
        'sub':  JOB_ABBR[sub] if 0 < sub < len(JOB_ABBR) else None,
        'hold': v.get('WB_S_HOLD', 0) > 0,
        # Campaign first: linkshell leaders don't call it to endgame events
        # while a campaign is on (worldbots_endgame.lua endgame.protected).
        'noendgame': v.get('WB_S_NOEG', 0) == 1,
        # Its pick per boss for the linkshell's loot council: boss key -> item id.
        'hnmwish': {k[len('WB_S_HNMWISH_'):]: int(val) for k, val in v.items() if k.startswith('WB_S_HNMWISH_') and int(val) > 0},
        'bans': [{'charid': c, 'name': names.get(c, 'bot %d' % c)} for c in bans],
    }


def _history(cur, charid, sponsor_accid=None):
    cur.execute(
        'SELECT h.ts, h.accid, h.account, h.action, h.detail, c.status, c.output'
        ' FROM world_bot_sponsor_actions h LEFT JOIN world_bot_commands c ON c.id = h.command_id'
        ' WHERE h.charid = ? ORDER BY h.id DESC LIMIT ?', (charid, HISTORY_SHOWN))
    return [{'ts': ts, 'account': _who(accid, account, sponsor_accid), 'action': action, 'detail': detail,
             'status': status or 'saved', 'result': (output or '').strip()}
            for ts, accid, account, action, detail, status, output in cur.fetchall()]


def _who(accid, account, sponsor_accid):
    """Who did it, as shown on a bot's page. Account names are for admins
    only - anyone else seeing a login name is an opening for phishing."""
    if _is_admin():
        return account
    if _signed_in() and accid == session['accid']:
        return 'You'
    return 'Sponsor' if accid == sponsor_accid else 'GM'


def _list_change(cur, charid, offline_vars):
    """A queue / wishlist change as the char vars it comes to (written as
    they are while the bot rests; online, the game makes the same change).
    Raises ActionError if it can't be made (full, already on it)."""
    if not offline_vars or not any(k.startswith('__') for k in offline_vars):
        return offline_vars
    out = {}
    if '__buy__' in offline_vars or '__unbuy__' in offline_vars:
        # Auction House buy orders (worldbots_ah.lua fillBuyOrders): WB_S_BUY<n>_ITEM / _MAX.
        v = _vars(cur, charid, 'WB_S_BUY')
        rows = [(v.get('WB_S_BUY%d_ITEM' % i, 0), v.get('WB_S_BUY%d_MAX' % i, 0)) for i in range(1, BUY_ORDERS + 1)]
        rows = [r for r in rows if r[0]]
        if '__buy__' in offline_vars:
            item, max_gil = offline_vars['__buy__']
            rows = [r for r in rows if r[0] != item]
            if len(rows) >= BUY_ORDERS:
                raise ActionError('It has %d buy orders already - cancel one first' % BUY_ORDERS)
            rows.append((item, max_gil))
        else:
            item = offline_vars['__unbuy__']
            rows = [r for r in rows if item and r[0] != item]
        for i in range(1, BUY_ORDERS + 1):
            r = rows[i - 1] if i <= len(rows) else (0, 0)
            out['WB_S_BUY%d_ITEM' % i] = r[0]
            out['WB_S_BUY%d_MAX' % i] = r[1]
        return out
    if '__bazaar__' in offline_vars or '__unbazaar__' in offline_vars:
        v = _vars(cur, charid, 'WB_BZ')
        rows = [(v.get('WB_BZ%d_L' % i, 0), v.get('WB_BZ%d_P' % i, 0)) for i in range(1, BAZAAR_MAX + 1)]
        rows = [r for r in rows if r[0]]
        now = int(time.time())
        if '__bazaar__' in offline_vars:
            listing, max_price = offline_vars['__bazaar__']
            cur.execute('SELECT itemid, price FROM world_bazaar_listings WHERE id = ? AND status = 0', (listing,))
            found = cur.fetchone()
            if found is None:
                raise ActionError('That listing has sold or been taken down')
            if any(r[0] == listing for r in rows):
                raise ActionError('It is already asked to buy that one')
            if len(rows) >= BAZAAR_MAX:
                raise ActionError('It has %d bazaar requests already - cancel one first' % BAZAAR_MAX)
            rows.append((listing, max_price))
            cur.execute('INSERT INTO world_bazaar_requests (charid, listing, itemid, max_price, requested_by, created_at) VALUES (?, ?, ?, ?, ?, ?)',
                        (charid, listing, found[0], max_price, _account_name()[:32], now))
        else:
            n = offline_vars['__unbazaar__']
            if n and n > len(rows):
                raise ActionError('No bazaar request there')
            gone = rows[n - 1:n] if n else rows
            for listing, _ in gone:
                cur.execute('UPDATE world_bazaar_requests SET status = 2, closed_at = ? WHERE charid = ? AND listing = ? AND status = 0',
                            (now, charid, listing))
            rows = rows[:n - 1] + rows[n:] if n else []
        for i in range(1, BAZAAR_MAX + 1):
            r = rows[i - 1] if i <= len(rows) else (0, 0)
            out['WB_BZ%d_L' % i] = r[0]
            out['WB_BZ%d_P' % i] = r[1]
        return out
    if '__queue__' in offline_vars or '__unqueue__' in offline_vars:
        rows = _queue_rows(_vars(cur, charid, 'WB_CQ'))
        if '__queue__' in offline_vars:
            if len(rows) >= QUEUE_MAX:
                raise ActionError('The queue is full (%d) - take one off first' % QUEUE_MAX)
            kind, a, b, item = offline_vars['__queue__']
            rows.append({'kind': kind, 'a': a, 'b': b, 'item': item, 'src': SRC_SPONSOR})
        else:
            n = offline_vars['__unqueue__']
            if n and n > len(rows):
                raise ActionError('Nothing queued there')
            rows = rows[:n - 1] + rows[n:] if n else []
        for i in range(1, QUEUE_MAX + 1):
            r = rows[i - 1] if i <= len(rows) else {}
            for f in Q_FIELDS:
                out['WB_CQ%d_%s' % (i, f)] = r.get(f.lower(), 0)
    else:
        rows = _wish_rows(_vars(cur, charid, 'WB_W'))
        if '__wish__' in offline_vars:
            mob, item = offline_vars['__wish__']
            if any(w['item'] == item for w in rows):
                raise ActionError('That is on the wishlist already')
            if len(rows) >= WISH_MAX:
                raise ActionError('The wishlist is full (%d) - take one off first' % WISH_MAX)
            rows.append({'item': item, 'mob': mob})
        else:
            item = offline_vars['__unwish__']
            rows = [w for w in rows if item and w['item'] != item]
        for i in range(1, WISH_MAX + 1):
            w = rows[i - 1] if i <= len(rows) else {}
            out['WB_W%d_ITEM' % i] = w.get('item', 0)
            out['WB_W%d_MOB' % i] = w.get('mob', 0)
    return out


@sponsors.route('/api/bots/<int:charid>/sponsor')
def api_bot_sponsor(charid):
    def load(cur):
        if not _is_bot(cur, charid):
            return None
        sponsor = _sponsor_of(cur, charid)
        mine = _signed_in() and sponsor is not None and sponsor['accid'] == session['accid']
        out = {
            'charid':   charid,
            # No account name for the public - just that it's sponsored.
            'sponsor':  ({'since': sponsor['since'], **({'account': sponsor['account']} if _is_admin() else {})}
                         if sponsor else None),
            'mine':     mine,
            'admin':    _is_admin(),
            'online':   _online(cur, charid),
            'campaign': _campaign(cur, charid),
            'queue':    _queue(cur, charid),
            'wishlist': _wishlist(cur, charid),
        }
        if mine or _is_admin():
            out['controls'] = _controls(cur, charid)
            out['history'] = _history(cur, charid, sponsor['accid'] if sponsor else None)
        return out

    data = _with_cursor(load)
    if data is None:
        return jsonify(error='No such bot'), 404
    return jsonify(data)


@sponsors.route('/api/me/sponsorship')
def api_my_sponsorship():
    if not _signed_in():
        return jsonify(sponsoring=None, bots=[], limit=BOTS_PER_ACCOUNT)

    bots, limit = _with_cursor(lambda cur: (sponsored_bots(cur, session['accid']), bot_limit(cur, session['accid'])))
    first = {'charid': bots[0]['charid'], 'name': bots[0]['name']} if bots else None
    return jsonify(sponsoring=first, bots=bots, limit=limit)


@sponsors.route('/api/sponsor/options')
def api_sponsor_options():
    def load(cur):
        cur.execute('SELECT w.charid, c.charname FROM world_bots w INNER JOIN chars c ON c.charid = w.charid ORDER BY c.charname')
        bots = [{'charid': cid, 'name': name} for cid, name in cur.fetchall()]
        zones = sorted(({'id': zid, 'name': name} for zid, name in _zone_names(cur).items() if name),
                       key=lambda z: z['name'])
        return {
            'jobs':   PLAYABLE_JOBS,
            'automaton': dict(automaton_parts(), roles=AUTO_ROLES, maneuvers=MANEUVERS, elements=ELEMENTS),
            'crafts': [{'id': k, 'name': v} for k, v in sorted(CRAFTS.items())],
            'zones':  zones,
            'bots':   bots,
            'stories': [{'id': token, 'name': name, 'rank': need} for _, (token, name, need) in sorted(STORY_CATS.items())],
            'limits': {'job_level': MAX_JOB_LEVEL, 'story': MAX_STORY, 'craft_level': CRAFT_MAX_LEVEL,
                       'nm_count': MAX_NM_COUNT, 'zone_hours': MAX_ZONE_HOURS, 'caskets': MAX_CASKETS, 'cap_hours': CAP_ONLINE_SEC // 3600,
                       'merits': MAX_MERITS, 'merit_level': MERIT_LEVEL, 'gather': MAX_GATHER, 'fish': MAX_FISH,
                       'gil_min': MIN_GIL, 'gil_max': MAX_GIL},
        }

    return jsonify(_with_cursor(load))


@sponsors.route('/api/sponsor/nmdrops')
def api_sponsor_nmdrops():
    """Item search for the NM campaign: "bounding" -> Bounding Boots, dropped by Leaping Lizzy."""
    query = request.args.get('q', '')[:40]
    return jsonify(items=_with_cursor(lambda cur: nm_index.search_items(cur, query)))


@sponsors.route('/api/sponsor/drops')
def api_sponsor_drops():
    """Item search for the wishlist, from any monster: "shikaree" -> Shikaree Ring, dropped by Stroper Chyme."""
    query = request.args.get('q', '')[:40]
    return jsonify(items=_with_cursor(lambda cur: nm_index.search_all_items(cur, query)))


@sponsors.route('/api/sponsor/nms')
def api_sponsor_nms():
    """NM search for the campaign form: "leaping" -> Leaping Lizzy."""
    query = request.args.get('q', '')[:40]
    return jsonify(nms=_with_cursor(lambda cur: nm_index.search(cur, query)))


# ── Actions ──────────────────────────────────────────────────────────────────

class ActionError(Exception):
    pass


# ── Automaton parts (scripts/globals/worldbots_automaton_parts.lua, generated) ──
_PARTS_LUA = os.path.normpath(os.path.join(os.path.dirname(__file__), '..', '..', 'scripts', 'globals', 'worldbots_automaton_parts.lua'))
AUTO_ROLES = ['tank', 'melee', 'ranged', 'healer', 'nuker']   # worldbots_pets.lua ROLES
MANEUVERS = ['Fire', 'Ice', 'Wind', 'Earth', 'Thunder', 'Water', 'Light', 'Dark']  # ALL_MANEUVERS order
ELEMENTS = MANEUVERS
_parts_cache = None


def _part_label(raw):
    return ' '.join(w.capitalize() for w in raw.replace('_', ' ').split())


def automaton_parts():
    """{'attachments': [{id, name, price, elements}], 'heads': [{enum, name, elements}], 'frames': [...]}"""
    global _parts_cache
    if _parts_cache is None:
        text = open(_PARTS_LUA, encoding='utf-8').read()
        att = [{'id': int(i), 'name': _part_label(n), 'price': int(p), 'elements': [int(x) for x in e.split(',')]}
               for n, i, p, e in re.findall(r'(\w+)\s*=\s*\{\s*id\s*=\s*(\d+),\s*price\s*=\s*(\d+),\s*elements\s*=\s*\{([^}]*)\}', text)]
        def bodies(kind):
            block = text[text.index(kind + ' ='):]
            block = block[:block.index('\n    },')]
            return [{'enum': int(en), 'name': _part_label(re.sub(r'_(head|frame)$', '', nm).split('_')[0]),
                     'elements': [int(x) for x in e.split(',')]}
                    for en, nm, e in re.findall(r"enum\s*=\s*(\d+),\s*name\s*=\s*'([^']+)',\s*elements\s*=\s*\{([^}]*)\}", block)]
        att.sort(key=lambda a: (a['name']))
        _parts_cache = {'attachments': att, 'heads': bodies('heads'), 'frames': bodies('frames')}
    return _parts_cache


def _unpack(packed):
    out = []
    while packed > 0:
        if packed % 32:
            out.append(packed % 32)
        packed //= 32
    return out


def _pack(ids):
    return sum(j * 32 ** i for i, j in enumerate(ids))


def _job(token, allow_empty=False):
    token = str(token or '').strip().upper()
    if not token and allow_empty:
        return 0
    if token not in PLAYABLE_JOBS:
        raise ActionError('Pick one of the jobs bots can play')
    return JOB_ABBR.index(token)


def _int(value, low, high, what):
    try:
        n = int(value)
    except (TypeError, ValueError):
        raise ActionError('%s must be a number' % what)
    if not low <= n <= high:
        raise ActionError('%s must be %d..%d' % (what, low, high))
    return n


def build_action(data, charid, online, zone_ids=None, find_nm=None, nm_item=None, find_mob=None, mob_item=None):
    """A sponsor's request -> (command args, history detail, char vars to write
    if the bot is resting or None, needs_online). Raises ActionError."""
    action = str(data.get('action', ''))

    if action == 'automaton':
        # Its automaton: role, head, frame, up to 3 maneuvers and 12 attachments
        # (empty = its own choice). It refits at Shamarhaan when next free.
        parts = automaton_parts()
        role = str(data.get('role') or '')
        role_n = AUTO_ROLES.index(role) + 1 if role in AUTO_ROLES else 0
        head = int(data.get('head') or 0)
        frame = int(data.get('frame') or 0)
        if head and head not in [h['enum'] for h in parts['heads']]:
            raise ActionError('Pick a head')
        if frame and frame not in [f['enum'] for f in parts['frames']]:
            raise ActionError('Pick a frame')
        mans = [MANEUVERS.index(m) + 1 for m in (data.get('maneuvers') or []) if m in MANEUVERS][:3]
        known = {a['id']: a['name'] for a in parts['attachments']}
        atts = []
        for v in data.get('attachments') or []:
            if str(v or '').strip():
                a = int(v)
                if a not in known:
                    raise ActionError('Unknown attachment')
                if a not in atts:
                    atts.append(a)
        if len(atts) > 12:
            raise ActionError('Up to 12 attachments')
        sig = int(time.time()) % 1000000
        args = 'automaton role=%d head=%d frame=%d man=%s att=%s' % (role_n, head, frame, ','.join(map(str, mans)), ','.join(map(str, atts)))
        head_name = next((h['name'] for h in parts['heads'] if h['enum'] == head), None)
        frame_name = next((f['name'] for f in parts['frames'] if f['enum'] == frame), None)
        detail = 'Automaton: %s' % ', '.join(x for x in [
            role or 'its role', (head_name + ' head') if head_name else None, (frame_name + ' frame') if frame_name else None,
            ('%d attachment%s' % (len(atts), '' if len(atts) == 1 else 's')) if atts else None,
            ('maneuvers ' + '/'.join(MANEUVERS[m - 1] for m in mans)) if mans else None] if x)
        offline = {'[WB]SAutoRole': role_n, '[WB]SAutoHead': head, '[WB]SAutoFrame': frame, '[WB]SAutoSig': sig}
        for n in range(1, 4):
            offline['[WB]SAutoMan%d' % n] = mans[n - 1] if n <= len(mans) else 0
        for n in range(1, 13):
            offline['[WB]SAutoAtt%d' % n] = atts[n - 1] if n <= len(atts) else 0
        return args, detail[:255], offline, False

    if action == 'queue':
        # Queued after the current campaign (worldbots_campaign.lua campaign.enqueue).
        args, detail, offline, _ = build_action(dict(data, action='campaign'), charid, online, zone_ids, find_nm, nm_item)
        entry = (offline['WB_C_KIND'], offline['WB_C_A'], offline['WB_C_B'], offline['WB_C_ITEM'] if offline['WB_C_ITEM'] > 0 else 0)
        return 'queue' + args[len('campaign'):], 'Queued: ' + detail, {'__queue__': entry}, False

    if action in ('queue_remove', 'queue_clear'):
        n = _int(data.get('n'), 1, QUEUE_MAX, 'Which one') if action == 'queue_remove' else 0
        return ('queue remove %d' % n if n else 'queue clear'), ('Took #%d off the queue' % n if n else 'Cleared the queue'), \
            {'__unqueue__': n}, False

    if action == 'wish':
        # From an NM (an NM hunt) or any monster (a farm) - worldbots_campaign.lua campaign.wish.
        item_id = _int(data.get('item'), 1, 65535, 'The item')
        mob_id = _int(data.get('nm'), 1, 2 ** 31 - 1, 'The monster')
        nm = (find_mob or find_nm)(mob_id) if (find_mob or find_nm) else None
        item = (mob_item or nm_item)(mob_id, item_id) if (mob_item or nm_item) else None
        if nm is None or item is None:
            raise ActionError('Pick an item, then the monster to get it from')
        return 'wish %d %d' % (mob_id, item_id), 'Wishlisted %s (from %s)' % (item['name'], nm['name']), \
            {'__wish__': (mob_id, item_id)}, False

    if action == 'bazaar':
        # Buy a listing from the augmented bazaar, up to max_price
        # (worldbots_bazaar.lua: WB_BZ<n>_L / _P, first come first served).
        listing = _int(data.get('listing'), 1, 2 ** 31 - 1, 'The listing')
        max_price = _int(data.get('max_price'), 1, 999999999, 'The most it may pay')
        return 'bazaar %d %d' % (listing, max_price), 'Asked it to buy bazaar listing #%d (up to %d gil)' % (listing, max_price), \
            {'__bazaar__': (listing, max_price)}, False

    if action in ('bazaar_cancel', 'bazaar_clear'):
        n = _int(data.get('n'), 1, BAZAAR_MAX, 'Which request') if action == 'bazaar_cancel' else 0
        return ('bazaar remove %d' % n if n else 'bazaar clear'), \
            ('Cancelled bazaar request #%d' % n if n else 'Cancelled its bazaar requests'), {'__unbazaar__': n}, False

    if action in ('wish_remove', 'wish_clear'):
        item_id = _int(data.get('item'), 1, 65535, 'The item') if action == 'wish_remove' else 0
        return ('wish remove %d' % item_id if item_id else 'wish clear'), \
            ('Took an item off the wishlist' if item_id else 'Cleared the wishlist'), {'__unwish__': item_id}, False

    if action == 'campaign':
        kind = str(data.get('kind', ''))
        if kind == 'level':
            job = _job(data.get('job'))
            level = _int(data.get('level'), 2, MAX_JOB_LEVEL, 'The target level')
            args, detail, a, b = 'campaign level %s %d' % (JOB_ABBR[job], level), 'Level %s to %d' % (JOB_ABBR[job], level), job, level
        elif kind == 'craft':
            craft = _int(data.get('craft'), 49, 56, 'The craft')
            level = _int(data.get('level'), 1, CRAFT_MAX_LEVEL, 'The craft level')
            args, detail, a, b = 'campaign craft %d %d' % (craft, level), 'Raise %s to %d' % (CRAFTS[craft], level), craft, level
        elif kind == 'nm' and data.get('item') not in (None, '', 0, '0'):
            # Hunt an NM until it has this many of an item from its drop table.
            item_id = _int(data.get('item'), 1, 65535, 'The item')
            mob_id = _int(data.get('nm'), 1, 2 ** 31 - 1, 'The NM')
            count = _int(data.get('count'), 1, MAX_NM_COUNT, 'How many')
            nm = find_nm(mob_id) if find_nm else None
            item = nm_item(mob_id, item_id) if nm_item else None
            if nm is None or item is None:
                raise ActionError('Pick an item, then the NM to get it from')
            what = item['name'] if count == 1 else '%d %s' % (count, item['name'])
            args = 'campaign nm %d %d %d' % (count, mob_id, item_id)
            detail, a, b = 'Get %s from %s (%s)' % (what, nm['name'], nm['zone']), mob_id, count
        elif kind == 'nm':
            count = _int(data.get('count'), 1, MAX_NM_COUNT, 'The number of NMs')
            mob_id = data.get('nm')
            if mob_id in (None, '', 0, '0'):
                args, detail, a, b = 'campaign nm %d' % count, 'Beat %d NM%s' % (count, '' if count == 1 else 's'), 0, count
            else:
                mob_id = _int(mob_id, 1, 2 ** 31 - 1, 'The NM')
                nm = find_nm(mob_id) if find_nm else None
                if nm is None:
                    raise ActionError('Pick an NM from the search')
                times = '' if count == 1 else ' %d times' % count
                args = 'campaign nm %d %d' % (count, mob_id)
                detail, a, b = 'Beat %s%s (%s)' % (nm['name'], times, nm['zone']), mob_id, count
        elif kind == 'zone':
            zone = _int(data.get('zone'), 1, 1023, 'The zone')
            if zone_ids is not None and zone not in zone_ids:
                raise ActionError('Unknown zone')
            hours = _int(data.get('hours'), 1, MAX_ZONE_HOURS, 'The hours')
            zone_name = zone_ids.get(zone) if isinstance(zone_ids, dict) else None
            args, detail, a, b = 'campaign zone %d %d' % (zone, hours), 'Train in %s for %dh' % (zone_name or 'zone %d' % zone, hours), zone, hours
        elif kind == 'treasure':
            count = _int(data.get('count'), 1, MAX_CASKETS, 'The number of caskets')
            token = str(data.get('grade') or 'any')
            if token not in GRADE_IDS:
                raise ActionError('Pick a casket grade')
            grade = GRADE_IDS[token]
            what = GRADES[grade][1] + ('' if count == 1 else 's')
            args, detail, a, b = 'campaign treasure %d %s' % (count, token), 'Open %d %s' % (count, what), grade, count
        elif kind == 'merits':
            count = _int(data.get('count'), 1, MAX_MERITS, 'The merit points')
            level = _with_cursor(lambda cur: _main_level(cur, charid))
            if level is not None and level < MERIT_LEVEL:
                raise ActionError('Merit points need level %d (it is %d)' % (MERIT_LEVEL, level))
            args, detail, a, b = 'campaign merits %d' % count, describe_campaign(8, 0, count), 0, count
        elif kind == 'gather':
            count = _int(data.get('count'), 1, MAX_GATHER, 'How many items')
            token = str(data.get('helm') or 'any')
            if token not in HELM_IDS:
                raise ActionError('Pick how it gathers')
            a = HELM_IDS[token]
            args, detail, b = 'campaign gather %d %s' % (count, token), describe_campaign(9, a, count), count
        elif kind == 'fish':
            count = _int(data.get('count'), 1, MAX_FISH, 'How many fish')
            args, detail, a, b = 'campaign fish %d' % count, describe_campaign(10, 0, count), 0, count
        elif kind == 'gil':
            amount = _int(data.get('amount'), MIN_GIL, MAX_GIL, 'The gil')
            args, detail, a, b = 'campaign gil %d' % amount, describe_campaign(11, 0, amount), 0, amount
        elif kind == 'story':
            token = str(data.get('story') or '')
            if token not in STORY_CAT_IDS:
                raise ActionError('Pick which story')
            cat = STORY_CAT_IDS[token]
            count = _int(data.get('count'), 1, MAX_STORY, 'How many')
            need = STORY_CATS[cat][2]
            if need > 1:
                rank = _with_cursor(lambda cur: _nation_rank(cur, charid))
                if rank is not None and rank < need:
                    raise ActionError('%s needs nation rank %d first (it is rank %d)' % (STORY_CATS[cat][1].replace(' missions', ''), need, rank))
            args = 'campaign story %s %d' % (token, count)
            detail, a, b = describe_campaign(7, cat, count), cat, count
        else:
            raise ActionError('Pick a kind of campaign')

        offline_vars = {'WB_C_KIND': KIND_IDS[kind], 'WB_C_A': a, 'WB_C_B': b, 'WB_C_START': int(time.time()),
                        'WB_C_TIME': 0, 'WB_C_PROG': 0, 'WB_C_SRC': SRC_SPONSOR, 'WB_C_ITEM': 0, 'WB_C_ITEM0': 0,
                        'WB_C_LP': 0, 'WB_C_GOLD': 0}
        if kind == 'nm' and data.get('item') not in (None, '', 0, '0'):
            offline_vars['WB_C_ITEM'] = int(data.get('item'))
            offline_vars['WB_C_ITEM0'] = OWNED_AT_START  # filled in with what it owns (api_sponsor_action)
        if kind == 'craft':
            offline_vars['[WB]CraftMain'] = a
        return args, detail, offline_vars, False

    if action == 'campaign_clear':
        return 'campaign clear', 'Called off the campaign', {v: 0 for v in CAMPAIGN_VARS}, False

    if action == 'job':
        main = _job(data.get('main'))
        sub = _job(data.get('sub'), allow_empty=True)
        if sub == main:
            raise ActionError('The support job must differ from the main job')
        args = 'job %s%s' % (JOB_ABBR[main], (' ' + JOB_ABBR[sub]) if sub else '')
        return args, 'Jobs: %s%s' % (JOB_ABBR[main], ('/' + JOB_ABBR[sub]) if sub else ''), {'WB_S_MAIN': main, 'WB_S_SUB': sub}, False

    if action == 'career':
        # Its career (the job it works towards for life) and, optionally, a
        # second career it levels alongside (worldbots_jobs.lua). second: '' =
        # leave it to the bot, 'none' = no second career, else a job.
        # mains: up to 4 more mains ('auto' / empty = its choice, 'none' = no
        # others); subs: up to 5 subjobs it levels to 37. (second: the old form.)
        career = _job(data.get('career'))
        raw = data.get('mains')
        if raw is None and data.get('second'):
            raw = [data.get('second')]
        if isinstance(raw, str):
            raw = [raw]
        tokens = [str(t or '').strip().lower() for t in (raw or [])]
        extras = None
        if 'none' in tokens:
            extras = []
        else:
            for t in tokens:
                if t in ('', 'auto'):
                    continue
                j = _job(t)
                if j == career:
                    raise ActionError('The other mains must differ from the career')
                extras = extras or []
                if j not in extras:
                    extras.append(j)
        if extras and len(extras) > 4:
            raise ActionError('Up to 5 mains in all, the career included')
        subs = []
        for t in data.get('subs') or []:
            if str(t or '').strip():
                j = _job(t)
                if j not in subs:
                    subs.append(j)
        if len(subs) > 5:
            raise ActionError('Up to 5 subjobs')
        mains_args = 'auto' if extras is None else ('none' if not extras else ' '.join(JOB_ABBR[j] for j in extras))
        args = 'career %s %s subs %s' % (JOB_ABBR[career], mains_args, ' '.join(JOB_ABBR[j] for j in subs))
        detail = 'Career: %s%s%s' % (JOB_ABBR[career],
                                     '' if extras is None else (', no other mains' if not extras else ', mains ' + '/'.join(JOB_ABBR[j] for j in extras)),
                                     (', subs to 37: ' + '/'.join(JOB_ABBR[j] for j in subs)) if subs else '')
        second = 0 if extras is None else (extras[0] if extras else NO_SECOND_CAREER)
        # '[WB]CareerRoll' set: the one-time career re-roll must never undo a sponsor's pick.
        return args.strip(), detail, {CAREER_DB_KEY: career, '[WB]Career2': second, '[WB]CareerRoll': 1,
                                      '[WB]Mains': 0 if extras is None else (_pack(extras) if extras else -1),
                                      '[WB]Subs': _pack(subs)}, False

    if action == 'job_clear':
        return 'job clear', 'Lets it pick its own jobs', {'WB_S_MAIN': 0, 'WB_S_SUB': 0}, False

    if action == 'online':
        if online:
            raise ActionError('Already online')
        return 'online', 'Brought online', None, False

    if action == 'rest':
        if not online:
            raise ActionError('Already resting')
        return 'rest', 'Sent to rest', None, True

    if action == 'hold':
        on = bool(data.get('on'))
        # Resting + on: the command logs it in; it sets the hold once online.
        vars_ = {'WB_S_HOLD': int(time.time()) if on else 0}
        return 'hold %s' % ('on' if on else 'off'), 'Keep online %s' % ('on' if on else 'off'), vars_, False

    if action == 'hnmwish':
        # Its pick from a boss's drops for the linkshell's loot council (a
        # tiebreak after fair shares - linkshells.py ENDGAME_DROPS).
        import linkshells as ls_module
        key = str(data.get('boss') or '')
        if key not in ls_module.ENDGAME_DROPS:
            raise ActionError('Unknown boss')
        item_id = _int(data.get('item'), 0, 65535, 'The item')
        import loot_priority
        if item_id and item_id not in loot_priority.boss_item_ids(key):  # (its drops and its abjurations)
            raise ActionError("That boss doesn't drop it")
        return 'hnmwish %s %d' % (key, item_id),             ('Priority item for %s set' % key) if item_id else ('Priority item for %s cleared' % key),             {'WB_S_HNMWISH_%s' % key: item_id}, False

    if action == 'noendgame':
        on = bool(data.get('on'))
        return 'noendgame %s' % ('on' if on else 'off'),             'Endgame recruitment %s during campaigns' % ('ignored' if on else 'allowed'), {'WB_S_NOEG': 1 if on else 0}, False

    if action == 'leaveparty':
        return 'leaveparty', 'Leave its party', None, True

    if action == 'bagrule':
        rule = str(data.get('rule') or '')
        names = {'crys': 'WB_R_CRYS', 'spare': 'WB_R_SPARE', 'ammo': 'WB_R_AMMO', 'outgrown': 'WB_R_OUTGROWN'}
        if rule not in names:
            raise ActionError('Unknown bag rule')
        value = _int(data.get('value'), 0, 3 if rule == 'crys' else 1, 'The setting')
        labels = {'crys': ['auto', 'sell all', 'keep a stack of each', 'keep two stacks of each'],
                  'spare': ['thin spare copies', 'keep every copy'], 'ammo': ['clear unused ammo', 'keep all ammo'],
                  'outgrown': ['clear outgrown gear', 'keep outgrown gear']}
        return 'bagrule %s %d' % (rule, value), 'Bags: %s' % labels[rule][value], {names[rule]: value}, False

    if action == 'buy':
        # An Auction House buy order (the gear planner's "Prioritise"): bought at
        # its next visit when listed at or under max_gil (worldbots_ah.lua).
        item_id = _int(data.get('item'), 1, 65535, 'The item')
        max_gil = _int(data.get('max'), 1, 99999999, 'The most it may pay')
        cur_name = _item_name_cache(item_id)
        return 'buy %d %d' % (item_id, max_gil), 'Buy %s on the auction house (up to %s gil)' % (cur_name, f'{max_gil:,}'),             {'__buy__': (item_id, max_gil)}, False

    if action == 'buy_cancel':
        item_id = _int(data.get('item'), 1, 65535, 'The item')
        return 'buy cancel %d' % item_id, 'Cancelled a buy order', {'__unbuy__': item_id}, False

    if action == 'order':
        # A crafter order (the gear planner's "Have it crafted"): paid now,
        # made by a crafter bot, delivered to it (worldbots_orders.lua).
        item_id = _int(data.get('item'), 1, 65535, 'The item')
        return 'order %d' % item_id, 'Have %s crafted' % _item_name_cache(item_id), None, True

    if action == 'bfwish':
        # Its battlefield goal (the gear planner's "Run ... for it"): the fight
        # that drops it comes first for 3 days (worldbots_bcnm.lua).
        item_id = _int(data.get('item'), 1, 65535, 'The item')
        return 'bfwish %d' % item_id, 'Run a battlefield for %s' % _item_name_cache(item_id),             {'WB_S_BFWISH': item_id, 'WB_S_BFWISH_AT': int(time.time())}, False

    if action == 'cleanup':
        # Its bags cleared out now (worldbot.lua sponsor cleanup) - online only.
        return 'cleanup', 'Clean up its bags', None, True

    if action in ('partywith', 'ban', 'unban'):
        other = _int(data.get('other'), 1, 2 ** 31 - 1, 'The other bot')
        if other == charid:
            raise ActionError('Pick a different bot')
        if action == 'partywith':
            return 'partywith %d' % other, 'Party with bot %d' % other, None, True
        return '%s %d' % (action, other), '%s bot %d' % ('Banned' if action == 'ban' else 'Unbanned', other), \
            {'WB_S_BAN_%d' % other: 1 if action == 'ban' else 0}, False

    raise ActionError('Unknown action')


@sponsors.route('/api/bots/<int:charid>/sponsor/actions', methods=['POST'])
def api_sponsor_action(charid):
    if not _signed_in():
        return jsonify(error='Not signed in'), 401
    if not request.is_json:
        return jsonify(error='Send JSON'), 415
    data = request.get_json(silent=True) or {}

    def act(cur):
        if not _is_bot(cur, charid):
            return 404, {'error': 'No such bot'}
        sponsor = _sponsor_of(cur, charid)
        if not _is_admin() and (sponsor is None or sponsor['accid'] != session['accid']):
            return 403, {'error': "You don't sponsor this bot"}

        online = _online(cur, charid)
        zone_ids = _zone_names(cur) if data.get('kind') == 'zone' else None
        def nm_item(mob_id, item_id):
            entry = nm_index.items(cur).get(item_id)
            return entry if entry and nm_index.drops_item(cur, mob_id, item_id) else None

        try:
            def mob_item(mob_id, item_id):
                entry = nm_index.all_items(cur).get(item_id)
                return entry if entry and nm_index.drops_any(cur, mob_id, item_id) else None

            args, detail, offline_vars, needs_online = build_action(data, charid, online, zone_ids,
                                                                    lambda mob_id: nm_index.find(cur, mob_id), nm_item,
                                                                    lambda mob_id: nm_index.find_any(cur, mob_id), mob_item)
        except ActionError as e:
            return 400, {'error': str(e)}

        if needs_online and not online:
            return 409, {'error': 'The bot is resting - bring it online first'}
        try:
            offline_vars = _list_change(cur, charid, offline_vars)
        except ActionError as e:
            return 400, {'error': str(e)}
        if data.get('action') in ('partywith', 'ban', 'unban') and not _is_bot(cur, int(data.get('other'))):
            return 400, {'error': 'That is not a world bot'}

        # Resting: save the settings now, so they apply when it logs in.
        if offline_vars and offline_vars.get('WB_C_ITEM0') == OWNED_AT_START:
            cur.execute('SELECT COALESCE(SUM(quantity), 0) FROM char_inventory WHERE charid = ? AND itemid = ?',
                        (charid, offline_vars['WB_C_ITEM']))
            offline_vars['WB_C_ITEM0'] = int(cur.fetchone()[0] or 0)

        if not online and offline_vars:
            for name, value in offline_vars.items():
                if name == CAREER_DB_KEY:
                    cur.execute('UPDATE world_bots SET career_job = ? WHERE charid = ?', (value, charid))
                else:
                    _set_var(cur, charid, name, value)

        account = _account_name()
        # The game is told a role, not the login: its activity log is public.
        role = 'sponsor' if sponsor is not None and sponsor['accid'] == session['accid'] else 'admin'
        command = 'sponsor %d %s by %s' % (charid, args, role)
        now = int(time.time())
        cur.execute('INSERT INTO world_bot_commands (created, source, command) VALUES (?, ?, ?)',
                    (now, ('sponsor:' + account)[:32], command))
        command_id = cur.lastrowid
        cur.execute('INSERT INTO world_bot_sponsor_actions (ts, accid, account, charid, action, detail, command_id)'
                    ' VALUES (?, ?, ?, ?, ?, ?, ?)', (now, session['accid'], account, charid,
                                                     str(data.get('action'))[:16], detail[:255], command_id))
        # The day's "set a campaign" task (wallet.py) - for its own sponsor.
        if data.get('action') in ('campaign', 'queue') and role == 'sponsor':
            import wallet
            try:
                wallet._with_cursor(lambda c: wallet.claim_campaign(c, session['accid']))
            except Exception:
                pass  # (a reward must never stop the campaign)
        return 201, {'ok': True, 'command_id': command_id, 'saved': not online and bool(offline_vars),
                     'detail': detail}

    status, body = _with_cursor(act)
    return jsonify(body), status


# ── Admin: who sponsors whom ─────────────────────────────────────────────────

def _admin_error():
    if not _signed_in():
        return jsonify(error='Not signed in'), 401
    if not _is_admin():
        return jsonify(error='Admins only'), 403
    return None


@sponsors.route('/api/console/sponsors')
def api_console_sponsors():
    denied = _admin_error()
    if denied:
        return denied

    def load(cur):
        cur.execute('SELECT s.accid, a.login, s.charid, c.charname, s.granted_by, s.granted_at, s.kind FROM world_bot_sponsors s'
                    ' LEFT JOIN accounts a ON a.id = s.accid LEFT JOIN chars c ON c.charid = s.charid ORDER BY a.login, c.charname')
        rows = [{'accid': r[0], 'account': r[1], 'charid': r[2], 'bot': r[3], 'granted_by': r[4], 'granted_at': r[5],
                 'kind': r[6]}
                for r in cur.fetchall()]
        cur.execute('SELECT w.charid, c.charname FROM world_bots w INNER JOIN chars c ON c.charid = w.charid'
                    ' WHERE w.charid NOT IN (SELECT charid FROM world_bot_sponsors) ORDER BY c.charname')
        free = [{'charid': cid, 'name': name} for cid, name in cur.fetchall()]
        return {'sponsors': rows, 'available_bots': free}

    return jsonify(_with_cursor(load))


@sponsors.route('/api/console/sponsors', methods=['POST'])
def api_console_sponsor_add():
    denied = _admin_error()
    if denied:
        return denied
    if not request.is_json:
        return jsonify(error='Send JSON'), 415
    data = request.get_json(silent=True) or {}
    login = str(data.get('account', '')).strip()
    try:
        charid = int(data.get('charid'))
    except (TypeError, ValueError):
        return jsonify(error='Pick a bot'), 400

    def add(cur):
        cur.execute('SELECT id FROM accounts WHERE login = ?', (login,))
        row = cur.fetchone()
        if not row:
            return 404, {'error': 'No account called "%s"' % login}
        accid = row[0]
        if not _is_bot(cur, charid):
            return 400, {'error': 'That is not a world bot'}
        limit = bot_limit(cur, accid)
        if sponsor_count(cur, accid) >= limit:
            return 409, {'error': '%s already sponsors %d bots - end one first' % (login, limit)}
        if _sponsor_of(cur, charid):
            return 409, {'error': 'That bot already has a sponsor'}
        cur.execute('INSERT INTO world_bot_sponsors (accid, charid, granted_by, granted_at, kind) VALUES (?, ?, ?, ?, ?)',
                    (accid, charid, _account_name(), int(time.time()), KIND_GRANTED))
        return 201, {'ok': True}

    status, body = _with_cursor(add)
    return jsonify(body), status


@sponsors.route('/api/console/sponsors/<int:charid>', methods=['DELETE'])
def api_console_sponsor_remove(charid):
    denied = _admin_error()
    if denied:
        return denied

    def remove(cur):
        cur.execute('DELETE FROM world_bot_sponsors WHERE charid = ?', (charid,))
        return {'ok': True}

    return jsonify(_with_cursor(remove))
