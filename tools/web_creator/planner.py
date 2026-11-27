"""The gear planner (the bot page's Gear tab), per job the bot holds - worked
out from the database, no live bot needed (asked for 2026-11-25: "set up the
planner for each job the bot holds - rather than it pulling from live so
sponsors have full control over gear").

For a job (and sub job and weapon), a situation - TP, a weapon skill, tanking,
idle, nuking, curing - and a target level:
  * its set for that situation, slot by slot: what its sponsor pinned
    (world_bot_gearsets, which the bot always wears), else its own pick - the
    best it owns, by the same sums (gear_calc.py; the bots' gear weights are
    generated from them so they choose alike)
  * per slot (/upgrades): what else it owns, and what it could get - ranked
    by what each adds, with where to get it (monsters, NMs, caskets, the
    Auction House, crafting)

    GET /api/bots/<charid>/planner?job=&sub=&weapon=&situation=&target=&tp=
    GET /api/bots/<charid>/planner/upgrades?...&slot=N
"""
import os
import re
import time
from collections import ChainMap

from flask import Blueprint, abort, jsonify, request

from db import get_connection
import gear_calc as G
import gear_model as M

planner = Blueprint('planner', __name__)

TARGET_DEFAULT_ABOVE = 10
SET_FOR = {'tp': 'engaged', 'tank': 'engaged', 'idle': 'idle', 'nuke': 'nuke', 'cure': 'cure', 'ws': 'ws'}
SLOT_NAMES = {0: 'Main', 1: 'Sub', 2: 'Ranged', 3: 'Ammo', 4: 'Head', 5: 'Body', 6: 'Hands', 7: 'Legs', 8: 'Feet',
              9: 'Neck', 10: 'Waist', 11: 'Ear 1', 12: 'Ear 2', 13: 'Ring 1', 14: 'Ring 2', 15: 'Back'}
JOB_ABBR = ['', 'WAR', 'MNK', 'WHM', 'BLM', 'RDM', 'THF', 'PLD', 'DRK', 'BST', 'BRD', 'RNG', 'SAM', 'NIN', 'DRG',
            'SMN', 'BLU', 'COR', 'PUP', 'DNC', 'SCH', 'GEO', 'RUN']
# worldbots_jobs.lua FEEDERS: the sub jobs a career wants, best first.
FEEDERS = {'PLD': ['WAR', 'WHM'], 'NIN': ['WAR', 'THF'], 'DRK': ['WAR', 'BLM'], 'SAM': ['WAR', 'MNK'],
           'DRG': ['WAR', 'MNK'], 'RUN': ['WAR', 'RDM'], 'DNC': ['THF'], 'BLU': ['BLM', 'RDM'], 'COR': ['THF', 'RDM'],
           'BRD': ['WHM', 'RDM'], 'SCH': ['RDM', 'WHM', 'BLM'], 'SMN': ['WHM', 'BLM'], 'GEO': ['RDM', 'BLM', 'WHM'],
           'RNG': ['WAR', 'THF'], 'BST': ['WAR', 'THF', 'WHM'], 'PUP': ['WAR', 'MNK', 'THF']}
MIN_JOB_LEVEL = 5
AUG_BASE = 1_000_000  # augmented copies get their own ids from here (this request only)


class _Args(dict):
    """A plain dict that answers .get(key, type=int) as request.args does."""
    def get(self, key, default=None, type=None):
        v = dict.get(self, key, default)
        if v is None or type is None:
            return v
        try:
            return type(v)
        except (TypeError, ValueError):
            return default


class PlanError(Exception):
    def __init__(self, message, status):
        super().__init__(message)
        self.status = status


def _item(items_db, iid):
    it = items_db.get(iid) if iid else None
    if not it:
        return None
    return {'id': it.get('real', iid), 'name': it['name'].replace('_', ' ').title(), 'level': it['level'],
            'augmented': 'real' in it}


def _pct(v, base):
    return round((v - base) / base * 100, 1) if base > 0 else None


def _default_sub(cur, charid, job, levels):
    cur.execute('SELECT mjob, sjob FROM char_stats WHERE charid = ?', (charid,))
    row = cur.fetchone()
    if row and row[0] == job and row[1]:
        return row[1]
    abbr = JOB_ABBR[job]
    for want in FEEDERS.get(abbr, []):
        j = JOB_ABBR.index(want)
        if levels.get(j, 0) > 1:
            return j
    others = sorted(((lv, j) for j, lv in levels.items() if j != job and lv > 1), reverse=True)
    return others[0][1] if others else 0


def _setup(cur, charid, args=None):
    """args: the request's (default), or a dict (upgrade_planner.py, outside a request)."""
    args = request.args if args is None else _Args(args)
    cur.execute('SELECT 1 FROM world_bots WHERE charid = ?', (charid,))
    if cur.fetchone() is None:
        abort(404)
    items_db = G.items(cur)
    levels = M.job_levels(cur, charid)
    jobs = [{'job': j, 'abbr': JOB_ABBR[j], 'level': lv} for j, lv in sorted(levels.items(), key=lambda x: -x[1])
            if lv >= MIN_JOB_LEVEL and 0 < j < len(JOB_ABBR)]
    if not jobs:
        raise PlanError('No job levelled far enough to plan for yet.', 409)
    cur.execute('SELECT mjob FROM char_stats WHERE charid = ?', (charid,))
    row = cur.fetchone()
    job = args.get('job', type=int) or (row[0] if row and levels.get(row[0], 0) >= MIN_JOB_LEVEL else jobs[0]['job'])
    if levels.get(job, 0) < 1:
        raise PlanError("It hasn't that job.", 400)
    sub = args.get('sub', type=int)
    if sub is None:
        sub = _default_sub(cur, charid, job, levels)
    model = M.char_model(cur, charid, job, sub or None)
    lvl = model['level']
    job_bit = 1 << (job - 1)

    # What it owns, and where one copy sits ("<bag>:<slot>": its hover card,
    # augments included - /api/character/<id>/item-cards). An augmented copy first.
    # An augmented copy is a piece of its own - scored on what it has, base
    # stats plus its augments (gear_calc.augment_mods) - under an id of its own
    # (AUG_BASE + n) that maps back to the real item ('real') for icons and pins.
    cur.execute('SELECT itemId, location, slot, extra FROM char_inventory WHERE charid = ?', (charid,))
    owned, where, overlay, aug_copies = {}, {}, {}, {}
    for iid, loc, slot, extra in cur.fetchall():
        if iid not in items_db:
            continue
        aug = G.augment_mods(cur, extra)
        if aug:
            vid = AUG_BASE + len(overlay)
            mods = dict(items_db[iid]['mods'])
            for k, v in aug.items():
                mods[k] = mods.get(k, 0) + v
            overlay[vid] = {**items_db[iid], 'id': vid, 'mods': mods, 'real': iid}
            owned[vid] = 1
            where[vid] = '%d:%d' % (loc, slot)
            aug_copies.setdefault(iid, []).append(vid)
            continue
        owned[iid] = owned.get(iid, 0) + 1
        where.setdefault(iid, '%d:%d' % (loc, slot))
    items_db = ChainMap(overlay, items_db)
    owned_real = {items_db[i].get('real', i) for i in owned}
    cur.execute('SELECT setname, slot, itemid FROM world_bot_gearsets WHERE charid = ? AND job = ? AND itemid > 0', (charid, job))
    pins = {}
    for setname, slot, iid in cur.fetchall():
        # (Pinned by item: if all it has of it are augmented copies, it wears one of those.)
        if iid not in owned and aug_copies.get(iid):
            iid = aug_copies[iid][0]
        pins.setdefault(setname, {})[slot] = iid

    # The weapon: chosen here, else its sponsor's pin, else what it wields now
    # on this job, else the best it owns for this job (by TP).
    weapons = [iid for iid in owned if iid < AUG_BASE and items_db[iid]['slot'] & 1 and items_db[iid]['jobs'] & job_bit
               and items_db[iid]['level'] <= lvl and items_db[iid].get('dmg')]
    weapon = args.get('weapon', type=int)
    if weapon not in weapons:
        weapon = pins.get('weapons', {}).get(0)
        if weapon not in weapons:
            cur.execute('SELECT ci.itemId FROM char_equip e JOIN char_inventory ci ON ci.charid = e.charid'
                        ' AND ci.location = e.containerid AND ci.slot = e.slotid JOIN char_stats st ON st.charid = e.charid'
                        ' WHERE e.charid = ? AND e.equipslotid = 0 AND st.mjob = ?', (charid, job))
            r = cur.fetchone()
            weapon = r[0] if r and r[0] in weapons else None
        if weapon is None and weapons:
            tgt0 = G.target(cur, lvl)

            def tp_of(w):
                st = M.compute(model, items_db, {0: w})
                return G.evaluate({'kind': 'tp'}, st, tgt0, {'delay': items_db[w].get('delay', 480), 'best_ws': None})[0]
            weapon = max(weapons, key=tp_of)

    base = M.compute(model, items_db, {0: weapon} if weapon else {})
    wsl = G.weapon_skills(cur, int(base['skillType']), int(base['skill']), job, sub or 0)
    situations = [{'key': 'tp', 'name': 'TP (auto-attack + WS)'}] + \
        [{'key': 'ws:' + w['key'], 'name': w['name']} for w in wsl] + \
        [{'key': 'tank', 'name': 'Tanking'}, {'key': 'idle', 'name': 'Idle'}, {'key': 'nuke', 'name': 'Nuking (estimate)'},
         {'key': 'cure', 'name': 'Curing (estimate)'}]
    # What it opens on: the job's own business - curing, nuking, tanking - else its best weapon skill.
    role = {'WHM': 'cure', 'BLM': 'nuke', 'SCH': 'nuke', 'GEO': 'nuke', 'SMN': 'idle', 'PLD': 'tank', 'RUN': 'tank'}
    key = args.get('situation') or role.get(JOB_ABBR[job]) or ('ws:' + wsl[-1]['key'] if wsl else 'tp')
    tp = max(1000, min(3000, args.get('tp', type=int) or G.DEFAULT_TP))
    tgt = G.target(cur, args.get('target', type=int) or min(99, lvl + TARGET_DEFAULT_ABOVE))
    if key.startswith('ws:'):
        ws = next((w for w in wsl if w['key'] == key[3:]), None)
        if ws is None:
            key = 'tp'
            sit = {'kind': 'tp'}
        else:
            sit = {'kind': 'ws', 'ws': ws, 'tp': tp}
    elif key in SET_FOR:
        sit = {'kind': key}
    else:
        raise PlanError('Unknown situation', 400)
    setname = SET_FOR[sit['kind']]
    ctx = {'delay': items_db[weapon].get('delay', 480) if weapon else 480, 'best_ws': wsl[-1] if wsl else None,
           'healing': model['skill'](33)}

    def value(gear):
        return G.evaluate(sit, M.compute(model, items_db, gear), tgt, ctx)

    # Its set: the pinned slots fixed, the rest its own pick (the best it owns).
    pinned = dict(pins.get(setname, {}))
    free = {iid: n for iid, n in owned.items()}
    gear = {0: weapon} if weapon else {}
    gear.update(pinned)
    gear = _best_owned(sit, value, items_db, free, gear, job_bit, lvl, fixed=set(pinned) | {0})
    v, d = value(gear)
    return {'where': where, 'owned_real': owned_real, 'items': items_db, 'model': model, 'job': job, 'sub': model['sub'], 'lvl': lvl, 'jobs': jobs,
            'weapon': weapon, 'weapons': weapons, 'owned': owned, 'pinned': pinned, 'gear': gear, 'sit': sit,
            'key': key, 'tp': tp, 'tgt': tgt, 'setname': setname, 'situations': situations, 'value': value,
            'v': v, 'd': d, 'levels': levels}


def _fits(it, slot, job_bit, lvl):
    return it['slot'] & (1 << slot) and it['jobs'] & job_bit and it['level'] <= lvl


def _best_owned(sit, value, items_db, owned, gear, job_bit, lvl, fixed, rounds=3):
    """Slot by slot, the best of what it owns (pairs need two copies)."""
    # Ties (a piece that adds nothing to this set's number - DEF and HP for a
    # TP set): wear something rather than nothing, the higher level one - as
    # the bots do (the engine's level tie-break), and their DEF/HP still count.
    def tie(iid):
        it = items_db.get(iid) if iid else None
        return (it['level'] + 1) if it else 0

    best = dict(gear)
    current = value(best)[0]
    for _ in range(rounds):
        changed = False
        for slot in G.ARMOUR_SLOTS:
            if slot in fixed:
                continue
            for iid in owned:
                it = items_db[iid]
                if iid == best.get(slot) or not _fits(it, slot, job_bit, lvl):
                    continue
                if sum(1 for s, x in best.items() if x == iid and s != slot) >= owned[iid]:
                    continue
                v = value({**best, slot: iid})[0]
                if v > current + 1e-6 or (abs(v - current) <= 1e-6 and tie(iid) > tie(best.get(slot))):
                    best, current, changed = {**best, slot: iid}, max(v, current), True
        if not changed:
            break
    return best


@planner.route('/api/bots/<int:charid>/planner')
def api_planner(charid):
    conn = get_connection()
    cur = conn.cursor()
    try:
        try:
            p = _setup(cur, charid)
        except PlanError as e:
            return jsonify(error=str(e)), e.status
        items_db = p['items']
        slots = []
        for s in range(16):
            iid = p['gear'].get(s)
            it = _item(items_db, iid)
            if it:
                it['card'] = p['where'].get(iid)
            slots.append({'slot': s, 'name': SLOT_NAMES[s], 'item': it,
                          'pinned': s in p['pinned'], 'weapon': s not in G.ARMOUR_SLOTS})
        m = p['model']
        return jsonify(
            job=p['job'], job_abbr=JOB_ABBR[p['job']], level=p['lvl'], sub=p['sub'], sub_level=m['slevel'],
            jobs=p['jobs'], subs=[{'job': j, 'abbr': JOB_ABBR[j], 'level': min(lv, p['lvl'] // 2)}
                                  for j, lv in sorted(p['levels'].items(), key=lambda x: -x[1]) if j != p['job'] and lv > 1],
            weapon=_item(items_db, p['weapon']), weapons=[_item(items_db, w) for w in p['weapons']],
            situation=p['key'], situations=p['situations'], target={'level': p['tgt']['level']}, tp=p['tp'],
            set=p['setname'], value=round(p['v']), details=p['d'], slots=slots)
    finally:
        cur.close()
        conn.close()


SHOWN = 6
SOON_LEVELS = 5
PAIR = {11: (11, 12), 12: (11, 12), 13: (13, 14), 14: (13, 14)}


@planner.route('/api/bots/<int:charid>/planner/upgrades')
def api_planner_upgrades(charid):
    """One slot: what else it owns (to pin), and what it could get - each
    ranked by what it adds to its set for this situation."""
    import gear_tab as T
    slot = request.args.get('slot', type=int)
    if slot not in G.ARMOUR_SLOTS:
        return jsonify(error='Pick an armour slot'), 400
    conn = get_connection()
    cur = conn.cursor()
    try:
        try:
            p = _setup(cur, charid)
        except PlanError as e:
            return jsonify(error=str(e)), e.status
        items_db, gear, lvl = p['items'], p['gear'], p['lvl']
        job_bit = 1 << (p['job'] - 1)
        positions = PAIR.get(slot, (slot,))
        cap = min(lvl + SOON_LEVELS, T.LEVEL_CAP)
        st = T._load(cur)
        drops = T.nm_index.source_items(cur)  # (HNMs, pop NMs and battlefield crates too)
        endgame_of = _endgame_items()
        caskets = casket_index()

        def with_item(iid):
            return max(p['value']({**gear, pos: iid})[0] for pos in positions)

        # What it owns that fits, best first (the one worn included, at +0).
        mine = []
        for iid in p['owned']:
            it = items_db[iid]
            if _fits(it, slot, job_bit, lvl) and (gear.get(slot) == iid or not any(gear.get(pos) == iid for pos in positions)):
                v = p['v'] if gear.get(slot) == iid else with_item(iid)
                mine.append({'id': it.get('real', iid), 'augmented': 'real' in it, 'card': p['where'].get(iid),
                             'name': it['name'].replace('_', ' ').title(), 'level': it['level'],
                             'pct': _pct(v, p['v']), 'worn': gear.get(slot) == iid})
        mine.sort(key=lambda x: -(x['pct'] or 0))

        found = []
        for it in items_db.values():
            if not (it['slot'] & (1 << slot)) or not (it['jobs'] & job_bit) or it['level'] > cap or not it['mods'] \
                    or it['id'] in p['owned_real'] or it['id'] >= AUG_BASE:
                continue
            v = with_item(it['id'])
            if v > p['v'] * 1.001:
                found.append((v, it))
        found.sort(key=lambda x: (-x[0], x[1]['level']))
        out, seen = [], {}
        for v, it in found:
            sig = (it['slot'], it['level'], tuple(sorted(it['mods'].items())))
            if sig in seen:
                seen[sig]['variants'].append(it['name'].replace('_', ' ').title())
                continue
            src = T._sources(cur, st['items'][it['id']], st['crafted'], drops) if it['id'] in st['items'] else \
                {'drops': [], 'ah': None, 'craft': None}
            src['caskets'] = caskets.get(it['id'], [])[:3]
            if not (src['drops'] or src['ah'] or src['craft'] or src['caskets'] or src.get('battlefields')):
                continue
            routes = _routes(it['id'], src, endgame_of)
            entry = {'id': it['id'], 'routes': routes, 'name': it['name'].replace('_', ' ').title(), 'level': it['level'], 'soon': it['level'] > lvl,
                     'rare': bool(it['flags'] & 0x8000), 'ex': bool(it['flags'] & 0x4000), 'pct': _pct(v, p['v']),
                     'stats': T._stats(st['items'][it['id']], T._weights(JOB_ABBR[p['job']])) if it['id'] in st['items'] else [],
                     'sources': src, 'variants': []}
            seen[sig] = entry
            out.append(entry)
            if len(out) >= SHOWN:
                break
        for e in out:
            if e['variants']:
                e['name'] = ' / '.join([e['name']] + e['variants'])
        return jsonify(slot=slot, name=SLOT_NAMES[slot], pinned=slot in p['pinned'], owned=mine[:SHOWN], upgrades=out)
    finally:
        cur.close()
        conn.close()


_endgame = {}


def _endgame_items():
    """item id -> (boss key, boss name) for the endgame bosses' loot (linkshells.py ENDGAME_DROPS)."""
    if 'data' not in _endgame:
        import linkshells as ls_module
        import loot_priority
        out = {}
        for key, (name, _) in ls_module.ENDGAME_DROPS.items():
            for iid in loot_priority.boss_item_ids(key):
                out.setdefault(iid, (key, name))
        _endgame['data'] = out
    return _endgame['data']


_results = {}


def _recipe_results():
    """Item ids a recipe makes (its normal result) - what crafter orders can ask for."""
    if 'ids' not in _results:
        conn = get_connection()
        cur = conn.cursor()
        try:
            cur.execute('SELECT DISTINCT Result FROM synth_recipes WHERE Desynth = 0')
            _results['ids'] = {r[0] for r in cur.fetchall()}
        finally:
            cur.close()
            conn.close()
    return _results['ids']


def _routes(item_id, src, endgame_of):
    """How its sponsor can make it go after this (the "Prioritise" buttons):
    each a sponsor action the bot already carries out."""
    out = []
    for d in src.get('drops', []):
        if d.get('scripted'):
            continue  # (an HNM or pop NM: its linkshell's business - see 'endgame')
        if d.get('nm'):
            out.append({'route': 'nm', 'label': 'Hunt %s for it' % d['mob'], 'mob': d['id']})
        else:
            out.append({'route': 'farm', 'label': 'Farm %s for it' % d['mob'], 'mob': d['id']})
    for c in src.get('caskets', [])[:2]:
        if c.get('zone_id'):
            out.append({'route': 'casket', 'label': 'Hunt caskets in %s (4h)' % c['zone'], 'zone': c['zone_id']})
    craft = src.get('craft')
    if craft and item_id in _recipe_results():  # (an HQ "+1" is luck, not a recipe's result: no order for it)
        out.append({'route': 'order', 'label': 'Have it crafted (%s %s)' % (craft.get('craft'), craft.get('level'))})
    for b in src.get('battlefields', [])[:1]:
        out.append({'route': 'bfwish', 'label': 'Run %s for it%s' % (b.get('name'), (' (%s)' % b['orb']) if b.get('orb') else '')})
    ah = src.get('ah') or {}
    price = ah.get('lowest') or ah.get('recent')
    if price:
        out.append({'route': 'ah', 'label': 'Buy on the AH (up to %s gil)' % f'{int(price * 1.1):,}', 'max': int(price * 1.1)})
    if item_id in endgame_of:
        key, name = endgame_of[item_id]
        import linkshells as ls_module
        needs = ls_module.SKY_NEEDS.get(key)
        out.append({'route': 'endgame', 'label': 'Its pick from %s (linkshell loot)' % name, 'boss': key,
                    'needs': ('pops with ' + needs) if needs else None})
    return out[:6]


_caskets = {}


def casket_index():
    """Item id -> [{zone, chance %, tier}] from scripts/globals/casket_loot.lua:
    the zones whose treasure caskets can hold it, and its share of that list
    (a casket rolls from it; the regional item is a rare extra)."""
    if 'data' in _caskets:
        return _caskets['data']
    root = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))

    def enum(path):
        out = {}
        for line in open(path, encoding='utf-8'):
            m = re.match(r'\s*([A-Z0-9_]+)\s*=\s*(\d+),', line)
            if m:
                out[m.group(1)] = int(m.group(2))
        return out
    item_ids = enum(os.path.join(root, 'scripts', 'enum', 'item.lua'))
    zone_ids = enum(os.path.join(root, 'scripts', 'enum', 'zone.codegen.lua'))
    conn = get_connection()
    cur = conn.cursor()
    cur.execute('SELECT zoneid, name FROM zone_settings')
    zone_names = {z: (n or '').replace('_', ' ') for z, n in cur.fetchall()}
    cur.close()
    conn.close()

    lists = {}
    zone, current = None, None
    for line in open(os.path.join(root, 'scripts', 'globals', 'casket_loot.lua'), encoding='utf-8'):
        m = re.match(r'\s*\[xi\.zone\.([A-Z0-9_]+)\]\s*=', line)
        if m:
            zone, current = zone_ids.get(m.group(1)), None
            continue
        m = re.match(r'\s*regionalItems\s*=\s*{(.*)}', line)
        if m and zone:
            for k in re.findall(r'xi\.item\.([A-Z0-9_]+)', m.group(1)):
                if k in item_ids:
                    lists.setdefault((zone, 'regional'), []).append((item_ids[k], 0))
            continue
        m = re.match(r'\s*(items|itemsHi|itemsLow|temps|tempsHi|tempsLow)\s*=', line)
        if m and zone:
            current = m.group(1)
            continue
        m = re.search(r'itemId\s*=\s*xi\.item\.([A-Z0-9_]+)\s*,\s*weight\s*=\s*(\d+)', line)
        if m and zone and current in ('items', 'itemsHi', 'itemsLow') and m.group(1) in item_ids:
            lists.setdefault((zone, current), []).append((item_ids[m.group(1)], int(m.group(2))))

    out = {}
    tier = {'items': None, 'itemsHi': 'high-level', 'itemsLow': 'low-level', 'regional': 'regional (rare)'}
    for (z, name), entries in lists.items():
        total = sum(w for _, w in entries) or 1
        for iid, w in entries:
            out.setdefault(iid, []).append({'zone': zone_names.get(z, str(z)), 'zone_id': z, 'tier': tier[name],
                                            'chance': round(w / total * 100, 1) if w else None})
    for v in out.values():
        v.sort(key=lambda c: -(c['chance'] or 0))
    _caskets['data'] = out
    return out
