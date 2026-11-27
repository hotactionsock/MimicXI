"""Writes scripts/globals/worldbots_gear_weights.lua: the bots' gear weights
worked out from the gear planner's own sums (tools/web_creator/gear_calc.py,
gear_model.py), so a bot choosing its own gear values each stat point the way
the planner does (asked for 2026-11-25: "bots should look at WS/Idle/TP sets").

For each job, at each level band, against a typical mob a few levels above:
what +1 of each stat adds to the set's number (TP: damage a minute with its
weapon skills; WS: its best weapon skill's damage; tanking / idle: how long
it stands; nuking / curing: their power), as weights on the scale the
static table in worldbots_gear.lua uses (its biggest weight in that set =
the generated biggest), so the engine's thresholds still mean the same.

Only the stats the sums model are generated; worldbots_gear.lua keeps its own
weights for the rest (fast cast, waltz, enmity...) and for shooters.

    python tools/gen_gear_weights.py
"""
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, 'tools', 'web_creator'))
import gear_calc as G      # noqa: E402
import gear_model as M     # noqa: E402
from db import get_connection  # noqa: E402

BANDS = [10, 20, 30, 40, 50, 60, 70, 75]
TARGET_ABOVE = 5
JOB_ABBR = M.JOB_COLS
JOBS = ['WAR', 'MNK', 'WHM', 'BLM', 'RDM', 'THF', 'PLD', 'DRK', 'BST', 'BRD', 'RNG', 'SAM', 'NIN', 'DRG', 'SMN', 'BLU',
        'COR', 'PUP', 'DNC', 'SCH', 'GEO', 'RUN']
# worldbots_gear.lua JOB_ARCHETYPE -> which sets come from which sum.
ARCH = {'WAR': 'melee', 'MNK': 'melee', 'THF': 'melee', 'DRK': 'melee', 'SAM': 'melee', 'DRG': 'melee', 'DNC': 'melee',
        'BST': 'melee', 'BLU': 'melee', 'PUP': 'melee', 'PLD': 'tank', 'NIN': 'tank', 'RUN': 'tank', 'WHM': 'healer',
        'BLM': 'nuker', 'SCH': 'nuker', 'SMN': 'nuker', 'GEO': 'nuker', 'RDM': 'hybrid', 'BRD': 'hybrid'}
SETS = {'melee': {'engaged': 'tp', 'ws': 'ws', 'idle': 'idle'},
        'tank': {'engaged': 'tank', 'ws': 'ws', 'idle': 'idle'},
        'healer': {'cure': 'cure', 'idle': 'idle'},
        'nuker': {'nuke': 'nuke', 'idle': 'idle'},
        'hybrid': {'engaged': 'tp', 'ws': 'ws', 'nuke': 'nuke', 'cure': 'cure', 'idle': 'idle'}}
# worldbots_gear.lua WEIGHTS key each set uses (for the scale).
STATIC_KEY = {('melee', 'engaged'): 'melee', ('tank', 'engaged'): 'tank', ('hybrid', 'engaged'): 'melee', 'ws': 'ws',
              'idle': 'idle', 'nuke': 'nuke', 'cure': 'cure'}
STATIC_TOP = {'melee': 1.8, 'tank': 3.0, 'ws': 2.5, 'idle': 15.0, 'nuke': 2.0, 'cure': 5.0}
# The stats probed, and how big a step (percent-type mods move in their own units).
PROBE = {'STR': 5, 'DEX': 5, 'VIT': 5, 'AGI': 5, 'INT': 5, 'MND': 5, 'ATT': 5, 'ACC': 5, 'EVA': 5, 'DEF': 10, 'HP': 30,
         'MP': 30, 'CRITHITRATE': 2, 'DOUBLE_ATTACK': 2, 'TRIPLE_ATTACK': 2, 'HASTE_GEAR': 200, 'STORETP': 3,
         'CRIT_DMG_INCREASE': 3, 'ALL_WSDMG_ALL_HITS': 3, 'ALL_WSDMG_FIRST_HIT': 3, 'REFRESH': 1, 'REGEN': 1,
         'DMG': -100, 'DMGPHYS': -100, 'MATT': 3, 'MACC': 3, 'CURE_POTENCY': 3}
# Job weapon skill (worldbots_gear JOB_WEAPON_SKILLS: the signature type).
WEAPON_SKILL = {'WAR': 6, 'MNK': 1, 'WHM': 11, 'BLM': 12, 'RDM': 3, 'THF': 2, 'PLD': 3, 'DRK': 7, 'BST': 5, 'BRD': 2,
                'RNG': 25, 'SAM': 10, 'NIN': 9, 'DRG': 8, 'SMN': 12, 'BLU': 3, 'COR': 2, 'PUP': 1, 'DNC': 2, 'SCH': 12,
                'GEO': 11, 'RUN': 4}
SUBS = {'PLD': 'WAR', 'NIN': 'WAR', 'DRK': 'WAR', 'SAM': 'WAR', 'DRG': 'WAR', 'RUN': 'WAR', 'DNC': 'THF', 'BLU': 'BLM',
        'COR': 'THF', 'BRD': 'WHM', 'SCH': 'RDM', 'SMN': 'WHM', 'GEO': 'RDM', 'RNG': 'WAR', 'BST': 'WAR', 'PUP': 'WAR',
        'WAR': 'MNK', 'MNK': 'WAR', 'THF': 'WAR', 'WHM': 'BLM', 'BLM': 'WHM', 'RDM': 'WHM'}


def typical_weapon(cur, items, skill, job_bit, lvl):
    """A weapon of the job's type near its level (the best damage per delay at or under it)."""
    best = None
    for it in items.values():
        if it.get('skill') == skill and it['jobs'] & job_bit and it['level'] <= lvl and it.get('dmg') and it.get('delay'):
            score = it['dmg'] / it['delay']
            if best is None or score > best[0]:
                best = (score, it['id'])
    return best[1] if best else None


def model_for(cur, job, lvl):
    """A Hume of the job at lvl (its usual sub at half), skills capped as bots have them."""
    sub = JOB_ABBR.index(SUBS.get(JOBS[job - 1], 'WAR').lower()) + 1
    slvl = lvl // 2
    traits = M.traits_for(cur, job, lvl)
    for k, v in M.traits_for(cur, sub, slvl).items():
        traits[k] = max(traits.get(k, 0), v)
    base = {}
    for i, st in enumerate(G.STAT_NAMES):
        base[st] = int(M.base_stat(M.RACE_GRADES[0][i + 2], M.JOB_GRADES[job][i + 2], lvl, M.JOB_GRADES[sub][i + 2], slvl) * M.BOT_STAT_MULT)

    def skill(sk):
        return M.skill_cap(cur, sk, job, lvl) or M.skill_cap(cur, sk, sub, slvl) if sk else 0
    return {'job': job, 'sub': sub, 'level': lvl, 'slevel': slvl, 'race': 0, 'base': base,
            'hp': int(M.base_hp(0, job, lvl, sub, slvl) * M.BOT_STAT_MULT), 'mp': int(M.base_mp(0, job, lvl, sub, slvl) * M.BOT_STAT_MULT),
            'traits': traits, 'levels': {}, 'skill': skill}


def typical_gear(lvl):
    """What a bot of that level wears besides its weapon, roughly - so the sums
    start from where it really is (near the hit cap with gear on, not naked)."""
    return {'ACC': lvl // 3, 'ATT': lvl // 3, 'DEF': lvl * 2, 'HP': lvl * 3, 'STR': lvl // 10, 'DEX': lvl // 10,
            'VIT': lvl // 10, 'AGI': lvl // 10, 'INT': lvl // 10, 'MND': lvl // 10, 'MP': lvl * 2}


def main():
    conn = get_connection()
    cur = conn.cursor()
    items = G.items(cur)
    out = {}
    for job_name in JOBS:
        arch = ARCH.get(job_name)
        if arch is None:
            continue  # (shooters: worldbots_gear.lua keeps its own)
        job = JOBS.index(job_name) + 1
        for lvl in BANDS:
            model = model_for(cur, job, lvl)
            weapon = typical_weapon(cur, items, WEAPON_SKILL[job_name], 1 << (job - 1), lvl)
            # The rest of its gear, as one pseudo item.
            items[-1] = {'id': -1, 'name': 'typical', 'level': 1, 'jobs': 0, 'slot': 0, 'flags': 0, 'mods': typical_gear(lvl)}
            gear = {0: weapon, 4: -1} if weapon else {4: -1}
            base = M.compute(model, items, gear)
            wsl = G.weapon_skills(cur, int(base['skillType']), int(base['skill']), job, model['sub'])
            ws = wsl[-1] if wsl else None
            tgt = G.target(cur, lvl + TARGET_ABOVE)
            ctx = {'delay': items[weapon].get('delay', 480) if weapon else 480, 'best_ws': ws, 'healing': model['skill'](33)}
            for set_name, kind in SETS[arch].items():
                sit = {'kind': kind}
                if kind == 'ws':
                    if ws is None:
                        continue
                    sit = {'kind': 'ws', 'ws': ws, 'tp': 1000}
                v0 = G.evaluate(sit, base, tgt, ctx)[0]
                if v0 <= 0:
                    continue
                per = {}
                for mod, step in PROBE.items():
                    items[-2] = {'id': -2, 'name': 'probe', 'level': 1, 'jobs': 0, 'slot': 0, 'flags': 0, 'mods': {mod: step}}
                    v = G.evaluate(sit, M.compute(model, items, {**gear, 5: -2}), tgt, ctx)[0]
                    per[mod] = (v - v0) / v0 * 100 / step  # % of the set's number per point
                top = max(per.values())
                if top <= 0:
                    continue
                key = STATIC_KEY.get((arch, set_name), STATIC_KEY.get(set_name, set_name))
                scale = STATIC_TOP.get(key, 2.0) / top
                weights = {m: round(p * scale, 4) for m, p in per.items() if abs(p * scale) >= 0.0005}
                out.setdefault(job_name, {}).setdefault(lvl, {})[set_name] = weights
    cur.close()
    conn.close()

    lines = ['-- Generated by tools/gen_gear_weights.py - do not edit by hand.',
             '-- The bots\' gear weights by job, level band and set, from the gear planner\'s sums',
             '-- (tools/web_creator/gear_calc.py): what a point of each stat adds. worldbots_gear.lua',
             '-- uses them over its own table for the stats listed here.',
             'xi = xi or {}', 'xi.worldbots = xi.worldbots or {}', 'xi.worldbots.genWeights =', '{']
    for job_name in sorted(out):
        lines.append('    %s =' % job_name)
        lines.append('    {')
        for lvl in sorted(out[job_name]):
            lines.append('        [%d] =' % lvl)
            lines.append('        {')
            for set_name in sorted(out[job_name][lvl]):
                w = out[job_name][lvl][set_name]
                body = ', '.join('%s = %s' % (k, ('%g' % v)) for k, v in sorted(w.items()))
                lines.append('            %s = { %s },' % (set_name, body))
            lines.append('        },')
        lines.append('    },')
    lines.append('}')
    path = os.path.join(ROOT, 'scripts', 'globals', 'worldbots_gear_weights.lua')
    open(path, 'w', newline='\n').write('\n'.join(lines) + '\n')
    print('wrote', path, '-', sum(len(v) for v in out.values()), 'job/level entries')


if __name__ == '__main__':
    main()
