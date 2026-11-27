"""
The live camera on the Spotlight page: which bot it's on, and who picks.

A GM spectator client (the botcam Ashita addon, on the director: /botcam auto)
watches whichever bot the server tells it to (scripts/globals/botcam.lua). The
server switches it on "!worldbot cam <charid> by <who>", queued here in
world_bot_commands like every other website action, and logs a camera_on
event when it has.

The director (a background thread) keeps the camera on what's worth watching:
when a shot has run SHOT_SEC, or its bot has gone offline, it cuts to the top
of its own ranking (_director_ranking) that hasn't been on camera in the last
RECENT shots. It looks for what's ABOUT to happen, not what just did: a party
going into a battlefield (BCNM), a bot heading to or camping a notorious
monster, a party out fighting. A bot that has just beaten its NM (or given
it up) is left alone for a while. Every GATHERING_EVERY-th cut it looks in on
a social gathering instead, if one is going. Nothing on the list: the
Spotlight ranking (chronicle._spotlight), else any online bot. It cuts early when the server
says nothing's happening (camera_idle: the bot hasn't fought or moved for a
while - scripts/globals/botcam.lua), once the shot has run MIN_SHOT_SEC. A
sponsor's (or admin's) pick cuts at once and is held for SPONSOR_HOLD_SEC;
they can also skip to the director's next pick (Next).

Staff (GM accounts) can line bots up for the director: its next cuts take
them first, in order (a bot that's offline then is passed over and kept;
one already on camera is dropped). The list lives in memory - a restart of
the website clears it.

    GET  /api/spotlight/camera   what's on camera, the stream, and whether you may pick
    POST /api/spotlight/camera   {"charid": n} - a sponsor's or admin's pick
    POST /api/spotlight/camera/next   skip to the director's next pick (sponsors, admins)
    POST   /api/spotlight/camera/hold   {"charid": n} or {"name": "..."} - pause the camera on that bot (admins)
    DELETE /api/spotlight/camera/hold   let the director carry on (admins)
    POST   /api/spotlight/camera/upnext   {"charid": n} or {"name": "..."} - add to the staff list (admins)
    DELETE /api/spotlight/camera/upnext/<charid>   take one off; DELETE .../upnext: clear (admins)
    GET  /live/cam/...           the video (HLS), passed on from MediaMTX
"""
import json
import os
import random
import threading
import time
import urllib.error
import urllib.request

from flask import Blueprint, Response, abort, jsonify, request, session

import battle_log
import bots
import chronicle
from db import get_connection

camera = Blueprint('camera', __name__)

SHOT_SEC          = 4 * 60   # the director's shot length
MIN_SHOT_SEC      = 60       # a director's shot that's gone quiet (camera_idle) can be cut after this
SPONSOR_HOLD_SEC  = 5 * 60   # a sponsor's pick is held this long
PICK_COOLDOWN_SEC = 60       # per account, between picks
TICK_SEC          = 20
RECENT            = 4        # don't come back to one of the last few shots
NO_CAMERA_RETRY   = 120      # with no spectator online, ask again this often
UP_NEXT_MAX       = 10       # the staff list's length
MAX_ON_SEC        = 8 * 60   # hard cap: no bot stays on camera longer than this, whoever picked it
STALE_COMMAND_SEC = 90       # a camera command still pending after this is given up on
GATHERING_EVERY   = 5        # every this many director cuts, a social gathering (if one's going)
JUST_DONE_SEC     = 10 * 60  # a bot that beat (or gave up) its NM this recently: not picked

# The director's ranking: (points, how long it counts) per log event - while
# no later event has closed it (an NM hunt: nm_defeated or nm_ended; a
# battlefield: its result).
DIRECTOR_EVENTS = {
    'bcnm_entered': (200, 95 * 60),  # in the arena now
    'nm_spotted':   (150, 10 * 60),  # it's in sight: the fight is starting
    'bcnm_set_off': (130, 25 * 60),  # on the way to one with the team
    'nm_camp':      (110, 40 * 60),  # camping it / its placeholders
    'goal_nm':      (70,  20 * 60),  # heading out to hunt one
    'bcnm_plan':    (40,  20 * 60),  # getting the orb together
}
NM_CLOSE         = ('nm_defeated', 'nm_ended')
BCNM_CLOSE       = ('bcnm_won', 'bcnm_lost', 'bcnm_abandoned')
PARTY_ACTIVE_SEC = 10 * 60  # a party member with loot or a level in this long: out fighting
GATHERING_SEC    = 40 * 60

# Fighting right now: the director puts a few party members on the live-view
# watch list (world_bot_watch - the map engine then snapshots them every
# couple of seconds into world_bot_live, as for watch.html) and reads off who
# is in combat. A party in a fight outranks everything but a battlefield.
PROBE_MAX         = 20       # bots watched for this at once (the engine snapshots 50 at most - live viewers need room)
PROBE_PER_PARTY   = 3        # (the leader first)
PROBE_WATCH_SEC   = 30       # (one director tick and a bit: a bot rotated out drops off soon)
FIGHT_RECENT_SEC  = 15       # a combat record this fresh in a snapshot: fighting
FIGHTING_POINTS   = 170      # + 6 per member
IDLE_CUT_SEC      = 90       # a director's shot with no fighting this long is cut - if a fight is on elsewhere

# The video: MediaMTX's HLS (tools/stream - local only, 127.0.0.1:8888),
# passed on to viewers by /live/cam/... here, through the site's own port.
HLS_UPSTREAM = os.environ.get('MIMICXI_HLS_UPSTREAM', 'http://127.0.0.1:8888/cam/')
STREAM_URL   = '/live/cam/index.m3u8'
_stream_up   = {'at': 0, 'up': False}

_lock   = threading.Lock()
_state  = {'recent': [], 'queued_at': 0, 'up_next': [], 'cuts': 0, 'why': {}, 'held': None}
# up_next: charids staff lined up; cuts: director cuts so far; why: charid -> the director's reason
# held: a bot staff paused the camera on (no cuts, no time limit) - till released, or it logs off
_picked = {}  # accid -> last pick time


def _with_cursor(fn):
    conn = get_connection()
    cur = conn.cursor()
    try:
        return fn(cur)  # (autocommit - db.py)
    finally:
        cur.close()
        conn.close()


def _online(cur):
    cur.execute('SELECT s.charid FROM accounts_sessions s INNER JOIN world_bots w ON w.charid = s.charid')
    return {r[0] for r in cur.fetchall()}


def _current(cur):
    """The shot on now: {charid, since, by} or None. `since` is when this bot
    first came on camera - the spectator logs camera_on again ('resumed')
    every time it arrives in a new zone after its bot, and counting from
    those kept a bot that zones a lot on camera for ever."""
    cur.execute("SELECT charid, ts, data FROM world_bot_log WHERE event = 'camera_on' ORDER BY id DESC LIMIT 200")
    rows = cur.fetchall()
    if not rows:
        return None
    charid, since, who = rows[0][0], rows[0][1], ''
    for cid, ts, data in rows:
        if cid != charid:
            break
        since = ts
        try:
            w = json.loads(data or '{}').get('who') or ''
        except (ValueError, TypeError):
            w = ''
        if w != 'resumed' and not who:
            who = w  # (the newest real switch to it says who picked it)
    by = 'sponsor' if who.startswith('sponsor') else ('admin' if who.startswith('admin') else 'director')
    return {'charid': charid, 'since': since, 'by': by}


def _last_command(cur):
    """The newest camera command: (status, output, created)."""
    cur.execute("SELECT status, output, created FROM world_bot_commands WHERE source = 'camera' ORDER BY id DESC LIMIT 1")
    return cur.fetchone()


def _camera_online(cur):
    """Not if the last switch found no spectator - unless the camera has come
    back since (the server logs camera_on when a spectator resumes a bot)."""
    last = _last_command(cur)
    if not (last and last[0] != 'pending' and 'no spectator camera' in (last[1] or '')):
        return True
    cur.execute("SELECT MAX(ts) FROM world_bot_log WHERE event = 'camera_on'")
    back = cur.fetchone()[0] or 0
    return back > (last[2] or 0)


def _queue(cur, charid, who):
    cur.execute('INSERT INTO world_bot_commands (created, source, command) VALUES (?, ?, ?)',
                (int(time.time()), 'camera', 'worldbot cam %d by %s' % (charid, who)))
    with _lock:
        _state['queued_at'] = time.time()
        _state['recent'] = ([charid] + [c for c in _state['recent'] if c != charid])[:RECENT]


def _gone_quiet(cur, shot):
    cur.execute("SELECT 1 FROM world_bot_log WHERE event = 'camera_idle' AND charid = ? AND ts >= ? LIMIT 1",
                (shot['charid'], shot['since']))
    return cur.fetchone() is not None


def _parties(cur, online):
    """{partyid: [(charid, flag)]} for parties of 2+ online bots, leader first."""
    cur.execute('SELECT charid, partyid, partyflag FROM accounts_parties')
    parties = {}
    for cid, pid, flag in cur.fetchall():
        if cid in online:
            parties.setdefault(pid, []).append((cid, flag or 0))
    return {pid: sorted(m, key=lambda m: not (m[1] & bots.PARTY_LEADER_FLAG))
            for pid, m in parties.items() if len(m) >= 2}


def _probe(cur, online, parties, shot):
    """Who's fighting right now: {charid: what at} for the bots watched for it
    (see PROBE_MAX) - and keeps them on the watch list for next time."""
    now = int(time.time())
    # Most likely to be fighting first: parties with loot or levels lately.
    cur.execute("SELECT charid, MAX(ts) FROM world_bot_log WHERE ts >= ? AND event IN ('obtained', 'level_up', 'hunt_summary')"
                ' GROUP BY charid', (now - PARTY_ACTIVE_SEC,))
    active = dict(cur.fetchall())
    order = sorted(parties.values(), key=lambda m: -max(active.get(c, 0) for c, _ in m))
    with _lock:
        last = list(_state.get('probed', []))
    ids = [shot['charid']] if shot and shot['charid'] in online else []
    # (half from the top of the list; the rest rotates through the others, so each gets a look)
    rest = [c for m in order for c, _ in m[:PROBE_PER_PARTY]]
    top = rest[:PROBE_MAX // 2]
    others = [c for c in rest[PROBE_MAX // 2:] if c not in last] + [c for c in rest[PROBE_MAX // 2:] if c in last]
    for c in top + others:
        if len(ids) >= PROBE_MAX:
            break
        if c not in ids:
            ids.append(c)
    with _lock:
        _state['probed'] = ids
    if not ids:
        return {}

    cur.executemany('INSERT INTO world_bot_watch (charid, until_ts) VALUES (?, ?)'
                    ' ON DUPLICATE KEY UPDATE until_ts = GREATEST(until_ts, VALUES(until_ts))',
                    [(c, now + PROBE_WATCH_SEC) for c in ids])
    cur.execute('SELECT charid, ts, data FROM world_bot_live WHERE ts >= ? AND charid IN (%s)'
                % ','.join('?' * len(ids)), (now - 10,) + tuple(ids))
    fighting = {}
    for cid, ts, data in cur.fetchall():
        try:
            snap = json.loads(data or '{}')
        except ValueError:
            continue
        target = snap.get('target') or {}
        recent = any((rec.get('t') or 0) >= ts - FIGHT_RECENT_SEC for rec in snap.get('battle') or [])
        if snap.get('state') == 'fighting' or target or recent:
            fighting[cid] = target.get('name') or ''
    with _lock:
        fought = _state.setdefault('fought', {})
        for cid in fighting:
            fought[cid] = now
        for cid in [c for c, t in fought.items() if now - t > 3600]:
            del fought[cid]
    return fighting


def _in_battlefield(cur, shot):
    """Did this bot go into a battlefield (BCNM) that hasn't ended? (Kept on
    camera even between fights there.)"""
    cur.execute("SELECT event FROM world_bot_log WHERE charid = ? AND ts >= ? AND event IN ('bcnm_entered', %s)"
                ' ORDER BY id DESC LIMIT 1' % ','.join('?' * len(BCNM_CLOSE)),
                (shot['charid'], int(time.time()) - DIRECTOR_EVENTS['bcnm_entered'][1]) + BCNM_CLOSE)
    row = cur.fetchone()
    return bool(row and row[0] == 'bcnm_entered')


def _director_ranking(cur, online, parties=None, fighting=None):
    """What's worth cutting to: ([(charid, points, reason)] best first,
    [(charid, reason)] at a gathering now, {charid} just finished an NM)."""
    now = int(time.time())
    longest = max(max(sec for _, sec in DIRECTOR_EVENTS.values()), GATHERING_SEC)
    events = tuple(DIRECTOR_EVENTS) + NM_CLOSE + BCNM_CLOSE + ('gathering', 'obtained', 'level_up')
    cur.execute('SELECT ts, charid, zone_id, event, message FROM world_bot_log WHERE ts >= ? AND event IN (%s) ORDER BY id'
                % ','.join('?' * len(events)), (now - longest,) + events)
    rows = [r for r in cur.fetchall() if r[1] in online]

    nm_closed, bcnm_closed, active, gathering = {}, {}, {}, {}
    for ts, cid, zone, event, message in rows:
        if event in NM_CLOSE:
            nm_closed[cid] = ts
        elif event in BCNM_CLOSE:
            bcnm_closed[cid] = ts
        elif event in ('obtained', 'level_up'):
            active[cid] = ts
        elif event == 'gathering' and now - ts <= GATHERING_SEC:
            gathering[cid] = (zone, message)
    just_done = {cid for cid, ts in nm_closed.items() if now - ts < JUST_DONE_SEC}

    best = {}  # charid -> (points, reason)
    for ts, cid, zone, event, message in rows:
        if event not in DIRECTOR_EVENTS:
            continue
        points, lasts = DIRECTOR_EVENTS[event]
        if now - ts > lasts:
            continue
        if event.startswith('bcnm'):
            if bcnm_closed.get(cid, 0) >= ts:
                continue  # that battlefield is over
        elif nm_closed.get(cid, 0) >= ts:
            continue  # that hunt is over
        worth = points * (1 - 0.5 * (now - ts) / lasts)  # (fresher first, never down to nothing)
        if worth > best.get(cid, (0, ''))[0]:
            best[cid] = (worth, message)

    # Parties: one member each (the leader), out fighting first. A party on
    # its way to an NM or a battlefield adds to that member's score instead.
    # In a fight now (the probe): the member who's fighting, ahead of the rest.
    if parties is None:
        parties = _parties(cur, online)
    fighting = fighting or {}
    for members in parties.values():
        ids = [m[0] for m in members]
        in_fight = [c for c in ids if c in fighting]  # (leader first)
        if in_fight:
            c = in_fight[0]
            points = FIGHTING_POINTS + 6 * len(ids)
            foe = fighting[c]
            why = ('Fighting %s with a party of %d' % (foe, len(ids))) if foe else 'In a fight with a party of %d' % len(ids)
            if c in best:  # (fighting the NM it was after, say: keep that story, add the fight)
                best[c] = (max(best[c][0], points) + 20, best[c][1])
            else:
                best[c] = (points, why)
            continue
        out = any(now - active.get(c, 0) < PARTY_ACTIVE_SEC for c in ids)
        points = (50 if out else 10) + 4 * len(ids)
        busy = [c for c in ids if c in best]
        if busy:
            c = max(busy, key=lambda c: best[c][0])
            best[c] = (best[c][0] + points / 2, best[c][1])
            continue
        best[ids[0]] = (points, ('Out training with a party of %d' if out else 'With a party of %d') % len(ids))

    # A solo bot in a fight (the current shot, say - it's probed too).
    for c, foe in fighting.items():
        if c not in best:
            best[c] = (60, ('Fighting %s' % foe) if foe else 'In a fight')

    ranked = sorted(((cid, pts, why) for cid, (pts, why) in best.items() if cid not in just_done),
                    key=lambda r: -r[1])

    # At a gathering now: joined one lately and still in its zone.
    social = []
    if gathering:
        cur.execute('SELECT charid, pos_zone FROM chars WHERE charid IN (%s)' % ','.join('?' * len(gathering)),
                    tuple(gathering))
        here = dict(cur.fetchall())
        social = [(cid, msg) for cid, (zone, msg) in gathering.items() if here.get(cid) == zone]
    return ranked, social, just_done


def _next_pick(cur, online, shot, parties=None, fighting=None):
    """The director's next bot: the first online one staff lined up, else the
    director's ranking (now and then a gathering), else the Spotlight ranking,
    else any online bot - never one on camera lately."""
    with _lock:
        recent = set(_state['recent'])
        for charid in list(_state['up_next']):
            if shot and charid == shot['charid']:
                _state['up_next'].remove(charid)  # (it's on now)
            elif charid in online:
                _state['up_next'].remove(charid)
                _state['why'] = {charid: 'Lined up by staff'}
                return charid
        _state['cuts'] += 1
        cuts = _state['cuts']
    if shot:
        recent.add(shot['charid'])

    ranked, social, just_done = _director_ranking(cur, online, parties, fighting)

    def take(charid, why):
        with _lock:
            _state['why'] = {charid: why}
        return charid

    if cuts % GATHERING_EVERY == 0:
        choices = [g for g in social if g[0] not in recent]
        if choices:
            return take(*random.choice(choices))
    for charid, _, why in ranked:
        if charid not in recent:
            return take(charid, why)
    for bot in chronicle._spotlight(cur).get('bots', []):
        if bot['charid'] in online and bot['charid'] not in recent and bot['charid'] not in just_done:
            return take(bot['charid'], bot.get('reason') or '')
    choices = sorted(online - recent) or sorted(online - {shot['charid']} if shot else online) or sorted(online)
    return random.choice(choices)


def _hold(shot):
    return SPONSOR_HOLD_SEC if shot and shot['by'] in ('sponsor', 'admin') else SHOT_SEC


# ── The director ─────────────────────────────────────────────────────────────

def _director_tick(cur):
    now = int(time.time())
    last = _last_command(cur)
    if last and last[0] == 'pending' and now - (last[2] or 0) < STALE_COMMAND_SEC:
        return  # the server hasn't run the last one yet (one it never ran doesn't hold the camera)

    if last and not _camera_online(cur) and now - (last[2] or 0) < NO_CAMERA_RETRY:
        return  # no spectator online: don't fill the queue

    online = _online(cur)
    if not online:
        return

    shot = _current(cur)

    # Paused on a bot by staff: stay there, whatever the shot's length (and
    # back to it if anything else moved the camera) - until it logs off.
    with _lock:
        held = _state['held']
    if held:
        if held not in online:
            with _lock:
                _state['held'] = None
            print('[camera] hold released: charid %d went offline' % held)
        else:
            if not shot or shot['charid'] != held:
                _queue(cur, held, 'admin')
            return

    parties = _parties(cur, online)
    try:
        fighting = _probe(cur, online, parties, shot)
    except Exception as e:  # (without it the director still works, on the log alone)
        print('[camera] probe failed:', e)
        fighting = {}

    if shot and now - shot['since'] >= MAX_ON_SEC:
        # Hard stop, whatever the reason the normal cut didn't happen: off this bot.
        print('[camera] forcing a cut: charid %d on for %ds' % (shot['charid'], now - shot['since']))
    elif shot and shot['charid'] in online and now - shot['since'] < _hold(shot):
        # Still within the shot - unless it's the director's own and has gone quiet.
        quiet = shot['by'] == 'director' and now - shot['since'] >= MIN_SHOT_SEC and _gone_quiet(cur, shot)
        # Standing around while a fight is on elsewhere: go to the fight.
        with _lock:
            fought = _state.get('fought', {}).get(shot['charid'], 0)
        idle = (shot['by'] == 'director' and now - shot['since'] >= IDLE_CUT_SEC
                and now - max(fought, shot['since']) >= IDLE_CUT_SEC
                and any(c != shot['charid'] for c in fighting)
                and not _in_battlefield(cur, shot))
        if not (quiet or idle):
            return

    _queue(cur, _next_pick(cur, online, shot, parties, fighting), 'director')


def start_director(every_sec=TICK_SEC):
    def loop():
        while True:
            try:
                _with_cursor(_director_tick)
            except Exception as e:  # keep going; log and try next time
                print('[camera] director failed:', e)
            time.sleep(every_sec)

    t = threading.Thread(target=loop, name='camera-director', daemon=True)
    t.start()
    return t


# ── API ──────────────────────────────────────────────────────────────────────

def _may_pick(cur):
    """'admin', 'sponsor' or None for the signed-in account."""
    if 'accid' not in session:
        return None
    if session.get('is_admin'):
        return 'admin'
    cur.execute('SELECT 1 FROM world_bot_sponsors WHERE accid = ? LIMIT 1', (session['accid'],))
    return 'sponsor' if cur.fetchone() else None


@camera.route('/api/spotlight/camera')
def api_camera():
    def load(cur):
        now = int(time.time())
        shot = _current(cur)
        on = None
        if shot:
            zones = bots._zone_name_map(cur)  # (first: it may use the cursor)
            cur.execute('SELECT c.charname, c.pos_zone, s.mjob, s.mlvl, l.race, l.face FROM chars c'
                        ' LEFT JOIN char_stats s ON s.charid = c.charid LEFT JOIN char_look l ON l.charid = c.charid'
                        ' WHERE c.charid = ?', (shot['charid'],))
            row = cur.fetchone()
            if row:
                # (everything the page's bar shows, for a bot that isn't in the Spotlight ranking)
                with _lock:
                    why = _state['why'].get(shot['charid'], '') if shot['by'] == 'director' else ''
                on = {'charid': shot['charid'], 'name': row[0], 'zone_id': row[1], 'zone': zones.get(row[1], ''),
                      'reason': why,
                      'job': bots._abbr(row[2]), 'level': row[3] or 0, 'race': row[4], 'face': row[5],
                      'since': shot['since'], 'by': shot['by'], 'until': shot['since'] + _hold(shot)}
                with _lock:
                    if _state['held'] == shot['charid']:
                        on['held'], on['until'] = True, None  # (paused: no end)
        role = _may_pick(cur)
        wait = 0
        if role == 'sponsor':  # (staff have no wait - the pick and Next don't hold them to one)
            wait = max(0, int(_picked.get(session['accid'], 0) + PICK_COOLDOWN_SEC - now))
        return {'on': on, 'live': _camera_online(cur), 'stream': STREAM_URL if _stream_ready() else None, 'now': now,
                'can_pick': role is not None, 'pick_wait': wait,
                'up_next': _up_next_list(cur), 'can_queue': role == 'admin', 'can_hold': role == 'admin'}

    return jsonify(_with_cursor(load))


@camera.route('/api/spotlight/camera', methods=['POST'])
def api_camera_pick():
    data = request.get_json(silent=True) or {}
    try:
        charid = int(data.get('charid'))
    except (TypeError, ValueError):
        return jsonify(error='charid required'), 400

    def pick(cur):
        role = _may_pick(cur)
        if role is None:
            return 403, {'error': 'Only sponsors can move the camera.'}
        now = time.time()
        if role != 'admin' and now - _picked.get(session['accid'], 0) < PICK_COOLDOWN_SEC:
            return 429, {'error': 'You moved the camera a moment ago - try again in a minute.'}
        if charid not in _online(cur):
            return 409, {'error': 'That bot is not online.'}
        if not _camera_online(cur):
            return 409, {'error': 'The camera is not running right now.'}
        _picked[session['accid']] = now
        _queue(cur, charid, role)  # (no account names in the log: shown publicly)
        return 201, {'ok': True}

    status, body = _with_cursor(pick)
    return jsonify(body), status


# ── The video (HLS from MediaMTX, passed on) ─────────────────────────────────

def _stream_ready():
    """Is MediaMTX serving the camera? (checked at most every 10s)"""
    now = time.time()
    if now - _stream_up['at'] < 10:
        return _stream_up['up']
    try:
        with urllib.request.urlopen(HLS_UPSTREAM + 'index.m3u8', timeout=2) as r:
            up = r.status == 200
    except (urllib.error.URLError, OSError):
        up = False
    _stream_up.update(at=now, up=up)
    return up


_HLS_TYPES = {'.m3u8': 'application/vnd.apple.mpegurl', '.ts': 'video/mp2t', '.mp4': 'video/mp4', '.m4s': 'video/iso.segment'}


@camera.route('/live/cam/<path:sub>')
def live(sub):
    # Only HLS files, by name: nothing else of MediaMTX is reachable.
    if '..' in sub or not any(sub.split('?')[0].endswith(ext) for ext in _HLS_TYPES):
        abort(404)
    url = HLS_UPSTREAM + sub
    if request.query_string:
        url += '?' + request.query_string.decode('ascii', 'ignore')
    try:
        with urllib.request.urlopen(url, timeout=10) as r:
            body = r.read()
            status = r.status
    except urllib.error.HTTPError as e:
        return Response(status=e.code)
    except (urllib.error.URLError, OSError):
        return Response(status=503)
    ext = next(ext for ext in _HLS_TYPES if sub.split('?')[0].endswith(ext))
    resp = Response(body, status=status, mimetype=_HLS_TYPES[ext])
    resp.headers['Cache-Control'] = 'no-cache' if ext == '.m3u8' else 'max-age=60'
    return resp


# ── Captions ─────────────────────────────────────────────────────────────────
#
# The battle log of the bot on camera, for the Spotlight page to lay over the
# video (as the in-game log would print it - battle_log.py). Read from its
# live-view snapshot (world_bot_live; it's kept on the watch list here, as the
# director's probe does) and shared by every viewer: one read per CAPTION_CACHE_SEC.

CAPTION_CACHE_SEC = 1.5
CAPTION_LINES     = 30
_captions = {'at': 0.0, 'data': None}


def _caption_data(cur):
    now = int(time.time())
    shot = _current(cur)
    if not shot:
        return {'charid': None, 'lines': [], 'now': now}
    cur.execute('INSERT INTO world_bot_watch (charid, until_ts) VALUES (?, ?)'
                ' ON DUPLICATE KEY UPDATE until_ts = GREATEST(until_ts, VALUES(until_ts))',
                (shot['charid'], now + PROBE_WATCH_SEC))
    cur.execute('SELECT ts, data FROM world_bot_live WHERE charid = ?', (shot['charid'],))
    row = cur.fetchone()
    lines = []
    if row and now - row[0] <= 10:
        try:
            records = json.loads(row[1] or '{}').get('battle')
        except ValueError:
            records = None
        lines = [l for l in battle_log.render(cur, records, shot['charid']) if (l.get('ts') or 0) >= shot['since']]
    return {'charid': shot['charid'], 'lines': lines[-CAPTION_LINES:], 'now': now}


@camera.route('/api/spotlight/camera/log')
def api_camera_log():
    with _lock:
        fresh = _captions['data'] is not None and time.time() - _captions['at'] < CAPTION_CACHE_SEC
        data = _captions['data']
    if not fresh:
        data = _with_cursor(_caption_data)
        with _lock:
            _captions.update(at=time.time(), data=data)
    return jsonify(data)


@camera.route('/api/spotlight/camera/next', methods=['POST'])
def api_camera_next():
    """Skip to the director's next pick (sponsors and admins; the same cooldown as a pick)."""
    def skip(cur):
        role = _may_pick(cur)
        if role is None:
            return 403, {'error': 'Only sponsors can move the camera.'}
        now = time.time()
        if role != 'admin' and now - _picked.get(session['accid'], 0) < PICK_COOLDOWN_SEC:
            return 429, {'error': 'You moved the camera a moment ago - try again in a minute.'}
        if not _camera_online(cur):
            return 409, {'error': 'The camera is not running right now.'}
        online = _online(cur)
        if not online:
            return 409, {'error': 'Nobody is online to watch.'}
        _picked[session['accid']] = now
        # (as the director: the next shot gets the director's timing, not a sponsor hold)
        _queue(cur, _next_pick(cur, online, _current(cur)), 'director')
        return 201, {'ok': True}

    status, body = _with_cursor(skip)
    return jsonify(body), status


# ── Coming up (the Spotlight page's schedule) ────────────────────────────────
#
# What's going on that's worth tuning in for, grouped - from the same log
# events the director ranks by (DIRECTOR_EVENTS), each still open: no result
# logged since, and within the time it usually takes.

COMING_UP = (
    # (key, heading, events, close events)
    ('arena',  'In a battlefield now',        ('bcnm_entered',),            BCNM_CLOSE),
    ('bcnm',   'Heading to a battlefield',    ('bcnm_set_off', 'bcnm_plan'), BCNM_CLOSE + ('bcnm_entered',)),
    ('nm',     'Hunting notorious monsters',  ('nm_spotted', 'nm_camp', 'goal_nm'), NM_CLOSE),
)
COMING_UP_MAX = 6   # per group
_coming = {'at': 0.0, 'data': None}


def _coming_up(cur):
    now = int(time.time())
    online = _online(cur)
    longest = max(sec for _, sec in DIRECTOR_EVENTS.values())
    events = set(DIRECTOR_EVENTS) | set(NM_CLOSE) | set(BCNM_CLOSE) | {'gathering'}
    cur.execute('SELECT l.ts, l.charid, c.charname, l.zone_id, l.event, l.message FROM world_bot_log l'
                ' JOIN chars c ON c.charid = l.charid WHERE l.ts >= ? AND l.event IN (%s) ORDER BY l.id'
                % ','.join('?' * len(events)), (now - max(longest, GATHERING_SEC),) + tuple(events))
    rows = [r for r in cur.fetchall() if r[1] in online]
    zones = bots._zone_name_map(cur)

    last = {}  # (charid, event) -> ts
    for ts, cid, _, _, event, _ in rows:
        last[(cid, event)] = ts

    # Where each is now (the log has where it was when it set off), and its
    # party: one line per party (members log the same hunt each).
    ids = tuple({r[1] for r in rows})
    where, party = {}, {}
    if ids:
        cur.execute('SELECT charid, pos_zone FROM chars WHERE charid IN (%s)' % ','.join('?' * len(ids)), ids)
        where = dict(cur.fetchall())
        cur.execute('SELECT charid, partyid FROM accounts_parties WHERE charid IN (%s)' % ','.join('?' * len(ids)), ids)
        party = dict(cur.fetchall())
    stage = {e: i for i, e in enumerate(('bcnm_entered', 'nm_spotted', 'bcnm_set_off', 'nm_camp', 'goal_nm', 'bcnm_plan'))}

    groups = []
    for key, heading, opens, closes in COMING_UP:
        latest = {}  # charid -> the newest opening row
        for ts, cid, name, zone, event, message in rows:
            if event not in opens or now - ts > DIRECTOR_EVENTS[event][1]:
                continue
            if any(last.get((cid, c), 0) >= ts for c in closes):
                continue  # (over, or moved on: in the arena now)
            if event == 'bcnm_entered' and where.get(cid) != zone:
                continue  # (left the battlefield's zone: over, whatever was logged)
            latest[cid] = {'charid': cid, 'name': name, 'zone': zones.get(where.get(cid, zone), ''), 'since': ts,
                           'event': event, 'text': message}
        # Furthest along first (in sight, then camping, then heading out), newest first within.
        items, seen = [], set()
        for item in sorted(latest.values(), key=lambda r: (stage.get(r['event'], 9), -r['since'])):
            group = party.get(item['charid']) or ('solo', item['charid'])
            if group in seen:
                continue
            seen.add(group)
            items.append(item)
        if items:
            groups.append({'key': key, 'heading': heading, 'items': items[:COMING_UP_MAX], 'more': max(0, len(items) - COMING_UP_MAX)})

    # Social gatherings going on now (joined lately, still in that zone).
    gathering = {}
    for ts, cid, name, zone, event, message in rows:
        if event == 'gathering' and now - ts <= GATHERING_SEC:
            gathering[cid] = {'charid': cid, 'name': name, 'zone': zones.get(zone, ''), 'zone_id': zone, 'since': ts,
                              'event': event, 'text': message}
    if gathering:
        cur.execute('SELECT charid, pos_zone FROM chars WHERE charid IN (%s)' % ','.join('?' * len(gathering)), tuple(gathering))
        here = dict(cur.fetchall())
        items = sorted((g for cid, g in gathering.items() if here.get(cid) == g['zone_id']), key=lambda r: -r['since'])
        for g in items:
            g.pop('zone_id', None)
        if items:
            groups.append({'key': 'social', 'heading': 'Gatherings', 'items': items[:COMING_UP_MAX], 'more': max(0, len(items) - COMING_UP_MAX)})
    return {'groups': groups, 'now': now}


@camera.route('/api/spotlight/coming-up')
def api_coming_up():
    with _lock:
        fresh = _coming['data'] is not None and time.time() - _coming['at'] < 15
        data = _coming['data']
    if not fresh:
        data = _with_cursor(_coming_up)
        with _lock:
            _coming.update(at=time.time(), data=data)
    return jsonify(data)


# ── The staff list (what the director takes next) ────────────────────────────

def _up_next_list(cur):
    with _lock:
        ids = list(_state['up_next'])
    if not ids:
        return []
    marks = ','.join('?' * len(ids))
    cur.execute('SELECT c.charid, c.charname, (s.charid IS NOT NULL) FROM chars c'
                ' LEFT JOIN accounts_sessions s ON s.charid = c.charid WHERE c.charid IN (%s)' % marks, tuple(ids))
    rows = {r[0]: (r[1], bool(r[2])) for r in cur.fetchall()}
    return [{'charid': c, 'name': rows[c][0], 'online': rows[c][1]} for c in ids if c in rows]


@camera.route('/api/spotlight/camera/hold', methods=['POST'])
def api_camera_hold():
    """Pause the camera on a bot (staff): it stays there, no time limit, till
    released (DELETE) or the bot logs off."""
    data = request.get_json(silent=True) or {}

    def hold(cur):
        if _may_pick(cur) != 'admin':
            return 403, {'error': 'Only staff can pause the camera.'}
        if data.get('charid') not in (None, ''):
            try:
                charid = int(data.get('charid'))
            except (TypeError, ValueError):
                return 400, {'error': 'charid must be a number'}
        else:
            name = str(data.get('name') or '').strip()
            cur.execute('SELECT w.charid FROM world_bots w INNER JOIN chars c ON c.charid = w.charid'
                        ' WHERE c.charname = ? LIMIT 1', (name,))
            row = cur.fetchone()
            if not name or row is None:
                return 404, {'error': 'No world bot by that name.'}
            charid = row[0]
        if charid not in _online(cur):
            return 409, {'error': 'That bot is not online.'}
        if not _camera_online(cur):
            return 409, {'error': 'The camera is not running right now.'}
        with _lock:
            _state['held'] = charid
        shot = _current(cur)
        if not shot or shot['charid'] != charid:
            _queue(cur, charid, 'admin')
        return 201, {'ok': True, 'held': charid}

    status, body = _with_cursor(hold)
    return jsonify(body), status


@camera.route('/api/spotlight/camera/hold', methods=['DELETE'])
def api_camera_release():
    def release(cur):
        if _may_pick(cur) != 'admin':
            return 403, {'error': 'Only staff can pause the camera.'}
        with _lock:
            _state['held'] = None
        return 200, {'ok': True}

    status, body = _with_cursor(release)
    return jsonify(body), status


@camera.route('/api/spotlight/camera/upnext', methods=['POST'])
def api_camera_upnext_add():
    data = request.get_json(silent=True) or {}

    def add(cur):
        if _may_pick(cur) != 'admin':
            return 403, {'error': 'Only staff can line up the camera.'}
        if data.get('charid') not in (None, ''):
            try:
                charid = int(data.get('charid'))
            except (TypeError, ValueError):
                return 400, {'error': 'charid must be a number'}
            cur.execute('SELECT w.charid FROM world_bots w WHERE w.charid = ?', (charid,))
        else:
            name = str(data.get('name') or '').strip()
            if not name:
                return 400, {'error': 'Give a bot name.'}
            cur.execute('SELECT w.charid FROM world_bots w INNER JOIN chars c ON c.charid = w.charid'
                        ' WHERE c.charname = ? LIMIT 1', (name,))
        row = cur.fetchone()
        if row is None:
            return 404, {'error': 'No world bot by that name.'}
        charid = row[0]
        with _lock:
            if charid not in _state['up_next']:
                if len(_state['up_next']) >= UP_NEXT_MAX:
                    return 409, {'error': 'The list is full (%d).' % UP_NEXT_MAX}
                _state['up_next'].append(charid)
        return 201, {'ok': True, 'up_next': _up_next_list(cur)}

    status, body = _with_cursor(add)
    return jsonify(body), status


@camera.route('/api/spotlight/camera/upnext', methods=['DELETE'])
@camera.route('/api/spotlight/camera/upnext/<int:charid>', methods=['DELETE'])
def api_camera_upnext_remove(charid=None):
    def remove(cur):
        if _may_pick(cur) != 'admin':
            return 403, {'error': 'Only staff can line up the camera.'}
        with _lock:
            if charid is None:
                _state['up_next'].clear()
            elif charid in _state['up_next']:
                _state['up_next'].remove(charid)
        return 200, {'ok': True, 'up_next': _up_next_list(cur)}

    status, body = _with_cursor(remove)
    return jsonify(body), status
