"""
The site-wide news ticker: only the exceptional (shell.js shows it under the
header on every page).

    GET /api/ticker     the last TICKER_WINDOW_SEC of it, newest first

What counts (ticker.json - edited by hand, read again every CONFIG_SEC):
  * an HNM beaten        (nm_defeated, its name in "hnm"; one line per party)
  * a ZNM beaten         (nm_defeated, its name in "znm" with its tier)
  (named for the linkshell whose event set out for it; else the killers'
  endgame linkshell - their social one if none; a bot's name only when
  none of them is in one)
  * a famous item        (obtained, its name in "items")
  * a server first       (a Hall of Fame first place)
  * a level 75           (level_up to 75)
From the bots' activity log (world_bot_log) and the Hall of Fame table.
"""
import json
import os
import re
import threading
import time

from flask import Blueprint, jsonify

import hall_of_fame
from db import get_connection

ticker = Blueprint('ticker', __name__)

HERE              = os.path.dirname(os.path.abspath(__file__))
CONFIG_FILE       = os.path.join(HERE, 'ticker.json')
CONFIG_SEC        = 60
TICKER_WINDOW_SEC = 24 * 3600
TICKER_MAX        = 20
CACHE_SEC         = 20
GROUP_SEC         = 120   # an HNM's kill logged by each party member this close together: one line
SOURCE_SEC        = 300   # a drop this soon after a battlefield win / NM kill came from it
SOURCE_LATE_SEC   = 60    # ...or this soon before (a battlefield's win is logged after its crate is opened)
LS_EVENT_SEC      = 3 * 3600  # an NM kill this soon after a linkshell set out for it was theirs

_lock   = threading.Lock()
_config = {'at': 0.0, 'mtime': None, 'data': None}
_cache  = {'at': 0.0, 'data': None}


def _norm(name):
    return ' '.join(str(name or '').replace('_', ' ').replace("'", '').lower().split())


def _settings():
    """ticker.json, normalised; re-read when it changes (checked every CONFIG_SEC)."""
    now = time.time()
    with _lock:
        if _config['data'] is not None and now - _config['at'] < CONFIG_SEC:
            return _config['data']
    try:
        mtime = os.path.getmtime(CONFIG_FILE)
        if _config['data'] is not None and mtime == _config['mtime']:
            data = _config['data']
        else:
            with open(CONFIG_FILE, encoding='utf-8') as f:
                raw = json.load(f)
            data = {'hnm': {_norm(n) for n in raw.get('hnm', [])},
                    'znm': {_norm(n): int(t) for n, t in (raw.get('znm') or {}).items()},
                    'items': {_norm(n) for n in raw.get('items', [])},
                    'firsts': bool(raw.get('hall_of_fame_firsts', True)),
                    'level_75': bool(raw.get('level_75', True))}
    except (OSError, ValueError) as e:
        print('[ticker] ticker.json unreadable:', e)
        data = _config['data'] or {'hnm': set(), 'znm': {}, 'items': set(), 'firsts': True, 'level_75': True}
        mtime = _config['mtime']
    with _lock:
        _config.update(at=now, mtime=mtime, data=data)
    return data


def _milestone_labels():
    labels = {}
    for key, group, entries in hall_of_fame.GROUPS:
        for milestone, label in entries:
            # (the per-job ones are labelled with just the job)
            labels[milestone] = 'first level 75 ' + label if key == 'jobs' else label[:1].lower() + label[1:]
    return labels


def _killers_shell(cur, charids):
    """The linkshell most of these bots are in (endgame first, then social), or None."""
    import linkshells
    for kind in ('endgame', 'social'):
        tally = {}
        for cid in charids:
            try:
                ls = linkshells.linkshell_of(cur, cid, kind=kind)
            except Exception:
                ls = None
            if ls and ls.get('name'):
                tally[ls['name']] = tally.get(ls['name'], 0) + 1
        if tally:
            return max(tally.items(), key=lambda kv: kv[1])[0]
    return None


def _build(cur):
    cfg = _settings()
    since = int(time.time()) - TICKER_WINDOW_SEC
    items = []

    # HNMs and ZNMs beaten: one line per kill (party members log it each).
    if cfg['hnm'] or cfg['znm']:
        cur.execute("SELECT l.ts, l.charid, c.charname, JSON_VALUE(l.data, '$.nm') FROM world_bot_log l"
                    " JOIN chars c ON c.charid = l.charid WHERE l.ts >= ? AND l.event = 'nm_defeated' ORDER BY l.ts", (since,))
        kills = {}
        for ts, cid, name, nm in cur.fetchall():
            if _norm(nm) not in cfg['hnm'] and _norm(nm) not in cfg['znm']:
                continue
            group = kills.get(nm)
            if group and ts - group['last'] <= GROUP_SEC:
                group['last'] = ts
                if name not in group['names']:
                    group['names'].append(name)
                    group['charids'].append(cid)
                continue
            group = {'ts': ts, 'last': ts, 'charid': cid, 'names': [name], 'charids': [cid], 'nm': nm}
            kills[nm] = group
            items.append(group)
        # (a linkshell event's kill reads as the linkshell, not whoever landed
        # the last blow: "Elysium set out for Vulpangue with 9 members")
        outings = []
        if any('nm' in i for i in items):
            cur.execute("SELECT ts, message FROM world_bot_log FORCE INDEX(category_ts) WHERE category = 'endgame'"
                        " AND ts >= ? AND event = 'ls_event_started'", (since - LS_EVENT_SEC,))
            for ts, message in cur.fetchall():
                m = re.match(r'(.+?) set out for (.+?) with \d+ members?', message or '')
                if m:
                    outings.append((ts, m.group(1), _norm(m.group(2))))
        for g in [i for i in items if 'nm' in i]:
            who = g['names'][0] if len(g['names']) == 1 else '{}\'s party'.format(g['names'][0])
            shell = next((o[1] for o in sorted(outings, key=lambda o: -o[0])
                          if o[2] == _norm(g['nm']) and 0 <= g['ts'] - o[0] <= LS_EVENT_SEC), None)
            # (no event for it: an HNM kill is still a linkshell's - the one
            # most of its killers are in, endgame first, 2026-12-06)
            if shell is None:
                shell = _killers_shell(cur, g.get('charids') or [g['charid']])
            tier = cfg['znm'].get(_norm(g['nm']))
            if tier:
                g.update(kind='znm', text='{} defeated {}, a tier {} Zeni NM!'.format(shell or who, g['nm'], tier))
            else:
                g.update(kind='hnm', text='{} defeated {}!'.format(shell or who, g['nm']))

    # Famous drops - and where from: the battlefield its team had just won
    # (an Armoury Crate - Kraken Club from Up in Arms), or the NM it had just beaten.
    if cfg['items']:
        cur.execute("SELECT l.ts, l.charid, c.charname, JSON_VALUE(l.data, '$.item') FROM world_bot_log l"
                    " JOIN chars c ON c.charid = l.charid WHERE l.ts >= ? AND l.event = 'obtained' ORDER BY l.ts", (since,))
        drops = [r for r in cur.fetchall() if _norm(r[3]) in cfg['items']]
        sources = []  # (ts, {charids}, 'in X' / 'from X')
        if drops:
            cur.execute("SELECT ts, charid, event, data FROM world_bot_log WHERE ts >= ? AND event IN ('bcnm_won', 'nm_defeated')",
                        (since - SOURCE_SEC,))
            for ts, cid, event, raw in cur.fetchall():
                try:
                    d = json.loads(raw or '{}')
                except ValueError:
                    d = {}
                if event == 'bcnm_won':
                    who = {cid} | {int(x) for x in str(d.get('member_ids') or '').split(',') if x.strip().isdigit()}
                    title = str(d.get('name') or '').replace('_', ' ').title()
                    sources.append((ts, who, 'in ' + title if title else ''))
                elif d.get('nm'):
                    sources.append((ts, {cid}, 'from ' + d['nm']))
        for ts, cid, name, item in drops:
            where = next((s[2] for s in sorted(sources, key=lambda s: -s[0])
                          if cid in s[1] and -SOURCE_LATE_SEC <= ts - s[0] <= SOURCE_SEC and s[2]), '')
            items.append({'ts': ts, 'charid': cid, 'kind': 'drop',
                          'text': '{} obtained the {}{}!'.format(name, item, ' ' + where if where else '')})

    # Server firsts (Hall of Fame first places).
    if cfg['firsts']:
        labels = _milestone_labels()
        cur.execute('SELECT ts, charid, charname, milestone FROM world_bot_hall_of_fame WHERE season = ? AND place = 1 AND ts >= ?',
                    (hall_of_fame.SEASON, since))
        for ts, cid, name, milestone in cur.fetchall():
            label = labels.get(milestone)
            if label:
                items.append({'ts': ts, 'charid': cid, 'kind': 'first', 'text': 'Server first! {}: {}'.format(name, label[:1].upper() + label[1:])})

    # Level 75s: once per bot and job (a level sync and back logs it again),
    # and not beside its own server first.
    if cfg['level_75']:
        firsts = {(i['charid'], i['ts'] // GROUP_SEC) for i in items if i['kind'] == 'first'}
        cur.execute("SELECT ts, charid, message, JSON_VALUE(data, '$.job') FROM world_bot_log WHERE ts >= ? AND event = 'level_up'"
                    " AND JSON_VALUE(data, '$.level') + 0 = 75 ORDER BY ts", (since,))
        seen = set()
        for ts, cid, message, job in cur.fetchall():
            if (cid, job) in seen or (cid, ts // GROUP_SEC) in firsts or (cid, ts // GROUP_SEC - 1) in firsts:
                continue
            seen.add((cid, job))
            items.append({'ts': ts, 'charid': cid, 'kind': 'level', 'text': message})

    # The tester bots (testers.py) are never news: no firsts, kills or drops.
    import testers
    skip = testers.tester_ids(cur)
    items = [i for i in items if i['charid'] not in skip]

    items.sort(key=lambda i: -i['ts'])
    out =[{'ts': i['ts'], 'charid': i['charid'], 'kind': i['kind'], 'text': i['text']} for i in items[:TICKER_MAX]]
    return {'items': out, 'now': int(time.time())}


@ticker.route('/api/ticker')
def api_ticker():
    with _lock:
        fresh = _cache['data'] is not None and time.time() - _cache['at'] < CACHE_SEC
        data = _cache['data']
    if not fresh:
        conn = get_connection()
        try:
            data = _build(conn.cursor())
        finally:
            conn.close()
        with _lock:
            _cache.update(at=time.time(), data=data)
    return jsonify(data)
