"""While you were away: the signed-in account's bots since its last visit
(my-bots.html) - the idle game's front page (asked for 2026-11-25: "the
browser being the primary way to interact, learning what your bots did and
slowly gearing them up").

A visit: a page load more than VISIT_GAP_SEC after the one before starts a new
visit, and the summary then covers the time since that earlier one - reloading
doesn't reset it. A first visit looks back FIRST_LOOK_SEC.

    GET /api/me/away                  since the last visit (and marks this one)
    GET /api/me/away?window=day|week  the last 24 hours / 7 days instead
"""
import json
import time

from flask import Blueprint, jsonify, request, session

from db import get_connection
import sponsors as sp

away = Blueprint('away', __name__)

VISIT_GAP_SEC = 30 * 60
FIRST_LOOK_SEC = 24 * 3600
WINDOWS = {'day': 24 * 3600, 'week': 7 * 24 * 3600}
MANY_DEATHS = 5
GEAR_SHOWN = 6
NMS_SHOWN = 5

_CREATE = ('CREATE TABLE IF NOT EXISTS account_visits ('
           '  accid     int(10) unsigned NOT NULL,'
           '  last_seen int(10) unsigned NOT NULL DEFAULT 0,'
           '  since     int(10) unsigned NOT NULL DEFAULT 0,'
           '  PRIMARY KEY (accid)'
           ') ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci')
_ready = False

EVENTS = ('level_up', 'hunt_summary', 'obtained', 'new_gear', 'learned_spell', 'nm_defeated', 'died', 'sold',
          'ah_sold', 'bazaar_sold', 'artifact', 'casket', 'unlocked_job', 'craft_rank_up', 'merit', 'changed_job',
          # Quests and missions (worldbots_quests.lua; the engine logs the completions).
          'quest_completed', 'mission_completed', 'mission_done')

# Its best moment, most special first.
HIGHLIGHT_ORDER = ('rank_up', 'bcnm_won', 'mission_completed', 'nm_defeated', 'unlocked_job', 'artifact', 'casket', 'craft_rank_up', 'level_up',
                   'new_gear', 'learned_spell')


def _visit_window(cur, accid, now):
    cur.execute('SELECT last_seen, since FROM account_visits WHERE accid = ?', (accid,))
    row = cur.fetchone()
    if row is None:
        since = now - FIRST_LOOK_SEC
        cur.execute('INSERT INTO account_visits (accid, last_seen, since) VALUES (?, ?, ?)', (accid, now, since))
        return since, True
    last_seen, since = row
    if now - last_seen >= VISIT_GAP_SEC:
        since = last_seen  # a new visit: everything since the last one
    cur.execute('UPDATE account_visits SET last_seen = ?, since = ? WHERE accid = ?', (now, since, accid))
    return since, False


def _data(raw):
    try:
        return json.loads(raw or '{}')
    except ValueError:
        return {}


def _summary(cur, bot, since, zones):
    charid = bot['charid']
    s = {'levels': {}, 'exp': 0, 'kills': 0, 'items': 0, 'gear': [], 'spells': [], 'nms': [], 'battlefields': [],
         'deaths': 0, 'gil': 0, 'jobs_unlocked': [], 'crafts': [], 'merits': 0, 'caskets': 0, 'artifacts': [],
         'quests': [], 'missions': [], 'ranks': []}
    best = {}  # event -> (ts, message)
    marks = ','.join('?' * len(EVENTS))
    cur.execute('SELECT ts, event, message, data FROM world_bot_log WHERE charid = ? AND ts >= ? AND event IN (' + marks + ')'
                ' ORDER BY id', (charid, since) + EVENTS)
    rows = cur.fetchall()
    bulk = {}  # (several missions "completed" in one second: its history filled in - worldbots_quests.lua backfill)
    for ts, event, _, _ in rows:
        if event == 'mission_completed':
            bulk[ts] = bulk.get(ts, 0) + 1
    for ts, event, message, raw in rows:
        if event == 'mission_completed' and bulk.get(ts, 0) >= 3:
            continue
        d = _data(raw)
        if event == 'level_up':
            job = sp.JOB_ABBR[d['job']] if 0 < d.get('job', 0) < len(sp.JOB_ABBR) else '?'
            lv = s['levels'].setdefault(job, {'job': job, 'from': d.get('level', 0) - 1, 'to': d.get('level', 0)})
            lv['from'] = min(lv['from'], d.get('level', 0) - 1)
            lv['to'] = max(lv['to'], d.get('level', 0))
        elif event == 'hunt_summary':
            s['exp'] += int(d.get('exp') or 0)
            s['kills'] += int(d.get('kills') or 0)
        elif event == 'obtained':
            s['items'] += 1
        elif event == 'new_gear':
            if d.get('item') and d['item'] not in s['gear']:
                s['gear'].append(d['item'])
        elif event == 'learned_spell':
            if d.get('spell'):
                s['spells'].append(d['spell'])
        elif event == 'nm_defeated':
            if d.get('nm'):
                s['nms'].append(d['nm'])
        elif event == 'died':
            s['deaths'] += 1
        elif event == 'sold':
            s['gil'] += int(d.get('gil') or 0)
        elif event in ('ah_sold', 'bazaar_sold'):
            s['gil'] += int(d.get('price') or d.get('gil') or 0)
        elif event == 'artifact':
            s['artifacts'].append(message)
        elif event == 'casket':
            s['caskets'] += 1
        elif event == 'unlocked_job':
            job = d.get('job', 0)
            s['jobs_unlocked'].append(sp.JOB_ABBR[job] if 0 < job < len(sp.JOB_ABBR) else '?')
        elif event == 'craft_rank_up':
            s['crafts'].append(message)
        elif event == 'merit':
            s['merits'] += 1
        elif event == 'quest_completed':
            s['quests'].append(str(d.get('name') or message.split('"')[1] if '"' in message else message))
        elif event == 'mission_completed':
            s['missions'].append(str(d.get('name') or message.split('"')[1] if '"' in message else message))
        elif event == 'mission_done':
            if d.get('rank_up'):
                s['ranks'].append(message.split(' - ')[-1])
                best['rank_up'] = (ts, message)
            continue
        best[event] = (ts, message)

    # Battlefields: logged on the party's leader, every member listed.
    cur.execute("SELECT ts, message, data FROM world_bot_log WHERE event = 'bcnm_won' AND ts >= ? AND data LIKE ?",
                (since, '%' + str(charid) + '%'))
    for ts, message, raw in cur.fetchall():
        d = _data(raw)
        members = [x.strip() for x in str(d.get('member_ids', '')).split(',')]
        if str(charid) in members:
            name = str(d.get('name') or '').replace('_', ' ').title()
            s['battlefields'].append(name)
            best['bcnm_won'] = (ts, message)

    s['levels'] = list(s['levels'].values())
    s['gear'] = s['gear'][:GEAR_SHOWN]
    s['nms'] = s['nms'][:NMS_SHOWN]
    highlight = next((best[e][1] for e in HIGHLIGHT_ORDER if e in best), None)
    return s, highlight


def _now(cur, bot, zones):
    """Where it is and what it's up to now (its latest travel/goal line)."""
    charid = bot['charid']
    cur.execute('SELECT pos_zone FROM chars WHERE charid = ?', (charid,))
    row = cur.fetchone()
    zone = zones.get(row[0]) if row else None
    cur.execute("SELECT message FROM world_bot_log WHERE charid = ? AND event LIKE 'goal\\_%' ORDER BY id DESC LIMIT 1",
                (charid,))
    row = cur.fetchone()
    cur.execute('SELECT quantity FROM char_inventory WHERE charid = ? AND itemId = 65535', (charid,))
    gil = cur.fetchone()
    return {'zone': zone, 'doing': row[0] if row else None, 'gil': int(gil[0]) if gil else 0}


def _nudges(cur, bot, s, campaign):
    out = []
    if campaign is None:
        out.append({'kind': 'campaign', 'text': 'No campaign set - give it a goal (level a job, hunt an NM, train somewhere).',
                    'href': 'watch.html?id=%d' % bot['charid']})
    try:
        import collections_tab
        st = collections_tab._load_static(cur)
        jobs = collections_tab._spells(cur, bot['charid'], st) or []
        main = next((j for j in jobs if j['role'] == 'main'), None)
        if main and main['missing']:
            sold = next((m['source'] for m in main['missing'] if m.get('source', '').startswith('Sold by')), None)
            out.append({'kind': 'spells', 'text': '%d %s spells missing for its level%s.' % (
                len(main['missing']), main['job'], (' - ' + sold[0].lower() + sold[1:]) if sold else ''),
                'href': 'bot.html?id=%d#collections' % bot['charid']})
    except Exception:  # (a nudge is a nicety: never the page's downfall)
        pass
    if s['deaths'] >= MANY_DEATHS:
        out.append({'kind': 'deaths', 'text': 'Died %d times - a safer camp or a better-geared party may help.' % s['deaths'],
                    'href': 'watch.html?id=%d' % bot['charid']})
    return out


@away.route('/api/me/away')
def api_me_away():
    if not sp._signed_in():
        return jsonify(error='Not authenticated'), 401
    global _ready
    accid = session['accid']
    now = int(time.time())
    window = request.args.get('window')

    conn = get_connection()
    cur = conn.cursor()
    try:
        if not _ready:
            cur.execute(_CREATE)
            _ready = True
        visit_since, first = _visit_window(cur, accid, now)
        since = now - WINDOWS[window] if window in WINDOWS else visit_since
        zones = sp._zone_names(cur)
        bots = sp.sponsored_bots(cur, accid)
        cards = []
        for bot in bots:
            s, highlight = _summary(cur, bot, since, zones)
            campaign = sp._campaign(cur, bot['charid'])
            cards.append({**bot, 'summary': s, 'highlight': highlight, 'now': _now(cur, bot, zones),
                          'campaign': campaign, 'nudges': _nudges(cur, bot, s, campaign)})
        return jsonify(since=since, now=now, first_visit=first, window=window if window in WINDOWS else 'visit',
                       bots=cards, limit=sp.bot_limit(cur, accid))
    finally:
        cur.close()
        conn.close()
