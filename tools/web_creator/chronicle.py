"""The world's goings-on for viewers: a news feed, daily awards and the hunt
board - all read from the bots' event log (world_bot_log).

    /chronicle.html                 the news feed and today's awards (site/)
    /hunts.html                     the hunt board (site/)
    GET /api/chronicle/news         headlines from the last two days, newest first
    GET /api/chronicle/awards       today's awards (the last 24 hours)
    GET /api/chronicle/hunts        NM camps now, recent kills and lost claims

Only headline-worthy things make the feed: a party wipe, levels 40+, an NM
beaten that dropped gear, a battlefield won (and what its Armoury Crate gave)
or lost, a new job or second career, friendships and
rivalries, linkshells founded, celebrations and Hall of Fame places. Everyday
things (a gold casket, a level 12) would drown it.
"""
import json
import random
import threading
import time

from flask import Blueprint, jsonify

import hall_of_fame
from db import get_connection

chronicle = Blueprint('chronicle', __name__)

NEWS_WINDOW_SEC  = 48 * 3600
NEWS_SHOWN       = 80
AWARD_WINDOW_SEC = 24 * 3600
CACHE_SEC        = 30
GROUP_SEC        = 120  # NM kills by a party, deaths in a wipe: this close together
WIPE_DEATHS      = 3    # deaths in one zone within GROUP_SEC that make a wipe
NEWS_LEVELS      = (40, 50, 60, 70, 75)
DROP_AFTER_SEC   = 90   # gear obtained this soon after an NM kill counts as its drop
GATHERING_HEADLINE = 3  # attendees before a gathering makes the news

_cache = {}
_lock  = threading.Lock()


def _cached(key, build, ttl=CACHE_SEC):
    now = time.time()
    with _lock:
        hit = _cache.get(key)
        if hit and now - hit[0] < ttl:
            return hit[1]
    conn = get_connection()
    try:
        value = build(conn.cursor())
    finally:
        conn.close()
    with _lock:
        _cache[key] = (now, value)
    return value


def _data(raw):
    try:
        return json.loads(raw) if raw else {}
    except (TypeError, ValueError):
        return {}


def _people(cur, charids):
    """charid -> {'charid', 'name', 'race', 'face'} (avatars and links)."""
    ids = sorted({c for c in charids if c})
    out = {}
    for i in range(0, len(ids), 500):
        chunk = ids[i:i + 500]
        cur.execute('SELECT c.charid, c.charname, cl.race, cl.face FROM chars c LEFT JOIN char_look cl ON cl.charid = c.charid '
                    'WHERE c.charid IN (%s)' % ','.join('?' * len(chunk)), tuple(chunk))
        for cid, name, race, face in cur.fetchall():
            out[cid] = {'charid': cid, 'name': name, 'race': race, 'face': face}
    return out


def _ids_by_name(cur, names):
    """Charids of bots by name (older celebrations kept only names)."""
    names = [n for n in names if n]
    if not names:
        return []
    cur.execute('SELECT c.charid FROM chars c INNER JOIN world_bots w ON w.charid = c.charid WHERE c.charname IN (%s)'
                % ','.join('?' * len(names)), tuple(names))
    return [r[0] for r in cur.fetchall()]


def _names(names):
    names = list(names)
    if len(names) <= 1:
        return ''.join(names)
    return ', '.join(names[:-1]) + ' and ' + names[-1]


def _groups(rows, key):
    """Rows (ts, ...) sorted by ts, grouped when key matches and they're within GROUP_SEC."""
    groups = []
    for row in rows:
        k = key(row)
        if groups and groups[-1]['key'] == k and row[0] - groups[-1]['last'] <= GROUP_SEC:
            groups[-1]['rows'].append(row)
            groups[-1]['last'] = row[0]
        else:
            groups.append({'key': k, 'rows': [row], 'last': row[0]})
    return groups


# ── News ─────────────────────────────────────────────────────────────────────

def _news(cur):
    since = int(time.time()) - NEWS_WINDOW_SEC
    items = []

    def add(ts, kind, text, charids):
        items.append({'ts': ts, 'kind': kind, 'text': text, 'charids': [c for c in charids if c]})

    simple = ('celebrated', 'friends', 'rivals', 'founded', 'unlocked_job', 'second_career', 'feud', 'poached', 'mentoring', 'mentored', 'ls_rivalry', 'ls_truce', 'ls_race')
    cur.execute('SELECT ts, charid, event, message, data FROM world_bot_log WHERE ts >= ? AND event IN (%s) ORDER BY id'
                % ','.join('?' * len(simple)), (since,) + simple)
    for ts, cid, event, message, raw in cur.fetchall():
        d = _data(raw)
        other = d.get('otherId') or d.get('invited_by') or d.get('mentee_id') or d.get('mentor_id')
        others = [other] if other else []
        if event == 'celebrated':
            # Who cheered: by_ids ("12,34"); older ones only name them, at the start of the sentence.
            ids = [int(x) for x in str(d.get('by_ids') or '').split(',') if x.strip().isdigit()]
            if not ids:
                lead = message.split(' cheered ')[0] if ' cheered ' in message else ''
                ids = _ids_by_name(cur, [n.strip() for n in lead.replace(' and ', ', ').split(',')])
            others = ids
        kind = {'celebrated': 'celebration', 'friends': 'friendship', 'rivals': 'rivalry',
                'founded': 'linkshell', 'poached': 'linkshell', 'ls_rivalry': 'ls_rivalry', 'ls_truce': 'linkshell', 'ls_race': 'ls_rivalry', 'mentoring': 'mentor', 'mentored': 'mentor', 'unlocked_job': 'job', 'second_career': 'job', 'feud': 'feud'}[event]
        add(ts, kind, message, [cid] + others)

    # Levels 40+ (the main job's real level).
    cur.execute("SELECT ts, charid, message, data FROM world_bot_log WHERE ts >= ? AND event = 'level_up' "
                "AND JSON_VALUE(data, '$.level') + 0 IN (%s) ORDER BY id" % ','.join(str(l) for l in NEWS_LEVELS), (since,))
    for ts, cid, message, raw in cur.fetchall():
        add(ts, 'level', message, [cid])

    # Wipes: several deaths in one zone at once.
    cur.execute("SELECT ts, charid, data FROM world_bot_log WHERE ts >= ? AND event = 'died' ORDER BY ts", (since,))
    deaths = [(ts, cid, _data(raw)) for ts, cid, raw in cur.fetchall()]
    for g in _groups(deaths, lambda r: r[2].get('zone_id')):
        if len(g['rows']) >= WIPE_DEATHS:
            first = g['rows'][0][2]
            foes = sorted({r[2].get('foe') for r in g['rows'] if r[2].get('foe')})
            people = _people(cur, [r[1] for r in g['rows']])
            names = [people[r[1]]['name'] for r in g['rows'] if r[1] in people]
            add(g['rows'][-1][0], 'wipe', 'A party wiped in {}: {} fell{}'.format(
                first.get('zone') or 'the wilds', _names(names), ' to ' + _names(foes) if foes else ''), [r[1] for r in g['rows']])

    # NMs beaten that dropped gear: who was there, and what they got.
    cur.execute("SELECT ts, charid, data FROM world_bot_log WHERE ts >= ? AND event = 'nm_defeated' ORDER BY ts", (since,))
    kills = [(ts, cid, _data(raw)) for ts, cid, raw in cur.fetchall()]
    if kills:
        cur.execute("SELECT l.ts, l.charid, JSON_VALUE(l.data, '$.item') FROM world_bot_log l "
                    "INNER JOIN item_equipment e ON e.itemId = JSON_VALUE(l.data, '$.item_id') "
                    "WHERE l.ts >= ? AND l.event = 'obtained' ORDER BY l.ts", (since,))
        gear = {}
        for ts, cid, item in cur.fetchall():
            gear.setdefault(cid, []).append((ts, item))
        for g in _groups(kills, lambda r: r[2].get('nm')):
            ids = [r[1] for r in g['rows']]
            got = []
            for cid in dict.fromkeys(ids):
                for ts, item in gear.get(cid, []):
                    if g['rows'][0][0] - 5 <= ts <= g['last'] + DROP_AFTER_SEC:
                        got.append((cid, item))
            if not got:
                continue
            people = _people(cur, ids)
            names = [people[c]['name'] for c in dict.fromkeys(ids) if c in people]
            spoils = '; '.join('{} got the {}'.format(people[c]['name'], item) for c, item in got if c in people)
            add(g['last'], 'nm', '{} defeated {} - {}'.format(_names(names), g['key'], spoils), ids)

    # Battlefields: won (with the Armoury Crate's spoils) or lost.
    for r in _bcnm_finished(cur, since):
        if r['phase'] not in ('won', 'lost'):
            continue
        people = _people(cur, r['members'])
        names = _names([people[c]['name'] for c in r['members'] if c in people])
        where = '{} at {}'.format(r['title'], r['zone']) if r['zone'] else r['title']
        if r['phase'] == 'lost':
            add(r['ended'], 'battlefield', '{} fell in {}'.format(names, where), r['members'])
            continue
        text = '{} won {}'.format(names, where)
        by = {}
        for s in r['spoils']:
            if s['charid'] in people:
                by.setdefault(s['charid'], []).append(s['item'])
        spoils = ['{} got the {}'.format(people[c]['name'], _names(got)) for c, got in by.items()]
        if spoils:
            text += ' - ' + '; '.join(spoils)
        if r['focus'] and not any(s['focus'] for s in r['spoils']):
            text += ' (no {} this time)'.format(r['focus'])
        add(r['ended'], 'battlefield', text, r['members'])

    # Gatherings: one headline each, once a few have turned up.
    cur.execute("SELECT ts, charid, data FROM world_bot_log WHERE ts >= ? AND event = 'gathering' ORDER BY ts", (since,))
    gatherings = {}
    for ts, cid, raw in cur.fetchall():
        d = _data(raw)
        g = gatherings.setdefault(d.get('gathering'), {'name': d.get('name'), 'zone_id': d.get('zone_id'), 'ids': [], 'last': ts})
        g['ids'].append(cid)
        g['last'] = max(g['last'], ts)
    if gatherings:
        cur.execute('SELECT zoneid, name FROM zone_settings')
        zone_names = {z: (n or '').replace('_', ' ') for z, n in cur.fetchall()}
        for g in gatherings.values():
            if len(g['ids']) >= GATHERING_HEADLINE:
                add(g['last'], 'gathering', '{} adventurers gathered for {} in {}'.format(
                    len(g['ids']), g['name'] or 'a gathering', zone_names.get(g['zone_id'], 'town')), g['ids'][:8])

    # Hall of Fame places.
    labels = {}
    for key, title, entries in hall_of_fame.GROUPS:
        for milestone, label in entries:
            labels[milestone] = label if key != 'jobs' else 'First level 75 ' + label
    cur.execute('SELECT ts, charid, charname, milestone, place FROM world_bot_hall_of_fame WHERE ts >= ? AND season = ?',
                (since, hall_of_fame.SEASON))
    for ts, cid, name, milestone, place in cur.fetchall():
        add(ts, 'hall', '{} took {} place in the Hall of Fame: {}'.format(
            name, {1: '1st', 2: '2nd', 3: '3rd'}.get(place, str(place)), labels.get(milestone, milestone)), [cid])

    items.sort(key=lambda i: -i['ts'])
    items = items[:NEWS_SHOWN]
    people = _people(cur, [c for i in items for c in i['charids']])
    for i in items:
        i['people'] = [people[c] for c in dict.fromkeys(i['charids']) if c in people]
        del i['charids']
    return {'items': items, 'crate': _crate_drops(cur, since), 'now': int(time.time())}


@chronicle.route('/api/chronicle/news')
def api_news():
    return jsonify(_cached('news', _news))


# ── Awards ───────────────────────────────────────────────────────────────────

# (key, title, what's counted, unit, quips) - the quip is picked per day.
AWARDS = [
    ('hunter', 'Top Hunter', 'monsters defeated', 'kills',
     ['The local wildlife has filed a complaint.', 'Nothing in the zone is safe.', 'Somebody count the bodies.']),
    ('exp', 'EXP Machine', 'experience earned', 'EXP',
     ['Did they sleep at all?', 'The level cap fears them.', 'Grinding is a lifestyle.']),
    ('deaths', 'Home Point Regular', 'deaths', 'deaths',
     ['The home point crystal knows them by name.', 'Weakness is just a status effect.', 'Raise II on speed dial.']),
    ('nms', 'NM Slayer', 'notorious monsters beaten', 'NMs',
     ['Placeholders tremble.', 'Claim first, ask questions later.', 'Every pop is their pop.']),
    ('social', 'Social Butterfly', 'parties joined or formed', 'parties',
     ['Never met a party they didn\'t like.', 'Their friend list needs a second page.', 'Seeking party, always.']),
    ('unlucky', 'Unluckiest Camper', 'NM camps that came to nothing', 'camps',
     ['Waited all day. Again.', 'The NM was right there. Somebody else claimed it.', 'Patience is a virtue. Supposedly.']),
    ('lucky', 'Lucky Charm', 'gold treasure caskets', 'caskets',
     ['Gold caskets just find them.', 'Is it luck, or is it skill? (It\'s luck.)', 'Buy them a lottery ticket.']),
    ('merchant', 'Merchant of the Day', 'gil from auction house sales', 'gil',
     ['Buy low, sell to bots.', 'The auction house is their second home.', 'Gil is the true endgame.']),
    ('climber', 'Fastest Climber', 'levels gained', 'levels',
     ['Ding, ding, ding.', 'Barely stopped to catch their breath.', 'Look at that EXP bar go.']),
]


def _awards(cur):
    since = int(time.time()) - AWARD_WINDOW_SEC
    q = {
        'hunter':   "SELECT charid, SUM(JSON_VALUE(data, '$.kills')) n FROM world_bot_log WHERE ts >= ? AND event = 'hunt_summary' GROUP BY charid",
        'exp':      "SELECT charid, SUM(JSON_VALUE(data, '$.exp')) n FROM world_bot_log WHERE ts >= ? AND event = 'hunt_summary' GROUP BY charid",
        'deaths':   "SELECT charid, COUNT(*) n FROM world_bot_log WHERE ts >= ? AND event = 'died' GROUP BY charid",
        'nms':      "SELECT charid, COUNT(*) n FROM world_bot_log WHERE ts >= ? AND event = 'nm_defeated' GROUP BY charid",
        'social':   "SELECT charid, COUNT(*) n FROM world_bot_log WHERE ts >= ? AND event IN ('joined', 'formed') GROUP BY charid",
        'unlucky':  "SELECT charid, COUNT(*) n FROM world_bot_log WHERE ts >= ? AND event = 'nm_ended' "
                    "AND JSON_VALUE(data, '$.outcome') IN ('gave up', 'claimed by someone else', 'too crowded') GROUP BY charid",
        'lucky':    "SELECT charid, COUNT(*) n FROM world_bot_log WHERE ts >= ? AND event = 'casket' "
                    "AND JSON_VALUE(data, '$.chest') + 0 = 4 GROUP BY charid",
        'merchant': "SELECT charid, SUM(JSON_VALUE(data, '$.price')) n FROM world_bot_log WHERE ts >= ? AND event = 'ah_sold' GROUP BY charid",
        'climber':  "SELECT charid, COUNT(*) n FROM world_bot_log WHERE ts >= ? AND event = 'level_up' GROUP BY charid",
    }
    day = time.strftime('%Y-%m-%d')
    results, ids = [], []
    for key, title, what, unit, quips in AWARDS:
        cur.execute(q[key] + ' ORDER BY n DESC LIMIT 3', (since,))
        top = [(cid, int(n or 0)) for cid, n in cur.fetchall() if n]
        if not top:
            continue
        ids += [cid for cid, _ in top]
        quip = random.Random(day + key).choice(quips)
        results.append({'key': key, 'title': title, 'what': what, 'unit': unit, 'quip': quip, 'top': top})

    people = _people(cur, ids)
    for r in results:
        r['top'] = [dict(people.get(cid, {'charid': cid, 'name': '?'}), count=n) for cid, n in r['top']]
    return {'awards': results, 'since': since, 'day': day}


@chronicle.route('/api/chronicle/awards')
def api_awards():
    return jsonify(_cached('awards', _awards, ttl=120))


# ── Hunt board ───────────────────────────────────────────────────────────────

CAMP_EVENTS = ('nm_camp', 'nm_ended', 'nm_defeated', 'logged_off', 'died', 'goal_level', 'goal_party', 'goal_shop',
               'goal_ah', 'goal_spells', 'goal_jobs', 'goal_craft', 'goal_home', 'goal_logoff')
HUNT_WINDOW_SEC = 24 * 3600


def _hunts(cur):
    now = int(time.time())
    since = now - HUNT_WINDOW_SEC

    # Camping now: online bots whose latest camp-related event is starting one.
    cur.execute('SELECT l.ts, l.charid, l.event, l.data FROM world_bot_log l '
                'INNER JOIN accounts_sessions s ON s.charid = l.charid '
                'WHERE l.ts >= ? AND l.event IN (%s) ORDER BY l.id' % ','.join('?' * len(CAMP_EVENTS)),
                (now - 3 * 3600,) + CAMP_EVENTS)
    latest = {}
    for ts, cid, event, raw in cur.fetchall():
        latest[cid] = (ts, event, _data(raw))
    camps = {}
    for cid, (ts, event, d) in latest.items():
        if event != 'nm_camp' or not d.get('nm'):
            continue
        camp = camps.setdefault(d['nm'], {'nm': d['nm'], 'zone': d.get('zone'), 'item': d.get('item'),
                                          'method': d.get('method'), 'since': ts, 'campers': []})
        camp['since'] = min(camp['since'], ts)
        camp['item'] = camp['item'] or d.get('item')
        camp['campers'].append(cid)

    # Kills (a party's grouped) and lost claims, last 24 hours.
    cur.execute("SELECT ts, charid, data FROM world_bot_log WHERE ts >= ? AND event = 'nm_defeated' ORDER BY ts", (since,))
    kills = []
    for g in _groups([(ts, cid, _data(raw)) for ts, cid, raw in cur.fetchall()], lambda r: r[2].get('nm')):
        kills.append({'nm': g['key'], 'ts': g['last'], 'by': list(dict.fromkeys(r[1] for r in g['rows']))})
    kills.sort(key=lambda k: -k['ts'])

    cur.execute("SELECT ts, charid, data FROM world_bot_log WHERE ts >= ? AND event = 'nm_ended' "
                "AND JSON_VALUE(data, '$.outcome') = 'claimed by someone else' ORDER BY ts DESC LIMIT 30", (since,))
    lost = [{'ts': ts, 'nm': _data(raw).get('nm'), 'by': [cid]} for ts, cid, raw in cur.fetchall()]

    # The most wanted: camps started and kills, per NM.
    cur.execute("SELECT JSON_VALUE(data, '$.nm') nm, COUNT(*) FROM world_bot_log WHERE ts >= ? AND event = 'nm_camp' "
                "GROUP BY nm ORDER BY 2 DESC LIMIT 12", (since,))
    wanted = [{'nm': nm, 'camps': n} for nm, n in cur.fetchall() if nm]
    killed = {}
    for k in kills:
        killed[k['nm']] = killed.get(k['nm'], 0) + 1
    for w in wanted:
        w['kills'] = killed.get(w['nm'], 0)

    kills = kills[:40]
    people = _people(cur, [c for camp in camps.values() for c in camp['campers']] +
                     [c for k in kills for c in k['by']] + [c for l in lost for c in l['by']])
    for camp in camps.values():
        camp['campers'] = [people[c] for c in camp['campers'] if c in people]
    for entry in kills + lost:
        entry['by'] = [people[c] for c in entry['by'] if c in people]

    return {'camps': sorted(camps.values(), key=lambda c: (-len(c['campers']), c['since'])),
            'kills': kills, 'lost': lost, 'wanted': wanted, 'now': now}


@chronicle.route('/api/chronicle/hunts')
def api_hunts():
    return jsonify(_cached('hunts', _hunts))


# ── Gatherings and feuds (the Chronicle's sidebar) ───────────────────────────
# The timetable mirrors worldbots_social.lua: the Jeuno social every three
# hours in Lower Jeuno; each linkshell's meeting once a day, its hour
# (id * 7 + 3) % 24 UTC and its city by id % 3. Each lasts half an hour.
GATHERING_SEC   = 30 * 60
JEUNO_EVERY_SEC = 3 * 3600
LS_CITIES       = [(230, "Southern San d'Oria"), (235, 'Bastok Markets'), (241, 'Windurst Woods')]
FEUD_WINDOW_SEC = 7 * 86400


def _social(cur):
    import linkshells
    now = int(time.time())
    upcoming = []
    start = now // JEUNO_EVERY_SEC * JEUNO_EVERY_SEC
    for s in (start, start + JEUNO_EVERY_SEC, start + 2 * JEUNO_EVERY_SEC):
        upcoming.append({'id': 'jeuno:%d' % s, 'kind': 'dance', 'name': 'The Jeuno social', 'zone': 'Lower Jeuno',
                         'start': s, 'end': s + GATHERING_SEC})
    day = now // 86400 * 86400
    for ls_id, shell in linkshells._registry(cur).items():
        if len(shell['members']) < 2:
            continue
        hour = ((ls_id * 7 + 3) % 24) * 3600
        zone = LS_CITIES[ls_id % 3][1]
        for s in (day - 86400 + hour, day + hour, day + 86400 + hour):
            upcoming.append({'id': 'ls%d:%d' % (ls_id, s), 'kind': 'linkshell', 'name': '%s meeting' % shell['name'],
                             'zone': zone, 'start': s, 'end': s + GATHERING_SEC, 'ls': ls_id})
    upcoming = sorted((u for u in upcoming if u['end'] > now and u['start'] < now + 24 * 3600), key=lambda u: u['start'])[:12]

    if upcoming:
        ids = tuple(u['id'] for u in upcoming)
        cur.execute("SELECT JSON_VALUE(data, '$.gathering'), COUNT(DISTINCT charid) FROM world_bot_log "
                    "WHERE ts >= ? AND event = 'gathering' AND JSON_VALUE(data, '$.gathering') IN (%s) GROUP BY 1"
                    % ','.join('?' * len(ids)), (now - 2 * 86400,) + ids)
        came = dict(cur.fetchall())
        for u in upcoming:
            u['attending'] = int(came.get(u['id'], 0))
            u['live'] = u['start'] <= now < u['end']

    # Fiercest feuds: incidents per pair in the last week, and the score.
    cur.execute("SELECT ts, charid, message, data FROM world_bot_log WHERE ts >= ? AND event = 'feud' ORDER BY ts",
                (now - FEUD_WINDOW_SEC,))
    pairs = {}
    for ts, cid, message, raw in cur.fetchall():
        d = _data(raw)
        other = d.get('otherId')
        if not other:
            continue
        key = (min(cid, other), max(cid, other))
        p = pairs.setdefault(key, {'a': key[0], 'b': key[1], 'incidents': 0, 'wins': {key[0]: 0, key[1]: 0}, 'last': '', 'ts': 0})
        p['incidents'] += 1
        if int(d.get('won') or 0) or d.get('kind') in ('mock', 'snub'):
            p['wins'][cid] = p['wins'].get(cid, 0) + 1
        p['last'], p['ts'] = message, ts
    top = sorted(pairs.values(), key=lambda p: (-p['incidents'], -p['ts']))[:8]
    people = _people(cur, [p['a'] for p in top] + [p['b'] for p in top])
    feuds = [{'a': people.get(p['a']), 'b': people.get(p['b']), 'score': [p['wins'].get(p['a'], 0), p['wins'].get(p['b'], 0)],
              'incidents': p['incidents'], 'last': p['last'], 'ts': p['ts']} for p in top if p['a'] in people and p['b'] in people]
    # Linkshell rivalries: declared ones first, then the worst tension.
    import linkshells
    shells = linkshells._registry(cur)
    ls_rivals = [{'a': {'id': r['a'], 'name': shells[r['a']]['name'], 'color': linkshells.linkshell_color(cur, r['a'])},
                  'b': {'id': r['b'], 'name': shells[r['b']]['name'], 'color': linkshells.linkshell_color(cur, r['b'])},
                  'value': r['value'], 'declared': r['declared']}
                 for r in linkshells.rivalries(cur, shells) if r['declared'] or r['value'] >= 20][:5]
    return {'upcoming': upcoming, 'feuds': feuds, 'ls_rivals': ls_rivals, 'now': now}


@chronicle.route('/api/chronicle/social')
def api_social():
    return jsonify(_cached('social', _social))


# ── The friendship map (friends.html) ────────────────────────────────────────
FRIEND_EDGE = 20   # mutual affinity (the two sides' average) for a friendship line
RIVAL_EDGE  = -20  # ...and for a rivalry


def _friendships(cur):
    import linkshells
    cur.execute(r"SELECT v.charid, CAST(SUBSTRING(v.varname, 6) AS UNSIGNED), v.value FROM char_vars v "
                r"INNER JOIN world_bots w ON w.charid = v.charid WHERE v.varname REGEXP '^WB_R_[0-9]+$'")
    feel = {}
    for a, b, value in cur.fetchall():
        feel[(a, b)] = value / 10
    edges, seen = [], set()
    for (a, b), v in feel.items():
        key = (min(a, b), max(a, b))
        if key in seen or a == b:
            continue
        seen.add(key)
        mutual = (v + feel.get((b, a), 0)) / 2
        if mutual >= FRIEND_EDGE or mutual <= RIVAL_EDGE:
            edges.append({'a': key[0], 'b': key[1], 'kind': 'friend' if mutual > 0 else 'rival', 'mutual': round(mutual, 1)})

    ids = {e['a'] for e in edges} | {e['b'] for e in edges}
    shells = linkshells._registry(cur)
    member_of = {cid: ls_id for ls_id, shell in shells.items() for cid in shell['members']}
    colors = {ls_id: linkshells.linkshell_color(cur, ls_id) for ls_id in shells}
    nodes = []
    if ids:
        marks = ','.join('?' * len(ids))
        cur.execute('SELECT c.charid, c.charname, cs.mlvl, cs.mjob, (s.charid IS NOT NULL), cl.race, cl.face FROM chars c '
                    'LEFT JOIN char_stats cs ON cs.charid = c.charid LEFT JOIN accounts_sessions s ON s.charid = c.charid '
                    'LEFT JOIN char_look cl ON cl.charid = c.charid '
                    'WHERE c.charid IN (%s)' % marks, tuple(ids))
        for cid, name, lvl, job, online, race, face in cur.fetchall():
            ls = member_of.get(cid)
            nodes.append({'id': cid, 'name': name, 'level': lvl or 0, 'job': job or 0, 'online': bool(online),
                          'race': race, 'face': face,
                          'ls': ls, 'ls_name': shells[ls]['name'] if ls else None, 'color': colors.get(ls)})
    known = {n['id'] for n in nodes}
    return {'nodes': nodes, 'edges': [e for e in edges if e['a'] in known and e['b'] in known],
            'linkshells': [{'id': i, 'name': s['name'], 'color': colors.get(i), 'members': len(s['members'])}
                           for i, s in sorted(shells.items()) if len(s['members']) >= 2]}


@chronicle.route('/api/chronicle/friendships')
def api_friendships():
    return jsonify(_cached('friendships', _friendships, ttl=120))


# ── Spotlight (spotlight.html): who's most worth watching right now ──────────
# Every online bot scored by what it's been up to lately: each recent event is
# worth its points, fading to nothing over SPOTLIGHT_WINDOW_SEC. The biggest
# contribution says why it's in the spotlight. An NM camp that has ended
# stops counting; deaths in a wipe count extra.
SPOTLIGHT_WINDOW_SEC = 20 * 60
SPOTLIGHT_SHOWN      = 12
SPOTLIGHT_POINTS = {
    'nm_defeated': 90, 'nm_spotted': 70, 'ls_race': 55, 'founded': 50, 'nm_camp': 45, 'mentoring': 45,
    'celebrated': 40, 'poached': 40, 'ls_rivalry': 40, 'artifact': 40, 'gathering': 35, 'feud': 30,
    'mentored': 30, 'second_career': 30, 'died': 25, 'unlocked_job': 25, 'casket': 20, 'level_up': 15,
    'friends_called': 15, 'formed': 12, 'joined': 12, 'new_gear': 8,
    'bcnm_entered': 140, 'bcnm_won': 60, 'bcnm_lost': 50,
}
BCNM_ENDED = ('bcnm_won', 'bcnm_lost', 'bcnm_abandoned')
WIPE_BONUS = 40


def _spotlight(cur):
    now = int(time.time())
    since = now - SPOTLIGHT_WINDOW_SEC
    cur.execute('SELECT s.charid FROM accounts_sessions s INNER JOIN world_bots w ON w.charid = s.charid')
    online = {r[0] for r in cur.fetchall()}
    if not online:
        return {'bots': [], 'now': now}

    events = tuple(SPOTLIGHT_POINTS) + ('nm_ended',) + BCNM_ENDED
    cur.execute('SELECT ts, charid, zone_id, event, message FROM world_bot_log WHERE ts >= ? AND event IN (%s) ORDER BY id'
                % ','.join('?' * len(events)), (since,) + events)
    rows = [r for r in cur.fetchall() if r[1] in online]

    ended = {}   # charid -> last nm_ended ts
    deaths = {}  # zone -> [ts]
    fought = {}  # charid -> last battlefield end ts (the log's charid is the run's leader)
    for ts, cid, zone, event, _ in rows:
        if event == 'nm_ended':
            ended[cid] = ts
        elif event in BCNM_ENDED:
            fought[cid] = ts
        elif event == 'died':
            deaths.setdefault(zone, []).append(ts)

    scored = {}
    for ts, cid, zone, event, message in rows:
        if event == 'nm_ended' or event == 'bcnm_abandoned':
            continue
        if event in ('nm_camp', 'nm_spotted') and ended.get(cid, 0) >= ts:
            continue  # that hunt is over
        if event == 'bcnm_entered' and fought.get(cid, 0) >= ts:
            continue  # that fight is over
        points = SPOTLIGHT_POINTS[event]
        if event == 'died' and sum(1 for t in deaths.get(zone, []) if abs(t - ts) <= GROUP_SEC) >= WIPE_DEATHS:
            points += WIPE_BONUS
        worth = points * max(0.0, 1 - (now - ts) / SPOTLIGHT_WINDOW_SEC)
        s = scored.setdefault(cid, {'score': 0.0, 'best': 0.0, 'reason': '', 'ts': 0})
        s['score'] += worth
        if worth > s['best']:
            s['best'], s['reason'], s['ts'] = worth, message, ts

    top = sorted(scored.items(), key=lambda kv: -kv[1]['score'])[:SPOTLIGHT_SHOWN]
    ids = [cid for cid, _ in top]
    info = {}
    if ids:
        import bots as bots_module
        zones = bots_module._zone_name_map(cur)  # (before the query below: it may use the cursor)
        cur.execute('SELECT c.charid, c.charname, c.pos_zone, cs.mlvl, cs.mjob, cl.race, cl.face FROM chars c '
                    'LEFT JOIN char_stats cs ON cs.charid = c.charid LEFT JOIN char_look cl ON cl.charid = c.charid '
                    'WHERE c.charid IN (%s)' % ','.join('?' * len(ids)), tuple(ids))
        for cid, name, zone, lvl, job, race, face in cur.fetchall():
            info[cid] = {'charid': cid, 'name': name, 'zone': zones.get(zone, ''), 'level': lvl or 0,
                         'job': bots_module._abbr(job), 'race': race, 'face': face}
    out = [dict(info[cid], score=round(s['score']), reason=s['reason'], ts=s['ts']) for cid, s in top if cid in info]
    return {'bots': out, 'now': now}


# ── Battlefields: bot teams in BCNMs (worldbots_bcnm.lua logs each run) ──────

BCNM_WINDOW_SEC = 3 * 3600
BCNM_RUN_MAX_SEC = 95 * 60   # a run the server lost (a restart) stops showing after this
BCNM_RESULTS     = 12
BCNM_EVENTS      = ('bcnm_set_off', 'bcnm_entered') + BCNM_ENDED
SMALL_WORDS      = {'of', 'a', 'an', 'the', 'and', 'in', 'to', 'on', 'by', 'for'}


def _bf_title(name):
    words = (name or '').lower().split('_')
    return ' '.join(w if (i and w in SMALL_WORDS) else w.capitalize() for i, w in enumerate(words) if w)


CRATE_AFTER_SEC = 90   # the crate's items reach the winners within this of the result (lotting)
CRATE_SHOWN     = 30


def _bcnm_finished(cur, since):
    """Battlefield runs that ended since `since`, oldest first: {leader, title,
    zone, members, focus, phase ('won', 'lost', 'abandoned'), entered, ended,
    spoils: [{charid, item, item_id, focus}]} - what the Armoury Crate gave
    (the items its members obtained between entering and just after the
    result: nothing drops in an arena but the crate)."""
    # (FORCE INDEX: through the few thousand 'bcnm' rows by time, not the whole
    # multi-million-row log - all-time records took seconds)
    cur.execute("SELECT ts, charid, event, data FROM world_bot_log FORCE INDEX (category_ts) "
                "WHERE category = 'bcnm' AND ts >= ? AND event IN (%s) ORDER BY ts, id"
                % ','.join('?' * len(BCNM_EVENTS)), (since - BCNM_RUN_MAX_SEC,) + BCNM_EVENTS)
    current, finished = {}, []
    for ts, leader, event, raw in cur.fetchall():
        d = _data(raw)
        run = current.get(leader)
        if event == 'bcnm_set_off' or run is None:
            run = {'leader': leader, 'key': d.get('name') or '', 'title': _bf_title(d.get('name')), 'zone': d.get('zone', ''),
                   'cap': d.get('cap'), 'size': d.get('size'), 'seals': d.get('seals'), 'auto': bool(d.get('auto')),
                   'members': [int(x) for x in str(d.get('member_ids') or leader).split(',') if x.strip().isdigit()],
                   'focus': d.get('focus') if event == 'bcnm_set_off' else None, 'entered': None, 'spoils': [], 'jobs': None}
            current[leader] = run
        if d.get('jobs'):
            # main/sub per member, as when it went in (the latest event's).
            run['jobs'] = [tuple(int(p) for p in j.split('/')) for j in str(d['jobs']).split(',') if '/' in j]
        if event == 'bcnm_entered':
            run['entered'] = ts
        elif event in BCNM_ENDED:
            run.update(phase=event[5:], ended=ts, reason=d.get('reason'))
            current.pop(leader)
            if ts >= since:
                finished.append(run)

    # The crate's spoils, one query per win (all-time records cover many days).
    for r in finished:
        if r['phase'] != 'won' or not r['entered'] or not r['members']:
            continue
        # (a finished run's crate never changes: read once, then remembered)
        known = _SPOILS.get((r['leader'], r['ended']))
        if known is not None:
            r['spoils'] = [dict(x) for x in known]
            continue
        cur.execute("SELECT charid, JSON_VALUE(data, '$.item'), JSON_VALUE(data, '$.item_id') FROM world_bot_log "
                    "WHERE event = 'obtained' AND ts BETWEEN ? AND ? AND charid IN (%s) ORDER BY id" % ','.join('?' * len(r['members'])),
                    (r['entered'], r['ended'] + CRATE_AFTER_SEC) + tuple(r['members']))
        focus = (r['focus'] or '').lower()
        for cid, item, item_id in cur.fetchall():
            if item:
                r['spoils'].append({'charid': cid, 'item': item, 'item_id': int(item_id or 0),
                                    'focus': bool(focus) and item.lower() == focus})
        if r['ended'] < time.time() - CRATE_AFTER_SEC:  # (its lotting is over)
            _SPOILS[(r['leader'], r['ended'])] = [dict(x) for x in r['spoils']]
    return finished


_SPOILS = {}  # (leader, ended) -> a finished win's spoils


def _lineup(run):
    """'PLD/WAR WHM/BLM BLM/RDM' - main jobs sorted (tank, healer...), or None."""
    import bots as bots_module
    if not run.get('jobs'):
        return None
    jobs = sorted(run['jobs'], key=lambda j: (LINEUP_ORDER.index(j[0]) if j[0] in LINEUP_ORDER else 99, j[1]))
    return ' '.join(bots_module._abbr(m) + ('/' + bots_module._abbr(s) if s else '') for m, s in jobs)


# Tanks, healers, support, then the rest - how a lineup reads.
LINEUP_ORDER = [7, 13, 3, 5, 10, 20, 15, 4, 17, 19]


# Every battlefield in the game (scripts/battlefields/<zone>/<fight>.lua), read
# once: its type, level cap, size and arena - the records' type filter, and the
# battlefields nobody has fought yet.
BF_BEASTMEN_ORBS = {'CLOUDY_ORB', 'SKY_ORB', 'STAR_ORB', 'COMET_ORB', 'MOON_ORB'}
BF_KINDRED_ORBS  = {'CLOTHO_ORB', 'LACHESIS_ORB', 'ATROPOS_ORB', 'THEMIS_ORB'}
_bf_catalogue = None


def bf_catalogue():
    """{KEY: {key, title, zone, type, cap, size}} - KEY as the records' (ROYAL_JELLY)."""
    global _bf_catalogue
    if _bf_catalogue is None:
        import glob
        import os
        import re
        root = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..', 'scripts', 'battlefields'))
        out = {}
        for path in glob.glob(os.path.join(root, '*', '*.lua')):
            try:
                with open(path, encoding='utf-8', errors='replace') as f:
                    text = f.read()
            except OSError:
                continue
            kind = re.search(r'local content = (\w+):new', text)
            key = re.search(r'battlefieldId\s*=\s*xi\.battlefield\.id\.(\w+)', text)
            if not kind or not key:
                continue
            zone = os.path.basename(os.path.dirname(path)).replace('_', ' ')
            cap = re.search(r'levelCap\s*=\s*(\d+)', text)
            size = re.search(r'maxPlayers\s*=\s*(\d+)', text)
            orb = re.search(r'requiredItems\s*=\s*\{\s*xi\.item\.(\w+)', text)
            orb = orb.group(1) if orb else ''
            if kind.group(1) == 'BattlefieldMission':
                typ = 'Mission'
            elif kind.group(1) == 'BattlefieldQuest':
                typ = 'Avatar' if zone.startswith('Cloister') else 'Quest'
            elif orb in BF_BEASTMEN_ORBS:
                typ = 'BCNM'
            elif orb in BF_KINDRED_ORBS:
                typ = 'KSNM'
            elif 'requiredKeyItems' in text:
                typ = 'ENM'
            else:
                typ = 'Other'
            k = key.group(1)
            out[k] = {'key': k, 'title': _bf_title(k), 'zone': zone, 'type': typ,
                      'cap': int(cap.group(1)) if cap else 0, 'size': int(size.group(1)) if size else 0}
        _bf_catalogue = out
    return _bf_catalogue


def _bcnm_records(cur):
    """Every battlefield bots have tried, all time: results, the fastest win
    (and who), the lineups that won and lost, and what the crate gave."""
    runs = _bcnm_finished(cur, 0)
    week_ago = int(time.time()) - 7 * 86400
    fights = {}
    for r in runs:
        f = fights.setdefault(r['key'], {'key': r['key'], 'title': r['title'], 'zone': r['zone'], 'cap': r['cap'], 'size': r['size'],
                                         'seals': r['seals'], 'won': 0, 'lost': 0, 'abandoned': 0, 'fastest': None, 'last': None,
                                         'drops': {}, 'lineups': {}, 'winners': {}, 'focus': {}, 'week': 0, 'week_won': 0})
        f[r['phase']] = f.get(r['phase'], 0) + 1
        if r['ended'] >= week_ago:
            f['week'] += 1
            f['week_won'] += r['phase'] == 'won'
        f['last'] = {'phase': r['phase'], 'ts': r['ended'], 'leader': r['leader']}
        if r['focus']:
            f['focus'][r['focus']] = f['focus'].get(r['focus'], 0) + 1
        lineup = _lineup(r)
        if lineup and r['phase'] in ('won', 'lost'):
            l = f['lineups'].setdefault(lineup, {'lineup': lineup, 'won': 0, 'lost': 0})
            l[r['phase']] += 1
        if r['phase'] != 'won':
            continue
        for c in r['members']:
            f['winners'][c] = f['winners'].get(c, 0) + 1
        for s in r['spoils']:
            f['drops'][s['item']] = f['drops'].get(s['item'], 0) + 1
        if r['entered']:
            secs = r['ended'] - r['entered']
            if f['fastest'] is None or secs < f['fastest']['secs']:
                f['fastest'] = {'secs': secs, 'ts': r['ended'], 'members': r['members'], 'lineup': lineup}

    ids = set()
    for f in fights.values():
        if f['fastest']:
            ids.update(f['fastest']['members'])
        if f['last']:
            ids.add(f['last']['leader'])
        f['top'] = sorted(f['winners'].items(), key=lambda kv: -kv[1])[:3]
        ids.update(c for c, _ in f['top'])
    people = _people(cur, ids)

    out = []
    for f in fights.values():
        decided = f['won'] + f['lost']
        if f['fastest']:
            f['fastest']['members'] = [people[c] for c in f['fastest']['members'] if c in people]
        if f['last']:
            f['last']['leader'] = people.get(f['last']['leader'])
        f['attempts'] = decided + f['abandoned']
        f['win_rate'] = round(100.0 * f['won'] / decided) if decided else None
        f['drops'] = [{'item': k, 'count': v, 'rate': round(100.0 * v / f['won']) if f['won'] else 0}
                      for k, v in sorted(f['drops'].items(), key=lambda kv: (-kv[1], kv[0]))]
        f['lineups'] = sorted(f['lineups'].values(), key=lambda l: (-l['won'], l['lost']))[:4]
        f['top'] = [dict(people[c], wins=n) for c, n in f['top'] if c in people]
        f['focus'] = [{'item': k, 'runs': v} for k, v in sorted(f['focus'].items(), key=lambda kv: -kv[1])][:3]
        del f['winners']
        out.append(f)
    out.sort(key=lambda f: (-f['attempts'], f['title']))
    # Its type (and arena) from the game's own definition; the rest of the
    # game's battlefields, never fought, for the catalogue.
    cat = bf_catalogue()
    for f in out:
        c = cat.get(f['key'])
        f['type'] = c['type'] if c else ('BCNM' if f.get('seals') else 'Other')
    fought = {f['key'] for f in out}
    unfought = sorted((dict(c) for k, c in cat.items() if k not in fought), key=lambda c: (c['type'], c['cap'] or 99, c['title']))
    totals = {'runs': sum(f['attempts'] for f in out), 'won': sum(f['won'] for f in out), 'lost': sum(f['lost'] for f in out),
              'fights': len(out), 'drops': sum(d['count'] for f in out for d in f['drops']),
              'week': sum(f['week'] for f in out), 'week_won': sum(f['week_won'] for f in out), 'catalogue': len(cat)}
    return {'fights': out, 'unfought': unfought, 'totals': totals, 'now': int(time.time())}


def _crate_drops(cur, since):
    """The Armoury Crate drops of recent wins, newest first."""
    runs = [r for r in _bcnm_finished(cur, since) if r['spoils']]
    drops = [dict(s, ts=r['ended'], title=r['title'], zone=r['zone'], leader=s['charid'] == r['leader'])
             for r in runs for s in r['spoils']]
    drops.sort(key=lambda d: -d['ts'])
    drops = drops[:CRATE_SHOWN]
    people = _people(cur, [d['charid'] for d in drops])
    for d in drops:
        d['person'] = people.get(d.pop('charid'))
    return [d for d in drops if d['person']]


def _battlefields(cur):
    now = int(time.time())
    cur.execute('SELECT ts, charid, event, message, data FROM world_bot_log WHERE ts >= ? AND event IN (%s) ORDER BY id'
                % ','.join('?' * len(BCNM_EVENTS)), (now - BCNM_WINDOW_SEC,) + BCNM_EVENTS)
    current, finished = {}, []
    for ts, leader, event, message, raw in cur.fetchall():
        d = _data(raw)
        run = current.get(leader)
        if event == 'bcnm_set_off' or run is None:
            run = {'leader': leader, 'battlefield': d.get('battlefield'), 'title': _bf_title(d.get('name')),
                   'zone': d.get('zone', ''), 'cap': d.get('cap'), 'size': d.get('size'), 'seals': d.get('seals'),
                   'members': [int(x) for x in str(d.get('member_ids') or leader).split(',') if x.strip().isdigit()],
                   'phase': 'travelling', 'since': d.get('started') or ts, 'area': None, 'entered': None}
            current[leader] = run
        if event == 'bcnm_entered':
            run.update(phase='fighting', area=d.get('area'), entered=ts)
        elif event in BCNM_ENDED:
            run.update(phase=event[5:], ended=ts, message=message, minutes=d.get('minutes'), reason=d.get('reason'))
            finished.append(current.pop(leader))

    cur.execute('SELECT s.charid FROM accounts_sessions s INNER JOIN world_bots w ON w.charid = s.charid')
    online = {r[0] for r in cur.fetchall()}
    cur.execute("SELECT value FROM server_variables WHERE name = '[WB]MapStartedAt'")
    row = cur.fetchone()
    started = int(row[0]) if row and row[0] else 0  # runs from before the last restart are gone
    live = [r for r in current.values()
            if r['leader'] in online and now - (r['since'] or now) < BCNM_RUN_MAX_SEC and (r['since'] or 0) >= started]
    results = list(reversed(finished))[:BCNM_RESULTS]

    # Who's in them, and who has fallen since the fight began.
    ids = sorted({cid for r in live + results for cid in r['members']})
    people = {}
    if ids:
        import bots as bots_module
        cur.execute('SELECT c.charid, c.charname, cs.mlvl, cs.mjob, cl.race, cl.face FROM chars c '
                    'LEFT JOIN char_stats cs ON cs.charid = c.charid LEFT JOIN char_look cl ON cl.charid = c.charid '
                    'WHERE c.charid IN (%s)' % ','.join('?' * len(ids)), tuple(ids))
        for cid, name, lvl, job, race, face in cur.fetchall():
            people[cid] = {'charid': cid, 'name': name, 'level': lvl or 0, 'job': bots_module._abbr(job), 'race': race, 'face': face}

    fighting = [r for r in live if r['entered']]
    fallen = set()
    if fighting:
        since = min(r['entered'] for r in fighting)
        member_ids = sorted({cid for r in fighting for cid in r['members']})
        cur.execute('SELECT charid, ts FROM world_bot_log WHERE event = ? AND ts >= ? AND charid IN (%s)' % ','.join('?' * len(member_ids)),
                    ('died', since) + tuple(member_ids))
        deaths = cur.fetchall()
        for r in fighting:
            for cid, ts in deaths:
                if cid in r['members'] and ts >= r['entered']:
                    fallen.add((r['leader'], cid))

    def shape(r):
        out = dict(r)
        out['members'] = [dict(people.get(cid, {'charid': cid, 'name': str(cid), 'level': 0, 'job': ''}),
                               fallen=(r['leader'], cid) in fallen, leader=cid == r['leader']) for cid in r['members']]
        return out

    # What each recent win's crate gave.
    spoils = {(r['leader'], r['ended']): r['spoils'] for r in _bcnm_finished(cur, now - BCNM_WINDOW_SEC)}
    for r in results:
        r['spoils'] = [dict(s, name=people.get(s['charid'], {}).get('name', '')) for s in spoils.get((r['leader'], r.get('ended')), [])]

    live.sort(key=lambda r: (r['phase'] != 'fighting', -(r['entered'] or r['since'] or 0)))
    return {'now': now, 'live': [shape(r) for r in live], 'results': [shape(r) for r in results]}


@chronicle.route('/api/chronicle/battlefields')
def api_battlefields():
    return jsonify(_cached('battlefields', _battlefields, ttl=10))


@chronicle.route('/api/chronicle/battlefield-records')
def api_battlefield_records():
    return jsonify(_cached('battlefield-records', _bcnm_records, ttl=120))


@chronicle.route('/api/chronicle/spotlight')
def api_spotlight():
    return jsonify(_cached('spotlight', _spotlight, ttl=15))
