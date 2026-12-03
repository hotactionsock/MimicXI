"""Friends between accounts (asked for 2026-12-03, phase 3 of the account
currency plan - wallet.py, shop.py): mutual friends see each other's bots
with a flair, and (phase 4) their bots can be invited into each other's
linkshells.

An account is never shown by its login (that's half of signing in). Friends
find each other by a friend code (each account's own, shareable), or from a
bot's page - "add its sponsor as a friend" - and are shown by their bots.

A friendship is one row per pair (a < b): 'pending' until the other accepts,
then 'accepted'. Declining, cancelling and unfriending delete it.

    GET    /api/me/friends               code, friends (with their bots), requests in and out
    POST   /api/me/friends               { code } or { charid }: ask to be friends
    POST   /api/me/friends/<id>/accept
    DELETE /api/me/friends/<id>          decline, cancel or unfriend
    GET    /api/me/friend-bots           { mine: [charid], friends: [charid] } - for the flair
    GET    /api/bots/<id>/friendship     can this bot's sponsor be asked? (bot.html)
"""
import secrets
import time

from flask import Blueprint, jsonify, request, session

from db import get_connection
import sponsors as sp
from gear_tab import JOB_ABBR

friends = Blueprint('friends', __name__)

MAX_FRIENDS = 50
MAX_PENDING_OUT = 20
CODE_ALPHABET = 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789'  # (no 0/O, 1/I)
CODE_LEN = 6

_CREATE_TABLES = [
    'CREATE TABLE IF NOT EXISTS account_friend_codes ('
    '  accid int(10) unsigned NOT NULL,'
    '  code  char(6)          NOT NULL,'
    '  PRIMARY KEY (accid),'
    '  UNIQUE KEY code (code)'
    ') ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci',
    'CREATE TABLE IF NOT EXISTS account_friends ('
    '  id           int(10) unsigned NOT NULL AUTO_INCREMENT,'
    '  a            int(10) unsigned NOT NULL,'
    '  b            int(10) unsigned NOT NULL,'
    '  requested_by int(10) unsigned NOT NULL,'
    "  status       varchar(8)       NOT NULL DEFAULT 'pending',"
    '  ts           int(10) unsigned NOT NULL,'
    '  accepted_ts  int(10) unsigned NOT NULL DEFAULT 0,'
    '  PRIMARY KEY (id),'
    '  UNIQUE KEY pair (a, b),'
    '  KEY b (b)'
    ') ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci',
]
_ready = False


def _with_cursor(fn):
    global _ready
    conn = get_connection()
    cur = conn.cursor()
    try:
        if not _ready:
            for sql in _CREATE_TABLES:
                cur.execute(sql)
            _ready = True
        return fn(cur)
    finally:
        cur.close()
        conn.close()


def code_of(cur, accid):
    cur.execute('SELECT code FROM account_friend_codes WHERE accid = ?', (accid,))
    row = cur.fetchone()
    if row:
        return row[0]
    for _ in range(20):
        code = ''.join(secrets.choice(CODE_ALPHABET) for _ in range(CODE_LEN))
        try:
            cur.execute('INSERT INTO account_friend_codes (accid, code) VALUES (?, ?)', (accid, code))
            return code
        except Exception:
            cur.execute('SELECT code FROM account_friend_codes WHERE accid = ?', (accid,))
            row = cur.fetchone()
            if row:
                return row[0]
    raise RuntimeError('could not make a friend code')


def _bots_of(cur, accids):
    """{accid: [bot, ...]} - the bots each account sponsors."""
    accids = list(set(accids))
    if not accids:
        return {}
    cur.execute('SELECT s.accid, c.charid, c.charname, cs.mjob, cs.mlvl, l.race, l.face,'
                ' (SELECT 1 FROM accounts_sessions x WHERE x.charid = c.charid LIMIT 1)'
                ' FROM world_bot_sponsors s INNER JOIN chars c ON c.charid = s.charid'
                ' LEFT JOIN char_stats cs ON cs.charid = c.charid LEFT JOIN char_look l ON l.charid = c.charid'
                ' WHERE s.accid IN (%s) ORDER BY cs.mlvl DESC' % ','.join('?' * len(accids)), accids)
    out = {a: [] for a in accids}
    for accid, charid, name, mjob, mlvl, race, face, online in cur.fetchall():
        out[accid].append({'charid': charid, 'name': name, 'job': JOB_ABBR[mjob] if mjob and 0 < mjob < len(JOB_ABBR) else None,
                           'level': mlvl, 'race': race, 'face': face, 'online': bool(online)})
    return out


def friend_accids(cur, accid):
    cur.execute("SELECT IF(a = ?, b, a) FROM account_friends WHERE (a = ? OR b = ?) AND status = 'accepted'",
                (accid, accid, accid))
    return [r[0] for r in cur.fetchall()]


def incoming_count(cur, accid):
    try:
        cur.execute("SELECT COUNT(*) FROM account_friends WHERE (a = ? OR b = ?) AND status = 'pending' AND requested_by <> ?",
                    (accid, accid, accid))
        return int(cur.fetchone()[0])
    except Exception:
        return 0  # (the table isn't there until someone opens friends)


def _sponsor_accid(cur, charid):
    cur.execute('SELECT accid FROM world_bot_sponsors WHERE charid = ?', (charid,))
    row = cur.fetchone()
    return row[0] if row else None


def _pair(x, y):
    return (x, y) if x < y else (y, x)


def _row_of(cur, accid, other):
    a, b = _pair(accid, other)
    cur.execute('SELECT id, status, requested_by FROM account_friends WHERE a = ? AND b = ?', (a, b))
    return cur.fetchone()


@friends.route('/api/me/friends')
def api_my_friends():
    if not sp._signed_in():
        return jsonify(error='Not authenticated'), 401
    accid = session['accid']

    def read(cur):
        cur.execute('SELECT id, a, b, requested_by, status, ts, accepted_ts FROM account_friends WHERE a = ? OR b = ?'
                    ' ORDER BY ts DESC', (accid, accid))
        rows = cur.fetchall()
        others = [b if a == accid else a for _, a, b, *_ in rows]
        bots = _bots_of(cur, others)
        out = {'code': code_of(cur, accid), 'friends': [], 'incoming': [], 'outgoing': []}
        for fid, a, b, by, status, ts, acc_ts in rows:
            other = b if a == accid else a
            entry = {'id': fid, 'ts': ts, 'since': acc_ts or None, 'bots': bots.get(other, [])}
            if status == 'accepted':
                out['friends'].append(entry)
            elif by == accid:
                out['outgoing'].append(entry)
            else:
                out['incoming'].append(entry)
        return out

    return jsonify(_with_cursor(read))


@friends.route('/api/me/friends', methods=['POST'])
def api_add_friend():
    if not sp._signed_in():
        return jsonify(error='Sign in to add friends'), 401
    accid = session['accid']
    data = request.get_json(silent=True) or {}

    def act(cur):
        other = None
        code = str(data.get('code') or '').strip().upper().replace('-', '').replace(' ', '')
        if code:
            cur.execute('SELECT accid FROM account_friend_codes WHERE code = ?', (code,))
            row = cur.fetchone()
            if row is None:
                return 404, {'error': 'No one has that friend code'}
            other = row[0]
        elif data.get('charid'):
            try:
                other = _sponsor_accid(cur, int(data.get('charid')))
            except (TypeError, ValueError):
                other = None
            if other is None:
                return 404, {'error': "That bot hasn't got a sponsor to befriend"}
        else:
            return 400, {'error': 'Give a friend code'}
        if other == accid:
            return 400, {'error': "That's you"}

        row = _row_of(cur, accid, other)
        now = int(time.time())
        if row:
            fid, status, by = row
            if status == 'accepted':
                return 409, {'error': "You're already friends"}
            if by == accid:
                return 409, {'error': 'You have already asked - waiting for them'}
            # (they asked us first: asking back accepts)
            cur.execute("UPDATE account_friends SET status = 'accepted', accepted_ts = ? WHERE id = ?", (now, fid))
            return 200, {'ok': True, 'status': 'accepted'}
        if len(friend_accids(cur, accid)) >= MAX_FRIENDS:
            return 400, {'error': 'You have %d friends - the most there can be' % MAX_FRIENDS}
        cur.execute("SELECT COUNT(*) FROM account_friends WHERE requested_by = ? AND status = 'pending'", (accid,))
        if cur.fetchone()[0] >= MAX_PENDING_OUT:
            return 400, {'error': 'Too many requests waiting - give them time'}
        a, b = _pair(accid, other)
        cur.execute('INSERT INTO account_friends (a, b, requested_by, ts) VALUES (?, ?, ?, ?)', (a, b, accid, now))
        return 201, {'ok': True, 'status': 'pending'}

    status, body = _with_cursor(act)
    return jsonify(body), status


@friends.route('/api/me/friends/<int:fid>/accept', methods=['POST'])
def api_accept_friend(fid):
    if not sp._signed_in():
        return jsonify(error='Not authenticated'), 401
    accid = session['accid']

    def act(cur):
        cur.execute("UPDATE account_friends SET status = 'accepted', accepted_ts = ? WHERE id = ? AND status = 'pending'"
                    " AND (a = ? OR b = ?) AND requested_by <> ?", (int(time.time()), fid, accid, accid, accid))
        return (200, {'ok': True}) if cur.rowcount else (404, {'error': 'No such request'})

    status, body = _with_cursor(act)
    return jsonify(body), status


@friends.route('/api/me/friends/<int:fid>', methods=['DELETE'])
def api_remove_friend(fid):
    if not sp._signed_in():
        return jsonify(error='Not authenticated'), 401
    accid = session['accid']

    def act(cur):
        cur.execute('DELETE FROM account_friends WHERE id = ? AND (a = ? OR b = ?)', (fid, accid, accid))
        return (200, {'ok': True}) if cur.rowcount else (404, {'error': 'Not found'})

    status, body = _with_cursor(act)
    return jsonify(body), status


@friends.route('/api/me/friend-bots')
def api_friend_bots():
    accid = session.get('accid')
    if not accid:
        return jsonify(mine=[], friends=[])

    def read(cur):
        bots = _bots_of(cur, [accid] + friend_accids(cur, accid))
        mine = [b['charid'] for b in bots.pop(accid, [])]
        return {'mine': mine, 'friends': [b['charid'] for lst in bots.values() for b in lst]}

    return jsonify(_with_cursor(read))


@friends.route('/api/bots/<int:charid>/friendship')
def api_bot_friendship(charid):
    """For the bot page's "Add friend": none (no sponsor), mine, friend,
    asked (we asked), asking (they asked us), or can."""
    accid = session.get('accid')

    def read(cur):
        other = _sponsor_accid(cur, charid)
        if other is None:
            return {'state': 'none'}
        if not accid:
            return {'state': 'signin'}
        if other == accid:
            return {'state': 'mine'}
        row = _row_of(cur, accid, other)
        if row is None:
            return {'state': 'can'}
        fid, status, by = row
        return {'state': 'friend' if status == 'accepted' else 'asked' if by == accid else 'asking', 'id': fid}

    return jsonify(_with_cursor(read))
