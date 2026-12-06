"""A bot's collections (the profile's Collections tab, beside Achievements):
what it has and what it still needs - so a sponsor can see at a glance which
spells a bot is missing and where to get them, and which battlefields it has
cleared.

    GET /api/bots/<charid>/collections
        spells:       per job it has levelled (main and sub first): spells known,
                      missing ones it could use now, and the next ones coming,
                      each with its scroll and where it's sold
        battlefields: every battlefield it has fought (as leader or member):
                      wins, losses, best time, last run
"""
import json
import os
import re
import time

from flask import Blueprint, abort, jsonify, request, session

from db import get_connection

collections = Blueprint('collections', __name__)

PRIORITY_SLOTS = 5
PRIORITY_VARS  = [f'WB_S_SPELL_{i}' for i in range(1, PRIORITY_SLOTS + 1)]

MAX_LEVEL = 75          # the server's cap (75-era)
COMING_LEVELS = 10      # "coming up": spells within this many levels of its job level
JOB_ABBR = ['', 'WAR', 'MNK', 'WHM', 'BLM', 'RDM', 'THF', 'PLD', 'DRK', 'BST', 'BRD', 'RNG', 'SAM', 'NIN', 'DRG',
            'SMN', 'BLU', 'COR', 'PUP', 'DNC', 'SCH', 'GEO', 'RUN']
JOB_COLS = [j.lower() for j in JOB_ABBR[1:]]
TRUST_GROUP = 8          # spell_list.group of Trust spells (ciphers, not scrolls)
BLUE_MAGIC_SKILL = 43    # learned from monsters, not scrolls
SUMMONING_SKILL = 38     # avatars and spirits: pacts from quests
# Expansions enabled on this server (settings/default/main.lua ENABLE_*);
# a spell tagged with any other can't be learned here. Geomancy is kept:
# GEO is a bot career job (worldbots_geo.lua).
ENABLED_TAGS = {None, '', 'ROTZ', 'COP', 'TOAU', 'WOTG'}
GEOMANCY_SKILL = 44

_ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
_VENDORS_LUA = os.path.join(_ROOT, 'scripts', 'globals', 'worldbots_scroll_vendors.lua')
_CACHE_SEC = 600
_static = {'at': 0}


def _label(raw):
    """cure_ii -> Cure II, utsusemi_ichi -> Utsusemi: Ichi style-ish."""
    words = (raw or '').replace('_', ' ').split()
    out = []
    for w in words:
        if re.fullmatch(r'(i|ii|iii|iv|v|vi)', w):
            out.append(w.upper())
        elif w in ('of', 'the') and out:
            out.append(w)
        else:
            out.append(w[:1].upper() + w[1:])
    return ' '.join(out)


def _vendors():
    """SCROLL_OF_X key -> [ 'Npc (Zone)' ] from the generated vendor table."""
    out = {}
    try:
        text = open(_VENDORS_LUA, encoding='utf-8').read()
    except OSError:
        return out
    zone = npc = None
    for line in text.splitlines():
        m = re.match(r'^    ([A-Z_]+) =\s*$', line)
        if m:
            zone = m.group(1)
            continue
        m = re.match(r"^        \['(.+)'\] =\s*$", line)
        if m:
            npc = m.group(1)
            continue
        m = re.match(r"^            '([A-Z0-9_]+)',", line)
        if m and zone and npc:
            out.setdefault(m.group(1), []).append('%s (%s)' % (npc, _label(zone.lower())))
    return out


def _load_static(cur):
    """Spells (with each job's level) and their scrolls - cached a while."""
    if time.time() - _static['at'] < _CACHE_SEC:
        return _static
    cur.execute('SELECT spellid, name, jobs, `group`, skill, content_tag FROM spell_list')
    spells = []
    for sid, name, jobs, group, skill, tag in cur.fetchall():
        if group == TRUST_GROUP or (tag not in ENABLED_TAGS and skill != GEOMANCY_SKILL):
            continue
        levels = bytes(jobs or b'')
        spells.append({'id': sid, 'name': name, 'levels': levels, 'skill': skill})
    names = ['scroll_of_' + s['name'] for s in spells]
    scrolls = {}
    for i in range(0, len(names), 400):
        chunk = names[i:i + 400]
        cur.execute('SELECT itemid, name FROM item_basic WHERE name IN (%s)' % ','.join('?' * len(chunk)), tuple(chunk))
        scrolls.update({n: iid for iid, n in cur.fetchall()})
    _static.update(at=time.time(), spells=spells, scrolls=scrolls, vendors=_vendors())
    return _static


def _spell_row(s, level, st):
    key = 'scroll_of_' + s['name']
    row = {'id': s['id'], 'name': _label(s['name']), 'level': level}
    if s['skill'] == BLUE_MAGIC_SKILL:
        row['source'] = 'Learned from monsters'
    elif key in st['scrolls']:
        row['scroll'] = {'id': st['scrolls'][key], 'name': _label(key)}
        sold = st['vendors'].get(key.upper())
        row['source'] = ('Sold by ' + ', '.join(sold)) if sold else 'Scroll: drop, quest or auction house'
    elif s['skill'] == SUMMONING_SKILL:
        row['source'] = 'Avatar pact (quest)'
    else:
        row['source'] = 'No scroll (quest or other)'
    return row


def _spells(cur, charid, st):
    cur.execute('SELECT mjob, sjob, mlvl, slvl FROM char_stats WHERE charid = ?', (charid,))
    stats = cur.fetchone()
    if stats is None:
        return None
    mjob, sjob = stats[0], stats[1]
    cur.execute('SELECT %s FROM char_jobs WHERE charid = ?' % ', '.join(JOB_COLS), (charid,))
    row = cur.fetchone() or [0] * len(JOB_COLS)
    job_levels = {j + 1: (row[j] or 0) for j in range(len(JOB_COLS))}
    cur.execute('SELECT spellid FROM char_spells WHERE charid = ?', (charid,))
    known = {r[0] for r in cur.fetchall()}

    # Its main, its sub, then every other job it has levelled past 1.
    order = [j for j in (mjob, sjob) if j] + sorted(j for j, lv in job_levels.items() if lv > 1 and j not in (mjob, sjob))
    out = []
    for job in order:
        lv = job_levels.get(job, 0)
        if lv <= 0:
            continue
        have, missing, coming, total = [], [], [], 0
        for s in st['spells']:
            need = s['levels'][job - 1] if len(s['levels']) >= job else 0
            if not need or need > MAX_LEVEL:
                continue
            total += 1
            if s['id'] in known:
                have.append({'id': s['id'], 'name': _label(s['name']), 'level': need})
            elif need <= lv:
                missing.append(_spell_row(s, need, st))
            elif need <= lv + COMING_LEVELS:
                coming.append(_spell_row(s, need, st))
        if total == 0:
            continue  # (a job with no spells: WAR, MNK...)
        key = lambda r: (r['level'], r['name'])
        out.append({'job': JOB_ABBR[job], 'level': lv, 'role': 'main' if job == mjob else 'sub' if job == sjob else None,
                    'known': len([h for h in have if h['level'] <= lv]), 'available': len([1 for s in st['spells']
                    if len(s['levels']) >= job and 0 < s['levels'][job - 1] <= lv]),
                    'total': total, 'missing': sorted(missing, key=key), 'coming': sorted(coming, key=key),
                    'have': sorted(have, key=key)})
    return out


def _battlefields(cur, charid):
    """Its battlefield runs from the activity log (bcnm_won / bcnm_lost are
    logged on the leader; member_ids lists everyone)."""
    cur.execute("SELECT charid, ts, event, data FROM world_bot_log WHERE event IN ('bcnm_won', 'bcnm_lost')"
                " AND (charid = ? OR data LIKE ?)", (charid, '%' + str(charid) + '%'))
    runs = {}
    for leader, ts, event, data in cur.fetchall():
        try:
            d = json.loads(data or '{}')
        except ValueError:
            continue
        members = [int(x) for x in str(d.get('member_ids', '')).split(',') if x.strip().isdigit()]
        if leader != charid and charid not in members:
            continue  # (the id turned up elsewhere in the text)
        key = d.get('name') or 'battlefield %s' % d.get('battlefield')
        r = runs.setdefault(key, {'name': _label(str(key).lower()), 'zone': d.get('zone'), 'cap': d.get('cap'),
                                  'wins': 0, 'losses': 0, 'best_minutes': None, 'last': 0, 'first_win': None})
        if event == 'bcnm_won':
            r['wins'] += 1
            mins = d.get('minutes')
            if isinstance(mins, (int, float)) and (r['best_minutes'] is None or mins < r['best_minutes']):
                r['best_minutes'] = mins
            r['first_win'] = ts if r['first_win'] is None else min(r['first_win'], ts)
        else:
            r['losses'] += 1
        r['last'] = max(r['last'], ts)
    return sorted(runs.values(), key=lambda r: (-r['wins'], r['name']))


def _can_prioritize(cur, charid):
    if 'accid' not in session:
        return False
    if session.get('is_admin', False):
        return True
    accid = session['accid']
    cur.execute('SELECT priv FROM accounts WHERE id = ?', (accid,))
    row = cur.fetchone()
    if row and int(row[0] or 0) >= 5:
        session['is_admin'] = True
        return True
    cur.execute('SELECT 1 FROM world_bot_sponsors WHERE charid = ? AND accid = ?', (charid, accid))
    return cur.fetchone() is not None


def _priority_scrolls(cur, charid):
    cur.execute(
        'SELECT varname, value FROM char_vars WHERE charid = ? AND varname IN (%s)' % ','.join('?' * len(PRIORITY_VARS)),
        (charid, *PRIORITY_VARS),
    )
    by_var = {v: int(val or 0) for v, val in cur.fetchall()}
    return [by_var[v] for v in PRIORITY_VARS if by_var.get(v, 0) > 0]


def _save_priority_scrolls(cur, charid, ids):
    cleaned = []
    for iid in ids:
        iid = int(iid)
        if iid > 0 and iid not in cleaned:
            cleaned.append(iid)
        if len(cleaned) >= PRIORITY_SLOTS:
            break
    for idx, varname in enumerate(PRIORITY_VARS):
        if idx < len(cleaned):
            cur.execute(
                'INSERT INTO char_vars (charid, varname, value) VALUES (?, ?, ?) '
                'ON DUPLICATE KEY UPDATE value = VALUES(value)',
                (charid, varname, cleaned[idx]),
            )
        else:
            cur.execute('DELETE FROM char_vars WHERE charid = ? AND varname = ?', (charid, varname))
    # Clear futile/retry lockouts so the bot chases newly pinned spells right away.
    cur.execute(
        "DELETE FROM char_vars WHERE charid = ? AND varname IN ('[WB]ScrollFutileLv', '[WB]ScrollFutileN', '[WB]ScrollFutileAt', '[WB]ScrollFutileZLv', '[WB]ScrollFutileZ', '[WB]ScrollTripAt')",
        (charid,),
    )
    return cleaned


@collections.route('/api/bots/<int:charid>/collections')
def api_bot_collections(charid):
    conn = get_connection()
    cur = conn.cursor()
    try:
        cur.execute('SELECT 1 FROM world_bots WHERE charid = ?', (charid,))
        if cur.fetchone() is None:
            abort(404)
        st = _load_static(cur)
        spells = _spells(cur, charid, st)
        if spells is None:
            abort(404)
        return jsonify(
            spells=spells,
            battlefields=_battlefields(cur, charid),
            cap=MAX_LEVEL,
            priority_scrolls=_priority_scrolls(cur, charid),
            priority_max=PRIORITY_SLOTS,
            can_prioritize=_can_prioritize(cur, charid),
        )
    finally:
        cur.close()
        conn.close()


@collections.route('/api/bots/<int:charid>/collections/priority', methods=['POST'])
def api_bot_collections_priority(charid):
    if 'accid' not in session:
        return jsonify(error='Not signed in'), 401
    if not request.is_json:
        return jsonify(error='Send JSON'), 415

    data = request.get_json(silent=True) or {}
    try:
        scroll_id = int(data.get('scroll_id') or 0)
    except (TypeError, ValueError):
        return jsonify(error='Invalid scroll_id'), 400
    want = bool(data.get('priority', True))
    if scroll_id <= 0:
        return jsonify(error='Invalid scroll_id'), 400

    conn = get_connection()
    cur = conn.cursor()
    try:
        cur.execute('SELECT 1 FROM world_bots WHERE charid = ?', (charid,))
        if cur.fetchone() is None:
            return jsonify(error='Bot not found'), 404
        if not _can_prioritize(cur, charid):
            return jsonify(error="Only this bot's sponsor or an admin can prioritize spells"), 403

        current = _priority_scrolls(cur, charid)
        if want:
            if scroll_id not in current:
                if len(current) >= PRIORITY_SLOTS:
                    return jsonify(error=f'You can prioritize at most {PRIORITY_SLOTS} spells at a time'), 409
                current.append(scroll_id)
        else:
            current = [x for x in current if x != scroll_id]

        updated = _save_priority_scrolls(cur, charid, current)
        return jsonify(priority_scrolls=updated, priority_max=PRIORITY_SLOTS)
    finally:
        cur.close()
        conn.close()
