"""Site-wide search: the search bar under the header (shell.js) and its
results page (search.html). 2026-12-06: "turn our search bar at the top into
a huge database search including adventurers, items, missions, linkshells
etc to really give our website an all-in-one feel".

One query, every kind of thing the site knows about, grouped:
  adventurers  the bots (bots._directory_all), online first
  linkshells   social, endgame and player-founded shells
  items        everything in item_basic, gear names from ShiningFantasia
  monsters     every open-world mob that drops something, NMs and HNMs too
  zones        open-world areas, with who's there now
  battlefields the scripted fights (scripts/battlefields)
  missions     nation, Zilart, Promathia, Aht Urhgan, Goddess
  quests       the 75-era quest logs
  pages        the site's own pages

Plus the database pages a result opens: an item (/api/db/item/<id>: what it
is, where it comes from, who carries it), a monster (/api/db/mob/<id>), a
zone (/api/db/zone/<id>) and a mission or quest (/api/db/story/...: who's
done it).

The game data is read once (a few seconds - warmed in a thread at start-up);
the live parts (adventurers, linkshells, who's done what) are re-read every
minute or so.
"""
import os
import re
import struct
import threading
import time

from flask import Blueprint, abort, jsonify, request

from db import get_connection
import bots as bots_module
import testers
import linkshells as ls_module
import nm_index
import progress

search = Blueprint('search', __name__)

_HERE = os.path.dirname(os.path.abspath(__file__))
_ROOT = os.path.normpath(os.path.join(_HERE, '..', '..'))
_BATTLEFIELDS = os.path.join(_ROOT, 'scripts', 'battlefields')
_ZONE_DATA = os.path.join(_ROOT, 'data', 'zones')

MAX_GEAR_LEVEL = 75    # the era's cap: gear above it isn't in the game here
MAX_MOB_LEVEL = 90
PER_GROUP = 6          # the bar's dropdown: this many of each kind
PAGE_LIMIT = 60        # the results page: this many of each kind
LIVE_SEC = 60          # adventurers, linkshells
STORY_SEC = 600        # who's done which mission / quest

JOBS = ['', 'WAR', 'MNK', 'WHM', 'BLM', 'RDM', 'THF', 'PLD', 'DRK', 'BST', 'BRD', 'RNG', 'SAM', 'NIN', 'DRG',
        'SMN', 'BLU', 'COR', 'PUP', 'DNC', 'SCH', 'GEO', 'RUN']
SLOTS = [(0x0001, 'Main'), (0x0002, 'Sub'), (0x0004, 'Ranged'), (0x0008, 'Ammo'), (0x0010, 'Head'),
         (0x0020, 'Body'), (0x0040, 'Hands'), (0x0080, 'Legs'), (0x0100, 'Feet'), (0x0200, 'Neck'),
         (0x0400, 'Waist'), (0x1800, 'Earring'), (0x6000, 'Ring'), (0x8000, 'Back')]

# Storylines and quest logs of the 75 era (the rest aren't played here).
MISSION_AREAS = ['sandoria', 'bastok', 'windurst', 'zilart', 'cop', 'toau', 'wotg']
QUEST_AREAS = ['sandoria', 'bastok', 'windurst', 'jeuno', 'otherAreas', 'outlands', 'ahtUrhgan', 'crystalWar']

# The site's own pages: (title, url, what it's for - searched too).
PAGES = [
    ('Adventurer directory', 'bots.html', 'every adventurer, filter by job, level, role, nation'),
    ('Friendships', 'friends.html', 'who is friends with whom'),
    ('Bazaar', 'bazaar.html', 'augmented gear for sale, market, buy'),
    ('Linkshells & live raids', 'linkshells.html', 'social and endgame linkshells, raids happening now'),
    ('Loot priorities', 'loot-priorities.html', 'endgame drop job order'),
    ('Battlefields', 'battlefields.html', 'bcnm ksnm burning circle fights, records, crates'),
    ('Hunt board', 'hunts.html', 'notorious monster camps, nm kills, hnm windows, claims'),
    ('Spotlight', 'index.html', 'home, live camera, featured adventurer'),
    ('Chronicle', 'chronicle.html', 'news, daily awards, what happened today'),
    ("Who's online", 'world.html', 'online now, zones, population'),
    ('Leaderboards', 'leaderboards.html', 'rankings, top adventurers, records'),
    ('Hall of Fame', 'hall-of-fame.html', 'first to each milestone, medals'),
    ('Fun facts', 'fun-facts.html', 'records, most liked, unluckiest'),
    ('Jobs', 'jobs.html', 'job population, roles'),
    ('Changes', 'changes.html', 'changelog, patch notes, updates'),
    ('Rules', 'rules.html', 'server rules'),
    ('About', 'about.html', 'about mimicxi, faq'),
    ('Join', 'join.html', 'how to play, install, connect'),
    ('My bots', 'my-bots.html', 'your bots, sponsor'),
    ('Create a bot', 'create-bot.html', 'make a new bot'),
    ('Account', 'account.html', 'your account, shards, wallet, shop'),
]

# Zone names as players write them (the data's folder names drop the apostrophes).
_ZONE_FIX = [("dOria", "d'Oria"), ('RuLude', "Ru'Lude"), ('RuAun', "Ru'Aun"), ('FeiYin', "Fei'Yin"),
             ('AlTaieu', "Al'Taieu"), ('RoMaeve', "Ro'Maeve"), ('HuXzoi', "Hu'Xzoi"), ('RuHmet', "Ru'Hmet"),
             ('LaTheine', 'La Theine'), ('AlZahbi', 'Al Zahbi'), ('ZiTah', "Zi'Tah"), ('LiTelor', "Li'Telor"),
             ('MuluPaghu', 'Mulu Paghu'), ('QuBia', "Qu'Bia"), ('VahzlTower', 'Vahzl Tower'),
             ('Ifrits_Cauldron', "Ifrit's Cauldron"), ('Garlaige', 'Garlaige'), ('Tahrongi', 'Tahrongi'),
             ('Oztroja', 'Oztroja'), ('Qufim', 'Qufim'), ('Ordelles', "Ordelle's"), ('Gustav', 'Gustav'),
             ('Kings_Tomb', "King's Tomb"), ('Kuftal', 'Kuftal'), ('Sacrarium', 'Sacrarium'),
             ('Rabao', 'Rabao'), ('Arrapago', 'Arrapago'), ('Halvung', 'Halvung')]


def zone_label(raw):
    name = raw or 'Unknown'
    for a, b in _ZONE_FIX:
        name = name.replace(a, b)
    return name.replace('_', ' ')


# ── matching ─────────────────────────────────────────────────────────────

_NON_WORD = re.compile(r"[^a-z0-9]+")


def norm(text):
    """Lower case, apostrophes gone, anything else not a letter or digit a space."""
    return ' '.join(_NON_WORD.sub(' ', str(text or '').lower().replace("'", '')).split())


def _keys(text):
    k = norm(text)
    return k, k.replace(' ', '')


def score(q, keys, extra=''):
    """How well the query fits (lower is better), or None. keys: (spaced, compact)."""
    spaced, compact = keys
    if not q:
        return None
    if spaced == q:
        return 0
    if spaced.startswith(q):
        return 1
    if (' ' + q) in (' ' + spaced):
        return 2
    qc = q.replace(' ', '')
    if compact.startswith(qc):
        return 3
    if q in spaced or (len(qc) >= 3 and qc in compact):
        return 4
    # every word somewhere (out of order: "boots leaping", "ouryu cop")
    words = q.split()
    if len(words) > 1:
        hay = spaced + ' ' + extra
        if all(w in hay for w in words):
            return 5
    elif extra and len(q) >= 3 and (' ' + q) in (' ' + extra):
        return 6  # its zone, family, storyline...
    return None


# ── the game data (read once) ─────────────────────────────────────────────

_lock = threading.Lock()
_static = None
_sf_detail = None  # app._sf_item_detail (set by configure: the gear names and stat text)
_sf_bulk = None    # app._load_sf_bulk (the raw ShiningFantasia entries: names, fast)


def configure(sf_detail, sf_bulk=None):
    global _sf_detail, _sf_bulk
    _sf_detail, _sf_bulk = sf_detail, sf_bulk


def _sf_name(bulk, item_id):
    et = (bulk.get(item_id) or {}).get('englishText')
    return et[0] if isinstance(et, list) and et and isinstance(et[0], str) else None


_SMALL = {'a', 'an', 'and', 'at', 'for', 'from', 'in', 'of', 'on', 'or', 'the', 'to', 'with'}


def _title(label):
    words = label.split(' ')
    return ' '.join(w.lower() if i and w.lower() in _SMALL else w for i, w in enumerate(words))


def _slot_name(mask):
    for bit, name in SLOTS:
        if mask & bit:
            return name
    return None


def _jobs_of(mask):
    return [JOBS[j] for j in range(1, len(JOBS)) if mask & (1 << (j - 1))]


def _jobs_text(jobs):
    if not jobs:
        return ''
    if len(jobs) >= 15:
        return 'All jobs'
    return ' '.join(jobs) if len(jobs) <= 6 else ' '.join(jobs[:5]) + ' +%d' % (len(jobs) - 5)


def _items(cur):
    cur.execute('SELECT b.itemid, b.name, b.flags, b.stackSize, e.level, e.slot, e.jobs FROM item_basic b '
                'LEFT JOIN item_equipment e ON e.itemId = b.itemid')
    rows = cur.fetchall()
    sources = nm_index.source_items(cur)
    bulk = _sf_bulk() if _sf_bulk else {}
    out = []
    for item_id, raw, flags, stack, level, slot, jobs in rows:
        if not raw or raw.lower() in ('nothing', 'none') or item_id <= 0:
            continue
        if level is not None and level > MAX_GEAR_LEVEL:
            continue
        name = _sf_name(bulk, item_id) or _title(nm_index._item_label(raw))
        flags = int(flags or 0)
        src = sources.get(item_id) or {}
        gear = level is not None
        bits = []
        if gear:
            jl = _jobs_of(int(jobs or 0))
            bits.append(('Lv.%d ' % level if level else '') + (_slot_name(int(slot or 0)) or 'Gear'))
            if jl:
                bits.append(_jobs_text(jl))
        else:
            bits.append('Item')
        if flags & 0x8000:
            bits.append('Rare')
        if flags & 0x4000:
            bits.append('Ex')
        n_src = len(src.get('nms') or []) + len(src.get('battlefields') or [])
        out.append({'id': item_id, 'name': name, 'sub': ' · '.join(bits), 'gear': gear, 'sources': n_src,
                    'keys': _keys(name)})
    return out


def _mobs(cur, zones):
    cur.execute('SELECT zoneid, name FROM zone_settings')
    zone_ids = {(name or '').lower(): zid for zid, name in cur.fetchall()}
    nm_index.source_items(cur)
    mobs = nm_index._source_mobs or nm_index._build(zone_ids, want_all=True, scripted=True)
    seen = {}
    for e in mobs:
        key = (e['name'].lower(), e['zone_id'])
        if key in seen or e['zone_id'] not in zones or e['min'] > MAX_MOB_LEVEL:
            continue  # (another spawn of it; or not of this era: Escha, Voidwatch, Lv.125 NMs)
        zone = zones[e['zone_id']]['name']
        lv = 'Lv.%d' % e['min'] if e['min'] == e['max'] else 'Lv.%d-%d' % (e['min'], e['max'])
        kind = 'HNM' if e.get('scripted') else 'NM' if e['nm'] else None
        seen[key] = {'id': e['id'], 'name': e['name'], 'zone': zone, 'zone_id': e['zone_id'], 'nm': bool(e['nm']),
                     'kind': kind, 'sub': ' · '.join(x for x in (kind, lv, zone) if x),
                     'drops': len(e['drops']), 'keys': _keys(e['name']), 'extra': norm(zone)}
    return list(seen.values())


def _zones(cur):
    import yaml
    cur.execute('SELECT zoneid, name FROM zone_settings')
    # (folder names don't always match: Promyvion-Holla is promyvion_holla)
    folders = {re.sub(r'[^a-z0-9]', '', f.lower()): f for f in os.listdir(_ZONE_DATA)}
    out = []
    for zid, raw in cur.fetchall():
        if not raw or zid <= 0 or zid >= 289 or raw.lower().startswith(('abyssea', 'unknown', 'residential', 'mog_garden')):
            continue
        path = os.path.join(_ZONE_DATA, folders.get(re.sub(r'[^a-z0-9]', '', raw.lower()), raw), 'zone.yaml')
        kind = None
        try:
            with open(path, encoding='utf-8') as f:
                types = (yaml.load(f, Loader=nm_index._Loader) or {}).get('type')
            types = set(nm_index._as_list(types))
            kind = 'City' if 'city' in types else 'Dungeon' if 'dungeon' in types else 'Outdoors' if 'outdoors' in types else None
        except OSError:
            pass
        if kind is None:
            continue
        name = zone_label(raw)
        out.append({'id': zid, 'raw': raw, 'name': name, 'sub': kind, 'keys': _keys(name)})
    return out


def _battlefields():
    out = []
    try:
        zones = sorted(os.listdir(_BATTLEFIELDS))
    except OSError:
        return out
    for zone in zones:
        folder = os.path.join(_BATTLEFIELDS, zone)
        if not os.path.isdir(folder):
            continue
        for fname in sorted(os.listdir(folder)):
            if not fname.endswith('.lua'):
                continue
            try:
                with open(os.path.join(folder, fname), encoding='utf-8', errors='replace') as f:
                    text = f.read(6000)
            except OSError:
                continue
            head = [l[2:].strip() for l in text.splitlines()[:6]
                    if l.startswith('-- ') and not l.startswith('---') and not l[3:].startswith('!')]
            tagged = {h.split(':', 1)[0].strip().lower(): h.split(':', 1)[1].strip() for h in head
                      if ':' in h and h.split(':', 1)[0].strip().lower() in ('name', 'area')}
            plain = [h for h in head if h.split(':', 1)[0].strip().lower() not in ('name', 'area')]
            name = tagged.get('name') or (plain[0] if plain else fname[:-4].replace('_', ' ').title())
            about = '' if 'name' in tagged else (plain[1] if len(plain) > 1 else '')
            cap = re.search(r'levelCap\s*=\s*(\d+)', text)
            where = zone_label(zone)
            bits = [where] + (['Lv.%s cap' % cap.group(1)] if cap and cap.group(1) != '0' else [])
            if about and about.lower() != where.lower():
                bits.insert(0, about)
            out.append({'name': name, 'zone': where, 'sub': ' · '.join(bits), 'keys': _keys(name),
                        'extra': norm(where + ' ' + about)})
    return out


def _story():
    names = progress.names()
    numbers = progress.mission_numbers()
    logs = dict(progress.MISSION_LOGS)
    missions, seen = [], set()
    for area in MISSION_AREAS:
        for mid, name in names['missions'].get(area, {}).items():
            if not name or name == 'None' or mid >= 65535:
                continue
            name = re.sub(r'(?<=[a-z])\d$', '', name)  # ('The Emissary Sandoria2': a second leg)
            if (area, name) in seen:
                continue
            seen.add((area, name))
            no = numbers.get(area, {}).get(name)
            line = logs.get(area, area)
            missions.append({'area': area, 'id': mid, 'name': name, 'number': no, 'line': line,
                             'sub': line + (' ' + no if no else ''), 'keys': _keys(name),
                             'extra': norm(line + ' ' + (no or '') + ' ' + {'zilart': 'zm rotz', 'cop': 'cop promathia',
                                                                              'toau': 'toau', 'wotg': 'wotg'}.get(area, ''))})
    areas = dict(progress.QUEST_AREAS)
    quests = []
    for area in QUEST_AREAS:
        for qid, name in names['quests'].get(area, {}).items():
            if not name or qid >= 256:
                continue
            quests.append({'area': area, 'id': qid, 'name': name, 'sub': areas.get(area, area) + ' quest',
                           'keys': _keys(name), 'extra': norm(areas.get(area, area))})
    return missions, quests


def _pages():
    return [{'name': t, 'url': u, 'sub': d, 'keys': _keys(t), 'extra': norm(d)} for t, u, d in PAGES]


def static_index():
    """The game data, read once (restart the site after data changes)."""
    global _static
    with _lock:
        if _static is not None:
            return _static
        started = time.time()
        conn = get_connection()
        cur = conn.cursor()
        try:
            missions, quests = _story()
            built = {
                'items': _items(cur),
                'zones': _zones(cur),
                'battlefields': _battlefields(),
                'missions': missions,
                'quests': quests,
                'pages': _pages(),
            }
        finally:
            cur.close()
            conn.close()
        built['zone_by_id'] = {z['id']: z for z in built['zones']}
        conn = get_connection()
        cur = conn.cursor()
        try:
            built['monsters'] = _mobs(cur, built['zone_by_id'])
        finally:
            cur.close()
            conn.close()
        built['mobs_by_zone'] = {}
        for m in built['monsters']:
            built['mobs_by_zone'].setdefault(m['zone_id'], []).append(m)
        print('[search] index built in %.1fs: %s' % (time.time() - started,
              ', '.join('%d %s' % (len(v), k) for k, v in built.items() if isinstance(v, list))))
        _static = built
        return built


def warm():
    threading.Thread(target=static_index, daemon=True, name='search-index').start()


# ── the live parts ────────────────────────────────────────────────────────

def _testers():
    """Test bots' charids: never in the search or its pages (2026-12-06)."""
    conn = get_connection()
    cur = conn.cursor()
    try:
        return testers.tester_ids(cur)
    finally:
        cur.close()
        conn.close()


def _adventurers():
    skip = _testers()
    return [b for b in bots_module._directory_all() if b['charid'] not in skip]


# Item text from ShiningFantasia: escaped line breaks, the game's element
# icons (an element then +N: resistance to it) and full-width range marks.
_BS = chr(92)
_ELEMENTS = {'EF1F': 'Fire', 'EF20': 'Ice', 'EF21': 'Wind', 'EF22': 'Earth',
             'EF23': 'Lightning', 'EF24': 'Water', 'EF25': 'Light', 'EF26': 'Dark'}


def clean_text(text):
    text = (text or '').replace(_BS + 'n', '\n')
    for code, name in _ELEMENTS.items():
        text = text.replace(_BS + 'u' + code, '[[' + name + ']]')
        text = text.replace(chr(int(code, 16)), '[[' + name + ']]')
    text = text.replace(chr(0x301C), '-').replace(chr(0x21D2), '->').replace(chr(0x21D4), '<->')
    text = re.sub(re.escape(_BS) + 'u[0-9A-Fa-f]{4}', '', text)
    return re.sub(r' {2,}', ' ', text).strip()


# The item card as the game shows it: "[Legs]All Races", "(Club)", "Lv.75 WAR/MNK".
_SLOT_TAGS = {'MAIN': 'Main', 'SUB': 'Sub', 'RANGED': 'Range', 'AMMO': 'Ammo', 'HEAD': 'Head', 'BODY': 'Body',
              'HANDS': 'Hands', 'LEGS': 'Legs', 'FEET': 'Feet', 'NECK': 'Neck', 'WAIST': 'Waist',
              'EAR1': 'Ear', 'EAR2': 'Ear', 'RING1': 'Ring', 'RING2': 'Ring', 'BACK': 'Back'}
_SKILLS = {1: 'Hand-to-Hand', 2: 'Dagger', 3: 'Sword', 4: 'Great Sword', 5: 'Axe', 6: 'Great Axe', 7: 'Scythe',
           8: 'Polearm', 9: 'Katana', 10: 'Great Katana', 11: 'Club', 12: 'Staff', 25: 'Archery',
           26: 'Marksmanship', 27: 'Throwing', 41: 'Stringed Instrument', 42: 'Wind Instrument'}
_RACES = [('Hume', {'HUME_M', 'HUME_F'}), ('Elvaan', {'ELVAAN_M', 'ELVAAN_F'}), ('Tarutaru', {'TARU_M', 'TARU_F'}),
          ('Mithra', {'MITHRA'}), ('Galka', {'GALKA'})]
_RACE_ONE = {'HUME_M': 'Hume Male', 'HUME_F': 'Hume Female', 'ELVAAN_M': 'Elvaan Male', 'ELVAAN_F': 'Elvaan Female',
             'TARU_M': 'Tarutaru Male', 'TARU_F': 'Tarutaru Female', 'MITHRA': 'Mithra', 'GALKA': 'Galka'}


def races_text(races):
    have = set(races or [])
    if not have or len(have) >= 8:
        return 'All Races'
    out = []
    for name, pair in _RACES:
        if pair <= have:
            out.append(name)
            have -= pair
    out += [_RACE_ONE.get(r, r) for r in sorted(have)]
    return ' '.join(out)

_live = {'at': 0, 'shells': None}
_story_done = {'at': 0, 'data': None}


def _shells():
    now = time.time()
    if _live['shells'] is None or now - _live['at'] >= LIVE_SEC:
        conn = get_connection()
        cur = conn.cursor()
        try:
            reg = ls_module._registry(cur)
        finally:
            cur.close()
            conn.close()
        rows = []
        for s in reg.values():
            members = len(s.get('members') or {})
            if members < 1:
                continue
            kind = 'Player linkshell' if s.get('player') else 'Endgame linkshell' if s.get('kind') == 'endgame' else 'Social linkshell'
            rows.append({'id': s['id'], 'name': s['name'], 'kind': s.get('kind'), 'members': members,
                         'sub': '%s · %d member%s' % (kind, members, '' if members == 1 else 's'), 'keys': _keys(s['name'])})
        _live['shells'], _live['at'] = rows, now
    return _live['shells']


def _story_completions():
    """{('mission'|'quest', area, id): set(charids)} for the bots: their mission
    and quest logs, plus the storylines bots count themselves ('[WB]ML_<line>'
    - the engine never marks Promathia's done; worldbots_quests.lua)."""
    now = time.time()
    if _story_done['data'] is not None and now - _story_done['at'] < STORY_SEC:
        return _story_done['data']
    s = static_index()
    log_index = {a: i for i, (a, _) in enumerate(progress.MISSION_LOGS)}
    quest_index = {a: i for i, (a, _) in enumerate(progress.QUEST_AREAS)}
    # A bot-counted storyline's missions in order (by number): the first N are done.
    order = {}
    for m in s['missions']:
        if m['area'] in progress.BOT_LINES and m['number']:
            key = tuple(int(x) for x in m['number'].split('-'))
            order.setdefault(m['area'], []).append((key, m['id']))
    for area in order:
        order[area] = [mid for _, mid in sorted(order[area])]
    done = {}
    conn = get_connection()
    cur = conn.cursor()
    try:
        cur.execute('SELECT c.charid, c.nation, c.missions, c.quests FROM chars c JOIN world_bots w ON w.charid = c.charid')
        skip = testers.tester_ids(cur)
        rows = [r for r in cur.fetchall() if r[0] not in skip]
        cur.execute("SELECT charid, varname, value FROM char_vars WHERE varname IN (%s)"
                    % ','.join('?' * len(progress.BOT_LINES)), tuple('[WB]ML_' + k for k in progress.BOT_LINES))
        counters = {}
        for cid, var, value in cur.fetchall():
            counters.setdefault(cid, {})[var[7:]] = int(value or 0)
    finally:
        cur.close()
        conn.close()
    for cid, nation, mblob, qblob in rows:
        mblob, qblob = bytes(mblob or b''), bytes(qblob or b'')
        for area in MISSION_AREAS:
            i = log_index[area]
            if i <= 2 and i != nation:
                continue
            chunk = mblob[i * 70:(i + 1) * 70]
            if len(chunk) == 70:
                for mid in range(64):
                    if chunk[6 + mid]:
                        done.setdefault(('mission', area, mid), set()).add(cid)
            n = counters.get(cid, {}).get(area, 0)
            for mid in order.get(area, [])[:n]:
                done.setdefault(('mission', area, mid), set()).add(cid)
        for area in QUEST_AREAS:
            i = quest_index[area]
            chunk = qblob[i * 64:(i + 1) * 64]
            if len(chunk) < 64:
                continue
            for qid in range(256):
                if chunk[32 + qid // 8] >> (qid % 8) & 1:
                    done.setdefault(('quest', area, qid), set()).add(cid)
    _story_done['data'], _story_done['at'] = done, now
    return done


# ── searching ─────────────────────────────────────────────────────────────

def _bot_row(b):
    job = '%s%d' % (b['main_abbr'], b['main_level']) + ('/%s%d' % (b['sub_abbr'], b['sub_level']) if b.get('sub_abbr') else '')
    shell = (b.get('ls_endgame') or b.get('ls_social') or {}).get('name')
    return {'id': b['charid'], 'name': b['name'], 'url': 'bot.html?id=%d' % b['charid'],
            'sub': ' · '.join(x for x in (job, shell, (b.get('status') or {}).get('text')) if x),
            'race': b.get('race'), 'face': b.get('face'), 'online': bool(b.get('online')), 'job': b['main_abbr']}


def _rank(rows, q, tiebreak, limit):
    hits = []
    for r in rows:
        sc = score(q, r['keys'], r.get('extra', ''))
        if sc is not None:
            hits.append((sc, tiebreak(r), r))
    hits.sort(key=lambda h: (h[0], h[1]))
    return len(hits), [h[2] for h in hits[:limit]]


def _public(r, url, **more):
    out = {k: v for k, v in r.items() if k not in ('keys', 'extra', 'raw')}
    out['url'] = url
    out.update(more)
    return out


def run_search(q, kinds=None, limit=PER_GROUP):
    q = norm(q)
    if len(q) < 2:
        return []
    s = static_index()
    groups = []

    def want(kind):
        return not kinds or kind in kinds

    if want('adventurers'):
        bots = [dict(b, keys=_keys(b['name'])) for b in _adventurers()]
        total, hits = _rank(bots, q, lambda b: (not b.get('online'), -b['main_level'], b['name']), limit)
        groups.append(('adventurers', 'Adventurers', total, [_bot_row(b) for b in hits]))
    if want('linkshells'):
        total, hits = _rank(_shells(), q, lambda r: (r['kind'] != 'endgame', -r['members'], r['name']), limit)
        groups.append(('linkshells', 'Linkshells', total, [_public(r, 'linkshell.html?id=%d' % r['id']) for r in hits]))
    if want('items'):
        total, hits = _rank(s['items'], q, lambda r: (not r['gear'] and not r['sources'], len(r['name']), r['name']), limit)
        groups.append(('items', 'Items', total, [_public(r, 'item.html?id=%d' % r['id'], icon='/item-icon/%d' % r['id'])
                                                 for r in hits]))
    if want('monsters'):
        total, hits = _rank(s['monsters'], q, lambda r: (not r['nm'], r['name'], r['zone']), limit)
        groups.append(('monsters', 'Monsters', total, [_public(r, 'mob.html?id=%d' % r['id']) for r in hits]))
    if want('zones'):
        total, hits = _rank(s['zones'], q, lambda r: r['name'], limit)
        groups.append(('zones', 'Zones', total, [_public(r, 'zone.html?id=%d' % r['id']) for r in hits]))
    if want('battlefields'):
        from urllib.parse import quote
        total, hits = _rank(s['battlefields'], q, lambda r: r['name'], limit)
        groups.append(('battlefields', 'Battlefields', total,
                       [_public(r, 'battlefields.html?q=%s' % quote(r['name'])) for r in hits]))
    if want('missions') or want('quests'):
        done = _story_completions()
        for kind, label in (('missions', 'Missions'), ('quests', 'Quests')):
            if not want(kind):
                continue
            total, hits = _rank(s[kind], q, lambda r: (r['area'], r['id']), limit)
            one = kind[:-1]
            groups.append((kind, label, total, [
                _public(r, 'story.html?kind=%s&area=%s&id=%d' % (one, r['area'], r['id']),
                        done=len(done.get((one, r['area'], r['id']), ()))) for r in hits]))
    if want('pages'):
        total, hits = _rank(s['pages'], q, lambda r: r['name'], limit)
        groups.append(('pages', 'Pages', total, [_public(r, r['url']) for r in hits]))
    return [{'kind': k, 'label': l, 'total': t, 'results': r} for k, l, t, r in groups if t]


@search.route('/api/search')
def api_search():
    q = (request.args.get('q') or '').strip()[:60]
    kinds = {k for k in (request.args.get('type') or '').split(',') if k}
    full = request.args.get('full') == '1'
    limit = PAGE_LIMIT if full else PER_GROUP
    groups = run_search(q, kinds or None, limit)
    # (the best single hit, for Enter in the bar: an exact name)
    best = None
    nq = norm(q)
    for g in groups:
        for r in g['results'][:1]:
            if norm(r['name']) == nq:
                best = r['url']
                break
        if best:
            break
    return jsonify({'q': q, 'groups': groups, 'best': best, 'ready': _static is not None})


# ── database pages ────────────────────────────────────────────────────────

def _with_cursor(fn):
    conn = get_connection()
    cur = conn.cursor()
    try:
        return fn(cur)
    finally:
        cur.close()
        conn.close()


_item_cache = {}


@search.route('/api/db/item/<int:item_id>')
def api_item(item_id):
    hit = _item_cache.get(item_id)
    if hit and time.time() - hit[0] < 60:
        return jsonify(hit[1])

    def load(cur):
        cur.execute('SELECT b.name, b.flags, b.stackSize, b.BaseSell, e.level, e.slot, e.jobs, e.ilevel '
                    'FROM item_basic b LEFT JOIN item_equipment e ON e.itemId = b.itemid WHERE b.itemid = ?', (item_id,))
        row = cur.fetchone()
        if not row:
            return None
        raw, flags, stack, sell, level, slot, jobs, ilvl = row
        detail = (_sf_detail(item_id) if _sf_detail else None) or {}
        flags = int(flags or 0)
        name = detail.get('name') or nm_index._item_label(raw)
        out = {
            'id': item_id, 'name': name, 'icon': '/item-icon/%d' % item_id,
            'description': clean_text(detail.get('description')),
            'races': races_text((detail.get('_raw') or {}).get('races')),
            'slot_tag': ' '.join(dict.fromkeys(_SLOT_TAGS.get(x, x.title()) for x in ((detail.get('_raw') or {}).get('slots') or []))) or None,
            'rare': bool(flags & 0x8000), 'ex': bool(flags & 0x4000),
            'stack': int(stack or 1), 'sell': int(sell or 0),
            'gear': level is not None, 'level': int(level or 0), 'ilevel': int(ilvl or 0),
            'slot': _slot_name(int(slot or 0)) if level is not None else None,
            'jobs': _jobs_of(int(jobs or 0)) if level is not None else [],
        }
        zones = static_index()['zone_by_id']
        if detail.get('jobs'):
            out['jobs'] = list(detail['jobs'])
        cur.execute('SELECT skill FROM item_weapon WHERE itemId = ?', (item_id,))
        w = cur.fetchone()
        out['skill'] = _SKILLS.get(int(w[0] or 0)) if w else None
        src = nm_index.source_items(cur).get(item_id) or {}
        out['drops'] = [dict(n, url='mob.html?id=%d' % n['id'], zone=(zones.get(n['zone_id']) or {}).get('name') or n['zone'])
                        for n in (src.get('nms') or [])[:40]]
        out['drops_more'] = max(0, len(src.get('nms') or []) - 40)
        out['battlefields'] = [dict(b, zone=zone_label(b['zone'].replace(' ', '_'))) for b in (src.get('battlefields') or [])]
        # Who carries one: bots, worn first.
        cur.execute('SELECT i.charid, c.charname, SUM(i.quantity), MAX(e.slotid IS NOT NULL), s.mjob, s.mlvl '
                    'FROM char_inventory i JOIN world_bots w ON w.charid = i.charid JOIN chars c ON c.charid = i.charid '
                    'LEFT JOIN char_stats s ON s.charid = i.charid '
                    'LEFT JOIN char_equip e ON e.charid = i.charid AND e.containerid = i.location AND e.slotid = i.slot '
                    'WHERE i.itemId = ? GROUP BY i.charid ORDER BY MAX(e.slotid IS NOT NULL) DESC, s.mlvl DESC LIMIT 400',
                    (item_id,))
        skip = testers.tester_ids(cur)
        holders = [{'id': cid, 'name': nm, 'qty': int(q or 1), 'worn': bool(worn),
                    'job': '%s%d' % (JOBS[mj] if mj and mj < len(JOBS) else '?', ml or 0)}
                   for cid, nm, q, worn, mj, ml in cur.fetchall() if cid not in skip]
        out['holders_total'] = len(holders)
        out['worn_total'] = sum(1 for h in holders if h['worn'])
        out['holders'] = holders[:30]
        cur.execute('SELECT COUNT(*), MIN(price) FROM world_bazaar_listings WHERE itemid = ? AND status = 0', (item_id,))
        n, low = cur.fetchone()
        out['bazaar'] = {'listings': int(n or 0), 'lowest': int(low) if low else None}
        return out

    data = _with_cursor(load)
    if data is None:
        abort(404)
    _item_cache[item_id] = (time.time(), data)
    return jsonify(data)


@search.route('/api/db/mob/<int:mob_id>')
def api_mob(mob_id):
    card = bots_module._with_connection(lambda cur: bots_module._mob_card(cur, mob_id))
    if card is None:
        abort(404)
    s = static_index()
    entry = next((m for m in s['monsters'] if m['id'] == mob_id), None)
    out = dict(card)
    if entry:
        out['zone'], out['zone_id'], out['kind'] = entry['zone'], entry['zone_id'], entry['kind']
        out['elsewhere'] = [_public(m, 'mob.html?id=%d' % m['id']) for m in s['monsters']
                            if m['name'].lower() == entry['name'].lower() and m['id'] != mob_id][:20]
    return jsonify(out)


@search.route('/api/db/zone/<int:zone_id>')
def api_zone(zone_id):
    s = static_index()
    z = s['zone_by_id'].get(zone_id)
    if z is None:
        abort(404)
    here = _keys(z['raw'].replace('_', ''))[1]
    bots = [_bot_row(b) for b in _adventurers()
            if b.get('online') and _keys((b.get('zone') or '').replace(' ', ''))[1] == here]
    mobs = sorted(s['mobs_by_zone'].get(zone_id, []), key=lambda m: (not m['nm'], m['name']))
    return jsonify({'id': zone_id, 'name': z['name'], 'kind': z['sub'], 'adventurers': bots,
                    'monsters': [_public(m, 'mob.html?id=%d' % m['id']) for m in mobs],
                    'battlefields': [b['name'] for b in s['battlefields'] if b['zone'] == z['name']]})


@search.route('/api/db/story/<kind>/<area>/<int:sid>')
def api_story(kind, area, sid):
    if kind not in ('mission', 'quest'):
        abort(404)
    s = static_index()
    entry = next((r for r in s[kind + 's'] if r['area'] == area and r['id'] == sid), None)
    if entry is None:
        abort(404)
    done = _story_completions().get((kind, area, sid), set())
    dir_rows = {b['charid']: b for b in _adventurers()}
    bots = sorted((_bot_row(dir_rows[c]) for c in done if c in dir_rows), key=lambda b: b['name'])
    # (its neighbours in the storyline, for prev / next)
    same = [r for r in s[kind + 's'] if r['area'] == area]
    if kind == 'mission':
        same.sort(key=lambda r: tuple(int(x) for x in (r['number'] or '99-99').split('-')))
    else:
        same.sort(key=lambda r: r['id'])
    i = same.index(entry)
    near = lambda r: r and {'name': r['name'], 'number': r.get('number'),
                            'url': 'story.html?kind=%s&area=%s&id=%d' % (kind, area, r['id'])}
    return jsonify({'kind': kind, 'name': entry['name'], 'line': entry.get('line') or entry['sub'],
                    'number': entry.get('number'), 'done_total': len(done), 'adventurers': bots,
                    'bots_total': len(dir_rows),
                    'prev': near(same[i - 1] if i > 0 else None), 'next': near(same[i + 1] if i + 1 < len(same) else None)})
