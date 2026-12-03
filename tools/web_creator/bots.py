"""World bots on the website: who they are, what they're doing right now, and
their life story, read from the bots' activity log (world_bot_log - see
src/map/utils/botlog.h in the game server).

Pages (public) - the public site's bots.html / bot.html (site/), built on the
JSON below; the old /bots URLs redirect there:
    /bots.html              every bot, with what it's doing now, and a live feed
    /bot.html?id=<charid>   one bot: profile, status, stats and its timeline
    /leaderboards.html      the top bots by level, kills, EXP, notorious monsters and more
    /watch.html?id=<charid> watch one bot live: radar, HP/MP/TP, what's around it

JSON (public, read-only):
    /api/bots                       every bot with its status line
    /api/bots/<charid>              profile, status, stats, title, achievements, storyline, quests/missions/crafts,
                                    personality, closest friends and worst rivals
                                    (progress) and recent events
    /api/bots/<charid>/events       events, newest first (?limit, ?before, ?since, ?category)
    /api/bots/feed                  latest events across all bots, with names (?since=<id>, ?limit)
    /api/bots/<charid>/live         live snapshot (and asks the game server to keep snapshotting it)
    /api/bots/<charid>/inventory    every bag it owns and what's in it (equipment: /api/character/<charid>/equipment)
    /api/bots/<charid>/auctions     its AH listings (and who's cheaper), recent sales and AH purse
    /api/zones/<zoneid>/layout      a zone's mob spawn points, for the live radar
    /api/bots/leaderboards          top bots by level, kills, EXP, NMs, achievements, defeats... (?period=all|week, ?limit)

Every log row already carries a ready-to-show sentence; this module adds the
"what is it doing now" status, worked out from the latest events, and titles
and achievements (ACHIEVEMENTS) worked out from the whole log.
"""

import datetime
import json
import re
import threading
import time

from flask import Blueprint, abort, jsonify, redirect, request

import battle_log
import bot_log_store as store
import mobdata
from db import get_connection, TRUE_LEVEL, TRUE_LEVEL_JOIN
from progress import character_progress

bots = Blueprint('bots', __name__)

# char_look.race -> what the game calls it (with gender where the race has two).
RACE_NAMES = {1: 'Hume ♂', 2: 'Hume ♀', 3: 'Elvaan ♂', 4: 'Elvaan ♀', 5: 'Tarutaru ♂', 6: 'Tarutaru ♀',
              7: 'Mithra', 8: 'Galka'}

JOB_NAMES = [
    '', 'Warrior', 'Monk', 'White Mage', 'Black Mage', 'Red Mage', 'Thief', 'Paladin', 'Dark Knight',
    'Beastmaster', 'Bard', 'Ranger', 'Samurai', 'Ninja', 'Dragoon', 'Summoner', 'Blue Mage', 'Corsair',
    'Puppetmaster', 'Dancer', 'Scholar', 'Geomancer', 'Rune Fencer',
]
JOB_ABBR = [
    '', 'WAR', 'MNK', 'WHM', 'BLM', 'RDM', 'THF', 'PLD', 'DRK', 'BST', 'BRD', 'RNG', 'SAM', 'NIN', 'DRG',
    'SMN', 'BLU', 'COR', 'PUP', 'DNC', 'SCH', 'GEO', 'RUN',
]
JOB_COLUMNS = [
    'war', 'mnk', 'whm', 'blm', 'rdm', 'thf', 'pld', 'drk', 'bst', 'brd', 'rng', 'sam', 'nin', 'drg',
    'smn', 'blu', 'cor', 'pup', 'dnc', 'sch', 'geo', 'run',
]

# An event older than this no longer counts as "right now".
STALE_AFTER_SEC = 2 * 60 * 60

# Events that say what a bot is doing, and how to phrase them as a status.
# {zone} is filled from the event's data.
STATUS_TEMPLATES = {
    'goal_level':   'Heading to {zone} to train',
    'goal_home':    'Heading home to {zone}',
    'goal_zone':    'Travelling to {zone}',
    'goal_sell':    'Heading to {zone} to sell loot',
    'goal_jobs':    'Heading to {zone} to change jobs',
    'goal_party':   'On the way to meet their party in {zone}',
    'arrived':      'In {zone}',
    'hunt_summary': 'Training in {zone}',
    'died':         'Recovering from a defeat in {zone}',
    'joined':       'Training with a party',
    'formed':       'Leading a party',
    'left':         'Back on their own',
    'changed_job':  'Getting used to a new job',
    'hired':        'Adventuring with {player}',
    'nm_camp':      'Hunting the notorious {nm} in {zone}',
    'nm_defeated':  'Just defeated the notorious {nm}',
    'goal_shop':    'Heading to {zone} to go shopping',
    'goal_nm':      'On the way to {zone} to hunt a notorious monster',
    'bought':       'Shopping in town',
    'dismissed':    'Back on their own',
    'left_for_player': 'Joining a player\'s party',
    'sold':         'Selling loot in town',
    'created':      'Just starting out in {zone}',
    'goal_logoff':  'Heading home to {zone} to log off',
    'logged_off':   'Logged off',
    'logged_on':    'Just logged on',
    'warp':         'Warping to {to}',
    'raised':       'Back on their feet after a raise',
    'quest_started':     'On the quest "{name}"',
    'mission_started':   'On the mission "{name}"',
    'quest_completed':   'Just completed the quest "{name}"',
    'mission_completed': 'Just completed the mission "{name}"',
    'synth':             'Crafting',
    'synth_failed':      'Crafting',
}

# Achievements, worked out from the log, job levels and character progress
# (_achievement_counts). Each has a rarity - the site's item rarity colours,
# common (grey) to mythic (orange) - and a bot's title is its rarest
# achievement (the later one on a tie). Relic and mythic titles get flair on
# the pages. aim=False: not something a bot aims for (left out of "next up").
#
# Rule: every achievement must stay reachable for every bot - genuine goals
# only. Nothing a bot can lose for good (no "never defeated", no "fewer than
# N deaths by level X") and nothing that rewards failing (no death counters).
RARITIES = ['common', 'uncommon', 'rare', 'exceptional', 'relic', 'mythic']

# Famous notorious monsters, by the name the log records them under.
NAMED_NMS = {
    'lizzy':    ['Leaping Lizzy'],
    'emperor':  ['Valkurm Emperor'],
    'arthro':   ['King Arthro'],
    'behemoth': ['Behemoth', 'King Behemoth'],
    'turtle':   ['Adamantoise', 'Aspidochelone'],
    'wyrm':     ['Fafnir', 'Nidhogg'],
}
ALL_JOBS  = 22
LEVEL_CAP_ACH = 75

def _ach(key, name, title, description, rarity, test, aim=True):
    return {'key': key, 'name': name, 'title': title, 'description': description, 'rarity': rarity, 'test': test, 'aim': aim}

ACHIEVEMENTS = [
    # ── Common ──
    _ach('first_steps',   'First Steps',          'the Fledgling',         'Reached level 10',                               'common', lambda c: c['max_level'] >= 10),
    _ach('resilient',     'Back on Their Feet',   'the Resilient',         'Was raised by a party member',                   'common', lambda c: c['raised'] >= 1, aim=False),
    _ach('regular',       'Regular',              'the Regular',           'Adventured for a week',                          'common', lambda c: c['days_active'] >= 7),
    _ach('peddler',       'Open for Business',    'the Peddler',           'Sold something on the auction house',            'common', lambda c: c['ah_sold'] >= 1),
    _ach('tinkerer',      'Tinkerer',             'the Tinkerer',          'Reached level 10 in a craft',                    'common', lambda c: c['craft_max'] >= 10),
    _ach('errand_runner', 'Errand Runner',        'the Errand Runner',     'Completed 5 quests',                             'common', lambda c: c['quests'] >= 5),
    # ── Uncommon ──
    _ach('seasoned',      'Seasoned',             'the Seasoned',          'Reached level 30',                               'uncommon', lambda c: c['max_level'] >= 30),
    _ach('companion',     'Hired Hand',           'the Companion',         'Adventured in a player\'s party',                'uncommon', lambda c: c['hired'] >= 1),
    _ach('team_player',   'Team Player',          'the Team Player',       'Took part in 25 parties',                        'uncommon', lambda c: c['parties'] >= 25),
    _ach('globetrotter',  'Globetrotter',         'the Globetrotter',      'Set foot in 30 different areas',                 'uncommon', lambda c: c['zones'] >= 30),
    _ach('slayer',        'Slayer',               'the Slayer',            'Defeated 1,000 monsters',                        'uncommon', lambda c: c['kills'] >= 1000),
    _ach('nm_hunter',     'Notorious Hunter',     'the Notorious Hunter',  'Defeated a notorious monster',                   'uncommon', lambda c: c['nm_defeated'] >= 1),
    _ach('meticulous',    'Fine Work',            'the Meticulous',        'Made a high-quality item',                       'uncommon', lambda c: c['hq_synths'] >= 1),
    _ach('well_travelled', 'Frequent Traveller',  'the Well-Travelled',    'Took 25 outpost teleports or home point warps',  'uncommon', lambda c: c['warps'] >= 25),
    _ach('problem_solver', 'Problem Solver',      'the Problem Solver',    'Completed 25 quests',                            'uncommon', lambda c: c['quests'] >= 25),
    _ach('lizzy',         'Lizzy\'s Bane',        'Lizzy\'s Bane',         'Defeated Leaping Lizzy',                         'uncommon', lambda c: c['nm_lizzy'] >= 1),
    # ── Rare ──
    _ach('veteran',       'Veteran',              'the Veteran',           'Reached level 50',                               'rare', lambda c: c['max_level'] >= 50),
    _ach('jack',          'Jack of All Trades',   'the Jack of All Trades', 'Levelled three jobs to 30',                     'rare', lambda c: c['jobs_30'] >= 3),
    _ach('gilded',        'Gilded',               'the Gilded',            'Opened a gold treasure casket',                  'rare', lambda c: c['gold_caskets'] >= 1),
    _ach('exterminator',  'Exterminator',         'the Exterminator',      'Defeated 10,000 monsters',                       'rare', lambda c: c['kills'] >= 10000),
    _ach('bane',          'Bane of the Notorious', 'Bane of the Notorious', 'Defeated 10 notorious monsters',                'rare', lambda c: c['nm_defeated'] >= 10),
    _ach('wayfarer',      'Wayfarer',             'the Wayfarer',          'Set foot in 75 different areas',                 'rare', lambda c: c['zones'] >= 75),
    _ach('friend',        'Friend to Many',       'Friend to Many',        'Adventured with 10 different players',           'rare', lambda c: c['players'] >= 10),
    _ach('socialite',     'Socialite',            'the Socialite',         'Took part in 100 parties',                       'rare', lambda c: c['parties'] >= 100),
    _ach('tycoon',        'Tycoon',               'the Tycoon',            'Sold 100 items on the auction house',            'rare', lambda c: c['ah_sold'] >= 100),
    _ach('artisan',       'Artisan',              'the Artisan',           'Reached level 60 in a craft',                    'rare', lambda c: c['craft_max'] >= 60),
    _ach('honoured',      'Honoured',             'the Honoured',          'Reached rank 6 in their nation',                 'rare', lambda c: c['nation_rank'] >= 6),
    _ach('emperor',       'Emperor\'s Bane',      'Emperor\'s Bane',       'Defeated the Valkurm Emperor',                   'rare', lambda c: c['nm_emperor'] >= 1),
    _ach('old_guard',     'Old Guard',            'the Old Guard',         'Adventured for half a year',                     'rare', lambda c: c['days_active'] >= 180),
    # ── Exceptional ──
    _ach('elite',         'Elite',                'the Elite',             'Reached level 60',                               'exceptional', lambda c: c['max_level'] >= 60),
    _ach('polymath',      'Polymath',             'the Polymath',          'Levelled six jobs to 50',                        'exceptional', lambda c: c['jobs_50'] >= 6),
    _ach('scourge',       'Scourge',              'the Scourge',           'Defeated 50,000 monsters',                       'exceptional', lambda c: c['kills'] >= 50000),
    _ach('monster_hunter', 'Monster Hunter',      'the Monster Hunter',    'Defeated 50 notorious monsters',                 'exceptional', lambda c: c['nm_defeated'] >= 50),
    _ach('cartographer',  'Cartographer',         'the Cartographer',      'Set foot in 120 different areas',                'exceptional', lambda c: c['zones'] >= 120),
    _ach('treasure_hunter', 'Treasure Hunter',    'the Treasure Hunter',   'Opened 10 gold treasure caskets',                'exceptional', lambda c: c['gold_caskets'] >= 10),
    _ach('magnate',       'Magnate',              'the Magnate',           'Earned 1,000,000 gil on the auction house',      'exceptional', lambda c: c['ah_gil'] >= 1000000),
    _ach('hero_people',   'Hero of the People',   'Hero of the People',    'Completed 100 quests',                           'exceptional', lambda c: c['quests'] >= 100),
    _ach('zilart',        'Vanquisher of Zilart', 'Vanquisher of Zilart',  'Completed the Rise of the Zilart missions',      'exceptional', lambda c: c['zilart_done'] >= 18),
    _ach('adept',         'Adept Crafter',        'the Adept',             'Reached level 80 in a craft',                    'exceptional', lambda c: c['craft_max'] >= 80),
    _ach('arthro',        'Crab King\'s Bane',    'the Crab King\'s Bane',  'Defeated King Arthro',                           'exceptional', lambda c: c['nm_arthro'] >= 1),
    _ach('master',        'Master',               'the Master',            'Reached level {}'.format(LEVEL_CAP_ACH),         'exceptional', lambda c: c['max_level'] >= LEVEL_CAP_ACH),
    # ── Relic (gold, with flair) ──
    _ach('paragon',       'Paragon',              'the Paragon',           'Took three jobs to level {}'.format(LEVEL_CAP_ACH), 'relic', lambda c: c['jobs_cap'] >= 3),
    _ach('calamity',      'Calamity',             'the Calamity',          'Defeated 100,000 monsters',                      'relic', lambda c: c['kills'] >= 100000),
    _ach('master_craftsman', 'Master Craftsman',  'the Master Craftsman',  'Reached level 100 in a craft',                   'relic', lambda c: c['craft_max'] >= 100),
    _ach('hero_nation',   'Hero of the Nation',   'Hero of the Nation',    'Reached rank 10 in their nation',                'relic', lambda c: c['nation_rank'] >= 10),
    _ach('dawn',          'Bringer of Dawn',      'Bringer of Dawn',       'Completed the Chains of Promathia missions',     'relic', lambda c: c['cop_done'] >= 40),
    _ach('behemoth',      'Behemoth\'s Bane',     'Behemoth\'s Bane',      'Defeated Behemoth or King Behemoth',             'relic', lambda c: c['nm_behemoth'] >= 1),
    _ach('turtle',        'Shell Breaker',        'the Shell Breaker',     'Defeated Adamantoise or Aspidochelone',          'relic', lambda c: c['nm_turtle'] >= 1),
    # ── Mythic (orange, with the most flair) ──
    _ach('wyrmslayer',    'Wyrmslayer',           'the Wyrmslayer',        'Defeated Fafnir or Nidhogg',                     'mythic', lambda c: c['nm_wyrm'] >= 1),
    _ach('champion',      'Champion of Vana\'diel', 'Champion of Vana\'diel', 'Reached rank 10 and completed the Zilart and Promathia missions', 'mythic',
         lambda c: c['nation_rank'] >= 10 and c['zilart_done'] >= 18 and c['cop_done'] >= 40),
    _ach('living_legend', 'Living Legend',        'the Living Legend',     'Took every job to level {}'.format(LEVEL_CAP_ACH), 'mythic', lambda c: c['jobs_cap'] >= ALL_JOBS),
]


def _job(job_id):
    return JOB_NAMES[job_id] if 0 <= (job_id or 0) < len(JOB_NAMES) else ''


def _abbr(job_id):
    return JOB_ABBR[job_id] if 0 <= (job_id or 0) < len(JOB_ABBR) else ''


def _zone_name(raw):
    return (raw or 'Unknown').replace('_', ' ')


def _event_row(row):
    """(id, charid, ts, zone_id, category, event, message, data[, charname]) -> dict"""
    try:
        data = json.loads(row[7]) if row[7] else {}
    except ValueError:
        data = {}

    event = {
        'id':       row[0],
        'charid':   row[1],
        'ts':       row[2],
        'zone_id':  row[3],
        'category': row[4],
        'event':    row[5],
        'message':  row[6],
        'data':     data,
    }
    if len(row) > 8:
        event['name'] = row[8]
    return event


def describe_now(events, now=None):
    """What a bot is doing, from its latest events (newest first).

    Returns {'text', 'since', 'stale'}: the first event that says what it's up
    to, phrased as a status. An arrival right after setting off to train there
    reads as training; anything older than STALE_AFTER_SEC is marked stale
    (the bot may be parked or the server down).
    """
    now = now or int(time.time())
    for index, e in enumerate(events):
        template = STATUS_TEMPLATES.get(e['event'])
        if template is None:
            continue

        zone = e['data'].get('zone') or 'somewhere'
        text = template.format(zone=zone, player=e['data'].get('player') or 'a player', nm=e['data'].get('nm') or 'monster',
                               to=e['data'].get('to') or 'somewhere', name=e['data'].get('name') or 'a task')

        # "In Valkurm Dunes" after "set off for Valkurm Dunes to train" = training there.
        if e['event'] == 'arrived':
            for older in events[index + 1:]:
                if older['event'].startswith('goal_'):
                    if older['event'] == 'goal_level' and older['data'].get('zone_id') == e['data'].get('zone_id'):
                        text = 'Training in {}'.format(zone)
                    break

        return {'text': text, 'since': e['ts'], 'stale': now - e['ts'] > STALE_AFTER_SEC}

    return {'text': 'No activity recorded yet', 'since': None, 'stale': True}


def _fetch_events(cur, charid=None, limit=50, before=None, category=None, since=None):
    sql = (
        'SELECT l.id, l.charid, l.ts, l.zone_id, l.category, l.event, l.message, l.data, c.charname'
        ' FROM world_bot_log l LEFT JOIN chars c ON c.charid = l.charid WHERE 1=1'
    )
    params = []
    if charid is not None:
        # (its own rows by charid_ts: ORDER BY id alone had the planner walk
        # the whole log backwards - a second a profile)
        sql = sql.replace('FROM world_bot_log l LEFT JOIN', 'FROM world_bot_log l FORCE INDEX (charid_ts) LEFT JOIN')
        sql += ' AND l.charid = ?'
        params.append(charid)
    if before:
        sql += ' AND l.id < ?'
        params.append(before)
    if since:
        sql += ' AND l.id > ?'
        params.append(since)
    if category:
        sql += ' AND l.category = ?'
        params.append(category)

    limit = max(1, min(int(limit), 200))
    sql += ' ORDER BY l.id DESC LIMIT ?'
    params.append(limit)

    cur.execute(sql, tuple(params))
    rows = [_event_row(r) for r in cur.fetchall()]

    # Paging back past the live log: on into the archive (bot_log_store).
    if len(rows) < limit and not since and (charid is not None or before):
        store.ensure(cur)
        bounds = [r['id'] for r in rows] + ([before] if before else [])
        upto = min(bounds) if bounds else None
        # (the archive's own index: charid_id, not the live log's charid_ts)
        asql = sql.replace('FORCE INDEX (charid_ts)', 'FORCE INDEX (charid_id)')
        asql = asql.replace('FROM world_bot_log l', 'FROM world_bot_log_archive l')
        asql = asql.replace(' ORDER BY', (' AND l.id < ?' if upto else '') + ' ORDER BY')
        aparams = params[:-1] + ([upto] if upto else []) + [limit - len(rows)]
        cur.execute(asql, tuple(aparams))
        rows += [_event_row(r) for r in cur.fetchall()]
    return rows


def _bot_profiles(cur, charid=None):
    sql = (
        'SELECT c.charid, c.charname, c.nation, cs.mjob, cs.sjob, ' + TRUE_LEVEL + ', cs.slvl, z.name, w.active, w.career_job,'
        ' (s.charid IS NOT NULL) AS online, cl.race, cl.face, cs.mlvl'
        ' FROM world_bots w'
        ' INNER JOIN chars c ON c.charid = w.charid'
        ' LEFT JOIN char_stats cs ON cs.charid = w.charid' + TRUE_LEVEL_JOIN +
        ' LEFT JOIN char_look cl ON cl.charid = w.charid'
        ' LEFT JOIN zone_settings z ON z.zoneid = c.pos_zone'
        ' LEFT JOIN accounts_sessions s ON s.charid = w.charid'
    )
    params = ()
    if charid is not None:
        sql += ' WHERE w.charid = ?'
        params = (charid,)

    sql += ' ORDER BY c.charname'
    cur.execute(sql, params)

    profiles = []
    for r in cur.fetchall():
        profiles.append({
            'charid':     r[0],
            'name':       r[1],
            'nation':     ["San d'Oria", 'Bastok', 'Windurst'][r[2]] if r[2] in (0, 1, 2) else '',
            'main_job':   _job(r[3]),
            'main_abbr':  _abbr(r[3]),
            'sub_job':    _job(r[4]),
            'sub_abbr':   _abbr(r[4]),
            'main_level': r[5] or 0,
            # Level synced down (a bot party syncs to its leader): the level it fights at now.
            'synced_level': r[13] if r[13] and r[5] and r[13] < r[5] else None,
            'sub_level':  r[6] or 0,
            'zone':       _zone_name(r[7]),
            'active':     bool(r[8]),
            'career':     _job(r[9]),
            'online':     bool(r[10]),
            'race':       r[11],
            'race_name':  RACE_NAMES.get(r[11], ''),
            'face':       r[12],
        })

    return profiles


LATEST_WINDOW_SEC = 6 * 3600  # the list's status lines come from this much of the log...
LATEST_CACHE_SEC  = 30        # ...worked out at most this often, by one request at a time
_latest_cache = {'at': 0.0, 'data': None}
_latest_lock  = threading.Lock()


def _latest_events_by_bot(cur, per_bot=12):
    """Each bot's latest few events (from the last LATEST_WINDOW_SEC - a bot
    with nothing since is offline), for status lines in the list view.

    Ranking the whole log (5 million rows) took minutes a time, and every
    refresh of the list started another: they piled up and slowed the database
    for everyone, the map server included (2026-11-19). Now a window on the
    ts index, cached, one at a time."""
    now = time.time()
    if _latest_cache['data'] is not None and now - _latest_cache['at'] < LATEST_CACHE_SEC:
        return _latest_cache['data']
    if not _latest_lock.acquire(blocking=_latest_cache['data'] is None):
        return _latest_cache['data']  # (someone's working it out: the last one will do)
    try:
        if _latest_cache['data'] is not None and time.time() - _latest_cache['at'] < LATEST_CACHE_SEC:
            return _latest_cache['data']
        # Which rows: ranked on (id, charid) alone - then those rows, by id.
        # (Ranking whole rows, their data text and all, took 37 seconds.)
        cur.execute(
            'SELECT id FROM ('
            '  SELECT l.id, ROW_NUMBER() OVER (PARTITION BY l.charid ORDER BY l.id DESC) AS rn FROM world_bot_log l'
            '  WHERE l.ts > ?'
            ') t WHERE rn <= ?',
            (int(now) - LATEST_WINDOW_SEC, per_bot),
        )
        ids = [r[0] for r in cur.fetchall()]
        result = {}
        for i in range(0, len(ids), 2000):
            chunk = ids[i:i + 2000]
            cur.execute('SELECT id, charid, ts, zone_id, category, event, message, data FROM world_bot_log WHERE id IN (%s) '
                        'ORDER BY charid, id DESC' % ','.join('?' * len(chunk)), chunk)
            for r in cur.fetchall():
                result.setdefault(r[1], []).append(_event_row(r))
        for rows in result.values():
            rows.sort(key=lambda e: -e['id'])
        _latest_cache['data'], _latest_cache['at'] = result, time.time()
        return result
    finally:
        _latest_lock.release()


def _job_levels(cur, charid):
    cur.execute('SELECT {} FROM char_jobs WHERE charid = ?'.format(', '.join('`{}`'.format(c) for c in JOB_COLUMNS)), (charid,))
    row = cur.fetchone()
    if not row:
        return []
    return [{'job': JOB_NAMES[i + 1], 'abbr': JOB_ABBR[i + 1], 'level': lvl} for i, lvl in enumerate(row) if lvl]


def _stats(cur, charid):
    """Lifetime totals, from the log's tallies (bot_log_store)."""
    t = store.tallies(cur, charid).get(charid, {})
    return {
        'level_ups':       store.n(t, 'ev:level_up'),
        'deaths':          store.n(t, 'ev:died'),
        'items_obtained':  store.n(t, 'ev:obtained'),
        'spells_learned':  store.n(t, 'ev:learned_spell'),
        'monsters_defeated': store.s(t, 'sum:hunt_summary:kills'),
        'exp_earned':      store.s(t, 'sum:hunt_summary:exp'),
        'gil_from_sales':  store.s(t, 'sum:sold:gil'),
        'parties':         store.n(t, 'ev:joined') + store.n(t, 'ev:formed'),
        'first_seen':      store.first_ts(t),
    }


_COUNT_KEYS = ['deaths', 'kills', 'nm_defeated', 'gold_caskets', 'zones', 'hired', 'players', 'parties', 'raised',
               'ah_sold', 'ah_gil', 'warps', 'hq_synths', 'first_ts'] + ['nm_' + k for k in NAMED_NMS]


def _blank_counts():
    c = {k: 0 for k in _COUNT_KEYS}
    c.update(max_level=0, jobs_30=0, jobs_50=0, jobs_cap=0, quests=0, nation_rank=1, zilart_done=0, cop_done=0,
             craft_max=0, days_active=0)
    return c


def _achievement_counts(cur, charid=None):
    """{charid: counts} for the achievement tests: totals from the log, job
    levels, and quests/missions/rank/crafts from the character tables."""
    where  = ' WHERE charid = ?' if charid is not None else ''
    params = (charid,) if charid is not None else ()
    now    = int(time.time())

    # Totals from the log's tallies (bot_log_store) - the whole history,
    # archived rows included.
    nm_keys = {key: {n.lower() for n in names} for key, names in NAMED_NMS.items()}
    counts = {}
    for c_id, t in store.tallies(cur, charid).items():
        c = _blank_counts()
        nms = {name.lower(): row['n'] for name, row in store.seen(t, 'nm')}
        c.update(
            deaths=store.n(t, 'ev:died'),
            kills=store.s(t, 'sum:hunt_summary:kills'),
            nm_defeated=store.n(t, 'ev:nm_defeated'),
            gold_caskets=store.n(t, 'cnt:gold_casket'),
            zones=len(store.seen(t, 'zone')),
            hired=store.n(t, 'ev:hired'),
            players=len(store.seen(t, 'hired')),
            parties=store.n(t, 'ev:joined') + store.n(t, 'ev:formed'),
            raised=store.n(t, 'ev:raised'),
            ah_sold=store.n(t, 'ev:ah_sold'),
            ah_gil=store.s(t, 'sum:ah_sold:price'),
            warps=store.n(t, 'ev:warp'),
            hq_synths=store.n(t, 'cnt:synth_hq'),
            first_ts=store.first_ts(t) or 0,
        )
        for key, names in nm_keys.items():
            c['nm_' + key] = sum(v for name, v in nms.items() if name in names)
        c['days_active'] = (now - c['first_ts']) // 86400 if c['first_ts'] else 0
        counts[c_id] = c

    # Job levels.
    cur.execute(
        'SELECT j.charid, {} FROM char_jobs j INNER JOIN world_bots w ON w.charid = j.charid'.format(
            ', '.join('j.`{}`'.format(col) for col in JOB_COLUMNS)) + (' WHERE j.charid = ?' if charid is not None else ''),
        params,
    )
    for r in cur.fetchall():
        levels = [lvl or 0 for lvl in r[1:]]
        c = counts.setdefault(r[0], _blank_counts())
        c['max_level'] = max(levels) if levels else 0
        c['jobs_30']   = sum(1 for lvl in levels if lvl >= 30)
        c['jobs_50']   = sum(1 for lvl in levels if lvl >= 50)
        c['jobs_cap']  = sum(1 for lvl in levels if lvl >= LEVEL_CAP_ACH)

    # Quests completed, nation rank and storylines (chars blobs - progress.py layout).
    cur.execute(
        'SELECT c.charid, c.nation, c.quests, c.missions, p.rank_sandoria, p.rank_bastok, p.rank_windurst '
        'FROM chars c INNER JOIN world_bots w ON w.charid = c.charid LEFT JOIN char_profile p ON p.charid = c.charid'
        + (' WHERE c.charid = ?' if charid is not None else ''),
        params,
    )
    for r in cur.fetchall():
        c = counts.setdefault(r[0], _blank_counts())
        quests = bytes(r[2] or b'')
        c['quests'] = sum(bin(b).count('1') for area in range(11) for b in quests[area * 64 + 32:area * 64 + 64])
        missions = bytes(r[3] or b'')
        done = lambda log: sum(1 for b in missions[log * 70 + 6:log * 70 + 70] if b)
        c['zilart_done'], c['cop_done'] = done(3), done(6)
        nation = int(r[1] or 0)
        c['nation_rank'] = int((r[4:7][nation] if nation < 3 else 1) or 1)

    # Best craft.
    cur.execute(
        'SELECT s.charid, MAX(s.value) FROM char_skills s INNER JOIN world_bots w ON w.charid = s.charid '
        'WHERE s.skillid BETWEEN 49 AND 56' + (' AND s.charid = ?' if charid is not None else '') + ' GROUP BY s.charid',
        params,
    )
    for r in cur.fetchall():
        counts.setdefault(r[0], _blank_counts())['craft_max'] = int(r[1] or 0) // 10

    return counts


def achievements_for(counts):
    """(title, [achievement]) for one bot's counts. The title is its rarest
    achievement's (the later one on a tie), or None until it has earned
    something; each achievement carries its rarity, and the title's is
    title_rarity(achievements)."""
    result, best = [], None
    for a in ACHIEVEMENTS:
        earned = bool(counts) and a['test'](counts)
        entry  = {k: a[k] for k in ('key', 'name', 'title', 'description', 'rarity', 'aim')}
        entry['earned'] = earned
        result.append(entry)
        if earned and (best is None or RARITIES.index(a['rarity']) >= RARITIES.index(best['rarity'])):
            best = entry
    return (best['title'] if best else None), result


# Achievement points and scores: achievements.py (the full catalogue).
def achievement_scores(cur):
    """{'points', 'share', 'scores': {charid: score}} - the full catalogue's
    (achievements.py), scored by rarity."""
    import achievements
    return achievements.scores(cur)


def title_rarity(achievements):
    """The rarity of the title achievements_for chose (None without one)."""
    best = None
    for a in achievements:
        if a['earned'] and (best is None or RARITIES.index(a['rarity']) >= RARITIES.index(best)):
            best = a['rarity']
    return best


# Leaderboards: (key, label, unit). 'level' (all time) and 'levels_gained'
# (a week) are the headline board; the rest count log events in the period.
LEADERBOARDS_ALL = [
    ('level',        'Highest level',                'level'),
    ('total_level',  'Total levels (all jobs)',      'levels'),
    ('achievements', 'Achievement points',           'points'),
    ('kills',        'Monsters defeated',            'monsters'),
    ('exp',          'EXP earned',                   'EXP'),
    ('nm_defeated',  'Notorious monsters defeated',  'NMs'),
    ('zones',        'Areas explored',               'areas'),
    ('gold_caskets', 'Gold caskets opened',          'caskets'),
    ('ah_gil',       'Most gil made on the AH',      'gil'),
    ('gil',          'Richest (gil on hand)',        'gil'),
    ('parties',      'Parties joined',               'parties'),
    ('deaths',       'Most defeats',                 'defeats'),
]
# Crafting (a section of their own on the page): skill from char_skills, synths from the log.
CRAFT_SKILLS = [(49, 'Woodworking'), (50, 'Smithing'), (51, 'Goldsmithing'), (52, 'Clothcraft'),
                (53, 'Leathercraft'), (54, 'Bonecraft'), (55, 'Alchemy'), (56, 'Cooking')]
CRAFT_BOARDS_ALL = [
    ('craft_best',   'Top crafter (highest craft)',  'level'),
    ('craft_total',  'Crafting levels (all crafts)', 'levels'),
    ('synths',       'Synths made',                  'synths'),
    ('hq_synths',    'High-quality synths',          'HQs'),
] + [('craft_{}'.format(sid), name, 'level') for sid, name in CRAFT_SKILLS]
CRAFT_BOARDS_WEEK = [
    ('synths',       'Synths made',                  'synths'),
    ('hq_synths',    'High-quality synths',          'HQs'),
]
LEADERBOARDS_WEEK = [
    ('levels_gained', 'Levels gained',               'levels'),
    ('kills',         'Monsters defeated',           'monsters'),
    ('exp',           'EXP earned',                  'EXP'),
    ('nm_defeated',   'Notorious monsters defeated', 'NMs'),
    ('zones',         'Areas explored',              'areas'),
    ('gold_caskets',  'Gold caskets opened',         'caskets'),
    ('ah_gil',        'Most gil made on the AH',     'gil'),
    ('parties',       'Parties joined',              'parties'),
    ('deaths',        'Most defeats',                'defeats'),
]
WEEK_SEC = 7 * 24 * 60 * 60


def _period_totals(cur, since):
    """{charid: totals} from the log, for rows at or after `since` (0 = all:
    from the tallies, so archived rows count; a week is all in the live log)."""
    if not since:
        totals = {}
        for c_id, t in store.tallies(cur).items():
            totals[c_id] = {
                'levels_gained': store.n(t, 'ev:level_up'),
                'kills':         store.s(t, 'sum:hunt_summary:kills'),
                'exp':           store.s(t, 'sum:hunt_summary:exp'),
                'nm_defeated':   store.n(t, 'ev:nm_defeated'),
                'zones':         len(store.seen(t, 'zone')),
                'gold_caskets':  store.n(t, 'cnt:gold_casket'),
                'parties':       store.n(t, 'ev:joined') + store.n(t, 'ev:formed'),
                'deaths':        store.n(t, 'ev:died'),
                'synths':        store.s(t, 'sum:craft_done:synths'),
                'hq_synths':     store.n(t, 'cnt:synth_hq'),
            }
        _ah_gil_since(cur, since, totals)
        return totals

    cur.execute(
        'SELECT charid,'
        "  SUM(event = 'level_up'),"
        "  COALESCE(SUM(CASE WHEN event = 'hunt_summary' THEN JSON_VALUE(data, '$.kills') END), 0),"
        "  COALESCE(SUM(CASE WHEN event = 'hunt_summary' THEN JSON_VALUE(data, '$.exp') END), 0),"
        "  SUM(event = 'nm_defeated'),"
        "  COUNT(DISTINCT CASE WHEN event = 'arrived' THEN JSON_VALUE(data, '$.zone_id') END),"
        "  SUM(event = 'casket' AND JSON_VALUE(data, '$.chest') = 4),"
        "  SUM(event = 'joined' OR event = 'formed'),"
        "  SUM(event = 'died'),"
        "  COALESCE(SUM(CASE WHEN event = 'craft_done' THEN JSON_VALUE(data, '$.synths') END), 0),"
        "  SUM(event = 'synth' AND JSON_VALUE(data, '$.hq') > 0)"
        ' FROM world_bot_log WHERE ts >= ? GROUP BY charid',
        (since,),
    )
    totals = {}
    for r in cur.fetchall():
        totals[r[0]] = {
            'levels_gained': int(r[1] or 0),
            'kills':         int(r[2] or 0),
            'exp':           int(r[3] or 0),
            'nm_defeated':   int(r[4] or 0),
            'zones':         int(r[5] or 0),
            'gold_caskets':  int(r[6] or 0),
            'parties':       int(r[7] or 0),
            'deaths':        int(r[8] or 0),
            'synths':        int(r[9] or 0),
            'hq_synths':     int(r[10] or 0),
        }

    _ah_gil_since(cur, since, totals)
    return totals


def _ah_gil_since(cur, since, totals):
    # Gil made selling on the Auction House: the sale prices of everything
    # sold (auction_house keeps sold listings, with the sale date).
    cur.execute(
        'SELECT a.seller, SUM(a.sale) FROM auction_house a INNER JOIN world_bots w ON w.charid = a.seller '
        'WHERE a.sale > 0 AND a.sell_date >= ? GROUP BY a.seller',
        (since,),
    )
    for seller, gil in cur.fetchall():
        totals.setdefault(seller, {})['ah_gil'] = int(gil or 0)


def _bot_gil(cur):
    """{charid: gil carried} - gil is item 65535 in the inventory."""
    cur.execute(
        'SELECT i.charid, i.quantity FROM char_inventory i INNER JOIN world_bots w ON w.charid = i.charid '
        'WHERE i.itemId = 65535 AND i.location = 0')
    return {r[0]: int(r[1] or 0) for r in cur.fetchall()}


def _best_jobs(cur):
    """({charid: (level, exp, job_id)}, {charid: (total_level, jobs_levelled)}):
    each bot's highest job of all it has levelled - by level, then by EXP into
    that level on a tie - and the sum of its levels across every job it has
    taken past 0."""
    cur.execute(
        'SELECT j.charid, {levels}, {exps} FROM char_jobs j INNER JOIN world_bots w ON w.charid = j.charid '
        'LEFT JOIN char_exp e ON e.charid = j.charid'.format(
            levels=', '.join('j.' + c for c in JOB_COLUMNS), exps=', '.join('COALESCE(e.{}, 0)'.format(c) for c in JOB_COLUMNS)))
    best, totals = {}, {}
    count = len(JOB_COLUMNS)
    for r in cur.fetchall():
        jobs = [(int(r[1 + i] or 0), int(r[1 + count + i] or 0), i + 1) for i in range(count)]
        best[r[0]] = max(jobs)
        levelled = [level for level, _, _ in jobs if level > 0]
        totals[r[0]] = (sum(levelled), len(levelled))
    return best, totals


def leaderboards(cur, period='all', limit=10, now=None):
    """{'period', 'boards': [{key, label, unit, entries: [{rank, charid, name, title, main_abbr,
    main_level, value}]}]}. Bots with nothing to show (value 0) are left off a board; ties share
    a rank, broken by name for order."""
    week    = period == 'week'
    since   = (now or int(time.time())) - WEEK_SEC if week else 0
    limit   = max(1, min(int(limit), 50))
    import testers
    skip    = testers.tester_ids(cur)  # (never on a leaderboard)
    bots    = {p['charid']: p for p in _bot_profiles(cur) if p['charid'] not in skip}
    totals  = _period_totals(cur, since)
    counts  = _achievement_counts(cur)
    best, job_totals = _best_jobs(cur) if not week else ({}, {})
    gil     = _bot_gil(cur) if not week else {}

    # Craft skills (x10, as stored), by bot and craft.
    crafts = {}
    if not week:
        cur.execute('SELECT s.charid, s.skillid, s.value FROM char_skills s INNER JOIN world_bots w ON w.charid = s.charid '
                    'WHERE s.skillid BETWEEN 49 AND 56 AND s.value > 0')
        for cid, sid, value in cur.fetchall():
            crafts.setdefault(cid, {})[int(sid)] = int(value or 0)
    craft_names = dict(CRAFT_SKILLS)

    ach_scores = achievement_scores(cur)

    # Sort key (higher is better; ties share a rank) and the value shown.
    def score_of(key, charid):
        if key == 'level':
            level, exp, _ = best.get(charid, (bots[charid]['main_level'] or 0, 0, 0))
            return (level, exp), level
        if key == 'total_level':
            # Ties go to the bot with the higher single job.
            total, _ = job_totals.get(charid, (0, 0))
            return (total, best.get(charid, (0, 0, 0))[0]), total
        if key == 'achievements':
            # Points from the full catalogue (achievements.py), by rarity; ties
            # go to whoever has earned more of them.
            value = ach_scores['scores'].get(charid, 0)
            return (value, ach_scores['earned'].get(charid, 0)), value
        if key == 'gil':
            value = gil.get(charid, 0)
            return (value,), value
        if key.startswith('craft_'):
            mine = crafts.get(charid, {})
            if key == 'craft_best':
                best_value = max(mine.values(), default=0)
                return (best_value, sum(mine.values())), best_value / 10.0
            if key == 'craft_total':
                total = sum(mine.values())
                return (total, max(mine.values(), default=0)), total / 10.0
            value = mine.get(int(key[6:]), 0)
            return (value,), value / 10.0
        value = totals.get(charid, {}).get(key, 0)
        return (value,), value

    boards = []
    groups = [('general', b) for b in (LEADERBOARDS_WEEK if week else LEADERBOARDS_ALL)] +              [('crafting', b) for b in (CRAFT_BOARDS_WEEK if week else CRAFT_BOARDS_ALL)]
    for group, (key, label, unit) in groups:
        scored = [score_of(key, charid) + (bot['name'], charid) for charid, bot in bots.items()]
        scored = sorted((row for row in scored if row[1] > 0), key=lambda row: tuple(-v for v in row[0]) + (row[2],))[:limit]

        entries, rank, previous = [], 0, None
        for index, (sort_key, value, name, charid) in enumerate(scored):
            if sort_key != previous:
                rank, previous = index + 1, sort_key
            bot = bots[charid]
            title, earned_list = achievements_for(counts.get(charid))
            rarity = title_rarity(earned_list)

            # The Highest level board shows the job that put the bot there.
            abbr, level = bot['main_abbr'], bot['main_level']
            if key == 'level' and charid in best:
                level, abbr = best[charid][0], _abbr(best[charid][2])

            entries.append({
                'rank':       rank,
                'charid':     charid,
                'name':       name,
                'title':      title,
                'title_rarity': rarity,
                'main_abbr':  abbr,
                'main_level': level,
                'race':       bot['race'],
                'face':       bot['face'],
                'value':      value,
            })
            if key == 'level' and charid in best:
                entries[-1]['exp'] = best[charid][1]
            if key == 'total_level' and charid in job_totals:
                entries[-1]['jobs'] = job_totals[charid][1]
            if key == 'craft_best':
                mine = crafts.get(charid, {})
                top = max(mine, key=lambda sid: mine[sid]) if mine else None
                entries[-1]['detail'] = craft_names.get(top, '')

        boards.append({'key': key, 'label': label, 'unit': unit, 'group': group, 'entries': entries})

    return {'period': 'week' if week else 'all', 'boards': boards}


# ── Storyline ────────────────────────────────────────────────────────────────
#
# A short, plain-English story for a bot's profile, written from its own log:
# what it's doing now, what it has done, and what it's working towards. Built
# from templates (no guessing): every sentence comes from a fact in the log,
# the character tables or its achievements, and a sentence is left out when
# the fact isn't there.

LEVEL_CAP          = 75   # settings/default/main.lua MAX_LEVEL
ADVANCED_JOB_LEVEL = 30   # a base job at this level unlocks the advanced jobs
BASE_JOBS          = {'Warrior', 'Monk', 'White Mage', 'Black Mage', 'Red Mage', 'Thief'}


def _story_facts(cur, charid):
    """Everything the storyline needs from the log - its tallies (bot_log_store)."""
    facts = {'created': None, 'nms': [], 'players': [], 'unlocked': [], 'last_foe': None, 'nm_target': None}
    t = store.tallies(cur, charid).get(charid, {})

    created = t.get('last:created')
    if created:
        facts['created'] = {'ts': created['last_ts'], 'data': _json(created['v'])}

    def latest(kind, k):
        return [v for v, _ in sorted(store.seen(t, kind), key=lambda e: -e[1]['last_id'])[:k]]

    facts['nms']      = latest('nm', 5)
    facts['players']  = latest('hired', 3)
    facts['unlocked'] = [_job(int(v)) for v, _ in sorted(store.seen(t, 'unlocked'), key=lambda e: e[1]['first_id'])
                         if str(v).lstrip('-').isdigit()]

    died = t.get('last:died')
    facts['last_foe'] = died['v'] if died and died['v'] else None

    # The NM it last set out after, if it hasn't beaten it since.
    nm = _json(t['last:nm']['v']) if t.get('last:nm') else {}
    if nm.get('event') == 'nm_camp' and nm.get('nm'):
        facts['nm_target'] = {'nm': nm['nm'], 'item': nm.get('item')}

    facts.update(ah_sold=store.n(t, 'ev:ah_sold'), ah_gil=store.s(t, 'sum:ah_sold:price'), ah_bought=store.n(t, 'ev:ah_bought'),
                 gold_caskets=store.n(t, 'cnt:gold_casket'), zones=len(store.seen(t, 'zone')))
    return facts


def _json(raw):
    try:
        return json.loads(raw) if raw else {}
    except (TypeError, ValueError):
        return {}


def _ago_words(ts, now=None):
    seconds = max(0, (now or int(time.time())) - (ts or 0))
    days = seconds // 86400
    if days >= 2:
        return '{} days ago'.format(days)
    if days == 1:
        return 'yesterday'
    hours = seconds // 3600
    return '{} hour{} ago'.format(hours, '' if hours == 1 else 's') if hours else 'just now'


def _list_words(items):
    items = [i for i in items if i]
    if len(items) <= 1:
        return ''.join(items)
    return '{} and {}'.format(', '.join(items[:-1]), items[-1])


def _plural(n, word, plural=None):
    return '{:,} {}'.format(n, word if n == 1 else (plural or word + 's'))


def build_story(bot, facts, achievements, now=None, progress=None):
    """{'now': [sentences], 'so_far': [sentences], 'long_term': [sentences]}."""
    name   = bot['name']
    stats  = bot.get('stats') or {}
    status = bot.get('status') or {}
    jobs   = sorted((j for j in bot.get('jobs') or [] if j['level'] > 1 or j['job'] == bot['main_job']),
                    key=lambda j: -j['level'])
    main, level, career = bot['main_job'], bot['main_level'], bot.get('career') or ''

    # ── Right now ────────────────────────────────────────────────────────────
    current = []
    text    = status.get('text') or ''
    if not bot.get('online') or text == 'Logged off':
        current.append('{} is resting for now and will be back in the world later.'.format(name))
    elif text and not status.get('stale'):
        # Status lines are phrased to follow "<name> is" ("Training in X",
        # "Heading to X to train"), bar a couple that are their own verb.
        lowered = text[0].lower() + text[1:]
        joiner  = ' ' if text.startswith(('Just defeated', 'Just logged on')) else ' is '
        current.append('{}{}{}.'.format(name, joiner, lowered))

    if career and career != main and main:
        current.append('They are levelling {} (level {}) on the way to becoming a {}.'.format(main, level, career))
    elif main:
        current.append('They are levelling {}, now at level {}.'.format(main, level))

    if facts.get('nm_target'):
        target = facts['nm_target']
        current.append('They have their eye on the notorious {}{}.'.format(
            target['nm'], ' and its {}'.format(target['item']) if target.get('item') else ''))

    # ── So far ───────────────────────────────────────────────────────────────
    so_far  = []
    created = facts.get('created')
    if created:
        data = created['data']
        so_far.append('{} began their adventure {} in {} as a {}{}.'.format(
            name, _ago_words(created['ts'], now), data.get('zone') or 'Vana\'diel', _job(data.get('job')) or 'new adventurer',
            ' of {}'.format(bot['nation']) if bot.get('nation') else ''))

    levelled = [j for j in jobs if j['level'] > 1]
    if levelled:
        levels = ['{} {}'.format(j['job'], j['level']) for j in levelled[:3]]
        so_far.append('{} they have reached {}.'.format('Since then' if created else 'So far', _list_words(levels)))

    kills, exp = stats.get('monsters_defeated') or 0, stats.get('exp_earned') or 0
    if kills or exp:
        where = ' across {}'.format(_plural(facts['zones'], 'area')) if facts.get('zones') else ''
        so_far.append('They have defeated {} and earned {:,} EXP{}.'.format(_plural(kills, 'monster'), exp, where))

    moments = []
    if facts.get('nms'):
        moments.append('defeated the notorious {}'.format(_list_words(facts['nms'][:3])))
    if facts.get('unlocked'):
        moments.append('unlocked {}'.format(_list_words(facts['unlocked'])))
    if facts.get('gold_caskets'):
        moments.append('opened {}'.format(_plural(facts['gold_caskets'], 'gold casket')))
    if facts.get('players'):
        moments.append('adventured alongside {}'.format(_list_words(facts['players'])))
    elif stats.get('parties'):
        moments.append('joined {}'.format(_plural(stats['parties'], 'party', 'parties')))
    if moments:
        so_far.append('Along the way they {}.'.format(_list_words(moments)))

    deaths = stats.get('deaths') or 0
    if deaths:
        so_far.append('They have been defeated {}{}.'.format(
            'once' if deaths == 1 else '{:,} times'.format(deaths),
            ', most recently by {}'.format(facts['last_foe']) if facts.get('last_foe') else ''))
    elif kills:
        so_far.append('They have never been defeated.')

    # Quests, missions and crafts (once bots take them on).
    progress = progress or {}
    deeds = []
    if progress.get('quests_completed'):
        deeds.append('completed {}'.format(_plural(progress['quests_completed'], 'quest')))
    if (progress.get('nation_rank') or 1) > 1:
        deeds.append('reached rank {} in {}'.format(progress['nation_rank'], bot.get('nation') or 'their nation'))
    for line in progress.get('missions', []):
        if line['completed'] and line['storyline'] not in ("San d'Oria Missions", 'Bastok Missions', 'Windurst Missions'):
            deeds.append('worked through {} of {}'.format(_plural(line['completed'], 'mission'), line['storyline']))
    best_craft = max((c for c in progress.get('crafts', []) if c['level'] > 0), key=lambda c: c['level'], default=None)
    if best_craft:
        deeds.append('taken up {} ({}, level {})'.format(best_craft['craft'], best_craft['rank'], best_craft['level']))
    if deeds:
        so_far.append('They have {}.'.format(_list_words(deeds)))

    if facts.get('ah_sold') or facts.get('ah_bought'):
        trade = []
        if facts['ah_sold']:
            trade.append('sold {} for {:,} gil'.format(_plural(facts['ah_sold'], 'item'), facts['ah_gil']))
        if facts['ah_bought']:
            trade.append('bought {}'.format(_plural(facts['ah_bought'], 'upgrade')))
        so_far.append('At the auction house they have {}.'.format(_list_words(trade)))

    # ── Long term ────────────────────────────────────────────────────────────
    long_term = []
    career_level = next((j['level'] for j in jobs if j['job'] == career), 0)
    if career and career_level == 0 and career not in BASE_JOBS:
        long_term.append('Their dream is to become a {}. First they need a job at level {} to unlock it.'.format(career, ADVANCED_JOB_LEVEL))
    elif career and career_level < LEVEL_CAP:
        long_term.append('Their goal is to take {} all the way to level {}.'.format(career, LEVEL_CAP))
    elif career:
        long_term.append('They have mastered {} at level {} and are looking for new challenges.'.format(career, LEVEL_CAP))

    # The next couple of achievements worth aiming for (not "be raised").
    # Easiest first: the lowest rarity it hasn't earned (and that's worth aiming for).
    upcoming = sorted((a for a in achievements or [] if not a['earned'] and a.get('aim', True)),
                      key=lambda a: RARITIES.index(a['rarity']) if a.get('rarity') in RARITIES else 0)[:2]
    if upcoming:
        long_term.append('Next achievements to aim for: {}.'.format(_list_words([a['name'] for a in upcoming])))

    if not so_far:
        so_far.append("{}'s story is just beginning.".format(name))

    return {'now': current, 'so_far': so_far, 'long_term': long_term}


def _with_connection(fn):
    conn = get_connection()
    cur  = conn.cursor()
    try:
        return fn(cur)
    finally:
        cur.close()
        conn.close()


def _all_bots(cur):
    import testers
    skip     = testers.tester_ids(cur)  # (testers: no titles)
    profiles = _bot_profiles(cur)
    latest   = _latest_events_by_bot(cur)
    counts   = _achievement_counts(cur)
    for p in profiles:
        events      = latest.get(p['charid'], [])
        p['status'] = describe_now(events)
        p['latest'] = events[0]['message'] if events else None
        p['title'], achievements = achievements_for(None if p['charid'] in skip else counts.get(p['charid']))
        p['title_rarity'] = title_rarity(achievements)
        p['tester'] = p['charid'] in skip
    return profiles


# ── Personality, allies and rivals (scripts/globals/worldbots_relations.lua) ──
#
# Kept as char vars on each bot: WB_P_* its five traits (0..100), WB_R_<other>
# how it feels about another bot (x10, -1000..1000), WB_RN_<other> parties
# they've shared. Feelings can be one-sided; "mutual" is the average of both.

TRAITS = [
    # key, char var, low end, high end
    ('sociable',    'WB_P_SOC', 'Loner',            'Sociable'),
    ('competitive', 'WB_P_CMP', 'Easygoing',        'Competitive'),
    ('loyal',       'WB_P_LOY', 'Fickle',           'Loyal'),
    ('reckless',    'WB_P_RCK', 'Careful',          'Reckless'),
    ('greedy',      'WB_P_GRD', 'Generous',         'Greedy'),
]

# The label for a bot's strongest trait, at the high and the low end.
_PERSONALITY_LABELS = {
    'sociable':    ('Social Butterfly',    'Lone Wolf'),
    'competitive': ('Glory Hound',         'Easygoing Soul'),
    'loyal':       ('Steadfast Friend',    'Fair-Weather Friend'),
    'reckless':    ('Daredevil',           'Careful Planner'),
    'greedy':      ('Gil Hoarder',         'Generous Heart'),
}

_TRAIT_PHRASES = {
    'sociable':    ('loves company and is always looking for a party', 'would rather go it alone'),
    'competitive': ('hates being outdone', "doesn't mind who's ahead"),
    'loyal':       ('sticks by friends through a bad day', 'forgets friends after one bad day'),
    'reckless':    ("pulls before everyone's ready", 'waits until everyone is topped up'),
    'greedy':      ('keeps a close eye on their gil', 'is generous with their time'),
}

RELATIONS_SHOWN = 3
AFFINITY_SCALE = 10  # stored as affinity x10


def describe_personality(traits):
    """{'sociable': 0..100, ...} -> label, blurb and the traits for display."""
    if not traits:
        return None

    ranked = sorted(TRAITS, key=lambda t: abs(traits.get(t[0], 50) - 50), reverse=True)
    top = ranked[0][0]
    high = traits.get(top, 50) >= 50
    label = _PERSONALITY_LABELS[top][0 if high else 1]

    phrases = []
    for key, _, _, _ in ranked[:2]:
        if abs(traits.get(key, 50) - 50) >= 15:
            phrases.append(_TRAIT_PHRASES[key][0 if traits.get(key, 50) >= 50 else 1])

    return {
        'label':  label,
        'blurb':  ('Someone who ' + ' and '.join(phrases) + '.') if phrases else 'Hard to pin down - a bit of everything.',
        'traits': [{'key': key, 'value': traits.get(key, 50), 'low': low, 'high': hi} for key, _, low, hi in TRAITS],
    }


def _relations(cur, charid):
    """The bot's personality and its closest friends and worst rivals."""
    cur.execute("SELECT varname, value FROM char_vars WHERE charid = ? AND varname LIKE 'WB%'", (charid,))
    traits, mine, parties = {}, {}, {}
    trait_vars = {var: key for key, var, _, _ in TRAITS}
    personality_set = False
    for name, value in cur.fetchall():
        if name in trait_vars:
            traits[trait_vars[name]] = value
        elif name == 'WB_P_SET':
            personality_set = bool(value)
        elif name.startswith('WB_RN_'):
            parties[_int(name[6:])] = value
        elif name.startswith('WB_R_'):
            mine[_int(name[5:])] = value / AFFINITY_SCALE

    # How the others feel about this bot.
    cur.execute('SELECT charid, value FROM char_vars WHERE varname = ?', ('WB_R_%d' % charid,))
    theirs = {other: value / AFFINITY_SCALE for other, value in cur.fetchall()}

    others = [o for o in set(mine) | set(theirs) if o and o != charid]
    people = []
    if others:
        marks = ', '.join('?' for _ in others)
        cur.execute(
            'SELECT c.charid, c.charname, cs.mjob, cs.mlvl, (s.charid IS NOT NULL) FROM chars c'
            ' LEFT JOIN char_stats cs ON cs.charid = c.charid'
            ' LEFT JOIN accounts_sessions s ON s.charid = c.charid'
            ' WHERE c.charid IN (' + marks + ')', tuple(others))
        for other, name, mjob, mlvl, online in cur.fetchall():
            a, b = mine.get(other, 0.0), theirs.get(other, 0.0)
            people.append({
                'charid':    other,
                'name':      name,
                'main_abbr': _abbr(mjob),
                'main_level': mlvl or 0,
                'online':    bool(online),
                'mine':      round(a, 1),   # how this bot feels about them
                'theirs':    round(b, 1),   # how they feel about this bot
                'mutual':    round((a + b) / 2, 1),
                'parties':   parties.get(other, 0),
            })

    friends = sorted((p for p in people if p['mutual'] > 0), key=lambda p: -p['mutual'])[:RELATIONS_SHOWN]
    rivals  = sorted((p for p in people if p['mutual'] < 0), key=lambda p: p['mutual'])[:RELATIONS_SHOWN]
    import linkshells  # (imports this module)
    return {
        'personality': describe_personality(traits) if personality_set else None,
        'friends':     friends,
        'rivals':      rivals,
        'linkshell':   linkshells.linkshell_of(cur, charid),
        'endgame_linkshell': linkshells.linkshell_of(cur, charid, 'endgame'),
        'feuds':       _feuds(cur, charid),
    }


FEUDS_SHOWN = 5


_feud_cache = {'at': 0.0, 'by': {}}
FEUD_CACHE_SEC = 300


def _feud_rows(cur, charid):
    """Every feud event (both sides), read at most every FEUD_CACHE_SEC and
    indexed by bot - 2026-11-27: one query per profile scanned the whole
    8-million-row log (no index on event) and took 4-15 seconds."""
    now = time.time()
    if now - _feud_cache['at'] >= FEUD_CACHE_SEC:
        cur.execute("SELECT ts, charid, message, data FROM world_bot_log WHERE category = 'social' AND event = 'feud' ORDER BY ts")
        by = {}
        for ts, cid, message, raw in cur.fetchall():
            d = _json(raw)
            row = (ts, int(cid), message, d)
            by.setdefault(int(cid), []).append(row)
            other = d.get('otherId')
            if other:
                try:
                    by.setdefault(int(other), []).append(row)
                except (TypeError, ValueError):
                    pass
        _feud_cache['by'], _feud_cache['at'] = by, now
    return _feud_cache['by'].get(int(charid), [])


def _feuds(cur, charid):
    """Its feuds (worldbots_relations.lua 'feud' events, either side): per
    rival, the head-to-head - wins (NM and level races), jabs (laughing at a
    fall) - and the latest incident."""
    rows = {}
    for ts, cid, message, d in _feud_rows(cur, charid):
        other = d.get('otherId') if cid == charid else cid
        if not other:
            continue
        r = rows.setdefault(int(other), {'charid': int(other), 'mine': 0, 'theirs': 0, 'incidents': 0, 'last': '', 'ts': 0})
        r['incidents'] += 1
        scored = int(d.get('won') or 0) or d.get('kind') in ('mock', 'snub')
        if scored:
            r['mine' if cid == charid else 'theirs'] += 1
        r['last'], r['ts'] = message, ts
    top = sorted(rows.values(), key=lambda r: (-r['incidents'], -r['ts']))[:FEUDS_SHOWN]
    if top:
        marks = ','.join('?' * len(top))
        cur.execute('SELECT charid, charname FROM chars WHERE charid IN (%s)' % marks, tuple(r['charid'] for r in top))
        names = dict(cur.fetchall())
        for r in top:
            r['name'] = names.get(r['charid'], '?')
    return top


def _int(text):
    try:
        return int(text)
    except ValueError:
        return 0


def _endgame_goals(cur, charid):
    """Bot's active wishlist ([WB]Wish1..5), sponsor HNM picks (WB_S_HNMWISH_*),
    and held abjurations awaiting uncursing."""
    cur.execute(
        "SELECT varname, value FROM char_vars WHERE charid = ? AND value > 0 "
        "AND (varname LIKE '[WB]Wish%' OR varname LIKE 'WB_S_HNMWISH_%')",
        (charid,),
    )
    wish_ids, sponsor_rows = [], []
    for vn, val in cur.fetchall():
        if vn.startswith('[WB]Wish'):
            wish_ids.append(val)
        elif vn.startswith('WB_S_HNMWISH_'):
            boss = vn[len('WB_S_HNMWISH_'):].replace('_', ' ').title()
            sponsor_rows.append((val, boss))

    # Held abjurations (across inventory & wardrobes).
    cur.execute(
        "SELECT DISTINCT i.itemId, b.name FROM char_inventory i "
        "JOIN item_basic b ON b.itemid = i.itemId "
        "WHERE i.charid = ? AND b.name LIKE '%abjuration%'",
        (charid,),
    )
    abj_rows = [(iid, nm.replace('_', ' ').title()) for iid, nm in cur.fetchall()]

    if not wish_ids and not sponsor_rows and not abj_rows:
        return None

    lookup = set(wish_ids) | {iid for iid, _ in sponsor_rows}
    names = {}
    if lookup:
        cur.execute(
            'SELECT itemid, name FROM item_basic WHERE itemid IN (%s)' % ','.join('?' * len(lookup)),
            tuple(lookup),
        )
        names = {iid: nm.replace('_', ' ').title() for iid, nm in cur.fetchall()}

    wishes = [{'item_id': iid, 'name': names.get(iid, '#%d' % iid)} for iid in wish_ids]
    sponsor_picks = [{'item_id': iid, 'name': names.get(iid, '#%d' % iid), 'boss': boss} for iid, boss in sponsor_rows]
    abjurations = [{'item_id': iid, 'name': nm} for iid, nm in abj_rows]
    return {'wishes': wishes, 'sponsor_picks': sponsor_picks, 'abjurations': abjurations}


def _one_bot(cur, charid):
    profiles = _bot_profiles(cur, charid)
    if not profiles:
        return None

    bot           = profiles[0]
    events        = _fetch_events(cur, charid=charid, limit=50)
    bot['status'] = describe_now(events)
    bot['jobs']   = _job_levels(cur, charid)
    bot['level_cap'] = LEVEL_CAP  # the job bars fill to this
    bot['stats']  = _stats(cur, charid)
    bot['events'] = events
    import testers
    tester = testers.is_tester(cur, charid)
    bot['tester'] = tester
    bot['title'], bot['achievements'] = achievements_for(None if tester else _achievement_counts(cur, charid).get(charid))
    bot['title_rarity'] = title_rarity(bot['achievements'])
    # The full catalogue (achievements.py): score, rank and the rarest earned,
    # for the profile's summary - the Achievements tab has the rest.
    import achievements
    full = achievements.achievements_of(cur, charid)
    if full:
        earned = sorted((i for i in full['items'] if i['earned']), key=lambda i: -i['points'])
        bot['achievement_score'] = full['score']
        bot['achievement_summary'] = {
            'score': full['score'], 'earned': full['earned'], 'total': full['total'], 'rank': full['rank'],
            'bots': full['bots'], 'top': [{k: i[k] for k in ('name', 'desc', 'points', 'share', 'rarity')} for i in earned[:6]],
        }
    bot['progress'] = character_progress(cur, charid)
    bot['endgame_goals'] = _endgame_goals(cur, charid)
    bot['story']    = build_story(bot, _story_facts(cur, charid), bot['achievements'], progress=bot['progress'])
    bot['relations'] = _relations(cur, charid)
    import hall_of_fame  # (imports db only, but keep it lazy like linkshells)
    bot['hall'] = hall_of_fame.honours_of(cur, charid)
    import preseason
    bot['preseason'] = preseason.of(cur, charid)  # (kept for season 1: tier, title - preseason.py)
    import storylines
    bot['storyline'] = None if tester else storylines.storyline_of(cur, charid)
    return bot


# ── JSON ─────────────────────────────────────────────────────────────────────

@bots.route('/api/bots')
def api_bots():
    return jsonify({'bots': _with_connection(_all_bots)})


# ── Directory (bots.html): filtered, sorted and paged here, not in the page ──
# The whole list is built at most every DIR_CACHE_SEC (it takes ~0.6s), then each
# request only filters and slices it.
DIR_CACHE_SEC = 20
DIR_PER_DEFAULT, DIR_PER_MAX = 25, 100
_dir_cache = {'at': 0.0, 'rows': None}

# Party roles by main job (scripts/globals/worldbots_jobs.lua ROLE_OF; the rest deal damage).
DIR_ROLE_OF = {'WHM': 'healer', 'SCH': 'healer', 'DNC': 'healer', 'PLD': 'tank', 'NIN': 'tank', 'RUN': 'tank',
               'RDM': 'support', 'BRD': 'support', 'COR': 'support', 'GEO': 'support'}
DIR_TOWN_WORDS = ('Jeuno', 'Bastok', "San d'Oria", 'Windurst', 'Aht Urhgan', 'Al Zahbi', 'Kazham', 'Norg',
                  'Rabao', 'Mhaura', 'Selbina', 'Tavnazian Safehold', 'Nashmau', 'Chateau', 'Heavens Tower',
                  'Metalworks', 'Ru\'Lude')


def _dir_doing(p):
    """What it's up to, as one of a few buckets (for the Doing filter)."""
    text = ((p.get('status') or {}).get('text') or '')
    t = text.lower()
    if not p.get('online') or t.startswith(('logged off', 'no activity', 'resting', 'asleep')):
        return 'resting'
    if 'notorious' in t or t.startswith('hunting'):
        return 'hunting'
    if t.startswith(('training', 'levell', 'fighting')) or 'party of' in t:
        return 'training'
    if t.startswith(('on the way', 'heading', 'set off', 'back on', 'travelling', 'returning')):
        return 'travelling'
    if any(w.lower() in (p.get('zone') or '').lower() for w in DIR_TOWN_WORDS):
        return 'town'
    return 'out'


def _directory_rows(cur):
    import linkshells  # (lazy: linkshells imports this module)
    ls_of = {}
    for shell in linkshells._registry(cur).values():
        for cid in shell['members']:
            ls_of.setdefault(cid, {})[shell['kind']] = {'id': shell['id'], 'name': shell['name']}
    rows = []
    for p in _all_bots(cur):
        if p.get('tester'):
            continue  # (test characters: not part of the world's directory)
        mine = ls_of.get(p['charid'], {})
        status = p.get('status') or {}
        rows.append({
            'charid': p['charid'], 'name': p['name'], 'title': p.get('title'), 'title_rarity': p.get('title_rarity'),
            'race': p.get('race'), 'face': p.get('face'), 'race_name': p.get('race_name'), 'nation': p.get('nation'),
            'main_abbr': p.get('main_abbr'), 'main_job': p.get('main_job'), 'main_level': p.get('main_level') or 0,
            'sub_abbr': p.get('sub_abbr'), 'sub_level': p.get('sub_level'), 'synced_level': p.get('synced_level'),
            'career': p.get('career'), 'online': bool(p.get('online')), 'zone': p.get('zone'),
            'status': {'text': status.get('text'), 'since': status.get('since'), 'stale': status.get('stale')},
            'doing': _dir_doing(p), 'role': DIR_ROLE_OF.get(p.get('main_abbr'), 'damage'),
            'ls_endgame': mine.get('endgame'), 'ls_social': mine.get('social'),
        })
    return rows


def _directory_all():
    now = time.time()
    if _dir_cache['rows'] is None or now - _dir_cache['at'] >= DIR_CACHE_SEC:
        _dir_cache['rows'] = _with_connection(_directory_rows)
        _dir_cache['at'] = now
    return _dir_cache['rows']


def _csv(name):
    v = request.args.get(name) or ''
    return {x.strip() for x in v.split(',') if x.strip()}


@bots.route('/api/bots/directory')
def api_bots_directory():
    rows = _directory_all()
    a = request.args
    q = (a.get('q') or '').strip().lower()
    roles, jobs, doing, nations, ids = _csv('role'), _csv('job'), _csv('doing'), _csv('nation'), _csv('ids')
    lvmin, lvmax = a.get('lvmin', default=1, type=int), a.get('lvmax', default=99, type=int)
    online, ls = a.get('online') == '1', a.get('ls') or ''

    def keep(r):
        if q and q not in r['name'].lower():
            return False
        if roles and r['role'] not in roles:
            return False
        if jobs and r['main_abbr'] not in jobs:
            return False
        if not (lvmin <= r['main_level'] <= lvmax):
            return False
        if online and not r['online']:
            return False
        if doing and r['doing'] not in doing:
            return False
        if nations and (r['nation'] or '') not in nations:
            return False
        if ls == 'endgame' and not r['ls_endgame']:
            return False
        if ls == 'any' and not (r['ls_endgame'] or r['ls_social']):
            return False
        if ls == 'none' and (r['ls_endgame'] or r['ls_social']):
            return False
        if ids and str(r['charid']) not in ids:
            return False
        return True

    hits = [r for r in rows if keep(r)]
    sort, way = a.get('sort') or 'recent', a.get('dir')
    since = lambda r: (r['status'] or {}).get('since') or 0
    keys = {
        'name':  lambda r: r['name'].lower(),
        'level': lambda r: (r['main_level'], r['name'].lower()),
        'job':   lambda r: (r['main_abbr'] or '', -r['main_level']),
        'zone':  lambda r: (r['zone'] or '').lower(),
        'ls':    lambda r: ((r['ls_endgame'] or r['ls_social'] or {}).get('name') or '~').lower(),
        'recent': lambda r: (r['online'], since(r)),
    }
    if sort not in keys:
        sort = 'recent'
    # Name, job, zone and linkshell read A-Z by default; level and recent, highest first.
    reverse = way == 'desc' if way in ('asc', 'desc') else sort in ('level', 'recent')
    hits.sort(key=keys[sort], reverse=reverse)

    per = max(1, min(DIR_PER_MAX, a.get('per', default=DIR_PER_DEFAULT, type=int)))
    pages = max(1, -(-len(hits) // per))
    page = max(1, min(pages, a.get('page', default=1, type=int)))
    levels = [r['main_level'] for r in rows]
    count = lambda key: {k: sum(1 for r in rows if r[key] == k) for k in sorted({r[key] for r in rows})}
    return jsonify({
        'total': len(hits), 'page': page, 'pages': pages, 'per': per, 'sort': sort,
        'rows': hits[(page - 1) * per: page * per],
        'all': {
            'total': len(rows), 'online': sum(1 for r in rows if r['online']),
            'avg_level': round(sum(levels) / len(levels)) if levels else 0, 'top_level': max(levels) if levels else 0,
            'lv75': sum(1 for r in rows if r['main_level'] >= 75),
            'endgame': sum(1 for r in rows if r['ls_endgame']),
            'roles': count('role'), 'doing': count('doing'),
            'jobs': sorted({r['main_abbr'] for r in rows if r['main_abbr']}),
            'nations': sorted({r['nation'] for r in rows if r['nation']}),
        },
    })


@bots.route('/api/bots/feed')
def api_bots_feed():
    since = request.args.get('since', type=int)
    limit = request.args.get('limit', default=50, type=int)
    return jsonify({'events': _with_connection(lambda cur: _fetch_events(cur, limit=limit, since=since))})


@bots.route('/api/bots/leaderboards')
def api_bots_leaderboards():
    period = request.args.get('period', default='all')
    limit  = request.args.get('limit', default=10, type=int)
    return jsonify(_with_connection(lambda cur: leaderboards(cur, period=period, limit=limit)))


@bots.route('/api/bots/<int:charid>/achievements')
def api_bot_achievements(charid):
    import achievements
    result = _with_connection(lambda cur: achievements.achievements_of(cur, charid))
    if result is None:
        abort(404)
    return jsonify(result)


@bots.route('/api/bots/<int:charid>')
def api_bot(charid):
    bot = _with_connection(lambda cur: _one_bot(cur, charid))
    if bot is None:
        abort(404)
    return jsonify(bot)


@bots.route('/api/bots/<int:charid>/events')
def api_bot_events(charid):
    args = request.args
    events = _with_connection(lambda cur: _fetch_events(
        cur, charid=charid,
        limit=args.get('limit', default=50, type=int),
        before=args.get('before', type=int),
        since=args.get('since', type=int),
        category=args.get('category') or None,
    ))
    return jsonify({'events': events})


# ── Live view (watch.html) ───────────────────────────────────────────────────
#
# Asking for a bot's live view puts it on the watch list (world_bot_watch) for
# WATCH_SEC; while it's there the map engine writes a snapshot every couple of
# seconds (world_bot_live - see src/map/utils/botwatch.h). The page polls, so
# a bot stops being snapshotted shortly after the last viewer leaves.

WATCH_SEC        = 30
LIVE_STALE_SEC   = 10   # a snapshot older than this: the bot isn't in the world right now
_zone_layouts    = {}   # zone id -> layout (static data, cached for the process)
_zone_names      = {}


def _zone_name_map(cur):
    if not _zone_names:
        cur.execute('SELECT zoneid, name FROM zone_settings')
        for zid, name in cur.fetchall():
            _zone_names[zid] = _zone_name(name)
    return _zone_names


# Characters never shown around a bot on its live map: the live camera's
# spectator (it stands beside whichever bot is on camera) and any hidden GM
# (!hide). Their charids, re-read every HIDDEN_CHARS_SEC.
HIDDEN_CHARS_SEC = 30
_hidden_chars = {'at': 0.0, 'ids': frozenset()}


def _hidden_char_ids(cur):
    now = time.time()
    if now - _hidden_chars['at'] >= HIDDEN_CHARS_SEC:
        cur.execute("SELECT DISTINCT charid FROM char_vars WHERE varname IN ('BotcamSpectator', 'GMHidden') AND value <> 0")
        _hidden_chars.update(at=now, ids=frozenset(r[0] for r in cur.fetchall()))
    return _hidden_chars['ids']


def _live(cur, charid):
    now = int(time.time())
    cur.execute('SELECT charname FROM chars c INNER JOIN world_bots w ON w.charid = c.charid WHERE c.charid = ?', (charid,))
    row = cur.fetchone()
    if not row:
        return None

    cur.execute('INSERT INTO world_bot_watch (charid, until_ts) VALUES (?, ?) ON DUPLICATE KEY UPDATE until_ts = VALUES(until_ts)',
                (charid, now + WATCH_SEC))

    cur.execute('SELECT ts, zone_id, data FROM world_bot_live WHERE charid = ?', (charid,))
    live = cur.fetchone()
    names = _zone_name_map(cur)

    result = {'charid': charid, 'name': row[0], 'now': now, 'snapshot': None, 'age': None, 'live': False}
    if live:
        snapshot = _json(live[2])
        hidden = _hidden_char_ids(cur)
        if hidden and isinstance(snapshot.get('chars'), list):
            snapshot['chars'] = [c for c in snapshot['chars'] if c.get('id') not in hidden]
        for line in snapshot.get('lines', []):
            line['zone'] = names.get(line.get('to'), 'Zone {}'.format(line.get('to')))
        snapshot['zone'] = names.get(live[1], 'Zone {}'.format(live[1]))
        camp = snapshot.get('camp')
        if isinstance(camp, dict) and camp.get('zone_id'):
            camp['zone'] = names.get(camp['zone_id'], 'Zone {}'.format(camp['zone_id']))
        result.update(snapshot=snapshot, age=now - live[0], live=now - live[0] <= LIVE_STALE_SEC)
        line_dest = {l['id']: l.get('to') for l in snapshot.get('lines', []) if 'id' in l}
        result['thoughts'] = [dict(t, text=battle_log.humanize_thought(t['text'], names, line_dest))
                              for t in _thoughts(snapshot.get('ai'), live[0]) if not _REDUNDANT_THOUGHT.match(t['text'])]
        result['battle'] = battle_log.render(cur, snapshot.pop('battle', None), charid)
        # What it's trying to do, in a sentence ("doing=..." at the head of its
        # AI trace - worldbots.lua doingText): its goal and why.
        result['doing'] = next((p.strip()[6:] for p in str(snapshot.get('ai') or '').split(' | ')
                                if p.strip().startswith('doing=')), None)
    result['exp'] = _exp_progress(cur, charid)
    result['jobs'] = _job_summary(cur, charid)
    result['bonds'] = _bonds(cur, charid)
    return result


BOND_AT = 20  # affinity (either way) that tags someone nearby as a friend or rival


def _bonds(cur, charid):
    """charid -> 'friend' / 'rival' for everyone this bot feels strongly about
    (char var WB_R_<id>, affinity x10 - worldbots_relations.lua)."""
    cur.execute(r"SELECT CAST(SUBSTRING(varname, 6) AS UNSIGNED), value FROM char_vars "
                r"WHERE charid = ? AND varname REGEXP '^WB_R_[0-9]+$' AND (value >= ? OR value <= ?)",
                (charid, BOND_AT * 10, -BOND_AT * 10))
    return {str(other): ('friend' if value > 0 else 'rival') for other, value in cur.fetchall()}


# -- Following (a viewer's followed bots, kept in their browser) --------------

FOLLOW_MAX = 30
# What makes a followed bot's "latest news" (everyday loot and gear swaps would drown it).
FOLLOW_NEWS = ('level_up', 'new_gear', 'died', 'nm_defeated', 'nm_camp', 'joined', 'formed', 'celebrated',
               'gathering', 'feud', 'changed_job', 'unlocked_job', 'casket', 'artifact', 'craft_rank_up',
               'founded', 'second_career', 'friends_called', 'unlocked_subjob', 'poached', 'mentoring', 'mentored')


def _following(cur, ids):
    if not ids:
        return []
    marks = ','.join('?' * len(ids))
    names = _zone_name_map(cur)  # (first: it may use the cursor)
    cur.execute('SELECT c.charid, c.charname, c.pos_zone, cs.mlvl, cs.mjob, cs.slvl, cs.sjob, cl.race, cl.face, '
                '(s.charid IS NOT NULL) FROM chars c INNER JOIN world_bots w ON w.charid = c.charid '
                'LEFT JOIN char_stats cs ON cs.charid = c.charid LEFT JOIN char_look cl ON cl.charid = c.charid '
                'LEFT JOIN accounts_sessions s ON s.charid = c.charid WHERE c.charid IN (%s)' % marks, tuple(ids))
    out = {}
    for cid, name, zone, mlvl, mjob, slvl, sjob, race, face, online in cur.fetchall():
        out[cid] = {'charid': cid, 'name': name, 'race': race, 'face': face, 'online': bool(online),
                    'zone': names.get(zone, ''), 'level': mlvl or 0,
                    'job': _abbr(mjob) + ('/' + _abbr(sjob) if sjob else ''), 'latest': None}
    news = ','.join('?' * len(FOLLOW_NEWS))
    stamp = lambda ts: int(ts.timestamp()) if hasattr(ts, 'timestamp') else int(ts)
    for cid, bot in out.items():
        cur.execute('SELECT ts, message FROM world_bot_log WHERE charid = ? AND event IN (%s) '
                    'ORDER BY id DESC LIMIT 1' % news, (cid,) + FOLLOW_NEWS)
        row = cur.fetchone()
        if row:
            bot['latest'] = {'ts': stamp(row[0]), 'message': row[1]}
        if bot['online']:  # its current plan: the newest goal_* decision
            cur.execute("SELECT ts, message FROM world_bot_log WHERE charid = ? AND category = 'travel' "
                        "AND event REGEXP '^goal_' ORDER BY id DESC LIMIT 1", (cid,))
            row = cur.fetchone()
            if row:
                bot['doing'] = {'ts': stamp(row[0]), 'message': row[1]}
    return [out[i] for i in ids if i in out]


@bots.route('/api/bots/following')
def api_bots_following():
    raw = request.args.get('ids', '')
    ids = []
    for part in raw.split(','):
        if part.strip().isdigit() and int(part) not in ids:
            ids.append(int(part))
    return jsonify({'bots': _with_connection(lambda cur: _following(cur, ids[:FOLLOW_MAX]))})


def _job_summary(cur, charid):
    """The watch page's Jobs card: every job it has levelled, which it plays now
    (main / support), and the ones it's working towards - its career and a
    second career (worldbots_jobs.lua: char var [WB]Career2, 99 = none)."""
    cur.execute('SELECT cs.mjob, cs.sjob, w.career_job FROM char_stats cs INNER JOIN world_bots w ON w.charid = cs.charid'
                ' WHERE cs.charid = ?', (charid,))
    row = cur.fetchone()
    if not row:
        return None
    main, sub, career = row
    cur.execute("SELECT value FROM char_vars WHERE charid = ? AND varname = '[WB]Career2'", (charid,))
    second = cur.fetchone()
    second = second[0] if second and 0 < second[0] < len(JOB_ABBR) else 0

    levels = _job_levels(cur, charid)
    return {
        'main':   _abbr(main),
        'sub':    _abbr(sub),
        'career': _abbr(career),
        'second': _abbr(second),
        'levels': [{'abbr': j['abbr'], 'job': j['job'], 'level': j['level']} for j in levels],
    }


# Combat actions the battle log already shows by name (older AI traces).
_REDUNDANT_THOUGHT = re.compile(r'^(weapon skill \d+|job ability \d+|spell)$')
_THOUGHT_RE = re.compile(r'^>\s*(\d{1,2}):(\d{2}):(\d{2})\s+(.*)$')


def _thoughts(ai, snapshot_ts):
    """The bot's recent decisions from its live snapshot's AI trace ("... |
    > 21:15:39 could not reach zone line ... | > 21:16:39 new goal: ..."), as
    [{ts, text}] oldest first. The trace stamps them with the map server's
    local clock (this machine's), so each is the latest such time at or
    before the snapshot."""
    if not ai:
        return []

    taken = datetime.datetime.fromtimestamp(snapshot_ts)
    out = []
    for part in str(ai).split(' | '):
        m = _THOUGHT_RE.match(part.strip())
        if not m:
            continue
        h, mi, se, text = int(m.group(1)), int(m.group(2)), int(m.group(3)), m.group(4).strip()
        when = taken.replace(hour=h, minute=mi, second=se, microsecond=0)
        if when > taken + datetime.timedelta(seconds=5):
            when -= datetime.timedelta(days=1)  # before midnight
        out.append({'ts': int(when.timestamp()), 'text': text})
    return out


def _exp_progress(cur, charid):
    """The main job's EXP toward its next level, by its true level (char_exp is
    saved on every gain, so this is live). None if unknown; 'tnl' is 0 at max level."""
    cur.execute(
        'SELECT cs.mjob, {level}, CAST(ELT(cs.mjob, {exp}) AS UNSIGNED), ex.limits FROM char_stats cs{join} '
        'LEFT JOIN char_exp ex ON ex.charid = cs.charid WHERE cs.charid = ?'.format(
            level=TRUE_LEVEL, join=TRUE_LEVEL_JOIN, exp=', '.join('ex.' + j for j in JOB_COLUMNS)),
        (charid,))
    row = cur.fetchone()
    if not row or row[2] is None:
        return None

    level = int(row[1])
    cur.execute('SELECT exp FROM exp_base WHERE level = ?', (level + 1,))  # exp_base row N+1 = TNL at level N
    tnl = cur.fetchone()
    out = {'level': level, 'exp': int(row[2]), 'tnl': int(tnl[0]) if tnl and level < LEVEL_CAP else 0}
    if level >= LEVEL_CAP:
        # At the cap EXP still fills, to one short of the next level (the
        # game holds it there), and limit points earn merits: 10,000 a merit.
        cur.execute('SELECT limits, merits FROM char_exp WHERE charid = ?', (charid,))
        lp = cur.fetchone()
        out['cap_tnl'] = int(tnl[0]) if tnl else 0
        out['limits'] = int(lp[0] or 0) if lp else 0
        out['merits'] = int(lp[1] or 0) if lp else 0
    return out


def _zone_layout(cur, zone_id):
    """Static shape of a zone for the radar: mob spawn points (name, levels,
    position) - where things live, which also outlines the walkable area."""
    if zone_id in _zone_layouts:
        return _zone_layouts[zone_id]

    # The spawns the map server places (data/zones/<zone>/mobs.yaml - mobdata.py).
    zone = mobdata.zone_mobs(cur, zone_id)
    spawns = []
    for spawn in zone['spawns'].values():
        at, name = spawn.get('at'), spawn.get('template')
        if not name or not isinstance(at, (list, tuple)) or len(at) < 3 or (not at[0] and not at[2]) or tuple(at[:3]) == (1, 1, 1):
            continue  # no position, or a placeholder scripts move at runtime (fished-up mobs...)
        tpl = zone['templates'].get(name) or {}
        min_lv, max_lv = mobdata.levels(spawn)
        label = spawn.get('display_name') or tpl.get('display_name') or re.sub(r'_?\[[^\]]*\]$', '', name)
        spawns.append({'name': _zone_name(label), 'min': min_lv, 'max': max_lv,
                       'x': round(float(at[0]), 1), 'z': round(float(at[2]), 1)})
    layout = {'zone_id': zone_id, 'zone': _zone_name_map(cur).get(zone_id, 'Zone {}'.format(zone_id)), 'spawns': spawns}
    _zone_layouts[zone_id] = layout
    return layout


# Containers as the game numbers them (src/map/item_container.h), in display
# order, with the char_storage column holding each one's size (None = no
# fixed size: Storage depends on Mog House furniture).
CONTAINERS = [
    (0,  'Inventory',  'inventory'),
    (7,  'Mog Case',   'case'),
    (5,  'Mog Satchel', 'satchel'),
    (6,  'Mog Sack',   'sack'),
    (8,  'Wardrobe',   'wardrobe'),
    (10, 'Wardrobe 2', 'wardrobe2'),
    (11, 'Wardrobe 3', 'wardrobe3'),
    (12, 'Wardrobe 4', 'wardrobe4'),
    (13, 'Wardrobe 5', 'wardrobe5'),
    (14, 'Wardrobe 6', 'wardrobe6'),
    (15, 'Wardrobe 7', 'wardrobe7'),
    (16, 'Wardrobe 8', 'wardrobe8'),
    (1,  'Mog Safe',   'safe'),
    (9,  'Mog Safe 2', 'safe'),
    (2,  'Storage',    None),
    (4,  'Mog Locker', 'locker'),
]
GIL_ITEM_ID = 65535


def _item_label(raw):
    return ' '.join(w[:1].upper() + w[1:] for w in (raw or '').replace('_', ' ').split())


def _inventory(cur, charid):
    """Every bag the bot owns with what's in it (equipped items marked), for
    the live view. Bags with no room and nothing in them are left out."""
    cur.execute('SELECT 1 FROM world_bots WHERE charid = ?', (charid,))
    if not cur.fetchone():
        return None

    sizes = {}
    cur.execute('SELECT inventory, safe, locker, satchel, sack, `case`, wardrobe, wardrobe2, wardrobe3, wardrobe4, '
                'wardrobe5, wardrobe6, wardrobe7, wardrobe8 FROM char_storage WHERE charid = ?', (charid,))
    row = cur.fetchone()
    if row:
        names = ['inventory', 'safe', 'locker', 'satchel', 'sack', 'case', 'wardrobe', 'wardrobe2', 'wardrobe3',
                 'wardrobe4', 'wardrobe5', 'wardrobe6', 'wardrobe7', 'wardrobe8']
        sizes = dict(zip(names, (int(v or 0) for v in row)))

    cur.execute('SELECT containerid, slotid FROM char_equip WHERE charid = ?', (charid,))
    equipped = {(r[0], r[1]) for r in cur.fetchall()}

    items = {}
    cur.execute('SELECT ci.location, ci.slot, ci.itemId, ci.quantity, ib.name, ib.stackSize FROM char_inventory ci '
                'LEFT JOIN item_basic ib ON ib.itemid = ci.itemId '
                'WHERE ci.charid = ? AND ci.itemId != ? ORDER BY ci.location, ci.slot', (charid, GIL_ITEM_ID))
    for loc, slot, item_id, qty, name, stack in cur.fetchall():
        items.setdefault(loc, []).append({
            'slot': slot, 'item_id': item_id, 'quantity': int(qty or 1), 'stack': int(stack or 1),
            'name': _item_label(name) or 'Item #{}'.format(item_id), 'equipped': (loc, slot) in equipped,
        })

    containers = []
    for loc, label, column in CONTAINERS:
        size = sizes.get(column) if column else None
        held = items.get(loc, [])
        if not held and not size:
            continue
        containers.append({'id': loc, 'name': label, 'size': size, 'items': held})

    return {'charid': charid, 'containers': containers}


@bots.route('/api/bots/<int:charid>/inventory')
def api_bot_inventory(charid):
    result = _with_connection(lambda cur: _inventory(cur, charid))
    if result is None:
        abort(404)
    return jsonify(result)


BOT_AH_LIST_LIMIT = 15  # settings/default/map.lua WORLDBOTS_AH_LIST_LIMIT


def _auctions(cur, charid):
    """The bot's Auction House picture for the live view: active listings
    (with whether someone else lists the same thing cheaper - the cheapest
    sells first), its last few sales, and its AH purse."""
    cur.execute('SELECT ah_purse FROM world_bots WHERE charid = ?', (charid,))
    row = cur.fetchone()
    if not row:
        return None

    cur.execute(
        'SELECT a.id, a.itemid, a.stack, a.price, a.date, ib.name, ib.stackSize, '
        '  (SELECT MIN(o.price) FROM auction_house o WHERE o.itemid = a.itemid AND o.stack = a.stack '
        '     AND o.sale = 0 AND o.seller != a.seller) AS cheapest_other, '
        '  (SELECT COUNT(*) FROM auction_house o WHERE o.itemid = a.itemid AND o.stack = a.stack AND o.sale = 0) AS on_sale '
        'FROM auction_house a LEFT JOIN item_basic ib ON ib.itemid = a.itemid '
        'WHERE a.seller = ? AND a.sale = 0 ORDER BY a.id', (charid,))
    listings = []
    for lid, item_id, stack, price, date, name, stack_size, cheapest, on_sale in cur.fetchall():
        listings.append({
            'item_id': item_id, 'name': _item_label(name) or 'Item #{}'.format(item_id), 'stack': bool(stack),
            'quantity': int(stack_size or 1) if stack else 1, 'price': int(price), 'listed_at': int(date),
            'cheapest_other': int(cheapest) if cheapest is not None else None, 'on_sale': int(on_sale or 0),
        })

    # Its sales, from the Auction House's own record: who bought, for how much.
    cur.execute(
        'SELECT a.sell_date, a.itemid, ib.name, a.sale, a.buyer_name, a.stack, ib.stackSize '
        'FROM auction_house a LEFT JOIN item_basic ib ON ib.itemid = a.itemid '
        'WHERE a.seller = ? AND a.sale > 0 ORDER BY a.sell_date DESC, a.id DESC LIMIT 6', (charid,))
    sales = [{'ts': int(ts or 0), 'item_id': int(item_id or 0), 'name': _item_label(name) or 'Item #{}'.format(item_id),
              'price': int(price or 0), 'buyer': buyer or '', 'stack': bool(stack),
              'quantity': int(stack_size or 1) if stack else 1}
             for ts, item_id, name, price, buyer, stack, stack_size in cur.fetchall()]

    return {'charid': charid, 'purse': int(row[0] or 0), 'listings': listings, 'limit': BOT_AH_LIST_LIMIT, 'recent_sales': sales}


def _market(cur):
    """Every bot's Auction House activity, for the Adventurers page: what's up
    for sale right now (cheapest of its kind marked) and the latest trades."""
    cur.execute(
        'SELECT a.itemid, a.stack, a.price, a.date, a.seller, c.charname, ib.name, ib.stackSize, '
        '  (SELECT MIN(o.price) FROM auction_house o WHERE o.itemid = a.itemid AND o.stack = a.stack AND o.sale = 0) AS cheapest '
        'FROM auction_house a '
        'INNER JOIN world_bots w ON w.charid = a.seller '
        'LEFT JOIN chars c ON c.charid = a.seller '
        'LEFT JOIN item_basic ib ON ib.itemid = a.itemid '
        'WHERE a.sale = 0 ORDER BY a.date DESC, a.id DESC LIMIT 200')
    listings = []
    for item_id, stack, price, date, seller, seller_name, name, stack_size, cheapest in cur.fetchall():
        listings.append({
            'item_id': item_id, 'name': _item_label(name) or 'Item #{}'.format(item_id), 'stack': bool(stack),
            'quantity': int(stack_size or 1) if stack else 1, 'price': int(price), 'listed_at': int(date),
            'seller_id': seller, 'seller': seller_name or '?', 'cheapest': cheapest is not None and int(price) <= int(cheapest),
        })

    cur.execute(
        "SELECT l.ts, l.charid, c.charname, l.event, JSON_VALUE(l.data, '$.item_id'), JSON_VALUE(l.data, '$.item'), "
        "  JSON_VALUE(l.data, '$.price') "
        "FROM world_bot_log l LEFT JOIN chars c ON c.charid = l.charid "
        "WHERE l.event IN ('ah_sold', 'ah_bought', 'ah_listed') ORDER BY l.id DESC LIMIT 40")
    trades = [{
        'ts': r[0], 'charid': r[1], 'name': r[2] or '?',
        'kind': {'ah_sold': 'sold', 'ah_bought': 'bought', 'ah_listed': 'listed'}.get(r[3], r[3]),
        'item_id': int(r[4] or 0), 'item': r[5] or '', 'price': int(r[6] or 0),
    } for r in cur.fetchall()]

    return {'listings': listings, 'trades': trades}


@bots.route('/api/bots/market')
def api_bots_market():
    return jsonify(_with_connection(_market))


@bots.route('/api/bots/<int:charid>/auctions')
def api_bot_auctions(charid):
    result = _with_connection(lambda cur: _auctions(cur, charid))
    if result is None:
        abort(404)
    return jsonify(result)


PARTY_LEADER_FLAG    = 0x0004  # src/map/party.h
ALLIANCE_LEADER_FLAG = 0x0008


def _party(cur, charid):
    """Who the bot is grouped with right now (accounts_parties - the engine's
    own party table): its party, and the other parties of its alliance."""
    cur.execute('SELECT partyid, allianceid FROM accounts_parties WHERE charid = ?', (charid,))
    row = cur.fetchone()
    if not row:
        return {'charid': charid, 'parties': []}

    party_id, alliance_id = row
    if alliance_id:
        where, param = 'p.allianceid = ?', alliance_id
    else:
        where, param = 'p.partyid = ?', party_id

    cur.execute(
        'SELECT p.partyid, p.charid, p.partyflag, c.charname, cs.mjob, ' + TRUE_LEVEL + ', cs.sjob, cs.slvl, z.name,'
        ' (w.charid IS NOT NULL) AS is_bot, (s.charid IS NOT NULL) AS online, cs.mlvl'
        ' FROM accounts_parties p'
        ' INNER JOIN chars c ON c.charid = p.charid'
        ' LEFT JOIN char_stats cs ON cs.charid = p.charid' + TRUE_LEVEL_JOIN +
        ' LEFT JOIN zone_settings z ON z.zoneid = c.pos_zone'
        ' LEFT JOIN world_bots w ON w.charid = p.charid'
        ' LEFT JOIN accounts_sessions s ON s.charid = p.charid'
        ' WHERE ' + where + ' ORDER BY p.partyid, (p.partyflag & ?) DESC, p.timestamp, c.charname',
        (param, PARTY_LEADER_FLAG),
    )

    parties = {}
    for pid, cid, flag, name, mjob, mlvl, sjob, slvl, zone, is_bot, online, eff in cur.fetchall():
        parties.setdefault(pid, []).append({
            'charid':     cid,
            'name':       name,
            'main_abbr':  _abbr(mjob),
            'main_level': mlvl or 0,
            'synced_level': eff if eff and mlvl and eff < mlvl else None,
            'sub_abbr':   _abbr(sjob),
            'sub_level':  slvl or 0,
            'zone':       _zone_name(zone),
            'leader':     bool(flag & PARTY_LEADER_FLAG),
            'alliance_leader': bool(flag & ALLIANCE_LEADER_FLAG),
            'bot':        bool(is_bot),
            'online':     bool(online),
            'me':         cid == charid,
        })

    import hall_of_fame
    fame = hall_of_fame.medals_of(cur, [m['charid'] for ms in parties.values() for m in ms])
    for ms in parties.values():
        for m in ms:
            medals = fame.get(m['charid'], [0, 0, 0])
            m['hall_medals'] = medals                                   # [golds, silvers, bronzes]
            m['hall_best']   = next((i + 1 for i, n in enumerate(medals) if n), 0)

    # The bot's own party first, then the rest of the alliance.
    ordered = sorted(parties.items(), key=lambda kv: kv[0] != party_id)
    return {'charid': charid, 'parties': [members for _, members in ordered]}


_PUPPET_PARTS = None

# What an attachment's modifiers do, for its tooltip (watch.html): label and
# how to show the number. 'pct100': hundredths of a percent (DMGPHYS -500 = -5%).
_AUTO_MOD_LABELS = {
    'ACC': ('Accuracy', ''), 'RACC': ('Ranged accuracy', ''), 'MACC': ('Magic accuracy', ''),
    'ATTP': ('Attack', '%'), 'RATTP': ('Ranged attack', '%'), 'MATT': ('Magic attack', ''),
    'EVA': ('Evasion', ''), 'MDEF': ('Magic defense', ''), 'ENMITY': ('Enmity', ''),
    'DMGPHYS': ('Physical damage taken', 'pct100'), 'CRITHITRATE': ('Critical hit rate', '%'),
    'DOUBLE_ATTACK': ('Double Attack', '%'), 'STORETP': ('Store TP', ''), 'STATUSRES': ('Status resistance', ''),
    'SKILLCHAINBONUS': ('Skillchain damage', '%'), 'SHIELDBLOCKRATE': ('Shield block rate', '%'),
    'RANGED_DMG_RATING': ('Ranged damage', ''), 'MAIN_DMG_RATING': ('Weapon damage', ''),
    'OCCULT_ACUMEN': ('Occult Acumen', ''), 'MAGIC_DAMAGE': ('Magic damage', ''),
    'MAGIC_BURST_BONUS_UNCAPPED': ('Magic burst damage', '%'), 'ELEMENTAL_CELERITY': ('Elemental casting time', '-%'),
    'AUTO_SHIELD_BASH_DELAY': ('Shield Bash recast', '-s'), 'AUTO_PERFORMANCE_BOOST': ('Performance', '%'),
    'AUTO_MAGIC_COOLDOWN': ('Spell recast', '-%'), 'AUTO_HEALING_THRESHOLD': ('Cures party members below HP', '%'),
    'AUTO_HEALING_DELAY': ('Cure recast', '-s'), 'WEAPONSKILL_DAMAGE_BASE': ('Weapon skill damage', '%'),
    'SHIELD_BASH': ('Shield Bash damage', ''), 'MP_COST_REDUCTION': ('Spell MP cost', '-%'), 'FASTCAST': ('Fast Cast', '%'),
    'DOUBLE_SHOT_RATE': ('Double Shot', '%'), 'COUNTER': ('Counter', '%'), 'CONSERVE_MP': ('Conserve MP', '%'),
    'COMBAT_SKILLUP_RATE': ('Combat skill-up rate', '%'), 'BURDEN_DECAY': ('Burden decay', ''),
    'AUTO_STEAM_JACKET_REDUCTION': ('Repeated damage taken', '-%'), 'AUTO_SHIELD_BASH_SLOW': ('Shield Bash Slow', '%'),
    'AUTO_SCHURZEN': ('Survives a fatal blow', ''), 'AUTO_SCAN_RESISTS': ('Reads enemy resistances', ''),
    'AUTO_RANGED_DELAY': ('Ranged attack recast', '-s'), 'AUTO_MAB_COEFFICIENT': ('Magic damage', '%'),
    'AUTO_EQUALIZER': ('Damage taken absorbed', '%'), 'AUTO_DECISION_DELAY': ('Acts faster', ''),
    'AUTO_ANALYZER': ('Learns enemy TP moves', ''), 'AUTO_RANGED_DAMAGEP': ('Ranged damage', '%'),
    'REGEN': ('Regen', ''), 'REFRESH': ('Refresh', ''),
}


def _auto_effects():
    """xi.automaton.attachmentModifiers (scripts/globals/automaton.lua):
    attachment script name -> [{'label', 'values'}] - the bonus at 0, 1, 2 and
    3 maneuvers of the attachment's element (None: it scales by level)."""
    import os
    path = os.path.normpath(os.path.join(os.path.dirname(__file__), '..', '..', 'scripts', 'globals', 'automaton.lua'))
    try:
        text = open(path, encoding='utf-8').read()
    except OSError:
        return {}
    start = text.find('xi.automaton.attachmentModifiers')
    end = text.find('\n}', start)
    out, current = {}, None
    for line in text[start:end].splitlines():
        m = re.match(r"\s*\['([^']+)'\s*\]", line)
        if m:
            current = m.group(1)
            out[current] = []
        for mod, vals in re.findall(r'xi\.mod\.([A-Z0-9_]+),\s*values\s*=\s*\{([^}]*)\}', line):
            if current is None:
                continue
            label, unit = _AUTO_MOD_LABELS.get(mod, (mod.replace('AUTO_', '').replace('_', ' ').capitalize(), ''))
            nums = []
            for v in vals.split(','):
                v = v.strip()
                nums.append(None if v in ('', 'nil') else int(v))
            if unit == 'pct100':
                nums = [None if n is None else n / 100 for n in nums]
                unit = '%'
            out[current].append({'label': label, 'unit': unit, 'values': nums})
    return out


_ELEMENT_NAMES = ['Fire', 'Ice', 'Wind', 'Earth', 'Thunder', 'Water', 'Light', 'Dark']


def _auto_note(script):
    """What an attachment's own script says it does (its header comment), or
    the ability it uses - for the ones automaton.lua's table doesn't cover."""
    import os
    path = os.path.normpath(os.path.join(os.path.dirname(__file__), '..', '..', 'scripts', 'actions', 'abilities',
                                         'pets', 'attachments', script + '.lua'))
    try:
        text = open(path, encoding='utf-8').read()
    except OSError:
        return None
    for line in text.splitlines():
        line = line.strip()
        if not line.startswith('--'):
            break
        body = line.lstrip('-').strip()
        if body and not body.startswith('@') and not body.lower().startswith(('attachment:', 'http')) and 'handled in' not in body.lower():
            return body
    m = re.search(r'xi\.mobSkill\.([A-Z0-9_]+)_AUTOMATON', text)
    return 'Uses {}.'.format(m.group(1).replace('_', ' ').title()) if m else None


def _puppet_parts(cur):
    """Automaton heads, frames and attachments (item_puppet): name, slot
    (1 head, 2 frame, 3 attachment) and per-element value - capacity given by
    a head/frame, cost for an attachment - one hex digit each, fire..dark -
    and for an attachment what it does (effects, from automaton.lua)."""
    global _PUPPET_PARTS
    if _PUPPET_PARTS is None:
        effects = _auto_effects()
        cur.execute('SELECT itemid, name, slot, element FROM item_puppet')
        _PUPPET_PARTS = {}
        for i, n, sl, el in cur.fetchall():
            part = {'name': _item_label(n), 'slot': int(sl), 'element': [(int(el) >> (4 * k)) & 0xF for k in range(8)]}
            if int(sl) == 3:
                script = 'tension_spring_v' if n == 'ten._spring_v' else n  # (item_puppet abbreviates it)
                if effects.get(script):
                    part['effects'] = effects[script]
                note = _auto_note(script)
                if note:
                    part['note'] = note
            _PUPPET_PARTS[int(i)] = part
    return _PUPPET_PARTS


@bots.route('/api/automaton-parts')
def api_automaton_parts():
    return jsonify({'parts': _with_connection(_puppet_parts)})


@bots.route('/api/bots/<int:charid>/party')
def api_bot_party(charid):
    return jsonify(_with_connection(lambda cur: _party(cur, charid)))


@bots.route('/api/bots/<int:charid>/live')
def api_bot_live(charid):
    result = _with_connection(lambda cur: _live(cur, charid))
    if result is None:
        abort(404)
    return jsonify(result)


@bots.route('/api/zones/<int:zone_id>/layout')
def api_zone_layout(zone_id):
    return jsonify(_with_connection(lambda cur: _zone_layout(cur, zone_id)))


# ── Pages ────────────────────────────────────────────────────────────────────

# The pages live on the public site (site/bots.html, site/bot.html); these
# keep the old URLs working.

@bots.route('/bots')
def bots_page():
    return redirect('/bots.html')


@bots.route('/bots/<int:charid>')
def bot_page(charid):
    return redirect('/bot.html?id={}'.format(charid))


# ── Monster card (watch.html: click a monster on the map) ────────────────────

JOB_ABBR = ['', 'WAR', 'MNK', 'WHM', 'BLM', 'RDM', 'THF', 'PLD', 'DRK', 'BST', 'BRD', 'RNG', 'SAM', 'NIN', 'DRG',
            'SMN', 'BLU', 'COR', 'PUP', 'DNC', 'SCH', 'GEO', 'RUN']

# mob_family_system.detects bits (EMobDetect)
DETECTS = [(0x01, 'Sight'), (0x02, 'Sound'), (0x04, 'Low HP'), (0x20, 'Magic'), (0x40, 'Weapon skills'),
           (0x80, 'Job abilities'), (0x100, 'Scent')]

_mob_cards = {}  # mob id -> card (static data, cached for the process)
_item_ids  = {}  # item_basic name -> id


def _item_id(cur, name):
    if not _item_ids:
        cur.execute('SELECT itemid, name FROM item_basic')
        for item_id, item_name in cur.fetchall():
            _item_ids.setdefault((item_name or '').lower(), int(item_id))
    return _item_ids.get((name or '').lower())


def _as_list(value):
    if value is None:
        return []
    return list(value) if isinstance(value, (list, tuple)) else [value]


def _mob_card(cur, mob_id):
    """Static facts about a monster for its card, from the data the map server
    loads (data/zones/<zone>/mobs.yaml - mobdata.py): levels, species, jobs,
    behaviour, respawn, immunities, and what it drops (rates in percent)."""
    if mob_id in _mob_cards:
        return _mob_cards[mob_id]

    found = mobdata.mob(cur, mob_id)
    if found is None:
        return None
    spawn, tpl, template_name, zone_id = found

    attrs     = tpl.get('attributes') or {}
    behaviors = attrs.get('behaviors') or {}
    spawning  = attrs.get('spawn') or {}
    stats     = attrs.get('stats') or {}
    resists   = attrs.get('resists') or {}
    jobs      = [str(j).upper() for j in _as_list(attrs.get('jobs'))]
    min_lv, max_lv = mobdata.levels(spawn)

    def item(name, rate):
        item_id = _item_id(cur, name)
        return {'item_id': item_id or 0, 'name': _item_label(name), 'rate': round(rate / 10.0, 2)}

    loot   = tpl.get('loot') or {}
    drops  = {'normal': [], 'groups': [], 'steal': [], 'despoil': []}
    for roll in loot.get('drops') or []:
        rate = mobdata.chance_per_1000(roll.get('chance'))
        one_of = roll.get('one_of')
        if not one_of:
            if roll.get('item') and roll.get('item') != 'nothing':
                drops['normal'].append(item(roll['item'], rate))
            continue
        # One roll, one of these by weight (a plain list: equal weights).
        weights = one_of if isinstance(one_of, dict) else {name: 1 for name in one_of}
        total = sum(float(w or 0) for w in weights.values()) or 1.0
        drops['groups'].append({'rate': round(rate / 10.0, 2), 'items': [
            item(name, rate * float(w or 0) / total) for name, w in weights.items() if name != 'nothing']})
    drops['steal'] = [dict(item(name, 0), rate=None) for name in _as_list(loot.get('steal'))]
    despoil = loot.get('despoil') or {}
    drops['despoil'] = [dict(item(name, 0), rate=None) for name in (despoil if isinstance(despoil, dict) else _as_list(despoil))]

    types  = [str(t) for t in _as_list(tpl.get('type'))]
    spawns = [str(t) for t in _as_list(spawning.get('type'))]
    name   = spawn.get('display_name') or tpl.get('display_name') or re.sub(r'_?\[[^\]]*\]$', '', template_name)
    card = {
        'mob_id': mob_id,
        'name': _zone_name(name),
        'min_level': min_lv, 'max_level': max_lv,
        'job': jobs[0] if jobs else None,
        'sub': jobs[1] if len(jobs) > 1 and jobs[1] != jobs[0] else None,
        'family': _item_label(tpl.get('species')) or None,
        'ecosystem': None,
        'aggressive': bool(behaviors.get('aggressive')),
        'links': bool(behaviors.get('links')),
        'true_detection': bool(behaviors.get('true_detection')),
        'detects': [],
        'notorious': 'notorious' in types,
        'respawn_sec': int(spawning.get('respawn') or 0),
        'spawn': [s.replace('_', ' ') for s in spawns],
        'hp': int(stats.get('hp') or 0),
        'immune': [str(s).replace('_', ' ') for s in _as_list(resists.get('immune_status'))],
        'drops': drops,
    }
    _mob_cards[mob_id] = card
    return card


@bots.route('/api/mobs/<int:mob_id>')
def api_mob(mob_id):
    card = _with_connection(lambda cur: _mob_card(cur, mob_id))
    if card is None:
        abort(404)
    return jsonify(card)
