"""A bot's gear, slot by slot, and where its next upgrades come from (the
profile's Gear tab) - so a sponsor can see what to go after (asked for
2026-11-25: the idle game's "slowly gearing them up").

Items are judged the way the bots judge them: WEIGHTS below are the stat
weights of worldbots_gear.lua for the set the bot fights in (melee, tank,
healer, nuker, shooter), per point of each stat. Keep them in step with that
file. (The bot's own planner also weighs weapons by damage/delay and its idle
and weapon-skill sets; this is the fighting set's view, a guide.)

    GET /api/bots/<charid>/gear
        slots: per armour slot - what it wears, its score, and the best
               upgrades for its job at its level (now) and a few levels on
               (soon), with their stats and sources: monsters that drop them,
               the auction house (listed now, lowest price), crafting
"""
import os
import re
import time

from flask import Blueprint, abort, jsonify

from db import get_connection
import nm_index

gear_tab = Blueprint('gear_tab', __name__)

JOB_ABBR = ['', 'WAR', 'MNK', 'WHM', 'BLM', 'RDM', 'THF', 'PLD', 'DRK', 'BST', 'BRD', 'RNG', 'SAM', 'NIN', 'DRG',
            'SMN', 'BLU', 'COR', 'PUP', 'DNC', 'SCH', 'GEO', 'RUN']
SLOT_NAMES = {0: 'Main', 1: 'Sub', 2: 'Ranged', 3: 'Ammo', 4: 'Head', 5: 'Body', 6: 'Hands', 7: 'Legs', 8: 'Feet',
              9: 'Neck', 10: 'Waist', 11: 'Ear', 12: 'Ear', 13: 'Ring', 14: 'Ring', 15: 'Back'}
ARMOUR_SLOTS = [4, 5, 6, 7, 8, 9, 10, 11, 13, 15]   # one row per pair (ears, rings)
PAIRS = {11: (11, 12), 13: (13, 14)}
SOON_LEVELS = 5
LEVEL_CAP = 75   # the server's cap: nothing above it is ever wearable
UPGRADES_NOW = 3
UPGRADES_SOON = 2
SOURCES_SHOWN = 3
MIN_GAIN = 0.5
FLAG_RARE, FLAG_EX = 0x8000, 0x4000
CACHE_SEC = 1800

# worldbots_gear.lua WEIGHTS - the fighting sets (see the docstring).
WEIGHTS = {
    'melee': {'ACC': 1.5, 'ATT': 0.5, 'STR': 0.4, 'DEX': 1.3, 'AGI': 0.3, 'EVA': 0.2, 'VIT': 0.1, 'CRITHITRATE': 1.8,
              'HASTE_GEAR': 0.024, 'DOUBLE_ATTACK': 2.4, 'TRIPLE_ATTACK': 4.8, 'QUAD_ATTACK': 7.2, 'STORETP': 0.8,
              'ZANSHIN': 0.5, 'DEF': 0.1, 'HP': 0.05},
    'tank': {'VIT': 1, 'EVA': 1, 'AGI': 0.8, 'DEX': 0.8, 'STR': 0.3, 'ACC': 0.8, 'ATT': 0.25, 'ENMITY': 3, 'DEF': 0.4,
             'CRITHITRATE': 0.9, 'DOUBLE_ATTACK': 1.2, 'DMG': -4, 'DMGPHYS': -4, 'DMGMAGIC': -2, 'HASTE_GEAR': 0.02,
             'SHIELDBLOCKRATE': 2, 'HP': 0.15},
    'healer': {'MND': 2, 'MP': 0.3, 'CURE_POTENCY': 4, 'HEALING': 1, 'CONSERVE_MP': 1, 'REFRESH': 20, 'VIT': 0.5,
               'INT': 0.3, 'HP': 0.15, 'DEF': 0.1, 'STR': 0.3, 'DEX': 0.3, 'ACC': 0.2, 'DMG': -3, 'DMGPHYS': -3},
    'nuker': {'INT': 2, 'MATT': 2, 'MACC': 1.5, 'ELEM': 1, 'MAGIC_DAMAGE': 1, 'MP': 0.3, 'CONSERVE_MP': 1,
              'REFRESH': 20, 'MND': 0.3, 'VIT': 0.3, 'HP': 0.15, 'DEF': 0.1, 'DMG': -3, 'DMGPHYS': -3},
    'caster': {'MP': 0.3, 'INT': 1, 'MND': 1, 'VIT': 0.3, 'HP': 0.1, 'DEF': 0.1, 'CONSERVE_MP': 0.5, 'MPHEAL': 2,
               'REFRESH': 20, 'REGEN': 8, 'DMG': -3, 'DMGPHYS': -3, 'DMGMAGIC': -2},
    'shooter': {'RACC': 1.5, 'AGI': 0.85, 'RATT': 0.5, 'STR': 0.35, 'CRITHITRATE': 1.2, 'STORETP': 0.8,
                'SNAPSHOT': 1.2, 'RAPID_SHOT': 1.2, 'DEX': 0.2, 'ACC': 0.2, 'EVA': 0.2, 'DEF': 0.1, 'HP': 0.05},
}
# Which set a job fights in (RDM, COR: half and half).
ROLE = {'WAR': ['melee'], 'MNK': ['melee'], 'THF': ['melee'], 'DRK': ['melee'], 'BST': ['melee'], 'SAM': ['melee'],
        'DRG': ['melee'], 'DNC': ['melee'], 'BLU': ['melee'], 'PUP': ['melee'], 'PLD': ['tank'], 'NIN': ['tank'],
        'RUN': ['tank'], 'WHM': ['healer'], 'BLM': ['nuker'], 'SCH': ['nuker'], 'GEO': ['nuker'],
        'RDM': ['healer', 'nuker'], 'SMN': ['caster'], 'BRD': ['caster'], 'RNG': ['shooter'], 'COR': ['melee', 'shooter']}
# How a stat reads on the page.
STAT_LABEL = {'CRITHITRATE': 'Crit%', 'HASTE_GEAR': 'Haste', 'DOUBLE_ATTACK': 'DA%', 'TRIPLE_ATTACK': 'TA%',
              'QUAD_ATTACK': 'QA%', 'STORETP': 'Store TP', 'DMG': 'DT', 'DMGPHYS': 'PDT', 'DMGMAGIC': 'MDT',
              'CURE_POTENCY': 'Cure Pot.', 'CONSERVE_MP': 'Conserve MP', 'MATT': 'MAB', 'MACC': 'M.Acc',
              'RACC': 'R.Acc', 'RATT': 'R.Att', 'SHIELDBLOCKRATE': 'Block%', 'MAGIC_DAMAGE': 'M.Dmg', 'ELEM': 'Elem.',
              'HEALING': 'Healing', 'MPHEAL': 'MP rec.', 'RAPID_SHOT': 'Rapid Shot', 'SNAPSHOT': 'Snapshot',
              'ZANSHIN': 'Zanshin'}

_ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
_MOD_ENUM = os.path.join(_ROOT, 'scripts', 'enum', 'mod.codegen.lua')
CRAFTS = ['Wood', 'Smith', 'Gold', 'Cloth', 'Leather', 'Bone', 'Alchemy', 'Cook']
CRAFT_NAMES = {'Wood': 'Woodworking', 'Smith': 'Smithing', 'Gold': 'Goldsmithing', 'Cloth': 'Clothcraft',
               'Leather': 'Leathercraft', 'Bone': 'Bonecraft', 'Alchemy': 'Alchemy', 'Cook': 'Cooking'}
_static = {'at': 0}


def _mod_names():
    wanted = {k for w in WEIGHTS.values() for k in w}
    out = {}
    try:
        for line in open(_MOD_ENUM, encoding='utf-8'):
            m = re.match(r'\s*([A-Z0-9_]+)\s*=\s*(\d+),', line)
            if m and m.group(1) in wanted:
                out[int(m.group(2))] = m.group(1)
    except OSError:
        pass
    return out


def _load(cur):
    if time.time() - _static['at'] < CACHE_SEC:
        return _static
    mods_by_id = _mod_names()
    cur.execute('SELECT e.itemId, e.name, e.level, e.jobs, e.slot, b.flags FROM item_equipment e'
                ' JOIN item_basic b ON b.itemid = e.itemId')
    items = {iid: {'id': iid, 'name': nm_index._item_label(name), 'level': lvl, 'jobs': jobs, 'slot': slot,
                   'rare': bool(flags & FLAG_RARE), 'ex': bool(flags & FLAG_EX), 'mods': {}}
             for iid, name, lvl, jobs, slot, flags in cur.fetchall()}
    if mods_by_id:
        marks = ','.join('?' * len(mods_by_id))
        cur.execute('SELECT itemId, modId, value FROM item_mods WHERE modId IN (' + marks + ')', tuple(mods_by_id))
        for iid, mid, value in cur.fetchall():
            if iid in items:
                items[iid]['mods'][mods_by_id[mid]] = value
    crafted = {}
    cur.execute('SELECT Result, ResultHQ1, ResultHQ2, ResultHQ3, ' + ', '.join(CRAFTS) + ' FROM synth_recipes WHERE Desynth = 0')
    for row in cur.fetchall():
        levels = dict(zip(CRAFTS, row[4:]))
        craft = max(levels, key=lambda c: levels[c] or 0)
        for result in row[:4]:
            if result in items and (result not in crafted or levels[craft] < crafted[result][1]):
                crafted[result] = (CRAFT_NAMES[craft], levels[craft] or 0)
    _static.update(at=time.time(), items=items, crafted=crafted)
    return _static


def _weights(job):
    roles = ROLE.get(job, ['melee'])
    out = {}
    for r in roles:
        for k, v in WEIGHTS[r].items():
            out[k] = out.get(k, 0) + v / len(roles)
    return out


def _score(item, w):
    if item is None:
        return 0.0
    return sum(w.get(k, 0) * v for k, v in item['mods'].items())


def _stats(item, w):
    """Its stats the job cares about, biggest weight first."""
    if item is None:
        return []
    parts = [(k, v) for k, v in item['mods'].items() if w.get(k)]
    parts.sort(key=lambda kv: -abs(w[kv[0]] * kv[1]))
    return ['%s%s%d' % (STAT_LABEL.get(k, k), '+' if v >= 0 else '', v) for k, v in parts[:6]]


_ah_cache = {'at': 0, 'data': {}}
AH_CACHE_SEC = 60


def _ah(cur):
    """Every single item's Auction House picture at once (listed, lowest, average
    of recent sales) - two grouped queries a minute, not two per item (the tab
    took 29 seconds)."""
    if time.time() - _ah_cache['at'] < AH_CACHE_SEC:
        return _ah_cache['data']
    data = {}
    cur.execute('SELECT itemid, COUNT(*), MIN(price) FROM auction_house WHERE sale = 0 AND stack = 0 GROUP BY itemid')
    for iid, n, low in cur.fetchall():
        data[iid] = [n, low, None]
    cur.execute('SELECT itemid, AVG(sale) FROM auction_house WHERE sale > 0 AND stack = 0 AND sell_date > ? GROUP BY itemid',
                (int(time.time()) - 30 * 86400,))
    for iid, avg in cur.fetchall():
        data.setdefault(iid, [0, None, None])[2] = avg
    _ah_cache.update(at=time.time(), data=data)
    return data


def _sources(cur, item, crafted, all_drops):
    out = {'drops': [], 'ah': None, 'craft': None}
    entry = all_drops.get(item['id'])
    if entry:
        for n in entry['nms'][:SOURCES_SHOWN]:
            out['drops'].append({'id': n['id'], 'scripted': bool(n.get('scripted')), 'mob': n['name'], 'zone': n['zone'], 'nm': bool(n.get('nm')), 'chance': n.get('chance'),
                                 'level': '%s-%s' % (n.get('min'), n.get('max')) if n.get('min') else None})
        out['more_drops'] = max(0, len(entry['nms']) - SOURCES_SHOWN)
    # Battlefield crates (orb fights, KSNMs - nm_index.source_items).
    out['battlefields'] = (entry or {}).get('battlefields', [])[:SOURCES_SHOWN]
    if not item['ex']:
        listed, low, recent = _ah(cur).get(item['id'], (0, None, None))
        if listed or recent:
            out['ah'] = {'listed': int(listed or 0), 'lowest': int(low) if low else None,
                         'recent': int(recent) if recent else None}
    if item['id'] in crafted:
        craft, lvl = crafted[item['id']]
        out['craft'] = {'craft': craft, 'level': lvl}
    return out


@gear_tab.route('/api/bots/<int:charid>/gear')
def api_bot_gear(charid):
    conn = get_connection()
    cur = conn.cursor()
    try:
        cur.execute('SELECT 1 FROM world_bots WHERE charid = ?', (charid,))
        if cur.fetchone() is None:
            abort(404)
        cur.execute('SELECT mjob, mlvl FROM char_stats WHERE charid = ?', (charid,))
        row = cur.fetchone()
        if row is None:
            abort(404)
        mjob, mlvl = row
        job = JOB_ABBR[mjob] if 0 < mjob < len(JOB_ABBR) else 'WAR'
        st = _load(cur)
        items, w = st['items'], _weights(job)
        all_drops = nm_index.all_items(cur)

        cur.execute('SELECT e.equipslotid, i.itemId FROM char_equip e JOIN char_inventory i'
                    ' ON i.charid = e.charid AND i.location = e.containerid AND i.slot = e.slotid WHERE e.charid = ?', (charid,))
        worn = {slot: items.get(iid) for slot, iid in cur.fetchall()}
        cur.execute('SELECT DISTINCT itemId FROM char_inventory WHERE charid = ?', (charid,))
        owned = {r[0] for r in cur.fetchall()}

        job_bit = 1 << (mjob - 1)
        slots = []
        for slot in ARMOUR_SLOTS:
            pair = PAIRS.get(slot, (slot,))
            wearing = [worn.get(s) for s in pair]
            # A pair (ears, rings): an upgrade beats the weaker of the two.
            base = min(_score(it, w) for it in wearing)
            fits = [it for it in items.values()
                    if it['slot'] & (1 << slot) and it['jobs'] & job_bit and it['level'] <= min(mlvl + SOON_LEVELS, LEVEL_CAP)
                    and all(it is not x for x in wearing)]
            better = [(it, _score(it, w) - base) for it in fits]
            better = [b for b in better if b[1] >= MIN_GAIN]
            better.sort(key=lambda b: (-b[1], b[0]['level'], b[0]['id']))

            # Race variants (Custom Slacks / Custom Pants: the same item for
            # different races - the server has no race data, the client
            # knows) are one entry; and only items there's a way to get
            # (GM gear and automaton parts are equipment too). Vendors aren't
            # known here, so vendor-only gear doesn't show.
            def pick(cands, limit):
                out, seen = [], {}
                for it, gain in cands:
                    sig = (it['slot'], it['level'], tuple(sorted(it['mods'].items())))
                    if sig in seen:
                        seen[sig]['variants'].append(it['name'])
                        continue
                    src = _sources(cur, it, st['crafted'], all_drops)
                    if not (src['drops'] or src['ah'] or src['craft']):
                        continue
                    if len(out) >= limit:
                        continue
                    entry = {'it': it, 'gain': gain, 'sources': src, 'variants': []}
                    seen[sig] = entry
                    out.append(entry)
                return out

            now = pick([b for b in better if b[0]['level'] <= mlvl], UPGRADES_NOW)
            soon = pick([b for b in better if b[0]['level'] > mlvl], UPGRADES_SOON)

            def card(e):
                it = e['it']
                return {'id': it['id'], 'name': ' / '.join([it['name']] + e['variants']), 'level': it['level'],
                        'gain': round(e['gain'], 1), 'stats': _stats(it, w), 'rare': it['rare'], 'ex': it['ex'],
                        'owned': it['id'] in owned, 'sources': e['sources']}

            slots.append({
                'slot': SLOT_NAMES[slot] + ('s' if slot in PAIRS else ''),
                'wearing': [{'id': it['id'], 'name': it['name'], 'level': it['level'], 'stats': _stats(it, w),
                             'score': round(_score(it, w), 1)} if it else None for it in wearing],
                'now': [card(e) for e in now],
                'soon': [card(e) for e in soon],
            })

        weapons = [{'slot': SLOT_NAMES[s], 'name': worn[s]['name'] if worn.get(s) else None} for s in (0, 1, 2, 3)]
        return jsonify(job=job, level=mlvl, roles=ROLE.get(job, ['melee']), slots=slots, weapons=weapons)
    finally:
        cur.close()
        conn.close()
