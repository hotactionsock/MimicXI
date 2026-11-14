"""Sponsors: accounts an admin trusts to direct one world bot each.

An admin assigns a sponsor to a bot (one bot per account, one sponsor per
bot). The sponsor can then, from the bot's page:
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
    DELETE /api/console/sponsors/<accid>         admin: end a sponsorship
"""
import re
import time

from flask import Blueprint, jsonify, request, session

from db import get_connection
import console as console_module
import nm_index

sponsors = Blueprint('sponsors', __name__)

JOB_ABBR = [
    '', 'WAR', 'MNK', 'WHM', 'BLM', 'RDM', 'THF', 'PLD', 'DRK', 'BST', 'BRD', 'RNG', 'SAM', 'NIN', 'DRG',
    'SMN', 'BLU', 'COR', 'PUP', 'DNC', 'SCH', 'GEO', 'RUN',
]
JOB_COLUMNS = [c.lower() for c in JOB_ABBR[1:]]
# Jobs the bot AI can play (worldbots_jobs.lua CAREER_WEIGHTS > 0) - pet jobs
# included (worldbots_pets.lua); not GEO yet.
PLAYABLE_JOBS = ['WAR', 'MNK', 'WHM', 'BLM', 'RDM', 'THF', 'PLD', 'DRK', 'BST', 'BRD', 'RNG', 'SAM', 'NIN', 'DRG',
                 'SMN', 'BLU', 'COR', 'PUP', 'DNC', 'SCH', 'RUN']
CRAFTS = {49: 'Woodworking', 50: 'Smithing', 51: 'Goldsmithing', 52: 'Clothcraft',
          53: 'Leathercraft', 54: 'Bonecraft', 55: 'Alchemy', 56: 'Cooking'}

# Must match worldbots_campaign.lua.
KINDS = {1: 'level', 2: 'craft', 3: 'nm', 4: 'zone', 5: 'treasure'}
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
    '  PRIMARY KEY (accid),'
    '  UNIQUE KEY charid (charid)'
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
]
_tables_ready = False


def _with_cursor(fn):
    global _tables_ready
    conn = get_connection()
    cur = conn.cursor()
    try:
        if not _tables_ready:
            for sql in _CREATE_TABLES + [console_module._CREATE_TABLE]:
                cur.execute(sql)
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
    cur.execute('SELECT s.accid, a.login, s.granted_at FROM world_bot_sponsors s'
                ' LEFT JOIN accounts a ON a.id = s.accid WHERE s.charid = ?', (charid,))
    row = cur.fetchone()
    return {'accid': row[0], 'account': row[1] or 'account %d' % row[0], 'since': row[2]} if row else None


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

def describe_campaign(kind, a, b, zone_names=None, nm_name=None, item_name=None):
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
    if kind == 4:
        zone = (zone_names or {}).get(a) or 'zone %d' % a
        return 'Train in %s for %d hour%s' % (zone, b, '' if b == 1 else 's')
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
    elif kind in (3, 5):
        current = prog
    else:
        current = prog // 3600

    item_name = None
    if kind == 3 and v.get('WB_C_ITEM', 0) > 0:
        cur.execute('SELECT name FROM item_basic WHERE itemid = ?', (v.get('WB_C_ITEM'),))
        row = cur.fetchone()
        item_name = nm_index._item_label(row[0]) if row else 'an item'

    return {
        'kind':        KINDS[kind],
        'item':        v.get('WB_C_ITEM', 0) or None,
        'nm':          _nm_status(cur, v) if kind == 3 and a > 0 else None,
        'nm_name':     _nm_name(cur, a) if kind == 3 and a > 0 else None,
        'text':        describe_campaign(kind, a, b, _zone_names(cur) if kind == 4 else None,
                                         _nm_name(cur, a) if kind == 3 and a > 0 else None, item_name),
        'current':     current,
        'target':      b,
        'started':     v.get('WB_C_START', 0),
        'online_sec':  v.get('WB_C_TIME', 0),
        'cap_sec':     CAP_ONLINE_SEC,
        'source':      {1: 'sponsor', 2: 'vote', 3: 'gm'}.get(v.get('WB_C_SRC', 0), 'gm'),
        'treasure':    {'grade': GRADES.get(a, GRADES[1])[0], 'limit_points': v.get('WB_C_LP', 0),
                        'gold': v.get('WB_C_GOLD', 0)} if kind == 5 else None,
    }


def _nm_name(cur, mob_id):
    nm = nm_index.find(cur, mob_id)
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
    return {
        'career': JOB_ABBR[career] if 0 < career < len(JOB_ABBR) else None,
        'second': 'none' if second == NO_SECOND_CAREER else (JOB_ABBR[second] if 0 < second < len(JOB_ABBR) else None),
        'main': JOB_ABBR[main] if 0 < main < len(JOB_ABBR) else None,
        'sub':  JOB_ABBR[sub] if 0 < sub < len(JOB_ABBR) else None,
        'hold': v.get('WB_S_HOLD', 0) > 0,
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
        return jsonify(sponsoring=None)

    def load(cur):
        cur.execute('SELECT s.charid, c.charname FROM world_bot_sponsors s INNER JOIN chars c ON c.charid = s.charid'
                    ' WHERE s.accid = ?', (session['accid'],))
        row = cur.fetchone()
        return {'charid': row[0], 'name': row[1]} if row else None

    return jsonify(sponsoring=_with_cursor(load))


@sponsors.route('/api/sponsor/options')
def api_sponsor_options():
    def load(cur):
        cur.execute('SELECT w.charid, c.charname FROM world_bots w INNER JOIN chars c ON c.charid = w.charid ORDER BY c.charname')
        bots = [{'charid': cid, 'name': name} for cid, name in cur.fetchall()]
        zones = sorted(({'id': zid, 'name': name} for zid, name in _zone_names(cur).items() if name),
                       key=lambda z: z['name'])
        return {
            'jobs':   PLAYABLE_JOBS,
            'crafts': [{'id': k, 'name': v} for k, v in sorted(CRAFTS.items())],
            'zones':  zones,
            'bots':   bots,
            'limits': {'job_level': MAX_JOB_LEVEL, 'craft_level': CRAFT_MAX_LEVEL,
                       'nm_count': MAX_NM_COUNT, 'zone_hours': MAX_ZONE_HOURS, 'caskets': MAX_CASKETS, 'cap_hours': CAP_ONLINE_SEC // 3600},
        }

    return jsonify(_with_cursor(load))


@sponsors.route('/api/sponsor/nmdrops')
def api_sponsor_nmdrops():
    """Item search for the NM campaign: "bounding" -> Bounding Boots, dropped by Leaping Lizzy."""
    query = request.args.get('q', '')[:40]
    return jsonify(items=_with_cursor(lambda cur: nm_index.search_items(cur, query)))


@sponsors.route('/api/sponsor/nms')
def api_sponsor_nms():
    """NM search for the campaign form: "leaping" -> Leaping Lizzy."""
    query = request.args.get('q', '')[:40]
    return jsonify(nms=_with_cursor(lambda cur: nm_index.search(cur, query)))


# ── Actions ──────────────────────────────────────────────────────────────────

class ActionError(Exception):
    pass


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


def build_action(data, charid, online, zone_ids=None, find_nm=None, nm_item=None):
    """A sponsor's request -> (command args, history detail, char vars to write
    if the bot is resting or None, needs_online). Raises ActionError."""
    action = str(data.get('action', ''))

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
        career = _job(data.get('career'))
        token = str(data.get('second') or '').strip().lower()
        if token in ('', 'auto'):
            second, second_text = 0, ''
        elif token == 'none':
            second, second_text = NO_SECOND_CAREER, ', no second career'
        else:
            second = _job(token)
            if second == career:
                raise ActionError('The second career must differ from the career')
            second_text = ', second career %s' % JOB_ABBR[second]
        args = 'career %s %s' % (JOB_ABBR[career], JOB_ABBR[second] if 0 < second < len(JOB_ABBR) else ('none' if second else 'auto'))
        # '[WB]CareerRoll' set: the one-time career re-roll must never undo a sponsor's pick.
        return args, 'Career: %s%s' % (JOB_ABBR[career], second_text),             {CAREER_DB_KEY: career, '[WB]Career2': second, '[WB]CareerRoll': 1}, False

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

    if action == 'leaveparty':
        return 'leaveparty', 'Leave its party', None, True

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
            args, detail, offline_vars, needs_online = build_action(data, charid, online, zone_ids,
                                                                    lambda mob_id: nm_index.find(cur, mob_id), nm_item)
        except ActionError as e:
            return 400, {'error': str(e)}

        if needs_online and not online:
            return 409, {'error': 'The bot is resting - bring it online first'}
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
        cur.execute('SELECT s.accid, a.login, s.charid, c.charname, s.granted_by, s.granted_at FROM world_bot_sponsors s'
                    ' LEFT JOIN accounts a ON a.id = s.accid LEFT JOIN chars c ON c.charid = s.charid ORDER BY a.login')
        rows = [{'accid': r[0], 'account': r[1], 'charid': r[2], 'bot': r[3], 'granted_by': r[4], 'granted_at': r[5]}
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
        cur.execute('SELECT charid FROM world_bot_sponsors WHERE accid = ?', (accid,))
        if cur.fetchone():
            return 409, {'error': '%s already sponsors a bot - end that first' % login}
        if _sponsor_of(cur, charid):
            return 409, {'error': 'That bot already has a sponsor'}
        cur.execute('INSERT INTO world_bot_sponsors (accid, charid, granted_by, granted_at) VALUES (?, ?, ?, ?)',
                    (accid, charid, _account_name(), int(time.time())))
        return 201, {'ok': True}

    status, body = _with_cursor(add)
    return jsonify(body), status


@sponsors.route('/api/console/sponsors/<int:accid>', methods=['DELETE'])
def api_console_sponsor_remove(accid):
    denied = _admin_error()
    if denied:
        return denied

    def remove(cur):
        cur.execute('DELETE FROM world_bot_sponsors WHERE accid = ?', (accid,))
        return {'ok': True}

    return jsonify(_with_cursor(remove))
