"""
The job audit: what each job's bots could use, and what they actually use.

    python job_audit.py [JOB ...] [--min-bots N]

Counts come from the map server (scripts/globals/worldbots_usage.lua): every
job ability, spell and weapon skill a bot used, by main job, saved as server
variables "[WBU]a|s|w.<job>.<id>" - lifetime totals from when it was added.

For each main job:
  * job abilities that job has at a level its online-or-offline bots have
    reached (abilities.job / level) - with how many bots could use them;
  * spells bots of that job actually know and can cast at their level
    (char_spells, spell_list.jobs);
  * weapon skills they've used.
Never-used ones first: those are the bugs to look at (Utsusemi, Call Beast,
Raise and Trick Attack were all "known, never used").
"""
import argparse
import sys

from db import get_connection

JOBS = ['', 'WAR', 'MNK', 'WHM', 'BLM', 'RDM', 'THF', 'PLD', 'DRK', 'BST', 'BRD', 'RNG', 'SAM', 'NIN', 'DRG', 'SMN',
        'BLU', 'COR', 'PUP', 'DNC', 'SCH', 'GEO', 'RUN']

# Menu headings and pet commands in the abilities table - not things a bot "uses".
CATEGORY_SUFFIXES = ('_i', '_ii', '_iii')
CATEGORY_NAMES = {'pet_commands', 'blood_pact_rage', 'blood_pact_ward', 'phantom_roll', 'quick_draw', 'sambas',
                  'waltzes', 'jigs', 'steps', 'flourishes_i', 'flourishes_ii', 'flourishes_iii', 'stratagems',
                  'ready', 'rune_enchantment', 'ward', 'effusion'}


def label(name):
    return ' '.join(w[:1].upper() + w[1:] for w in (name or '').replace('_', ' ').split())


def usage_counts(cur):
    cur.execute("SELECT name, value FROM server_variables WHERE name LIKE '[WBU]%'")
    counts = {}
    for name, value in cur.fetchall():
        try:
            kind, job, item = name[len('[WBU]'):].split('.')
            counts[(kind, int(job), int(item))] = int(value)
        except ValueError:
            continue
    return counts


def bot_levels(cur):
    """{job: [main levels of its bots]}"""
    cur.execute('SELECT s.mjob, s.mlvl FROM char_stats s JOIN world_bots w ON w.charid = s.charid')
    out = {}
    for job, lvl in cur.fetchall():
        out.setdefault(job, []).append(lvl)
    return out


def audit(cur, jobs, min_bots):
    counts = usage_counts(cur)
    levels = bot_levels(cur)
    report = []

    cur.execute('SELECT abilityId, name, job, level, addType FROM abilities WHERE level > 0')
    abilities = cur.fetchall()

    for job in jobs:
        lv = levels.get(job, [])
        if len(lv) < min_bots:
            continue
        lines = ['## {} - {} bots (levels {}-{})'.format(JOBS[job], len(lv), min(lv), max(lv))]

        # Job abilities at the levels its bots have.
        rows = []
        for aid, name, ajob, alvl, addtype in abilities:
            if ajob != job or alvl > max(lv) or name in CATEGORY_NAMES or (addtype or 0) & 0xC0:
                continue
            if name.endswith(CATEGORY_SUFFIXES) and name.split('_')[-2] in ('flourishes', 'stratagems'):
                continue
            able = sum(1 for l in lv if l >= alvl)
            rows.append((counts.get(('a', job, aid), 0), alvl, label(name), able))
        rows.sort(key=lambda r: (r[0] > 0, r[1]))
        if rows:
            lines.append('Job abilities (uses / level / name / bots able):')
            lines += ['  {:>6}  Lv{:<3} {:<26} {} bots{}'.format(n, l, name, able, '   <-- NEVER USED' if n == 0 else '')
                      for n, l, name, able in rows]

        # Spells its bots know and can cast at their level.
        cur.execute('''SELECT k.spellid, sl.name, ORD(SUBSTRING(sl.jobs, ?, 1)) AS lvl, COUNT(*) AS bots
                       FROM char_spells k JOIN world_bots w ON w.charid = k.charid
                       JOIN char_stats s ON s.charid = k.charid JOIN spell_list sl ON sl.spellid = k.spellid
                       WHERE s.mjob = ? AND ORD(SUBSTRING(sl.jobs, ?, 1)) BETWEEN 1 AND s.mlvl
                       GROUP BY k.spellid, sl.name, lvl''', (job, job, job))
        spells = [(counts.get(('s', job, sid), 0), lvl, label(name), bots) for sid, name, lvl, bots in cur.fetchall()]
        spells.sort(key=lambda r: (r[0] > 0, r[1]))
        if spells:
            lines.append('Spells known and castable (uses / level / name / bots knowing):')
            lines += ['  {:>6}  Lv{:<3} {:<26} {} bots{}'.format(n, l, name, bots, '   <-- NEVER CAST' if n == 0 else '')
                      for n, l, name, bots in spells]

        # Weapon skills used.
        ws = sorted(((n, item) for (kind, j, item), n in counts.items() if kind == 'w' and j == job), reverse=True)
        if ws:
            cur.execute('SELECT weaponskillid, name FROM weapon_skills WHERE weaponskillid IN (%s)' % ','.join('?' * len(ws)),
                        tuple(i for _, i in ws))
            names = dict(cur.fetchall())
            lines.append('Weapon skills used: ' + ', '.join('{} x{}'.format(label(names.get(i, str(i))), n) for n, i in ws))
        report.append('\n'.join(lines))
    return report


def main():
    ap = argparse.ArgumentParser(description=__doc__.split('\n')[1])
    ap.add_argument('jobs', nargs='*', help='job abbreviations (default: all)')
    ap.add_argument('--min-bots', type=int, default=1)
    args = ap.parse_args()
    jobs = [JOBS.index(j.upper()) for j in args.jobs if j.upper() in JOBS] or list(range(1, len(JOBS)))

    conn = get_connection()
    try:
        cur = conn.cursor()
        cur.execute("SELECT COUNT(*), COALESCE(SUM(value), 0) FROM server_variables WHERE name LIKE '[WBU]%'")
        keys, total = cur.fetchone()
        print('# Job audit - {} counters, {} uses recorded so far\n'.format(keys, total))
        print('\n\n'.join(audit(cur, jobs, args.min_bots)))
    finally:
        conn.close()


if __name__ == '__main__':
    sys.exit(main())
