"""A character's quests, missions and crafts, read straight from the game's own
tables - for the bot profile (bot.html). Works for any character; bots are
what it's used for today.

  quests   - chars.quests: 11 areas x (32 bytes "current" bits, 32 bytes "complete" bits)
             (questlog_t, src/common/mmo.h)
  missions - chars.missions: 15 logs x (uint16 current, uint16 statusUpper,
             uint16 statusLower, bool complete[64]) (missionlog_t)
  rank     - char_profile.rank_<nation>, rank_points
  crafts   - char_skills, skill ids 49 (Woodworking) .. 56 (Cooking): value is skill x10

Quest and mission names come from the server's own id tables
(scripts/globals/quests.lua, missions.lua), read once and cached.
"""

import os
import re
import struct

_HERE    = os.path.dirname(os.path.abspath(__file__))
_SCRIPTS = os.path.normpath(os.path.join(_HERE, '..', '..', 'scripts', 'globals'))

QUEST_AREAS = [  # quest log id order (xi.questLog)
    ('sandoria', "San d'Oria"), ('bastok', 'Bastok'), ('windurst', 'Windurst'), ('jeuno', 'Jeuno'),
    ('otherAreas', 'Other Areas'), ('outlands', 'Outlands'), ('ahtUrhgan', 'Aht Urhgan'),
    ('crystalWar', 'Crystal War'), ('abyssea', 'Abyssea'), ('adoulin', 'Adoulin'), ('coalition', 'Coalition'),
]

MISSION_LOGS = [  # mission log id order (xi.mission.log_id)
    ('sandoria', "San d'Oria Missions"), ('bastok', 'Bastok Missions'), ('windurst', 'Windurst Missions'),
    ('zilart', 'Rise of the Zilart'), ('toau', 'Treasures of Aht Urhgan'), ('wotg', 'Wings of the Goddess'),
    ('cop', 'Chains of Promathia'), ('assault', 'Assault'), ('campaign', 'Campaign'),
    ('acp', 'A Crystalline Prophecy'), ('amk', "A Moogle Kupo d'Etat"), ('asa', 'A Shantotto Ascension'),
    ('soa', 'Seekers of Adoulin'), ('rov', "Rhapsodies of Vana'diel"), ('tvr', 'The Voracious Resurgence'),
]
# Storylines shown on a profile (the rest - Assault, Campaign, add-on scenarios - are left out for now).
SHOWN_MISSIONS = {'zilart', 'toau', 'wotg', 'cop'}

CRAFTS = [(49, 'Woodworking'), (50, 'Smithing'), (51, 'Goldsmithing'), (52, 'Clothcraft'),
          (53, 'Leathercraft'), (54, 'Bonecraft'), (55, 'Alchemy'), (56, 'Cooking')]
CRAFT_RANKS = ['Amateur', 'Recruit', 'Initiate', 'Novice', 'Apprentice', 'Journeyman', 'Craftsman',
               'Artisan', 'Adept', 'Veteran', 'Expert']

NATIONS = ['sandoria', 'bastok', 'windurst']

_SMALL = {'a', 'an', 'and', 'at', 'for', 'from', 'in', 'of', 'on', 'or', 'the', 'to', 'with'}
_names = None


def _title(key):
    words = []
    for word in key.split('_'):
        lower = word.lower()
        if re.fullmatch(r'[IVX]+', word):
            words.append(word)
        elif words and lower in _SMALL:
            words.append(lower)
        else:
            words.append(lower[:1].upper() + lower[1:])
    return ' '.join(words)


# Fame (char_profile; levels as scripts/data/fame.lua, Jeuno as the engine's getFame).
FAME_LEVELS = [0, 50, 125, 225, 325, 425, 488, 550, 613]
_title_names = None


def _fame_level(points):
    level = 1
    for i, need in enumerate(FAME_LEVELS):
        if points >= need:
            level = i + 1
    return level


def _titles():
    """{title id: name} from scripts/enum/title.lua."""
    global _title_names
    if _title_names is None:
        names = {}
        try:
            with open(os.path.join(_SCRIPTS, '..', 'enum', 'title.lua'), encoding='utf-8', errors='replace') as handle:
                for line in handle:
                    m = re.match(r'^\s+([A-Z0-9_]+)\s*=\s*(\d+)', line)
                    if m:
                        names[int(m.group(2))] = _title(m.group(1))
        except OSError:
            pass
        _title_names = names
    return _title_names


def _read_tables(path, block_re):
    """{area key: {id: name}} from a Lua id table file. block_re matches the
    line opening an area's table (group 1 = its key); ['plain'] keys count too."""
    tables, current = {}, None
    try:
        with open(path, encoding='utf-8', errors='replace') as handle:
            for line in handle:
                start = re.match(block_re, line) or re.match(r"^\s{4}\['([a-zA-Z]+)'\]\s*=", line)
                if start:
                    current = tables.setdefault(start.group(1), {})
                    continue
                if current is not None and re.match(r'^\s{4}\},?\s*$', line):
                    current = None
                    continue
                entry = re.match(r'^\s+([A-Z][A-Z0-9_]*)\s*=\s*(\d+)', line)
                if current is not None and entry:
                    current.setdefault(int(entry.group(2)), _title(entry.group(1)))
    except OSError:
        pass
    return tables


def names():
    global _names
    if _names is None:
        quest_keys   = {f'xi.questLog.{k}': a for k, a in zip(
            ['SANDORIA', 'BASTOK', 'WINDURST', 'JEUNO', 'OTHER_AREAS', 'OUTLANDS', 'AHT_URHGAN', 'CRYSTAL_WAR',
             'ABYSSEA', 'ADOULIN', 'COALITION'], [a for a, _ in QUEST_AREAS])}
        mission_keys = {f'xi.mission.log_id.{k.upper()}': a for a, _ in MISSION_LOGS for k in [a]}
        raw_q = _read_tables(os.path.join(_SCRIPTS, 'quests.lua'), r'^\s{4}\[xi\.quest\.area\[(xi\.questLog\.[A-Z_]+)\]\]\s*=')
        raw_m = _read_tables(os.path.join(_SCRIPTS, 'missions.lua'), r'^\s{4}\[xi\.mission\.area\[(xi\.mission\.log_id\.[A-Z_]+)\]\]\s*=')
        _names = {
            'quests':   {quest_keys.get(k, k): v for k, v in raw_q.items()},
            'missions': {mission_keys.get(k, k): v for k, v in raw_m.items()},
        }
    return _names


def _quests(blob):
    result = []
    blob = bytes(blob or b'')
    table = names()['quests']
    for index, (area, label) in enumerate(QUEST_AREAS):
        chunk = blob[index * 64:(index + 1) * 64]
        if len(chunk) < 64:
            break
        current  = [i for i in range(256) if chunk[i // 8] >> (i % 8) & 1]
        complete = [i for i in range(256) if chunk[32 + i // 8] >> (i % 8) & 1]
        if not current and not complete:
            continue
        area_names = table.get(area, {})
        result.append({
            'area': label,
            'completed': len(complete),
            'in_progress': [area_names.get(q, 'Quest #{}'.format(q)) for q in current],
        })
    return result


# Storylines a world bot works through itself (worldbots_quests.lua): its own
# count of missions done ('[WB]ML_<key>' - the engine never marks Promathia's
# complete), and how many there are (the numbered scripts in each folder).
BOT_LINES = {'zilart': 'rotz', 'cop': 'cop', 'toau': 'toau'}
_line_totals = {}


def line_total(key):
    if key not in _line_totals:
        folder = os.path.normpath(os.path.join(_SCRIPTS, '..', 'missions', BOT_LINES[key]))
        try:
            _line_totals[key] = sum(1 for f in os.listdir(folder) if re.match(r'^\d+_', f) and f.endswith('.lua'))
        except OSError:
            _line_totals[key] = 0
    return _line_totals[key]


# Mission numbers as players say them (2026-11-27: "show mission progress as
# 2-5 etc") - from the script file names: nation and Promathia '2_5_Ancient_Vows'
# -> '2-5' (a 2-3 route leg, '2_3_1_...', is still 2-3); Zilart and Aht Urhgan
# '05_Headstone_Pilgrimage' -> '5'. Keyed by area and the mission's display name.
MISSION_FOLDERS = {'sandoria': 'sandoria', 'bastok': 'bastok', 'windurst': 'windurst', 'zilart': 'rotz', 'toau': 'toau',
                   'cop': 'cop', 'wotg': 'wotg'}
_mission_numbers = None


def mission_numbers():
    global _mission_numbers
    if _mission_numbers is None:
        _mission_numbers = {}
        for area, folder in MISSION_FOLDERS.items():
            path = os.path.normpath(os.path.join(_SCRIPTS, '..', 'missions', folder))
            table = _mission_numbers.setdefault(area, {})
            try:
                files = os.listdir(path)
            except OSError:
                continue
            for f in files:
                m = re.match(r'^(\d+)_(\d+)_', f) if area in ('sandoria', 'bastok', 'windurst', 'cop') else re.match(r'^(\d+)_', f)
                if not m or not f.endswith('.lua'):
                    continue
                number = '%d-%d' % (int(m.group(1)), int(m.group(2))) if m.lastindex == 2 else str(int(m.group(1)))
                try:
                    with open(os.path.join(path, f), encoding='utf-8', errors='replace') as handle:
                        text = handle.read(4000)
                except OSError:
                    continue
                key = re.search(r'xi\.mission\.id\.\w+\.([A-Z0-9_]+)', text)
                if key:
                    table.setdefault(_title(key.group(1)), number)
    return _mission_numbers


def _missions(blob, nation, bot_lines=None):
    bot_lines = bot_lines or {}
    result = []
    blob = bytes(blob or b'')
    table = names()['missions']
    for index, (area, label) in enumerate(MISSION_LOGS):
        if index <= 2 and index != nation:
            continue  # only its own nation's missions
        if index > 2 and area not in SHOWN_MISSIONS:
            continue
        chunk = blob[index * 70:(index + 1) * 70]
        if len(chunk) < 70:
            break
        current = struct.unpack_from('<H', chunk, 0)[0]
        done    = max(sum(1 for b in chunk[6:70] if b), bot_lines.get(area, 0))
        none    = 65535 if index <= 2 else 0
        if current == none and not done:
            continue
        area_names = dict(table.get(area, {}))
        if index <= 2:
            for mid, name in table.get('nation', {}).items():
                area_names.setdefault(mid, name)
        current_name = None if current == none else area_names.get(current, 'Mission #{}'.format(current))
        if current_name == 'None':
            current_name = None  # (the log's own 'no mission')
        numbers = mission_numbers().get(area, {})
        # The furthest one done, by number (a bot between missions: its nation's, mostly).
        best_done, best_key = None, (-1, -1)
        for mid in range(64):
            if mid < len(chunk) - 6 and chunk[6 + mid]:
                no = numbers.get(area_names.get(mid))
                if no:
                    key = tuple(int(x) for x in no.split('-')) + ((0,) if '-' not in no else ())
                    if key > best_key:
                        best_done, best_key = no, key
        result.append({
            'storyline': label,
            'key':       area,
            'total':     line_total(area) if area in BOT_LINES else None,
            'completed': done,
            'current': current_name,
            'number':  numbers.get(current_name),
            'done_number': best_done,
        })
    return result


def character_progress(cur, charid):
    cur.execute('SELECT c.nation, c.quests, c.missions, p.rank_sandoria, p.rank_bastok, p.rank_windurst, p.rank_points, '
                'p.fame_sandoria, p.fame_bastok, p.fame_windurst, p.fame_norg, c.titles, s.title '
                'FROM chars c LEFT JOIN char_profile p ON p.charid = c.charid LEFT JOIN char_stats s ON s.charid = c.charid '
                'WHERE c.charid = ?', (charid,))
    row = cur.fetchone()
    if not row:
        return None

    nation = int(row[0] or 0)
    ranks  = [row[3], row[4], row[5]]

    cur.execute('SELECT skillid, value, `rank` FROM char_skills WHERE charid = ? AND skillid BETWEEN 49 AND 56', (charid,))
    skills = {r[0]: (int(r[1] or 0), int(r[2] or 0)) for r in cur.fetchall()}
    # A world bot's main craft (worldbots_craft.lua: char var '[WB]CraftMain').
    cur.execute("SELECT value FROM char_vars WHERE charid = ? AND varname = '[WB]CraftMain'", (charid,))
    main_row = cur.fetchone()
    main = int(main_row[0]) if main_row else 0

    crafts = []
    for skill_id, label in CRAFTS:
        value, rank = skills.get(skill_id, (0, 0))
        crafts.append({'craft': label, 'level': value // 10, 'rank': CRAFT_RANKS[rank] if rank < len(CRAFT_RANKS) else str(rank),
                       'main': skill_id == main})

    cur.execute("SELECT varname, value FROM char_vars WHERE charid = ? AND varname IN "
                "('[WB]ML_zilart', '[WB]ML_cop', '[WB]ML_toau', '[WB]Quests', '[WB]Missions')", (charid,))
    bot_vars = {r[0]: int(r[1] or 0) for r in cur.fetchall()}
    bot_lines = {k: bot_vars.get('[WB]ML_' + k, 0) for k in BOT_LINES}

    # Its latest steps (worldbots_quests.lua, and the engine's own quest / mission lines).
    # (Several missions "completed" in one second are its history filled in at
    # once - worldbots_quests.lua backfill - not steps it took: left out.)
    recent = []
    # (FORCE INDEX: with ORDER BY id the planner walked the whole log backwards
    # by id - 2 seconds a profile; its own rows by charid_ts are a few thousand)
    cur.execute("SELECT ts, event, message FROM world_bot_log FORCE INDEX (charid_ts) WHERE charid = ? AND event IN "
                "('quest_completed', 'mission_completed', 'mission_done', 'mission_bf', 'story_backfill') ORDER BY id DESC LIMIT 60",
                (charid,))
    rows = cur.fetchall()
    bulk = {}
    for ts, event, _ in rows:
        if event == 'mission_completed':
            bulk[ts] = bulk.get(ts, 0) + 1
    for ts, event, message in rows:
        if event == 'mission_completed' and bulk.get(ts, 0) >= 3:
            continue
        recent.append({'ts': int(ts), 'event': event, 'text': message})
        if len(recent) >= 8:
            break

    sandy, bastok, windy, norg = (int(x or 0) for x in row[7:11])
    fame = [{'area': area, 'level': _fame_level(pts)} for area, pts in
            (("San d'Oria", sandy), ('Bastok', bastok), ('Windurst', windy), ('Jeuno', (sandy + bastok + windy) // 2), ('Norg', norg))]
    blob = bytes(row[11] or b'')
    earned = sum(bin(byte).count('1') for byte in blob)
    current = _titles().get(int(row[12] or 0)) if row[12] else None

    quests = _quests(row[1])
    return {
        'fame':            fame,
        'titles':          {'count': earned, 'current': current},
        'recent':          recent,
        'nation_rank':     int(ranks[nation] or 1) if nation < 3 else None,
        'rank_points':     int(row[6] or 0),
        'missions':        _missions(row[2], nation, bot_lines),
        'quests':          quests,
        'quests_completed': sum(q['completed'] for q in quests),
        'crafts':          crafts,
    }
