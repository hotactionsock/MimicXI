"""Endgame loot priorities: which jobs each boss drop is meant for.

A GM sets, for any endgame drop (abjurations included), the order of jobs it
should go to - Ridill: WAR, DRK, THF, PLD... - and the jobs that should never
get it. The bots' loot council (scripts/globals/worldbots_endgame.lua
rankDrop / councilPick) reads it live: fewest HNM items had first, then a
sponsor's pick, then this order, then the bot's own reckoning of how well the
item's stats suit its job. A drop with no GM order uses that reckoning alone.
It also steers which endgame NMs the bots chase: a bot counts a boss as worth
it only for a drop meant for its job (lacksDrops).

Stored as server variables, read by the map server on every call:
    WB_LP_<itemId>          number of jobs listed (0 / absent: no GM order)
    WB_LP_<itemId>_<jobId>  its place (1 = first), 99 = never

    GET  /api/loot/priorities            every boss, its drops and abjurations, their orders
    POST /api/loot/priorities            admin: {"item_id": n, "order": ["WAR", ...], "never": ["BLM", ...]}
    GET  /api/loot/needs?job=WAR         what a job should be chasing, boss by boss
    GET  /api/loot/mybot                 the signed-in sponsor's bot: its job and its picks
                                         (set with POST /api/bots/<charid>/sponsor/actions
                                         {"action": "hnmwish", "boss": key, "item": id} - sponsors.py)
"""
import os
import re

from flask import Blueprint, jsonify, request, session

from db import get_connection
from linkshells import ENDGAME_DROPS, _item_key

loot_priority = Blueprint('loot_priority', __name__)

JOB_ABBR = [
    '', 'WAR', 'MNK', 'WHM', 'BLM', 'RDM', 'THF', 'PLD', 'DRK', 'BST', 'BRD', 'RNG', 'SAM', 'NIN', 'DRG',
    'SMN', 'BLU', 'COR', 'PUP', 'DNC', 'SCH', 'GEO', 'RUN',
]
JOB_ID = {a: i for i, a in enumerate(JOB_ABBR) if a}
NEVER = 99

_SCRIPTS = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..', 'scripts'))
_abjurations = None  # abjuration id -> (nq armour id, hq armour id)


def abjurations():
    """scripts/globals/abjurations.lua, item names resolved by scripts/enum/item.lua."""
    global _abjurations
    if _abjurations is None:
        enum = {}
        try:
            with open(os.path.join(_SCRIPTS, 'enum', 'item.lua'), encoding='utf-8') as f:
                for m in re.finditer(r'^\s*([A-Z0-9_]+)\s*=\s*(\d+)', f.read(), re.M):
                    enum[m.group(1)] = int(m.group(2))
            with open(os.path.join(_SCRIPTS, 'globals', 'abjurations.lua'), encoding='utf-8') as f:
                text = f.read()
            body = text[text.index('xi.abjurations'):]
            names = re.findall(r'xi\.item\.([A-Z0-9_]+)', body)
            ids = [enum.get(n) for n in names]
            out = {}
            for i in range(0, len(ids) - 4, 5):
                if ids[i] and ids[i + 3]:
                    out[ids[i]] = (ids[i + 3], ids[i + 4] or 0)
            _abjurations = out
        except (OSError, ValueError):
            _abjurations = {}
    return _abjurations


def _is_admin():
    return bool(session.get('is_admin', False))


def _jobs_of(mask):
    return [JOB_ABBR[j] for j in range(1, len(JOB_ABBR)) if mask & (1 << (j - 1))]


def _pretty(name):
    return ' '.join(w.capitalize() for w in (name or '').split('_'))


_yaml_drops = None  # mob name (data/zones/*/mobs.yaml template key) -> {item names}


def yaml_drops():
    """Loot tables from the zone data files (data/zones/<zone>/mobs.yaml):
    newer zones keep their mobs and drops there, not in mob_groups /
    mob_droplist (King Behemoth's Wyrmal Abjuration is only there)."""
    global _yaml_drops
    if _yaml_drops is None:
        out = {}
        try:
            import glob
            import yaml
            # (libyaml's C loader: the pure-Python one took 40-100s over these files)
            loader = getattr(yaml, 'CSafeLoader', yaml.SafeLoader)
            root = os.path.normpath(os.path.join(_SCRIPTS, '..', 'data', 'zones'))
            for path in glob.glob(os.path.join(root, '*', 'mobs.yaml')):
                try:
                    with open(path, encoding='utf-8') as f:
                        doc = yaml.load(f, Loader=loader) or {}
                except (OSError, yaml.YAMLError):
                    continue
                for name, mob in (doc.get('templates') or {}).items():
                    loot = (mob or {}).get('loot') or {}
                    items = set()
                    for d in loot.get('drops') or []:
                        if isinstance(d, dict):
                            if d.get('item'):
                                items.add(str(d['item']))
                            for k in (d.get('one_of') or {}):
                                items.add(str(k))
                    if items:
                        out.setdefault(name, set()).update(items)
        except ImportError:
            pass
        _yaml_drops = out
    return _yaml_drops


# Each boss's HQ form, whose drop table (abjurations) counts too.
BOSS_HQ = {'behemoth': 'King Behemoth', 'fafnir': 'Nidhogg', 'adamantoise': 'Aspidochelone'}


def _boss_items(cur, key, boss_name):
    """[(item_id, kind)] - its listed drops, then the abjurations it (or its
    HQ form - King Behemoth's Wyrmal Abjuration) drops."""
    out = []
    for name in ENDGAME_DROPS[key][1]:
        cur.execute('SELECT itemid FROM item_basic WHERE name = ? LIMIT 1', (_item_key(name),))
        row = cur.fetchone()
        if row:
            out.append((int(row[0]), 'drop'))
    abj = abjurations()
    if abj:
        names = [boss_name.replace(' ', '_')]
        if key in BOSS_HQ:
            names.append(BOSS_HQ[key].replace(' ', '_'))
        cur.execute('SELECT DISTINCT d.itemId FROM mob_pools p JOIN mob_groups g ON g.poolid = p.poolid '
                    'JOIN mob_droplist d ON d.dropId = g.dropid WHERE p.name IN (%s)' % ','.join('?' * len(names)),
                    names)
        found = {int(r[0]) for r in cur.fetchall()}
        # (and the zone data files' loot tables - by item name)
        ynames = set()
        for n in names:
            ynames |= yaml_drops().get(n, set())
        if ynames:
            marks = ','.join('?' * len(ynames))
            cur.execute('SELECT itemid FROM item_basic WHERE name IN (%s)' % marks, list(ynames))
            found |= {int(r[0]) for r in cur.fetchall()}
        seen = {i for i, _ in out}
        for item_id in sorted(found):
            if item_id in abj and item_id not in seen:
                out.append((item_id, 'abjuration'))
                seen.add(item_id)
    return out


def boss_item_ids(key):
    """Everything a boss's loot council hands out that a sponsor can pick:
    its listed drops and its abjurations."""
    if key not in ENDGAME_DROPS:
        return set()
    conn = get_connection()
    try:
        return {i for i, _ in _boss_items(conn.cursor(), key, ENDGAME_DROPS[key][0])}
    finally:
        conn.close()


def _orders(cur, item_ids):
    """item_id -> {'order': [abbr...], 'never': [abbr...]}"""
    out = {i: {'order': [], 'never': []} for i in item_ids}
    if not item_ids:
        return out
    cur.execute("SELECT name, value FROM server_variables WHERE name LIKE 'WB\\_LP\\_%'")
    places = {}
    for name, value in cur.fetchall():
        parts = name.split('_')  # WB, LP, item[, job]
        if len(parts) == 4 and parts[2].isdigit() and parts[3].isdigit():
            item, job = int(parts[2]), int(parts[3])
            if item in out and 0 < job < len(JOB_ABBR) and value:
                places.setdefault(item, []).append((int(value), JOB_ABBR[job]))
    for item, lst in places.items():
        lst.sort()
        out[item]['order'] = [a for v, a in lst if v < NEVER]
        out[item]['never'] = [a for v, a in lst if v >= NEVER]
    return out


def _catalogue(cur):
    bosses = []
    all_items = []
    for key, (boss_name, _) in ENDGAME_DROPS.items():
        items = _boss_items(cur, key, boss_name)
        bosses.append((key, boss_name, items))
        all_items += [i for i, _ in items]
    abj = abjurations()
    info = {}
    if all_items:
        lookup = set(all_items) | {a[0] for i, a in abj.items() if i in all_items}
        marks = ','.join('?' * len(lookup))
        cur.execute('SELECT b.itemid, b.name, e.jobs, e.level FROM item_basic b LEFT JOIN item_equipment e ON e.itemId = b.itemid '
                    'WHERE b.itemid IN (%s)' % marks, list(lookup))
        for item_id, name, jobs, level in cur.fetchall():
            info[int(item_id)] = {'name': _pretty(name), 'jobs': int(jobs or 0), 'level': int(level or 0)}
    orders = _orders(cur, all_items)
    out = []
    for key, boss_name, items in bosses:
        drops = []
        for item_id, kind in items:
            meta = info.get(item_id, {'name': str(item_id), 'jobs': 0, 'level': 0})
            makes = None
            if kind == 'abjuration' and item_id in abj:
                armour = info.get(abj[item_id][0])
                if armour:
                    makes = armour['name']
                    meta = {**meta, 'jobs': armour['jobs'], 'level': armour['level']}
            drops.append({
                'item_id': item_id, 'name': meta['name'], 'kind': kind, 'makes': makes,
                'level': meta['level'], 'jobs': _jobs_of(meta['jobs']),
                'order': orders[item_id]['order'], 'never': orders[item_id]['never'],
            })
        label = boss_name + (' / ' + BOSS_HQ[key] if key in BOSS_HQ else '')
        out.append({'key': key, 'name': label, 'drops': drops})
    return out


@loot_priority.route('/api/loot/priorities')
def api_priorities():
    conn = get_connection()
    try:
        return jsonify({'bosses': _catalogue(conn.cursor()), 'jobs': JOB_ABBR[1:], 'admin': _is_admin()})
    finally:
        conn.close()


@loot_priority.route('/api/loot/priorities', methods=['POST'])
def api_set_priority():
    if not _is_admin():
        return jsonify({'error': 'GMs only.'}), 403
    body = request.get_json(silent=True) or {}
    try:
        item_id = int(body.get('item_id'))
    except (TypeError, ValueError):
        return jsonify({'error': 'Which item?'}), 400
    order = [j for j in (body.get('order') or []) if j in JOB_ID]
    never = [j for j in (body.get('never') or []) if j in JOB_ID and j not in order]
    order = list(dict.fromkeys(order))  # (no repeats, first place kept)

    conn = get_connection()
    try:
        cur = conn.cursor()
        # Only endgame drops (what the page lists) - not any server variable.
        if item_id not in {d['item_id'] for b in _catalogue(cur) for d in b['drops']}:
            return jsonify({'error': 'Not an endgame drop.'}), 400
        cur.execute("DELETE FROM server_variables WHERE name = ? OR name LIKE ?",
                    ('WB_LP_%d' % item_id, 'WB\\_LP\\_%d\\_%%' % item_id))
        rows = [('WB_LP_%d_%d' % (item_id, JOB_ID[a]), n) for n, a in enumerate(order, 1)]
        rows += [('WB_LP_%d_%d' % (item_id, JOB_ID[a]), NEVER) for a in never]
        if rows:
            rows.append(('WB_LP_%d' % item_id, len(order) or 1))
        for name, value in rows:
            cur.execute('INSERT INTO server_variables (name, value) VALUES (?, ?) '
                        'ON DUPLICATE KEY UPDATE value = VALUES(value)', (name, value))
        conn.commit()
        return jsonify({'ok': True, 'item_id': item_id, 'order': order, 'never': never})
    finally:
        conn.close()


@loot_priority.route('/api/loot/mybot')
def api_my_bot():
    """The bot the signed-in account sponsors: its main job and its pick for
    each boss (null when it sponsors none)."""
    if 'accid' not in session:
        return jsonify(bot=None)
    conn = get_connection()
    try:
        cur = conn.cursor()
        want = request.args.get('charid', type=int)
        cur.execute('SELECT s.charid, c.charname, st.mjob FROM world_bot_sponsors s JOIN chars c ON c.charid = s.charid '
                    'LEFT JOIN char_stats st ON st.charid = s.charid WHERE s.accid = ? '
                    'ORDER BY (s.charid = ?) DESC, s.granted_at, s.charid', (session['accid'], want or 0))
        row = cur.fetchone()
        if not row:
            return jsonify(bot=None)
        charid, name, mjob = row
        cur.execute(r"SELECT varname, value FROM char_vars WHERE charid = ? AND varname LIKE 'WB\_S\_HNMWISH\_%'", (charid,))
        picks = {v[len('WB_S_HNMWISH_'):]: int(val) for v, val in cur.fetchall() if int(val) > 0}
        job = JOB_ABBR[mjob] if mjob and 0 < mjob < len(JOB_ABBR) else None
        return jsonify(bot={'charid': charid, 'name': name, 'job': job, 'picks': picks})
    finally:
        conn.close()


@loot_priority.route('/api/loot/needs')
def api_needs():
    """What a job should be chasing: every endgame drop it can use, where it
    stands for it (a GM's place, or "open" with no GM order), boss by boss."""
    job = (request.args.get('job') or '').upper()
    if job not in JOB_ID:
        return jsonify({'error': 'Which job?'}), 400
    conn = get_connection()
    try:
        out = []
        for boss in _catalogue(conn.cursor()):
            wants = []
            for d in boss['drops']:
                if job in d['never'] or (d['jobs'] and job not in d['jobs']):
                    continue
                if d['order']:
                    if job not in d['order']:
                        wants.append({**d, 'place': None, 'status': 'after the listed jobs'})
                        continue
                    place = d['order'].index(job) + 1
                    wants.append({**d, 'place': place, 'status': 'first pick' if place == 1 else '#%d' % place})
                else:
                    wants.append({**d, 'place': None, 'status': 'open - by stats'})
            if wants:
                out.append({'key': boss['key'], 'name': boss['name'], 'drops': wants})
        return jsonify({'job': job, 'bosses': out})
    finally:
        conn.close()
