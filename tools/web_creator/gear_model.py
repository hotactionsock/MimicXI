"""The offline character model for the gear planner: any job a bot holds, any
sub job and weapon, any set - from the database alone, no live bot needed
(asked for 2026-11-25: "set up the planner for each job the bot holds - rather
than it pulling from live so sponsors have full control over gear").

compute() gives the same shape a !worldbot gearsnap does, so gear_calc's
situation sums take either. Ported from (keep in step):
  src/map/grades.cpp                  JobGrades, RaceGrades, StatGrowth, StatHalfPointsGained61To75, HP/MP tables
  src/map/utils/charutils.cpp         CalculateStats (world bots: x1.5 base HP, MP and stats - kBotStatMultiplier)
  src/map/entities/battle_entity.cpp  ATT, ACC (GetAccFromSkill), EVA, DEF (VIT x PLAYER_ALLIES_VIT_DEF_MULTIPLIER, level part)
  traits table                        job traits by level, the highest rank reached; main and sub
Not counted yet: merits, food, buffs.
"""
import gear_calc as G

JOB_GRADES = [
    (0, 0, 0, 0, 0, 0, 0, 0, 0), (2, 0, 1, 3, 4, 3, 6, 6, 5), (1, 0, 3, 2, 1, 6, 7, 4, 5), (5, 3, 4, 6, 4, 5, 5, 1, 3),
    (6, 2, 6, 3, 6, 3, 1, 5, 4), (4, 4, 4, 4, 5, 5, 3, 3, 4), (4, 0, 4, 1, 4, 2, 3, 7, 7), (3, 6, 2, 5, 1, 7, 7, 3, 3),
    (3, 6, 1, 3, 3, 4, 3, 7, 7), (3, 0, 4, 3, 4, 6, 5, 5, 1), (4, 0, 4, 4, 4, 6, 4, 4, 2), (5, 0, 5, 4, 4, 1, 5, 4, 5),
    (2, 0, 3, 3, 3, 4, 5, 5, 4), (4, 0, 3, 2, 3, 2, 4, 7, 6), (2, 0, 2, 4, 3, 4, 6, 5, 3), (7, 1, 6, 5, 6, 4, 2, 2, 2),
    (4, 4, 5, 5, 5, 5, 5, 5, 5), (4, 0, 5, 3, 5, 2, 3, 5, 5), (4, 0, 5, 2, 4, 3, 5, 6, 3), (4, 0, 4, 3, 5, 2, 6, 6, 2),
    (5, 4, 6, 4, 5, 4, 2, 4, 3), (4, 3, 6, 4, 4, 5, 2, 2, 5), (2, 6, 3, 4, 5, 2, 4, 4, 6)]
RACE_GRADES = [(4, 4, 4, 4, 4, 4, 4, 4, 4), (3, 5, 2, 5, 3, 6, 6, 2, 4), (7, 1, 6, 4, 5, 3, 1, 5, 4),
               (4, 4, 5, 1, 5, 2, 4, 5, 6), (1, 7, 3, 4, 1, 5, 5, 4, 6)]
STAT_GROWTH = [(0, 0), (5, 10), (4, 9), (4, 8), (3, 7), (3, 6), (2, 5), (2, 4)]
HALF_61_75 = [[0] * 15, [0, 0, 0, 0, 1, 1, 1, 1, 1, 2, 2, 2, 2, 2, 3], [0, 0, 1, 1, 2, 2, 2, 3, 3, 4, 4, 4, 5, 5, 6],
              [0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 7, 7, 8], [0, 1, 2, 2, 3, 4, 4, 5, 6, 7, 7, 8, 9, 9, 10],
              [0, 1, 2, 2, 3, 4, 4, 5, 6, 7, 7, 8, 9, 9, 10], [0, 1, 2, 3, 4, 4, 5, 6, 7, 8, 8, 9, 10, 11, 12],
              [0, 1, 2, 3, 4, 4, 5, 6, 7, 8, 8, 9, 10, 11, 12]]
HP_RACE = [(17, 7, 9, 9, 10, 4), (18, 8, 9, 10, 11, 4), (16, 6, 8, 9, 10, 4), (17, 7, 9, 9, 10, 4), (19, 9, 10, 11, 12, 4)]
HP_JOB = [(0,) * 6, (19, 9, 10, 11, 12, 4), (17, 8, 9, 10, 11, 4), (16, 7, 8, 9, 10, 4), (14, 6, 7, 7, 8, 4),
          (13, 5, 6, 6, 7, 3), (11, 4, 5, 5, 6, 3), (10, 3, 4, 4, 5, 3)]
MP_RACE = [(14, 5, 4), (12, 4, 4), (16, 6, 4), (14, 5, 4), (8, 3, 4)]
MP_JOB = [(0, 0, 0), (16, 6, 4), (14, 5, 4), (12, 4, 4), (10, 3, 4), (0, 0, 0), (6, 1, 2), (0, 0, 0)]
RACE_OF = {1: 0, 2: 0, 3: 1, 4: 1, 5: 2, 6: 2, 7: 3, 8: 4}   # char_look.race -> grade row
BOT_STAT_MULT = 1.5
VIT_DEF = 1.5          # PLAYER_ALLIES_VIT_DEF_MULTIPLIER
SJ_MP_DIVISOR = 2.0
ENABLED_TAGS = {None, '', 'ROTZ', 'COP', 'TOAU', 'WOTG'}
JOB_COLS = ['war', 'mnk', 'whm', 'blm', 'rdm', 'thf', 'pld', 'drk', 'bst', 'brd', 'rng', 'sam', 'nin', 'drg', 'smn', 'blu',
            'cor', 'pup', 'dnc', 'sch', 'geo', 'run']
EVASION_SKILL = 29
MNK = 2

_cache = {}


def _levels_in(at, lo, hi):
    return max(0, min(at - lo + 1, hi - lo + 1))


def _banded_hp(t, lvl):
    lvl = min(lvl, 75)
    return (t[0] + t[1] * _levels_in(lvl, 2, 10) + t[2] * _levels_in(lvl, 11, 30) + t[3] * _levels_in(lvl, 31, 50)
            + t[4] * _levels_in(lvl, 51, 60) + t[5] * _levels_in(lvl, 61, 75))


def _mp_line(t, lvl):
    lvl = min(lvl, 75)
    return t[0] + t[1] * _levels_in(lvl, 2, 60) + t[2] * _levels_in(lvl, 61, 75)


def base_stat(race_rank, job_rank, lvl, sub_rank, slvl):
    def half(rank, at):
        at = max(1, min(at, 75))
        a, g = STAT_GROWTH[rank]
        h = (20 * a + g * (min(at, 60) - 1)) // 10
        return h if at <= 60 else h + HALF_61_75[rank][at - 61]
    sub = half(sub_rank, slvl) if slvl > 0 else 0
    return (half(race_rank, lvl) + half(job_rank, lvl) + sub // 2) // 2


def base_hp(race, job, lvl, sub, slvl):
    hp = _banded_hp(HP_RACE[race], lvl) + _banded_hp(HP_JOB[JOB_GRADES[job][0]], lvl)
    if slvl > 0:
        hp += _banded_hp(HP_JOB[JOB_GRADES[sub][0]], slvl) // 2
    return hp


def base_mp(race, job, lvl, sub, slvl):
    jr = JOB_GRADES[job][1]
    sr = JOB_GRADES[sub][1] if sub else 0
    if jr and slvl > 0 and sr:
        return _mp_line(MP_RACE[race], lvl) + _mp_line(MP_JOB[jr], lvl) + int(_mp_line(MP_JOB[sr], slvl) / SJ_MP_DIVISOR)
    if jr:
        return _mp_line(MP_RACE[race], lvl) + _mp_line(MP_JOB[jr], lvl)
    if slvl > 0 and sr:
        return int(_mp_line(MP_RACE[race], slvl) / SJ_MP_DIVISOR) + int(_mp_line(MP_JOB[sr], slvl) / SJ_MP_DIVISOR)
    return 0


def acc_from_skill(skill):
    if skill > 600:
        return int((skill - 600) * 0.9) + 540
    if skill > 400:
        return int((skill - 400) * 0.8) + 380
    if skill > 200:
        return int((skill - 200) * 0.9) + 200
    return skill


def eva_from_skill(skill):
    return int(200 + (skill - 200) * 0.9) if skill > 200 else skill


def skill_cap(cur, skill, job, lvl):
    """How high a job's skill goes at a level (skill_ranks: its rank; skill_caps: rank -> value)."""
    key = ('rank', skill, job)
    if key not in _cache:
        cur.execute('SELECT `%s` FROM skill_ranks WHERE skillid = ?' % JOB_COLS[job - 1], (skill,))
        row = cur.fetchone()
        _cache[key] = row[0] if row else 0
    rank = _cache[key]
    if not rank:
        return 0
    key = ('caps',)
    if key not in _cache:
        cur.execute('SELECT * FROM skill_caps')
        _cache[key] = {r[0]: r[1:] for r in cur.fetchall()}
    row = _cache[key].get(min(lvl, 99))
    return row[rank] if row and rank < len(row) else 0


def traits_for(cur, job, lvl):
    """{mod name: value} of a job's traits at a level: the highest rank of each reached."""
    names = G.mod_ids()
    cur.execute('SELECT traitid, `rank`, modifier, value, content_tag, meritid FROM traits WHERE job = ? AND level <= ?', (job, lvl))
    best = {}
    for tid, rank, mod, value, tag, merit in cur.fetchall():
        if merit or tag not in ENABLED_TAGS or mod not in names:
            continue
        if tid not in best or rank > best[tid][0]:
            best[tid] = (rank, names[mod], value)
    out = {}
    for _, name, value in best.values():
        out[name] = max(out.get(name, 0), value)
    return out


def job_levels(cur, charid):
    cur.execute('SELECT ' + ', '.join(JOB_COLS) + ' FROM char_jobs WHERE charid = ?', (charid,))
    row = cur.fetchone()
    return {j + 1: (row[j] or 0) for j in range(len(JOB_COLS))} if row else {}


def char_model(cur, charid, job, sub=None):
    """The bot as that job and sub (its levels, base stats, skills, traits),
    to wear sets over. None if it hasn't the job."""
    levels = job_levels(cur, charid)
    lvl = levels.get(job, 0)
    if lvl < 1:
        return None
    cur.execute('SELECT race FROM char_look WHERE charid = ?', (charid,))
    r = cur.fetchone()
    race = RACE_OF.get(r[0] if r else 1, 0)
    slvl = min(levels.get(sub, 0), lvl // 2) if sub and sub != job else 0
    if slvl <= 0:
        sub = 0
    cur.execute('SELECT skillid, value FROM char_skills WHERE charid = ?', (charid,))
    raw = {s: v // 10 for s, v in cur.fetchall()}
    traits = traits_for(cur, job, lvl)
    if sub:
        for k, v in traits_for(cur, sub, slvl).items():
            traits[k] = max(traits.get(k, 0), v)
    base = {}
    for i, st in enumerate(G.STAT_NAMES):
        sub_rank = JOB_GRADES[sub][i + 2] if sub else 0
        base[st] = int(base_stat(RACE_GRADES[race][i + 2], JOB_GRADES[job][i + 2], lvl, sub_rank, slvl) * BOT_STAT_MULT)
    skills = {}

    def skill(sk):
        # World bots fight with every combat and magic skill capped for their
        # level (charutils.cpp: weapons 1-12, ranged 25-27, guard/evasion/
        # shield/parry 28-31, magic 32-45): the main job's cap, else the sub's.
        if not sk:
            return 0
        if sk not in skills:
            main_cap = skill_cap(cur, sk, job, lvl)
            if 1 <= sk <= 12 or 25 <= sk <= 45:
                skills[sk] = main_cap or (skill_cap(cur, sk, sub, slvl) if sub else 0)
            else:
                skills[sk] = min(raw.get(sk, 0), main_cap)
        return skills[sk]
    skill(EVASION_SKILL)
    return {'charid': charid, 'job': job, 'sub': sub, 'level': lvl, 'slevel': slvl, 'race': race, 'base': base,
            'hp': int(base_hp(race, job, lvl, sub, slvl) * BOT_STAT_MULT),
            'mp': int(base_mp(race, job, lvl, sub, slvl) * BOT_STAT_MULT),
            'traits': traits, 'levels': levels, 'skill': skill}


def compute(model, items_db, gear):
    """Totals of the model wearing `gear` (slot -> item id), gearsnap-shaped."""
    mods = dict(model['traits'])
    for iid in gear.values():
        it = items_db.get(iid) if iid else None
        if it:
            for k, v in it['mods'].items():
                mods[k] = mods.get(k, 0) + v
    s = {k: model['base'][k] + mods.get(k, 0) for k in G.STAT_NAMES}
    weapon = items_db.get(gear.get(0)) if gear.get(0) else None
    skill_type = weapon.get('skill', 0) if weapon else 0
    if skill_type == 0 and model['job'] == MNK:
        skill_type = G.H2H  # (a Monk's bare fists)
    kind = 'h2h' if skill_type == G.H2H else '2h' if skill_type in G.TWO_HANDED else '1h'
    skill = model['skill'](skill_type)
    dmg = weapon.get('dmg', 0) if weapon else 0
    att = 8 + mods.get('ATT', 0) + s['STR'] * G.STR_ATT[kind] + skill
    s['ATT'] = int(att * (1 + mods.get('ATTP', 0) / 100))
    s['ACC'] = acc_from_skill(skill) + int(s['DEX'] * G.DEX_ACC) + mods.get('ACC', 0)
    s['EVA'] = eva_from_skill(model['skill'](EVASION_SKILL)) + mods.get('EVA', 0) + s['AGI'] // 2
    lvl = model['level']
    lvl_def = lvl if lvl < 51 else 2 * lvl - 42 if lvl < 61 else lvl + 18
    s['DEF'] = 8 + int(s['VIT'] * VIT_DEF) + lvl_def + mods.get('DEF', 0)
    s['HP'] = model['hp'] + mods.get('HP', 0)
    s['MP'] = model['mp'] + mods.get('MP', 0)
    s.update(level=lvl, mjob=model['job'], sjob=model['sub'], slevel=model['slevel'], skillType=skill_type, skill=skill,
             weaponDmg=dmg, dmgRank=dmg // 9)
    for k, v in mods.items():
        s['mod_' + k] = v
    for slot in range(16):
        s['eq%d' % slot] = gear.get(slot) or 0
    return s
