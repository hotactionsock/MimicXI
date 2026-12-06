"""Player-founded linkshells (phase 4 of the account currency plan - wallet.py,
shop.py, friends.py; asked for 2026-12-03).

Bought in the Shard shop: one of your bots founds a social or endgame
linkshell, under a name you type, with a second bot - another of yours, or a
friend's (then the friend must accept first). After that you can put more of
your bots and (again with their OK) your friends' bots in, take them out, or
break it up. The map server does the work (worldbots_linkshell.lua
playerFound / playerAdd / playerRemove / playerDisband through
`!worldbot linkshell player|add|remove|disband`, queued in world_bot_commands);
this module keeps the orders and invitations, and settles them once the
command has run (a founding that fails is refunded).

The decisions: the player types the name; a friend's bot is never moved
without its sponsor's OK; the founder's bot is locked as leader and the bots
sponsors put in never leave or get kicked on their own; founding needs a
second bot.

    GET  /api/me/linkshells                    yours, the ones your bots were put in, invitations
    POST /api/me/linkshells/<pid>/invite       { charid }: your bot goes in; a friend's is asked
    POST /api/me/linkshells/<pid>/remove       { charid }: founder - any but the leader; else your own bot
    POST /api/me/linkshells/<pid>/disband      founder only
    POST /api/me/linkshells/<pid>/officer      { charid, on }: founder - makes a member an officer or not
    POST /api/me/linkshells/<pid>/settings     { apps, recruit, roles, standards }: founder, endgame
    POST /api/me/linkshells/<pid>/applications/<charid>/accept|reject   founder, endgame

The founder runs the shell (asked for 2026-12-03): it picks the officers
(nobody is promoted on their own), and for an endgame shell says who decides
applications (the officers, the founder, or nobody - closed), whether the
officers go out recruiting, which roles it's after and how high its bar is.
The settings are one server variable the map server reads every check
(WB_LS_<id>_CFG - worldbots_linkshell.lua).
    POST /api/me/ls-invites/<id>/accept|decline
    DELETE /api/me/ls-invites/<id>             cancel one you sent
"""
import re
import time

from flask import Blueprint, jsonify, request, session

from db import get_connection
import friends as F
import linkshells as L
import bots as bots_module
import sponsors as sp
import wallet as W

player_ls = Blueprint('player_ls', __name__)

KINDS = {'ls_social': 'social', 'ls_endgame': 'endgame'}
EG_LEVEL = 70            # worldbots_linkshell.lua EG_LEVEL
NAME_RE = re.compile(r'^[A-Z][A-Za-z]{2,19}$')
INVITE_TTL = 7 * 86400   # an unanswered invitation lapses
COMMAND_STALE = 15 * 60  # a command the map server never ran: given up on

# WB_LS_<id>_CFG = apps + 4*recruiting off + 8*roles + 128*standards (worldbots_linkshell.lua)
APP_MODES = ('officers', 'me', 'closed')
ROLE_BITS = {'tank': 1, 'healer': 2, 'support': 4, 'damage': 8}
STANDARDS = ('normal', 'relaxed', 'strict')


def _cfg_var(ls_id):
    return 'WB_LS_%d_CFG' % ls_id


def read_settings(cur, ls_id):
    cur.execute('SELECT value FROM server_variables WHERE name = ?', (_cfg_var(ls_id),))
    row = cur.fetchone()
    v = int(row[0] or 0) if row else 0
    roles = (v // 8) % 16
    return {'apps': APP_MODES[min(v % 4, 2)], 'recruit': (v // 4) % 2 == 0,
            'roles': [r for r, b in ROLE_BITS.items() if roles & b],
            'standards': STANDARDS[min((v // 128) % 4, 2)]}


def _write_settings(cur, ls_id, st):
    v = APP_MODES.index(st['apps']) + (0 if st['recruit'] else 4) + \
        8 * sum(ROLE_BITS[r] for r in st['roles']) + 128 * STANDARDS.index(st['standards'])
    cur.execute('INSERT INTO server_variables (name, value) VALUES (?, ?) ON DUPLICATE KEY UPDATE value = VALUES(value)',
                (_cfg_var(ls_id), v))

_CREATE_TABLES = [
    'CREATE TABLE IF NOT EXISTS account_linkshells ('
    '  id         int(10) unsigned NOT NULL AUTO_INCREMENT,'
    '  accid      int(10) unsigned NOT NULL,'
    '  ls_id      int(10) unsigned NOT NULL DEFAULT 0,'
    '  kind       varchar(8)       NOT NULL,'
    '  name       varchar(20)      NOT NULL,'
    '  leader     int(10) unsigned NOT NULL,'
    '  other      int(10) unsigned NOT NULL,'
    "  status     varchar(10)      NOT NULL DEFAULT 'waiting',"
    '  ts         int(10) unsigned NOT NULL,'
    '  order_id   int(10) unsigned NOT NULL DEFAULT 0,'
    '  price      int(10) unsigned NOT NULL DEFAULT 0,'
    "  currency   varchar(16)      NOT NULL DEFAULT 'shard',"
    '  command_id int(10) unsigned NOT NULL DEFAULT 0,'
    '  error      varchar(200)     NULL,'
    '  PRIMARY KEY (id),'
    '  KEY accid (accid),'
    '  KEY ls_id (ls_id)'
    ') ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci',
    # kind: 'found' (the second founder) or 'join'
    'CREATE TABLE IF NOT EXISTS account_ls_invites ('
    '  id         int(10) unsigned NOT NULL AUTO_INCREMENT,'
    '  ts         int(10) unsigned NOT NULL,'
    '  pls_id     int(10) unsigned NOT NULL,'
    '  from_accid int(10) unsigned NOT NULL,'
    '  to_accid   int(10) unsigned NOT NULL,'
    '  charid     int(10) unsigned NOT NULL,'
    "  kind       varchar(6)       NOT NULL DEFAULT 'join',"
    "  status     varchar(10)      NOT NULL DEFAULT 'pending',"
    '  command_id int(10) unsigned NOT NULL DEFAULT 0,'
    '  error      varchar(200)     NULL,'
    '  PRIMARY KEY (id),'
    '  KEY to_accid (to_accid, status),'
    '  KEY pls_id (pls_id)'
    ') ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci',
]
_ready = False


class LsError(Exception):
    pass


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


def _command(cur, text):
    cur.execute('INSERT INTO world_bot_commands (created, source, command) VALUES (?, ?, ?)',
                (int(time.time()), 'player_ls', text))
    return cur.lastrowid


def _names(cur, ids):
    ids = [i for i in set(ids) if i]
    if not ids:
        return {}
    cur.execute('SELECT charid, charname FROM chars WHERE charid IN (%s)' % ','.join('?' * len(ids)), ids)
    return dict(cur.fetchall())


def _sponsor(cur, charid):
    return F._sponsor_accid(cur, charid)


def _endgame_ready(cur, charid):
    """As worldbots_linkshell.lua endgameReady, near enough: its best main job."""
    cur.execute("SELECT value FROM server_variables WHERE name = ?", ('WB_MLV_%d' % charid,))
    row = cur.fetchone()
    if row and int(row[0] or 0) >= EG_LEVEL:
        return True
    cur.execute('SELECT GREATEST(war, mnk, whm, blm, rdm, thf, pld, drk, bst, brd, rng, sam, nin, drg, smn, blu,'
                ' cor, pup, dnc, sch, geo, run) FROM char_jobs WHERE charid = ?', (charid,))
    row = cur.fetchone()
    return bool(row and int(row[0] or 0) >= EG_LEVEL)


def _may_use(cur, accid, charid):
    """'mine', 'friend' (its sponsor is a friend: they must say yes) or None."""
    owner = _sponsor(cur, charid)
    if owner is None:
        return None, None
    if owner == accid:
        return 'mine', owner
    if owner in F.friend_accids(cur, accid):
        return 'friend', owner
    return None, owner


def check_name(cur, name):
    name = str(name or '').strip()
    if not NAME_RE.match(name):
        raise LsError('A name is one word of 3-20 letters, starting with a capital (like RedMages)')
    low = name.lower()
    if any(s['name'].lower() == low for s in L._registry(cur).values()):
        raise LsError('There is already a linkshell called %s' % name)
    cur.execute("SELECT 1 FROM account_linkshells WHERE LOWER(name) = ? AND status IN ('waiting', 'founding', 'active')",
                (low,))
    if cur.fetchone():
        raise LsError('Someone has already taken the name %s' % name)
    return name


# ── Founding (from shop.py's buy) ───────────────────────────────────────────

def order_found(cur, accid, key, item, data):
    """Pays for and founds (or asks the friend first). Returns (status, body)."""
    _with_cursor(lambda c: None)
    kind = KINDS[key]
    try:
        leader, other = int(data.get('charid')), int(data.get('other'))
    except (TypeError, ValueError):
        return 400, {'error': 'Pick your founding bot and a second bot'}
    try:
        if leader == other:
            raise LsError('Pick two different bots')
        if _sponsor(cur, leader) != accid:
            raise LsError('The founder must be one of your bots')
        use, owner = _may_use(cur, accid, other)
        if use is None:
            raise LsError('The second bot must be yours or a friend\'s')
        name = check_name(cur, data.get('name'))
        names = _names(cur, [leader, other])
        if kind == 'endgame':
            for c in (leader, other):
                if not _endgame_ready(cur, c):
                    raise LsError('%s needs a main job at level %d for an endgame linkshell' % (names.get(c, '?'), EG_LEVEL))
        cur.execute("SELECT 1 FROM account_linkshells WHERE accid = ? AND status IN ('waiting', 'founding')", (accid,))
        if cur.fetchone():
            raise LsError('You already have a linkshell being founded - wait for that one first')

        try:
            W._with_cursor(lambda c: None)
            W.change(cur, accid, item['currency'], -item['price'], 'shop', '%s %s' % (item['name'], name))
        except W.WalletError as e:
            raise LsError(str(e))

        now = int(time.time())
        cur.execute('INSERT INTO account_shop_orders (ts, accid, charid, item, currency, price, status, result)'
                    " VALUES (?, ?, ?, ?, ?, ?, 'waiting', ?)",
                    (now, accid, leader, key, item['currency'], item['price'],
                     '{"name": "%s", "other": %d}' % (name, other)))
        order_id = cur.lastrowid
        cur.execute('INSERT INTO account_linkshells (accid, kind, name, leader, other, status, ts, order_id, price, currency)'
                    " VALUES (?, ?, ?, ?, ?, 'waiting', ?, ?, ?, ?)",
                    (accid, kind, name, leader, other, now, order_id, item['price'], item['currency']))
        pid = cur.lastrowid
        if use == 'friend':
            cur.execute("INSERT INTO account_ls_invites (ts, pls_id, from_accid, to_accid, charid, kind) VALUES (?, ?, ?, ?, ?, 'found')",
                        (now, pid, accid, owner, other))
            note = 'waiting for %s\'s sponsor to say yes' % names.get(other, 'their bot')
        else:
            _start_founding(cur, pid)
            note = 'being founded'
        return 201, {'ok': True, 'bot': names.get(leader), 'status': 'waiting', 'items': [],
                     'result': {'name': name, 'linkshell': note, 'waiting': 'linkshell'},
                     'balances': W.balances(cur, accid)}
    except LsError as e:
        return 400, {'error': str(e)}


def _start_founding(cur, pid):
    cur.execute('SELECT accid, kind, name, leader, other FROM account_linkshells WHERE id = ?', (pid,))
    accid, kind, name, leader, other = cur.fetchone()
    cid = _command(cur, 'linkshell player %s %d %d %d %s' % (kind, accid, leader, other, name))
    cur.execute("UPDATE account_linkshells SET status = 'founding', command_id = ? WHERE id = ?", (cid, pid))


def _refund(cur, pid, why):
    cur.execute('SELECT accid, name, price, currency, order_id, status FROM account_linkshells WHERE id = ?', (pid,))
    accid, name, price, currency, order_id, status = cur.fetchone()
    if status in ('failed', 'declined', 'cancelled'):
        return
    if price:
        W.change(cur, accid, currency, price, 'refund', 'Linkshell %s' % name, 'refund:pls:%d' % pid)
    cur.execute("UPDATE account_linkshells SET status = 'failed', error = ? WHERE id = ?", (why[:200], pid))
    if order_id:
        cur.execute("UPDATE account_shop_orders SET status = 'refunded' WHERE id = ?", (order_id,))


def _output(cur, cid):
    """(done, ok, text) for a queued console command."""
    cur.execute('SELECT status, output, created FROM world_bot_commands WHERE id = ?', (cid,))
    row = cur.fetchone()
    if row is None:
        return True, False, 'lost'
    status, out, created = row
    if status in ('pending', 'running'):
        if time.time() - created > COMMAND_STALE:
            return True, False, 'the world did not answer (is the map server up?)'
        return False, False, ''
    m = re.search(r'player-ls: (ok|error) ?(.*)', out or '')
    if m is None:
        return True, False, (out or 'no answer')[:200]
    return True, m.group(1) == 'ok', m.group(2).strip()


def settle(cur):
    """Picks up finished commands and lapsed invitations."""
    _with_cursor(lambda c: None)
    changed = False
    cur.execute("SELECT id, command_id, order_id FROM account_linkshells WHERE status = 'founding' AND command_id > 0")
    for pid, cid, order_id in cur.fetchall():
        done, ok, text = _output(cur, cid)
        if not done:
            continue
        changed = True
        if ok and text.isdigit():
            cur.execute("UPDATE account_linkshells SET status = 'active', ls_id = ? WHERE id = ?", (int(text), pid))
            cur.execute("UPDATE account_shop_orders SET status = 'done' WHERE id = ?", (order_id,))
        else:
            _refund(cur, pid, text or 'it could not be founded')

    cur.execute("SELECT id, command_id FROM account_ls_invites WHERE status = 'accepted' AND command_id > 0 AND kind = 'join'")
    for iid, cid in cur.fetchall():
        done, ok, text = _output(cur, cid)
        if done:
            changed = True
            cur.execute('UPDATE account_ls_invites SET status = ?, error = ? WHERE id = ?',
                        ('done' if ok else 'failed', None if ok else text[:200], iid))

    cutoff = int(time.time()) - INVITE_TTL
    cur.execute("SELECT id, pls_id, kind FROM account_ls_invites WHERE status = 'pending' AND ts < ?", (cutoff,))
    for iid, pid, kind in cur.fetchall():
        changed = True
        cur.execute("UPDATE account_ls_invites SET status = 'lapsed' WHERE id = ?", (iid,))
        if kind == 'found':
            _refund(cur, pid, 'the invitation lapsed')
    if changed:
        L.forget_meta()


def pending_count(cur, accid):
    try:
        cur.execute("SELECT COUNT(*) FROM account_ls_invites WHERE to_accid = ? AND status = 'pending'", (accid,))
        return int(cur.fetchone()[0])
    except Exception:
        return 0  # (no table until the first linkshell)


# ── The API ──────────────────────────────────────────────────────────────────

def _member_rows(cur, accid, shell, friends):
    ids = list(shell['members'])
    names = _names(cur, ids)
    owners = {}
    if ids:
        cur.execute('SELECT charid, accid FROM world_bot_sponsors WHERE charid IN (%s)' % ','.join('?' * len(ids)), ids)
        owners = dict(cur.fetchall())
    out = []
    for c in sorted(ids, key=lambda c: (c != shell['leader'], c not in shell['officers'], (names.get(c) or '').lower())):
        owner = owners.get(c)
        out.append({'charid': c, 'name': names.get(c, '?'),
                    'rank': 'Leader' if c == shell['leader'] else 'Officer' if c in shell['officers']
                    else 'Recruit' if c in shell['recruits'] else 'Member',
                    'whose': 'mine' if owner == accid else 'friend' if owner in friends else 'sponsored' if owner else None})
    return out


@player_ls.route('/api/me/linkshells')
def api_my_linkshells():
    if not sp._signed_in():
        return jsonify(error='Not authenticated'), 401
    accid = session['accid']

    def read(cur):
        settle(cur)
        reg = L._registry(cur)
        friends = set(F.friend_accids(cur, accid))
        cur.execute('SELECT id, ls_id, kind, name, leader, other, status, ts, error FROM account_linkshells'
                    ' WHERE accid = ? ORDER BY id DESC LIMIT 20', (accid,))
        rows = cur.fetchall()
        names = _names(cur, [r[4] for r in rows] + [r[5] for r in rows])
        mine = []
        profiles = None
        for pid, ls_id, kind, name, leader, other, status, ts, error in rows:
            shell = reg.get(ls_id) if ls_id else None
            if status == 'active' and shell is None:
                cur.execute("UPDATE account_linkshells SET status = 'gone' WHERE id = ?", (pid,))
                status = 'gone'
            if status in ('gone',) and time.time() - ts > 14 * 86400:
                continue
            entry = {'id': pid, 'ls_id': ls_id, 'kind': kind, 'name': name, 'status': status, 'ts': ts,
                     'error': error, 'leader': names.get(leader), 'other': names.get(other)}
            if shell:
                entry['members'] = _member_rows(cur, accid, shell, friends)
                if kind == 'endgame':
                    if profiles is None:
                        profiles = {p['charid']: p for p in bots_module._bot_profiles(cur)}
                    entry['settings'] = read_settings(cur, ls_id)
                    entry['applications'] = L._applicants(cur, ls_id, profiles)
                    entry['decisions'] = L._decisions(cur, ls_id, profiles)[:6]
            cur.execute("SELECT i.id, i.charid, c.charname, i.status FROM account_ls_invites i LEFT JOIN chars c ON c.charid = i.charid"
                        " WHERE i.pls_id = ? AND i.status IN ('pending', 'accepted')", (pid,))
            entry['invites'] = [{'id': i, 'charid': c, 'name': n, 'status': s} for i, c, n, s in cur.fetchall()]
            mine.append(entry)

        # Shells your bots were put in by someone else (you may take them out).
        cur.execute("SELECT DISTINCT p.id, p.ls_id, p.kind, p.name FROM account_linkshells p"
                    " INNER JOIN account_ls_invites i ON i.pls_id = p.id AND i.to_accid = ? AND i.status IN ('done', 'accepted')"
                    " WHERE p.status = 'active' AND p.accid <> ?", (accid, accid))
        theirs = []
        for pid, ls_id, kind, name in cur.fetchall():
            shell = reg.get(ls_id)
            if shell:
                members = _member_rows(cur, accid, shell, friends)
                if any(m['whose'] == 'mine' for m in members):
                    theirs.append({'id': pid, 'ls_id': ls_id, 'kind': kind, 'name': name, 'members': members})

        cur.execute("SELECT i.id, i.kind, i.ts, i.charid, c.charname, p.name, p.kind, p.leader, lc.charname"
                    " FROM account_ls_invites i INNER JOIN account_linkshells p ON p.id = i.pls_id"
                    " LEFT JOIN chars c ON c.charid = i.charid LEFT JOIN chars lc ON lc.charid = p.leader"
                    " WHERE i.to_accid = ? AND i.status = 'pending' ORDER BY i.ts DESC", (accid,))
        incoming = [{'id': i, 'kind': k, 'ts': ts, 'charid': c, 'bot': bn, 'name': n, 'ls_kind': lk, 'leader': ln}
                    for i, k, ts, c, bn, n, lk, _l, ln in cur.fetchall()]

        # What you could invite: your bots and your friends' bots.
        pool = F._bots_of(cur, [accid] + list(friends))
        bots = [dict(b, whose='mine') for b in pool.pop(accid, [])] + \
               [dict(b, whose='friend') for lst in pool.values() for b in lst]
        return {'mine': mine, 'theirs': theirs, 'incoming': incoming, 'bots': bots}

    return jsonify(_with_cursor(read))


def _own_shell(cur, pid, accid):
    cur.execute("SELECT ls_id, kind, name, leader FROM account_linkshells WHERE id = ? AND accid = ? AND status = 'active'",
                (pid, accid))
    row = cur.fetchone()
    if row is None:
        raise LsError('That is not one of your linkshells')
    shell = L._registry(cur).get(row[0])
    if shell is None:
        raise LsError('That linkshell has broken up')
    return {'ls_id': row[0], 'kind': row[1], 'name': row[2], 'leader': row[3], 'shell': shell}


def _act(fn):
    if not sp._signed_in():
        return jsonify(error='Not authenticated'), 401
    accid = session['accid']
    data = request.get_json(silent=True) or {}

    def run(cur):
        try:
            return fn(cur, accid, data)
        except LsError as e:
            return 400, {'error': str(e)}

    status, body = _with_cursor(run)
    return jsonify(body), status


@player_ls.route('/api/me/linkshells/<int:pid>/invite', methods=['POST'])
def api_invite(pid):
    def go(cur, accid, data):
        p = _own_shell(cur, pid, accid)
        try:
            charid = int(data.get('charid'))
        except (TypeError, ValueError):
            raise LsError('Pick a bot')
        if charid in p['shell']['members']:
            raise LsError("It's already in %s" % p['name'])
        use, owner = _may_use(cur, accid, charid)
        if use is None:
            raise LsError("Only your bots and your friends' bots")
        name = _names(cur, [charid]).get(charid, '?')
        if p['kind'] == 'endgame' and not _endgame_ready(cur, charid):
            raise LsError('%s needs a main job at level %d' % (name, EG_LEVEL))
        cur.execute("SELECT 1 FROM account_ls_invites WHERE pls_id = ? AND charid = ? AND status IN ('pending', 'accepted')",
                    (pid, charid))
        if cur.fetchone():
            raise LsError('%s has already been asked' % name)
        now = int(time.time())
        if use == 'mine':
            cid = _command(cur, 'linkshell add %d %d' % (p['ls_id'], charid))
            cur.execute("INSERT INTO account_ls_invites (ts, pls_id, from_accid, to_accid, charid, kind, status, command_id)"
                        " VALUES (?, ?, ?, ?, ?, 'join', 'accepted', ?)", (now, pid, accid, accid, charid, cid))
            return 201, {'ok': True, 'status': 'joining', 'message': '%s is joining %s' % (name, p['name'])}
        cur.execute("INSERT INTO account_ls_invites (ts, pls_id, from_accid, to_accid, charid, kind) VALUES (?, ?, ?, ?, ?, 'join')",
                    (now, pid, accid, owner, charid))
        return 201, {'ok': True, 'status': 'asked', 'message': "Asked %s's sponsor" % name}

    return _act(go)


@player_ls.route('/api/me/linkshells/<int:pid>/remove', methods=['POST'])
def api_remove(pid):
    def go(cur, accid, data):
        try:
            charid = int(data.get('charid'))
        except (TypeError, ValueError):
            raise LsError('Pick a bot')
        cur.execute("SELECT accid, ls_id, leader, name FROM account_linkshells WHERE id = ? AND status = 'active'", (pid,))
        row = cur.fetchone()
        if row is None:
            raise LsError('No such linkshell')
        founder, ls_id, leader, name = row
        if charid == leader:
            raise LsError('The leader stays - break the linkshell up instead')
        if founder != accid and _sponsor(cur, charid) != accid:
            raise LsError('You can only take out your own bots')
        _command(cur, 'linkshell remove %d %d' % (ls_id, charid))
        cur.execute("UPDATE account_ls_invites SET status = 'removed' WHERE pls_id = ? AND charid = ? AND status IN ('done', 'accepted')",
                    (pid, charid))
        return 200, {'ok': True, 'message': 'Taken out of %s' % name}

    return _act(go)


@player_ls.route('/api/me/linkshells/<int:pid>/disband', methods=['POST'])
def api_disband(pid):
    def go(cur, accid, data):
        p = _own_shell(cur, pid, accid)
        _command(cur, 'linkshell disband %d' % p['ls_id'])
        cur.execute("UPDATE account_linkshells SET status = 'gone' WHERE id = ?", (pid,))
        cur.execute("UPDATE account_ls_invites SET status = 'cancelled' WHERE pls_id = ? AND status = 'pending'", (pid,))
        return 200, {'ok': True, 'message': '%s is breaking up' % p['name']}

    return _act(go)


def _charid(data):
    try:
        return int(data.get('charid'))
    except (TypeError, ValueError):
        raise LsError('Pick a bot')


@player_ls.route('/api/me/linkshells/<int:pid>/officer', methods=['POST'])
def api_officer(pid):
    def go(cur, accid, data):
        p = _own_shell(cur, pid, accid)
        charid, on = _charid(data), bool(data.get('on'))
        if charid not in p['shell']['members']:
            raise LsError("They're not in %s" % p['name'])
        if charid == p['shell']['leader']:
            raise LsError('That is the leader')
        name = _names(cur, [charid]).get(charid, '?')
        _command(cur, 'linkshell officer %d %d %d' % (p['ls_id'], charid, 1 if on else 0))
        return 200, {'ok': True, 'message': ('%s is being made an officer' if on else '%s is stepping down as an officer') % name}

    return _act(go)


@player_ls.route('/api/me/linkshells/<int:pid>/settings', methods=['POST'])
def api_settings(pid):
    def go(cur, accid, data):
        p = _own_shell(cur, pid, accid)
        if p['kind'] != 'endgame':
            raise LsError('Only endgame linkshells take applications')
        st = read_settings(cur, p['ls_id'])
        if 'apps' in data:
            if data['apps'] not in APP_MODES:
                raise LsError('Who decides: officers, me or closed')
            st['apps'] = data['apps']
        if 'recruit' in data:
            st['recruit'] = bool(data['recruit'])
        if 'roles' in data:
            roles = data['roles'] if isinstance(data['roles'], list) else []
            if any(r not in ROLE_BITS for r in roles):
                raise LsError('Roles: tank, healer, support, damage')
            st['roles'] = [r for r in ROLE_BITS if r in roles]
        if 'standards' in data:
            if data['standards'] not in STANDARDS:
                raise LsError('Standards: normal, relaxed or strict')
            st['standards'] = data['standards']
        _write_settings(cur, p['ls_id'], st)
        return 200, {'ok': True, 'settings': st, 'message': 'Saved'}

    return _act(go)


@player_ls.route('/api/me/linkshells/<int:pid>/applications/<int:charid>/<what>', methods=['POST'])
def api_decide(pid, charid, what):
    if what not in ('accept', 'reject'):
        return jsonify(error='Not found'), 404

    def go(cur, accid, data):
        p = _own_shell(cur, pid, accid)
        if p['kind'] != 'endgame':
            raise LsError('Only endgame linkshells take applications')
        cur.execute('SELECT value FROM server_variables WHERE name = ?', ('WB_LSAP_%d' % charid,))
        row = cur.fetchone()
        if not row or int(row[0] or 0) != p['ls_id']:
            raise LsError('That application has been settled')
        name = _names(cur, [charid]).get(charid, '?')
        _command(cur, 'linkshell decide %d %d %s' % (p['ls_id'], charid, what))
        return 200, {'ok': True, 'message': ('%s is joining %s' if what == 'accept' else 'Turned %s down') % ((name, p['name']) if what == 'accept' else (name,))}

    return _act(go)


@player_ls.route('/api/me/ls-invites/<int:iid>/<what>', methods=['POST'])
def api_answer(iid, what):
    if what not in ('accept', 'decline'):
        return jsonify(error='Not found'), 404

    def go(cur, accid, data):
        cur.execute("SELECT pls_id, charid, kind FROM account_ls_invites WHERE id = ? AND to_accid = ? AND status = 'pending'",
                    (iid, accid))
        row = cur.fetchone()
        if row is None:
            raise LsError('No such invitation')
        pid, charid, kind = row
        if _sponsor(cur, charid) != accid:
            raise LsError('That bot is no longer yours')
        if what == 'decline':
            cur.execute("UPDATE account_ls_invites SET status = 'declined' WHERE id = ?", (iid,))
            if kind == 'found':
                _refund(cur, pid, 'the other sponsor said no')
                cur.execute("UPDATE account_linkshells SET status = 'declined' WHERE id = ?", (pid,))
            return 200, {'ok': True, 'message': 'Declined'}
        if kind == 'found':
            cur.execute("SELECT status FROM account_linkshells WHERE id = ?", (pid,))
            if (cur.fetchone() or [''])[0] != 'waiting':
                raise LsError('That linkshell is no longer waiting')
            _start_founding(cur, pid)
            cur.execute("UPDATE account_ls_invites SET status = 'done' WHERE id = ?", (iid,))
            return 200, {'ok': True, 'message': 'Founding it now'}
        cur.execute("SELECT ls_id FROM account_linkshells WHERE id = ? AND status = 'active'", (pid,))
        row = cur.fetchone()
        if row is None:
            raise LsError('That linkshell has broken up')
        cid = _command(cur, 'linkshell add %d %d' % (row[0], charid))
        cur.execute("UPDATE account_ls_invites SET status = 'accepted', command_id = ? WHERE id = ?", (cid, iid))
        return 200, {'ok': True, 'message': 'Joining now'}

    return _act(go)


@player_ls.route('/api/me/ls-invites/<int:iid>', methods=['DELETE'])
def api_cancel(iid):
    def go(cur, accid, data):
        cur.execute("SELECT pls_id, kind FROM account_ls_invites WHERE id = ? AND from_accid = ? AND status = 'pending'",
                    (iid, accid))
        row = cur.fetchone()
        if row is None:
            raise LsError('No such invitation')
        cur.execute("UPDATE account_ls_invites SET status = 'cancelled' WHERE id = ?", (iid,))
        if row[1] == 'found':
            _refund(cur, row[0], 'cancelled')
            cur.execute("UPDATE account_linkshells SET status = 'cancelled' WHERE id = ?", (row[0],))
        return 200, {'ok': True, 'message': 'Cancelled'}

    return _act(go)
