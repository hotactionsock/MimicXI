"""The full achievement catalogue: hundreds of goals, most of them generated -
per job, per zone, per region, per notorious monster, per craft - plus
running totals with tiers and a little flavour. Shown on a bot's own
Achievements tab (bot.html); scored by rarity (scores) for bots and
linkshells (linkshells.py).

Points come from how many bots have each achievement, not its category:
10 x log2(1 / share) + 5 rounded to the nearest 5, between 5 and 150, the
share smoothed ((earned + 1) / (bots + 1)) - half the bots: 15 points, one in
ten: 40, one in a hundred: 70. A bot's score is the points of what it has earned.

The catalogue follows the world: a zone, region or NM only gets
achievements once some adventurer has reached that zone (the zone tallies),
so nothing is listed that no bot can get to. Content bots can't take on yet
(Dynamis, Limbus, Sky, Sea, Salvage...) is listed but locked: shown greyed
out and worth nothing until it opens.

    achievements_of(cur, charid)   one bot's catalogue with progress
    scores(cur)                    {'points', 'share', 'scores'} (cached)
"""
import json
import math
import os
import threading
import time

import bot_log_store as store
import nm_index

_DIR = os.path.dirname(__file__)
SCORE_CACHE_SEC = 300

JOB_NAMES = ['', 'Warrior', 'Monk', 'White Mage', 'Black Mage', 'Red Mage', 'Thief', 'Paladin', 'Dark Knight',
             'Beastmaster', 'Bard', 'Ranger', 'Samurai', 'Ninja', 'Dragoon', 'Summoner', 'Blue Mage', 'Corsair',
             'Puppetmaster', 'Dancer', 'Scholar', 'Geomancer', 'Rune Fencer']
JOB_COLUMNS = ['war', 'mnk', 'whm', 'blm', 'rdm', 'thf', 'pld', 'drk', 'bst', 'brd', 'rng', 'sam', 'nin', 'drg',
               'smn', 'blu', 'cor', 'pup', 'dnc', 'sch', 'geo', 'run']
JOBS = [j for j in range(1, 23) if j != 21]  # every job bots play (no Geomancer)

CRAFTS = [(49, 'Woodworking', 'Woodworker'), (50, 'Smithing', 'Smith'), (51, 'Goldsmithing', 'Goldsmith'),
          (52, 'Clothcraft', 'Weaver'), (53, 'Leathercraft', 'Tanner'), (54, 'Bonecraft', 'Boneworker'),
          (55, 'Alchemy', 'Alchemist'), (56, 'Cooking', 'Culinarian')]
CRAFT_RANKS = [(10, 'Recruit'), (20, 'Initiate'), (30, 'Novice'), (40, 'Apprentice'), (50, 'Journeyman'),
               (60, 'Craftsman'), (70, 'Artisan'), (80, 'Adept'), (90, 'Veteran'), (100, 'Master')]

CATEGORIES = [
    ('jobs', 'Levels & jobs'), ('exploration', 'Exploration'), ('hunting', 'Hunting'),
    ('notorious', 'Notorious monsters'), ('crafting', 'Crafting'), ('wealth', 'Trade & treasure'),
    ('social', 'Social'), ('story', 'Story & journey'), ('endgame', 'Endgame'),
]
RARITIES = ['common', 'uncommon', 'rare', 'exceptional', 'relic', 'mythic']


def _rarity(points):
    for limit, name in ((12, 'common'), (25, 'uncommon'), (45, 'rare'), (65, 'exceptional'), (85, 'relic')):
        if points < limit:
            return name
    return 'mythic'


def _points(earned, bots):
    share = (earned + 1) / (bots + 1)
    raw = 10 * math.log2(1 / share) + 5
    return max(5, min(150, int(5 * round(raw / 5))))  # to the nearest 5


# ── What's known about each bot ──────────────────────────────────────────────

def _facts(cur, charid=None):
    """{charid: facts} - the tallies, job and craft levels, story progress,
    friendships and linkshell standing the catalogue's tests read."""
    import bots as bots_module  # (bots imports this module lazily too)

    base = bots_module._achievement_counts(cur, charid)  # quests, ranks, missions...
    out = {}
    for cid, t in store.tallies(cur, charid).items():
        f = dict(base.get(cid) or bots_module._blank_counts())
        f['t'] = t
        f['zones_seen'] = {int(z) for z, _ in store.seen(t, 'zone') if str(z).isdigit()}
        f['nms'] = {name.lower(): row['n'] for name, row in store.seen(t, 'nm')}
        f['zk'] = {int(k[3:]): row['s'] for k, row in t.items() if k.startswith('zk:') and k[3:].isdigit()}
        f['jobs'] = [0] * 23
        f['crafts'] = {}
        f['friends'] = f['rivals'] = 0
        f['ls_member'] = f['ls_officer'] = False
        out[cid] = f

    where, params = ('WHERE j.charid = ?', (charid,)) if charid is not None else ('', ())
    cur.execute('SELECT j.charid, {} FROM char_jobs j INNER JOIN world_bots w ON w.charid = j.charid {}'.format(
        ', '.join('j.`{}`'.format(c) for c in JOB_COLUMNS), where), params)
    for r in cur.fetchall():
        if r[0] in out:
            out[r[0]]['jobs'] = [0] + [lvl or 0 for lvl in r[1:]]

    cur.execute('SELECT s.charid, s.skillid, s.value FROM char_skills s INNER JOIN world_bots w ON w.charid = s.charid '
                'WHERE s.skillid BETWEEN 49 AND 56' + (' AND s.charid = ?' if charid is not None else ''), params)
    for cid, skill, value in cur.fetchall():
        if cid in out:
            out[cid]['crafts'][int(skill)] = int(value or 0) // 10

    cur.execute("SELECT v.charid, SUM(v.value >= 500), SUM(v.value <= -500) FROM char_vars v "
                "INNER JOIN world_bots w ON w.charid = v.charid WHERE v.varname LIKE 'WB\\_R\\_%'"
                + (' AND v.charid = ?' if charid is not None else '') + ' GROUP BY v.charid', params)
    for cid, friends, rivals in cur.fetchall():
        if cid in out:
            out[cid]['friends'], out[cid]['rivals'] = int(friends or 0), int(rivals or 0)

    # Either linkshell counts: social (WB_LSM_/WB_LSO_) or endgame (WB_LSE_/WB_LSEO_).
    cur.execute("SELECT name, value FROM server_variables WHERE (name LIKE 'WB\\_LSM\\_%' OR name LIKE 'WB\\_LSO\\_%' "
                "OR name LIKE 'WB\\_LSE\\_%' OR name LIKE 'WB\\_LSEO\\_%') AND value > 0")
    for name, value in cur.fetchall():
        cid = int(name.rsplit('_', 1)[1]) if name.rsplit('_', 1)[1].isdigit() else 0
        if cid in out:
            out[cid]['ls_officer' if name.startswith(('WB_LSO_', 'WB_LSEO_')) else 'ls_member'] = True
    return out


# ── The world the catalogue is built for ─────────────────────────────────────

_world = {'at': 0, 'value': None}
_lock = threading.Lock()


def _world_context(cur):
    """Zones some adventurer has reached, their names and regions, and the
    notorious monsters living in them. Rebuilt with the scores."""
    now = time.time()
    if _world['value'] is not None and now - _world['at'] < SCORE_CACHE_SEC:
        return _world['value']

    cur.execute("SELECT DISTINCT k FROM world_bot_tally WHERE k LIKE 'seen:zone:%'")
    reached = {int(k[10:]) for (k,) in cur.fetchall() if k[10:].isdigit()}
    cur.execute("SELECT DISTINCT SUBSTRING(k, 4) FROM world_bot_tally WHERE k LIKE 'zk:%'")
    hunted = {int(z) for (z,) in cur.fetchall() if str(z).isdigit()}
    cur.execute('SELECT zoneid, name FROM zone_settings')
    names = {zid: (name or '').replace('_', ' ') for zid, name in cur.fetchall()}
    try:
        regions = {int(k): v for k, v in json.load(open(os.path.join(_DIR, 'zone_regions.json'))).items()}
    except (OSError, ValueError):
        regions = {}

    nms = {}
    for e in nm_index.index(cur):
        if e['zone_id'] in reached:
            nms.setdefault(e['key'], e)  # one entry per name (several spawn points)
    value = {'reached': reached, 'hunted': hunted, 'names': names, 'regions': regions, 'nms': list(nms.values())}
    with _lock:
        _world.update(at=now, value=value)
    return value


# ── The catalogue ────────────────────────────────────────────────────────────

def _ach(out, key, name, desc, cat, group, target, metric, locked=False):
    out.append({'key': key, 'name': name, 'desc': desc, 'cat': cat, 'group': group,
                'target': target, 'metric': metric, 'locked': locked})


def _tiers(out, key, cat, group, metric, tiers, desc):
    for target, name in tiers:
        _ach(out, '{}_{}'.format(key, target), name, desc.format(n='{:,}'.format(target)), cat, group, target, metric)


def _ev(name):
    return lambda f: store.n(f['t'], 'ev:' + name)


def _sum(key):
    return lambda f: store.s(f['t'], key)


def _cnt(name):
    return lambda f: store.n(f['t'], 'cnt:' + name)


def catalogue(world):
    out = []
    names, regions = world['names'], world['regions']

    # Levels & jobs.
    for job in JOBS:
        jn = JOB_NAMES[job]
        for lvl, tier in ((10, 'Apprentice'), (30, 'Journeyman'), (50, 'Veteran'), (75, 'Master')):
            _ach(out, 'job_{}_{}'.format(job, lvl), '{} {}'.format(tier, jn), 'Reach level {} as a {}'.format(lvl, jn),
                 'jobs', 'Each job', lvl, lambda f, j=job: f['jobs'][j])
    every = len(JOBS)
    for lvl, name in ((10, 'Dabbler'), (20, 'Well-Rounded'), (30, 'Versatile'), (40, 'Polymath'), (50, 'Renaissance Adventurer'),
                      (60, 'Paragon'), (75, 'Master of Everything')):
        _ach(out, 'alljobs_{}'.format(lvl), name, 'Every job to level {}'.format(lvl), 'jobs', 'Every job', every,
             lambda f, l=lvl: sum(1 for j in JOBS if f['jobs'][j] >= l))
    _tiers(out, 'jobs75', 'jobs', 'Jobs mastered', lambda f: sum(1 for j in JOBS if f['jobs'][j] >= 75),
           [(2, 'Double Mastery'), (3, 'Triple Threat'), (5, 'Five-Star Adventurer'), (10, 'Grand Master')], '{n} jobs at level 75')
    _tiers(out, 'unlocked', 'jobs', 'Jobs mastered', _ev('unlocked_job'),
           [(3, 'Branching Out'), (6, 'Open Book'), (10, 'Jack of All Jobs'), (15, 'Every Door Open')], 'Unlock {n} advanced jobs')
    _tiers(out, 'jobchange', 'jobs', 'Jobs mastered', _ev('changed_job'),
           [(10, 'Restless'), (50, 'Never Settles'), (200, 'Job Hopper')], 'Change job {n} times')
    _ach(out, 'second_career', 'Second Wind', 'Take up a second main job', 'jobs', 'Jobs mastered', 1, _ev('second_career'))
    _tiers(out, 'spells', 'jobs', 'Magic', _ev('learned_spell'),
           [(10, 'Spell Student'), (50, 'Spellbinder'), (100, 'Grimoire Keeper'), (200, 'Living Library')], 'Learn {n} spells')

    # Exploration.
    _tiers(out, 'zones', 'exploration', 'Zones visited', lambda f: len(f['zones_seen']),
           [(5, 'Day Tripper'), (10, 'Wanderer'), (25, 'Traveller'), (50, 'Explorer'), (75, 'Pathfinder'),
            (100, 'Cartographer'), (150, 'World Walker')], 'Set foot in {n} different areas')
    by_region = {}
    for zid in world['reached']:
        if zid in regions:
            by_region.setdefault(regions[zid], []).append(zid)
    for region, zones in sorted(by_region.items()):
        if len(zones) >= 2:
            zs = frozenset(zones)
            _ach(out, 'region_' + region.lower().replace(' ', '_').replace("'", ''), 'Explorer of ' + region,
                 'Set foot in every area of {} adventurers have reached ({})'.format(region, len(zs)),
                 'exploration', 'Regions', len(zs), lambda f, zs=zs: len(f['zones_seen'] & zs))
    for zid in sorted(world['hunted'], key=lambda z: names.get(z, '')):
        zn = names.get(zid)
        if not zn:
            continue
        for kills, tier in ((100, 'Regular of'), (1000, 'Scourge of'), (5000, 'Legend of')):
            _ach(out, 'zk_{}_{}'.format(zid, kills), '{} {}'.format(tier, zn), 'Defeat {:,} monsters in {}'.format(kills, zn),
                 'exploration', 'Zone mastery', kills, lambda f, z=zid: f['zk'].get(z, 0))
    _tiers(out, 'warps', 'exploration', 'Getting around', _ev('warp'),
           [(1, 'Shortcut'), (10, 'Frequent Flyer'), (100, 'Teleport Addict'), (500, 'Never Walks Anywhere')], 'Warp {n} times')
    _ach(out, 'warp_stock', 'Ready to Go', 'Trade conquest points for warp items', 'exploration', 'Getting around', 1, _ev('warp_stock'))

    # Hunting.
    _tiers(out, 'kills', 'hunting', 'Monsters defeated', _sum('sum:hunt_summary:kills'),
           [(100, 'Monster Hunter'), (1000, 'Slayer'), (5000, 'Exterminator'), (10000, 'Bane of Beasts'),
            (25000, 'Cataclysm'), (50000, 'Extinction Event'), (100000, 'The Last Thing They See')], 'Defeat {n} monsters')
    _tiers(out, 'exp', 'hunting', 'Experience', _sum('sum:hunt_summary:exp'),
           [(100000, 'Seasoned'), (1000000, 'Million EXP'), (10000000, 'Ten Million EXP'), (50000000, 'Experience Itself')],
           'Earn {n} EXP from hunting')
    _tiers(out, 'gear', 'hunting', 'Gearing up', _ev('new_gear'),
           [(10, 'Kitted Out'), (50, 'Fashionista'), (200, 'Wardrobe Overflow')], 'Pick up {n} gear upgrades')
    _tiers(out, 'artifact', 'hunting', 'Gearing up', _ev('artifact'),
           [(1, 'Heirloom'), (5, 'Family Regalia')], 'Receive {n} pieces of artifact gear')

    # Notorious monsters.
    _tiers(out, 'nm', 'notorious', 'Notorious totals', _ev('nm_defeated'),
           [(1, 'Notorious Hunter'), (10, 'Bane of the Notorious'), (25, 'NM Specialist'), (50, 'Infamy Hunter'),
            (100, 'Centurion of the Notorious'), (250, 'Notorious Nemesis'), (500, 'Living Myth')],
           'Defeat {n} notorious monsters')
    _tiers(out, 'nm_kinds', 'notorious', 'Notorious totals', lambda f: len(f['nms']),
           [(5, 'Collector'), (20, 'Bestiary'), (50, 'Field Guide'), (100, 'Encyclopedia of Infamy')],
           'Defeat {n} different notorious monsters')
    nm_regions = {}
    for e in sorted(world['nms'], key=lambda e: (e['min'], e['name'])):
        region = regions.get(e['zone_id'], 'Elsewhere')
        nm_regions.setdefault(region, []).append(e['key'])
        _ach(out, 'nmk_' + e['key'].replace(' ', '_'), e['name'], 'Defeat {} in {} (level {})'.format(
            e['name'], e['zone'], e['min'] if e['min'] == e['max'] else '{}-{}'.format(e['min'], e['max'])),
            'notorious', region, 1, lambda f, k=e['key']: f['nms'].get(k, 0))
    for region, keys in sorted(nm_regions.items()):
        if len(keys) >= 2:
            ks = frozenset(keys)
            _ach(out, 'nmset_' + region.lower().replace(' ', '_').replace("'", ''), 'Terror of ' + region,
                 'Defeat every notorious monster of {} ({})'.format(region, len(ks)), 'notorious', 'Collections',
                 len(ks), lambda f, ks=ks: sum(1 for k in ks if f['nms'].get(k)))

    # Crafting.
    for skill, craft, crafter in CRAFTS:
        for lvl, rank in CRAFT_RANKS:
            _ach(out, 'craft_{}_{}'.format(skill, lvl), '{} {}'.format(rank, crafter), 'Reach {} {}'.format(craft, lvl),
                 'crafting', craft, lvl, lambda f, s=skill: f['crafts'].get(s, 0))
    _tiers(out, 'synths', 'crafting', 'At the bench', _sum('sum:craft_done:synths'),
           [(10, 'Tinkerer'), (100, 'Workshop Regular'), (1000, 'Production Line'), (5000, 'Industrial Revolution')],
           'Complete {n} synths')
    _tiers(out, 'hq', 'crafting', 'At the bench', _cnt('synth_hq'),
           [(1, 'High Quality'), (10, 'Quality Assured'), (100, 'Signature Work')], 'Make {n} high-quality items')
    _tiers(out, 'crafts60', 'crafting', 'At the bench', lambda f: sum(1 for v in f['crafts'].values() if v >= 60),
           [(2, 'Two Trades'), (4, 'Guild Hopper'), (8, 'Master of All Crafts')], '{n} crafts at 60 or more')

    # Trade & treasure.
    _tiers(out, 'ah_sold', 'wealth', 'Auction House', _ev('ah_sold'),
           [(1, 'Open for Business'), (10, 'Stallholder'), (100, 'Market Regular'), (500, 'Auction Baron'), (1000, 'Market Maker')],
           'Sell {n} items on the auction house')
    _tiers(out, 'ah_gil', 'wealth', 'Auction House', _sum('sum:ah_sold:price'),
           [(10000, 'Pocket Money'), (100000, 'Comfortable'), (1000000, 'Gil Millionaire'), (10000000, 'Tycoon')],
           'Earn {n} gil on the auction house')
    _tiers(out, 'ah_bought', 'wealth', 'Auction House', _ev('ah_bought'),
           [(1, 'First Bid'), (10, 'Bargain Hunter'), (100, 'Big Spender')], 'Buy {n} items on the auction house')
    _tiers(out, 'vendor_gil', 'wealth', 'Shops', _sum('sum:sold:gil'),
           [(10000, 'Junk Dealer'), (100000, 'Scrap Merchant'), (1000000, 'Vendor Trash Magnate')], 'Earn {n} gil selling to shops')
    _tiers(out, 'bought', 'wealth', 'Shops', _ev('bought'),
           [(10, 'Window Shopper'), (100, 'Valued Customer'), (500, 'Shopaholic')], 'Buy from shops {n} times')
    _tiers(out, 'gold', 'wealth', 'Treasure', _cnt('gold_casket'),
           [(1, 'Gilded'), (10, 'Treasure Hunter'), (50, 'Casket Connoisseur'), (100, 'Lucky Streak'),
            (250, 'Born Lucky'), (500, 'Fortune Itself')], 'Open {n} gold treasure caskets')
    _tiers(out, 'casket_plus', 'wealth', 'Treasure', _cnt('casket_plus'),
           [(1, 'Hidden Treasure'), (10, 'Treasure Connoisseur'), (50, 'Plus One Collector')], 'Find a +1 item in {n} caskets')

    # Social.
    parties = lambda f: store.n(f['t'], 'ev:joined') + store.n(f['t'], 'ev:formed')
    _tiers(out, 'parties', 'social', 'Parties', parties,
           [(1, 'First Party'), (10, 'Team Player'), (50, 'Party Animal'), (100, 'Socialite'), (500, 'Life of the Party'),
            (1000, 'Never Solo')], 'Take part in {n} parties')
    _tiers(out, 'formed', 'social', 'Parties', _ev('formed'),
           [(1, 'Party Leader'), (10, 'Rallying Cry'), (100, 'Natural Leader')], 'Form {n} parties')
    _tiers(out, 'friends', 'social', 'Friends & rivals', lambda f: f['friends'],
           [(1, 'Good Friend'), (3, 'Circle of Friends'), (5, 'Popular'), (10, 'Beloved')], 'Count {n} adventurers as good friends')
    _tiers(out, 'rivals', 'social', 'Friends & rivals', lambda f: f['rivals'],
           [(1, 'Bad Blood'), (3, 'Many Enemies')], 'Have {n} sworn rivals')
    _ach(out, 'ls_member', 'Pearled', 'Join a linkshell', 'social', 'Linkshells', 1, lambda f: 1 if f['ls_member'] else 0)
    _ach(out, 'ls_officer', 'Linkshell Officer', 'Become an officer of a linkshell', 'social', 'Linkshells', 1,
         lambda f: 1 if f['ls_officer'] else 0)
    _ach(out, 'ls_founder', 'Founder', 'Found a linkshell', 'social', 'Linkshells', 1, _ev('founded'))
    _tiers(out, 'cheered', 'social', 'Celebrations', _ev('celebrated'),
           [(1, 'Cheered On'), (10, 'Crowd Pleaser'), (50, 'Crowd Favourite')], 'Be cheered on by friends {n} times')
    _tiers(out, 'hired', 'social', 'Adventurers for hire', _ev('hired'),
           [(1, 'For Hire'), (10, 'In Demand'), (100, 'Fully Booked')], 'Be hired by players {n} times')
    _tiers(out, 'players', 'social', 'Adventurers for hire', lambda f: len(store.seen(f['t'], 'hired')),
           [(5, 'Popular with Players'), (20, 'Everyone\'s Favourite')], 'Be hired by {n} different players')

    # Story & journey.
    _tiers(out, 'quests', 'story', 'Quests', lambda f: f.get('quests', 0),
           [(1, 'Errand Runner'), (10, 'Helping Hand'), (25, 'Questing Knight'), (50, 'Hero for Hire'), (100, 'Legend of the Realm')],
           'Complete {n} quests')
    _tiers(out, 'rank', 'story', 'Nation', lambda f: f.get('nation_rank', 1),
           [(3, 'Trusted Agent'), (5, 'Rising Star'), (7, 'Pride of the Nation'), (10, 'National Hero')], 'Reach nation rank {n}')
    _tiers(out, 'zilart', 'story', 'Missions', lambda f: f.get('zilart_done', 0),
           [(5, 'Zilart: Awakening'), (10, 'Zilart: Ascension')], 'Complete {n} Rise of the Zilart missions')
    _tiers(out, 'cop', 'story', 'Missions', lambda f: f.get('cop_done', 0),
           [(5, 'Promathia: The Chains'), (10, 'Promathia: The Path'), (20, 'Promathia: Twilight')], 'Complete {n} Chains of Promathia missions')
    _tiers(out, 'days', 'story', 'The long road', lambda f: f.get('days_active', 0),
           [(1, 'First Steps'), (7, 'One Week In'), (30, 'Month of Adventure'), (90, 'Season Veteran'), (365, 'One Year Strong')],
           'Adventure for {n} days')

    # Endgame bots can't take on yet: listed, locked.
    locked = []
    for name in ("San d'Oria", 'Bastok', 'Windurst', 'Jeuno', 'Beaucedine', 'Xarcabard', 'Valkurm', 'Buburimu', 'Qufim', 'Tavnazia'):
        locked.append(('dynamis', 'Dynamis', 'Dynamis - ' + name, 'Defeat the final boss of Dynamis - ' + name))
    for name in ("San d'Oria", 'Bastok', 'Windurst', 'Jeuno'):
        locked.append(('dynamis_d', 'Dynamis', 'Dynamis - {} [D]'.format(name), 'Clear Dynamis - {} [D]'.format(name)))
    for tower in ('Northern Tower', 'Eastern Tower', 'Western Tower', 'Central Temenos'):
        locked.append(('temenos', 'Limbus', 'Temenos - ' + tower, 'Clear Temenos - ' + tower))
    for tower in ('North-West', 'North-East', 'South-West', 'South-East', 'Central'):
        locked.append(('apollyon', 'Limbus', 'Apollyon - ' + tower, 'Clear Apollyon - ' + tower))
    for god in ('Genbu', 'Seiryu', 'Byakko', 'Suzaku', 'Kirin'):
        locked.append(('sky', "Tu'Lia", god, 'Defeat {} in the Ru\'Aun Gardens'.format(god)))
    for jailer in ('Jailer of Hope', 'Jailer of Justice', 'Jailer of Prudence', 'Jailer of Love', 'Absolute Virtue'):
        locked.append(('sea', "Al'Taieu", jailer, 'Defeat ' + jailer))
    for remnant in ('Zhayolm', 'Arrapago', 'Bhaflau', 'Silver Sea'):
        locked.append(('salvage', 'Salvage', remnant + ' Remnants', 'Clear the {} Remnants'.format(remnant)))
    locked += [('nyzul', 'Nyzul Isle', 'Nyzul Isle - Floor 100', 'Reach the 100th floor of Nyzul Isle'),
               ('einherjar', 'Einherjar', 'Odin', 'Defeat Odin in Einherjar'),
               ('assault', 'Assault', 'Captain of Assault', 'Reach the rank of Captain in Assault'),
               ('promathia', 'Missions', 'Dawn', 'Defeat Promathia and see the dawn')]
    for i, (family, group, name, desc) in enumerate(locked):
        _ach(out, 'end_{}_{}'.format(family, i), name, desc, 'endgame', group, 1, lambda f: 0, locked=True)
    return out


# ── Scores and one bot's view ────────────────────────────────────────────────

_scores = {'at': 0, 'value': None}


def scores(cur):
    """{'points': {key: points}, 'share': {key: fraction}, 'scores': {charid: score}, 'cat': {...}}."""
    now = time.time()
    if _scores['value'] is not None and now - _scores['at'] < SCORE_CACHE_SEC:
        return _scores['value']

    store.refresh(cur)
    world = _world_context(cur)
    cat = catalogue(world)
    import testers
    skip = testers.tester_ids(cur)  # (testers earn nothing, and don't count toward rarity)
    facts = {cid: f for cid, f in _facts(cur).items() if cid not in skip}
    bots = len(facts)
    earned = {a['key']: 0 for a in cat}
    per_bot = {cid: [] for cid in facts}
    for cid, f in facts.items():
        for a in cat:
            if not a['locked'] and a['metric'](f) >= a['target']:
                earned[a['key']] += 1
                per_bot[cid].append(a['key'])
    points = {a['key']: (0 if a['locked'] else _points(earned[a['key']], bots)) for a in cat}
    value = {
        'points': points,
        'share': {k: (n / bots if bots else 0) for k, n in earned.items()},
        'scores': {cid: sum(points[k] for k in keys) for cid, keys in per_bot.items()},
        'earned': {cid: len(keys) for cid, keys in per_bot.items()},
        'total': sum(1 for a in cat if not a['locked']),
    }
    with _lock:
        _scores.update(at=now, value=value)
    return value


def achievements_of(cur, charid):
    """One bot's catalogue: every achievement with its progress, points and
    rarity, grouped for the Achievements tab."""
    import testers
    if testers.is_tester(cur, charid):
        return None
    sc = scores(cur)
    world = _world_context(cur)
    f = _facts(cur, charid).get(charid)
    if f is None:
        return None
    items = []
    for a in catalogue(world):
        value = 0 if a['locked'] else a['metric'](f)
        pts = sc['points'].get(a['key'], 0)
        items.append({
            'key': a['key'], 'name': a['name'], 'desc': a['desc'], 'cat': a['cat'], 'group': a['group'],
            'target': a['target'], 'value': min(value, a['target']) if isinstance(value, (int, float)) else 0,
            'earned': (not a['locked']) and value >= a['target'], 'locked': a['locked'],
            'points': pts, 'share': round(sc['share'].get(a['key'], 0) * 100, 1),
            'rarity': 'locked' if a['locked'] else _rarity(pts),
        })
    earned = [i for i in items if i['earned']]
    return {
        'charid': charid,
        'score': sum(i['points'] for i in earned),
        'earned': len(earned),
        'total': sum(1 for i in items if not i['locked']),
        'locked': sum(1 for i in items if i['locked']),
        'rank': 1 + sum(1 for s in sc['scores'].values() if s > sc['scores'].get(charid, 0)),
        'bots': len(sc['scores']),
        'categories': [{'key': k, 'label': label} for k, label in CATEGORIES],
        'items': items,
    }
