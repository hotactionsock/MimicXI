"""The gear planner's calculator (asked for 2026-11-25: "select an 'Asuran
Fists' setting and instantly know what their best gear currently is for this
WS ... against mobs ~10 levels above them").

Expected values (averages, not dice rolls) of the server's own formulas,
ported - keep in step with them:
  scripts/globals/weaponskills.lua      calculateRawWSDmg, getSingleHitDamage, getMultiAttacks, getMeleeDmg
  scripts/combat/physical_utilities.lua calculateMeleeStatFactor (fSTR), calculateWSC, calculateMeleePDIF,
                                        wRatioCapPC, getSpikeRatio, calculateSwingCriticalRate,
                                        criticalRateFromStatDiff, pDifWeaponCapTable
  scripts/combat/physical_hit_rate.lua  accuracyAndEvasionToHitRate (cap 0.95, floor 0.2)
  src/map/entities/battle_entity.cpp    ATT (STR x multiplier by weapon type), ACC (DEX x 0.75)
  src/map/utils/mobutils.cpp            GetBaseToRank, GetBaseDefEva, mob stats (family + job + sub/2)
  settings/default/main.lua             the STR/DEX multipliers, USE_ADOULIN_WEAPON_SKILL_CHANGES (on)

The attacker starts from a live snapshot (!worldbot gearsnap: its totals with
what it wears) and a candidate set changes it by the difference in gear mods -
so traits, merits, food and skill are counted once, as the server has them.
Weapons are held fixed (a new weapon changes skill, delay and the WS list).

The target is a typical mob of a level (family and job ranks C), as
mobutils builds one.
"""
import json
import os
import re
import time

from db import get_connection

ROOT = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
MOD_ENUM = os.path.join(ROOT, 'scripts', 'enum', 'mod.codegen.lua')
WS_DIR = os.path.join(ROOT, 'scripts', 'actions', 'weaponskills')

ARMOUR_SLOTS = [3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15]  # ammo .. back (weapons held fixed)
STAT_NAMES = ['STR', 'DEX', 'VIT', 'AGI', 'INT', 'MND', 'CHR']
TWO_HANDED = {4, 6, 7, 8, 10, 12}       # great sword, great axe, scythe, polearm, great katana, staff
H2H = 1
STR_ATT = {'2h': 1.0, 'h2h': 1.0, '1h': 0.75}
DEX_ACC = 0.75
PDIF_CAP = {0: 3, 1: 3.5, 2: 3.25, 3: 3.25, 4: 3.75, 5: 3.25, 6: 3.75, 7: 4, 8: 3.75, 9: 3.25, 10: 3.5, 11: 3.25,
            12: 3.75, 25: 3.25, 26: 3.5, 27: 3.25}
HIT_CAP, HIT_FLOOR = 0.95, 0.2
GEAR_HASTE_CAP = 2500  # HASTE_GEAR is in hundredths of a percent; gear haste caps at 25%
DEFAULT_TP = 1000

_cache = {}


def _u(v):
    """gearsnap prints getMod as unsigned: back to signed."""
    v = int(v)
    return v - 2 ** 32 if v >= 2 ** 31 else v


# -------------------------------------------------------------------- static data

def mod_ids():
    if 'mods' not in _cache:
        out = {}
        for line in open(MOD_ENUM, encoding='utf-8'):
            m = re.match(r'\s*([A-Z0-9_]+)\s*=\s*(\d+),', line)
            if m:
                out[int(m.group(2))] = m.group(1)
        _cache['mods'] = out
    return _cache['mods']


def items(cur):
    """Every piece of equipment: level, jobs, slots, and its mods by name."""
    if 'items' in _cache and time.time() - _cache['items_at'] < 3600:
        return _cache['items']
    names = mod_ids()
    cur.execute('SELECT e.itemId, e.name, e.level, e.jobs, e.slot, b.flags FROM item_equipment e JOIN item_basic b ON b.itemid = e.itemId')
    out = {iid: {'id': iid, 'name': name, 'level': lvl, 'jobs': jobs, 'slot': slot, 'flags': flags, 'mods': {}}
           for iid, name, lvl, jobs, slot, flags in cur.fetchall()}
    cur.execute('SELECT itemId, modId, value FROM item_mods')
    for iid, mid, value in cur.fetchall():
        if iid in out and mid in names:
            out[iid]['mods'][names[mid]] = out[iid]['mods'].get(names[mid], 0) + value
    cur.execute('SELECT itemId, delay, dmg, skill FROM item_weapon')
    for iid, delay, dmg, skill in cur.fetchall():
        if iid in out:
            out[iid].update(delay=delay, dmg=dmg, skill=skill)
    _cache.update(items=out, items_at=time.time())
    return out


def skill_caps(cur):
    if 'caps' not in _cache:
        cur.execute('SELECT level, r1, r3 FROM skill_caps')
        _cache['caps'] = {lvl: (r1, r3) for lvl, r1, r3 in cur.fetchall()}
    return _cache['caps']


def _ws_params(path):
    """params.* of a weapon skill script, the Adoulin block applied (the setting is on)."""
    text = open(path, encoding='utf-8').read()
    params, adoulin = {}, {}
    block = None
    for line in text.splitlines():
        s = line.strip()
        if s.startswith('if xi.settings.main.USE_ADOULIN_WEAPON_SKILL_CHANGES'):
            block = adoulin
            continue
        if block is adoulin and s == 'end':
            block = None
            continue
        for m in re.finditer(r'params\.(\w+)\s*=\s*({[^}]*}|[\w.\-]+)', s):
            key, raw = m.group(1), m.group(2)
            if raw.startswith('{'):
                val = [float(x) for x in re.findall(r'-?\d+(?:\.\d+)?', raw)]
            elif raw in ('true', 'false'):
                val = raw == 'true'
            else:
                try:
                    val = float(raw)
                except ValueError:
                    continue
            (block if block is not None else params)[key] = val
    params.update(adoulin)
    return params


def weapon_skills(cur, skill_type, skill_level, mjob, sjob):
    """The weapon skills it can use now with its weapon type, physical ones parsed."""
    # (skilllevel 0: relic / mythic / empyrean weapon skills - they need that weapon)
    cur.execute('SELECT weaponskillid, name, jobs, skilllevel, main_only FROM weapon_skills WHERE type = ? AND skilllevel BETWEEN 1 AND ?'
                ' ORDER BY skilllevel', (skill_type, skill_level))
    out = []
    for wid, name, jobs, lvl, main_only in cur.fetchall():
        jobs = bytes(jobs or b'')
        ok = (mjob and len(jobs) >= mjob and jobs[mjob - 1]) or (not main_only and sjob and len(jobs) >= sjob and jobs[sjob - 1])
        path = os.path.join(WS_DIR, name + '.lua')
        if not ok or not os.path.exists(path):
            continue
        p = _ws_params(path)
        if 'numHits' not in p or 'ftpMod' not in p:
            continue  # (a magical or hybrid WS: not modelled yet)
        out.append({'id': wid, 'key': name, 'name': name.replace('_', ' ').title(), 'params': p})
    return out


# -------------------------------------------------------------------- the target

def _base_to_rank(rank, lvl):
    a, b = {1: (5, 50), 2: (4, 45), 3: (4, 40), 4: (3, 35), 5: (3, 30), 6: (2, 25), 7: (2, 20)}[rank]
    return a + ((lvl - 1) * b) // 100


def _base_def_eva(lvl, rank):
    hi = {1: (153, 5.0), 2: (147, 4.9), 3: (142, 4.8), 4: (136, 4.7), 5: (126, 4.5)}
    lo = {1: (6, 3.0), 2: (5, 2.9), 3: (5, 2.8), 4: (4, 2.7), 5: (4, 2.5)}
    if lvl > 50:
        a, b = hi[rank]
        return int(a + (lvl - 50) * b)
    a, b = lo[rank]
    return int(a + (lvl - 1) * b)


def target(cur, lvl):
    """A typical mob of level lvl: family, job and sub-job ranks C."""
    lvl = max(1, min(99, int(lvl)))
    stat = _base_to_rank(3, lvl) * 2 + _base_to_rank(3, lvl) // 2
    caps = skill_caps(cur).get(lvl, (lvl * 3, lvl * 3))
    return {'level': lvl, 'VIT': stat, 'AGI': stat, 'STR': stat, 'DEX': stat, 'INT': stat, 'MND': stat,
            'DEF': _base_def_eva(lvl, 3) + 8 + stat // 2, 'EVA': _base_def_eva(lvl, 3) + stat // 2,
            'ATT': caps[0] + 8 + stat // 2, 'ACC': caps[0] + stat // 2}


# -------------------------------------------------------------------- the attacker

def stats_for(snap, items_db, worn, candidate):
    """The snapshot changed by swapping `worn` (slot -> item id) for `candidate`."""
    delta = {}
    for slot in set(worn) | set(candidate):
        a, b = worn.get(slot), candidate.get(slot)
        if a == b:
            continue
        for sign, iid in ((-1, a), (1, b)):
            it = items_db.get(iid) if iid else None
            if it:
                for k, v in it['mods'].items():
                    delta[k] = delta.get(k, 0) + sign * v
    s = dict(snap)
    for k in STAT_NAMES:
        s[k] = snap[k] + delta.get(k, 0)
    kind = 'h2h' if snap['skillType'] == H2H else '2h' if snap['skillType'] in TWO_HANDED else '1h'
    s['ATT'] = snap['ATT'] + delta.get('ATT', 0) + delta.get('STR', 0) * STR_ATT[kind]
    s['ACC'] = snap['ACC'] + delta.get('ACC', 0) + delta.get('DEX', 0) * DEX_ACC
    s['EVA'] = snap['EVA'] + delta.get('EVA', 0) + delta.get('AGI', 0) * 0.5
    s['DEF'] = snap['DEF'] + delta.get('DEF', 0) + delta.get('VIT', 0) * 0.5
    s['HP'] = snap['HP'] + delta.get('HP', 0)
    s['MP'] = snap['MP'] + delta.get('MP', 0)
    for k, v in snap.items():
        if k.startswith('mod_'):
            s[k] = v + delta.get(k[4:], 0)
    return s


# -------------------------------------------------------------------- melee pieces

def f_str(atk, tgt, rank):
    diff = atk['STR'] - tgt['VIT']
    diff = max((7 + rank * 2) * -2, min((14 + rank * 2) * 2, diff))
    for floor_, add in ((12, 4), (6, 6), (1, 7), (-2, 8), (-7, 9), (-15, 10), (-21, 12)):
        if diff >= floor_:
            f = diff + add
            break
    else:
        f = diff + 13
    lo = -1 if rank == 0 else -rank
    return max(lo, min(rank + 8, f / 4))


def hit_rate(acc, eva, bonus=0):
    return max(HIT_FLOOR, min(HIT_CAP, (75 + (acc + bonus - eva) / 2) / 100))


def _w_caps(w, final):
    if w < 0.5:
        up = w + 0.5
    elif w < 0.7:
        up = 1
    elif w < 1.2:
        up = w + 0.3
    elif w < 1.5:
        up = w + w * 0.25
    else:
        up = min(w + 0.375, final)
    if w < 0.38:
        lo = 0
    elif w < 1.25:
        lo = w * 1176 / 1024 - 448 / 1024
    elif w < 1.51:
        lo = 1
    elif w < 2.44:
        lo = w * 1176 / 1024 - 775 / 1024
    else:
        lo = min(w - 0.375, final)
    return lo, up


def pdif(att, defense, weapon_type, crit, crit_dmg=0):
    """calculateMeleePDIF, averaged: the spike, the 50/50 upper bound, the melee random (avg 1.025)."""
    w = att / max(1, defense) + (1 if crit else 0)
    final = PDIF_CAP.get(weapon_type, 3) + (1 if crit else 0)
    spike = max(0, min(1 / 3, (0.5 - abs(w - 1)) * 1.2)) if 0.5 < w < 1.5 else 0
    lo, up = _w_caps(w, final)
    lo = max(lo, 0)
    mean = 0.5 * (lo + max(up, 0.5)) / 2 + 0.5 * ((lo + up) / 2 if up > 0 else 0)
    p = spike * 1.0 + (1 - spike) * mean * 1.025
    if crit:
        p *= (100 + max(0, min(100, crit_dmg))) / 100
    return p


def crit_rate(atk, tgt, extra=0.0):
    d = atk['DEX'] - tgt['AGI']
    if d > 50:
        b = 0.15
    elif d >= 40:
        b = (d - 35) / 100
    else:
        b = next((v for floor_, v in ((30, .04), (20, .03), (14, .02), (7, .01)) if d >= floor_), 0)
    return max(0.05, min(1, 0.05 + b + atk.get('mod_CRITHITRATE', 0) / 100 + extra))


def ftp(tp, table):
    if not table:
        return 0
    t = list(table) + [table[-1]] * (3 - len(table))
    if tp >= 2000:
        return t[1] + (tp - 2000) * (t[2] - t[1]) / 1000
    if tp >= 1000:
        return t[0] + (tp - 1000) * (t[1] - t[0]) / 1000
    return t[0]


def _melee_damage(atk):
    """getMeleeDmg: H2H adds skill x 0.11 + 3."""
    d = atk['weaponDmg']
    if atk['skillType'] in (H2H, 0):
        d += atk['skill'] * 0.11 + 3
    return d


def ws_damage(atk, tgt, ws, tp=DEFAULT_TP):
    """Expected damage of one weapon skill (calculateRawWSDmg, averaged)."""
    p = ws['params']
    rank = int(atk['dmgRank'])
    wsc = 0
    for st in STAT_NAMES:
        mult = p.get(st.lower() + '_wsc', 0) + atk.get('mod_WS_%s_BONUS' % st, 0) / 100
        wsc += int(atk[st] * mult)
    base = int(_melee_damage(atk) + f_str(atk, tgt, rank) + wsc)
    f1 = ftp(tp, p.get('ftpMod'))
    att = atk['ATT'] * (ftp(tp, p['atkVaries']) if p.get('atkVaries') else 1)
    acc_bonus = ftp(tp, p['accVaries']) if p.get('accVaries') else 0
    hr_first = hit_rate(atk['ACC'], tgt['EVA'], acc_bonus + 100)
    hr = hit_rate(atk['ACC'], tgt['EVA'], acc_bonus)
    cr = crit_rate(atk, tgt, ftp(tp, p['critVaries'])) if p.get('critVaries') else 0
    cdmg = atk.get('mod_CRIT_DMG_INCREASE', 0)
    wt = atk['skillType']

    def one(rate, mult):
        normal = base * mult * pdif(att, tgt['DEF'], wt, False)
        crit = base * mult * pdif(att, tgt['DEF'], wt, True, cdmg)
        return rate * ((1 - cr) * normal + cr * crit)

    first = one(hr_first, f1)
    later = f1 if p.get('multiHitfTP') else 1.0
    hits = int(p['numHits'])
    offhand = 1 if (wt == H2H or atk.get('mod_DUAL_WIELD', 0) > 0) else 0
    room = max(0, 8 - hits - offhand)
    multi = (atk.get('mod_QUAD_ATTACK', 0) * 3 + atk.get('mod_TRIPLE_ATTACK', 0) * 2 + atk.get('mod_DOUBLE_ATTACK', 0)) / 100
    extra = min(room, 2 * multi)
    rest = (hits - 1 + offhand + extra) * one(hr, later)
    total = first * (1 + atk.get('mod_ALL_WSDMG_FIRST_HIT', 0) / 100) + rest
    return total * (1 + atk.get('mod_ALL_WSDMG_ALL_HITS', 0) / 100), hr


def melee(atk, tgt, delay):
    """Auto-attack: damage a minute, and the TP it builds."""
    wt = atk['skillType']
    rank = int(atk['dmgRank'])
    d = _melee_damage(atk) + f_str(atk, tgt, rank)
    hr = hit_rate(atk['ACC'], tgt['EVA'])
    cr = crit_rate(atk, tgt)
    per_hit = hr * ((1 - cr) * d * pdif(atk['ATT'], tgt['DEF'], wt, False)
                    + cr * d * pdif(atk['ATT'], tgt['DEF'], wt, True, atk.get('mod_CRIT_DMG_INCREASE', 0)))
    multi = 1 + (atk.get('mod_QUAD_ATTACK', 0) * 3 + atk.get('mod_TRIPLE_ATTACK', 0) * 2 + atk.get('mod_DOUBLE_ATTACK', 0)) / 100
    swings = 2 if (wt == H2H or atk.get('mod_DUAL_WIELD', 0) > 0) else 1
    eff = delay - (atk.get('mod_MARTIAL_ARTS', 0) if wt == H2H else 0)
    haste = min(GEAR_HASTE_CAP, atk.get('mod_HASTE_GEAR', 0)) / 10000 + atk.get('mod_HASTE_MAGIC', 0) / 10000 + atk.get('mod_HASTE_ABILITY', 0) / 10000
    round_sec = max(0.5, eff * (1 - min(0.8, haste)) / 60) * (swings if wt != H2H else 1)
    per_round = per_hit * swings * multi
    tp_per_hit = (61 + (eff / swings - 180) * 1.5 / 10) if eff / swings > 180 else 61  # rough TP/hit from delay
    tp_per_round = tp_per_hit * hr * swings * multi * (1 + atk.get('mod_STORETP', 0) / 100)
    return per_round * 60 / round_sec, tp_per_round * 60 / round_sec, hr


def survival(atk, tgt):
    """Damage it takes a minute from a typical mob hitting at 1 swing per 4s (relative)."""
    mob_hr = hit_rate(tgt['ACC'], atk['EVA'])
    ratio = tgt['ATT'] / max(1, atk['DEF'])
    dmg = (tgt['level'] + 2) * pdif(tgt['ATT'], atk['DEF'], 0, False) * 0.5 + ratio
    dt = (100 + atk.get('mod_DMG', 0) / 100 + atk.get('mod_DMGPHYS', 0) / 100) / 100
    taken = mob_hr * dmg * max(0.5, dt) * 15
    regen = atk.get('mod_REGEN', 0) * 20
    return taken - regen, mob_hr


# -------------------------------------------------------------------- situations

def evaluate(sit, atk, tgt, ctx):
    """One number to maximise for a situation, and the details to show."""
    kind = sit['kind']
    if kind == 'ws':
        dmg, hr = ws_damage(atk, tgt, sit['ws'], sit.get('tp', DEFAULT_TP))
        return dmg, {'damage': round(dmg), 'hit': round(hr * 100)}
    if kind == 'tp':
        dpm, tpm, hr = melee(atk, tgt, ctx['delay'])
        best = ctx.get('best_ws')
        ws_dpm = (tpm / 1000) * ws_damage(atk, tgt, best)[0] if best else 0
        return dpm + ws_dpm, {'per_minute': round(dpm + ws_dpm), 'melee': round(dpm), 'ws_per_min': round(tpm / 1000, 2),
                              'hit': round(hr * 100)}
    if kind == 'tank':
        # How long it stands against the mob alone (seconds), enmity as a tie-break.
        taken, mob_hr = survival(atk, tgt)
        lasts = atk['HP'] / max(1, taken) * 60
        return lasts * (1 + atk.get('mod_ENMITY', 0) / 200), {'survives_sec': round(lasts), 'taken_per_min': round(taken),
                                                             'mob_hits': round(mob_hr * 100), 'hp': atk['HP']}
    if kind == 'idle':
        # Standing up to a hit-and-run, and MP back (refresh) while resting.
        taken, mob_hr = survival(atk, tgt)
        lasts = atk['HP'] / max(1, taken) * 60
        return lasts + atk.get('mod_REFRESH', 0) * 30, {'survives_sec': round(lasts), 'refresh': atk.get('mod_REFRESH', 0),
                                                         'regen': atk.get('mod_REGEN', 0)}
    if kind == 'nuke':
        dint = atk['INT'] - tgt['INT']
        power = (1 + atk.get('mod_MATT', 0) / 100) * (100 + 2 * max(-50, min(100, dint)))
        land = max(0.05, min(0.95, 0.75 + (atk.get('mod_MACC', 0) + dint) / 200))
        return power * land, {'power': round(power * land), 'land': round(land * 100)}
    if kind == 'cure':
        power = atk['MND'] // 2 + atk['VIT'] // 4 + ctx.get('healing', 0)
        amount = power * (1 + min(50, atk.get('mod_CURE_POTENCY', 0)) / 100)
        return amount, {'power': round(amount)}
    return 0, {}


def optimise(sit, snap, items_db, owned, worn, job, level, tgt, ctx, rounds=3):
    """Best set from `owned` (item id -> copies) for the situation: slot by slot, a few passes."""
    job_bit = 1 << (job - 1)
    by_slot = {}
    for iid, n in owned.items():
        it = items_db.get(iid)
        if it is None or not it['jobs'] & job_bit or it['level'] > level:
            continue
        for slot in ARMOUR_SLOTS:
            if it['slot'] & (1 << slot):
                by_slot.setdefault(slot, []).append(iid)
    best = {s: worn.get(s) for s in ARMOUR_SLOTS}

    def score(cand):
        return evaluate(sit, stats_for(snap, items_db, worn, cand), tgt, ctx)[0]

    current = score(best)
    for _ in range(rounds):
        changed = False
        for slot in ARMOUR_SLOTS:
            for iid in [None] + by_slot.get(slot, []):
                if iid == best.get(slot):
                    continue
                used = sum(1 for s, v in best.items() if v == iid and s != slot)
                if iid is not None and used >= owned.get(iid, 0):
                    continue  # (two rings need two of them)
                trial = dict(best)
                trial[slot] = iid
                v = score(trial)
                if v > current + 1e-6:
                    best, current, changed = trial, v, True
        if not changed:
            break
    return best, current


# -------------------------------------------------------------------- augments
# A copy's augments as mods by name, from its char_inventory.extra blob - the
# server's formula (app.py _augment_stat_dict): (base +/- value) x multiplier.

_aug_table = {}


def augment_mods(cur, extra):
    """{mod name: value} of an augmented copy (empty if it has none)."""
    if extra is None:
        return {}
    blob = bytes(extra)
    if len(blob) < 12 or blob[0] != 0x02:
        return {}
    pairs = []
    for i in range(5):
        raw16 = blob[2 + i * 2] | (blob[3 + i * 2] << 8)
        if raw16 & 0x07FF:
            pairs.append((raw16 & 0x07FF, (raw16 >> 11) & 0x1F))
    if not _aug_table:
        cur.execute('SELECT augmentId, multiplier, modId, value FROM augments')
        for aug_id, mult, mod_id, base in cur.fetchall():
            _aug_table.setdefault(int(aug_id), []).append((int(mult), int(mod_id), int(base)))
    names = mod_ids()
    out = {}
    for aug_id, val in pairs:
        for mult, mod_id, base in _aug_table.get(aug_id, []):
            v = (base + val) if base > 0 else (base - val)
            if mult > 1:
                v *= mult
            if mod_id in names:
                out[names[mod_id]] = out.get(names[mod_id], 0) + v
    return out
