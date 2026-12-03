"""Account currencies, daily activity and cheers (asked for 2026-12-03).

Two currencies, both the account's (not a bot's):
    shard    Crystal Shards   - earned by taking part: the daily tasks below
    cluster  Crystal Clusters - premium: granted by staff (donators, staff)

Currencies are rows, not columns: a currency is a code in CURRENCIES, every
change is a ledger row (account_wallet_ledger) and account_wallet keeps the
running balance per (account, currency). So a currency can be retired - or
replaced by a seasonal one ('shard_s2') - by adding a code and changing the
old one's status, without touching the tables:
    active   earned and spent
    frozen   spent, no longer earned (the balance runs down)
    retired  hidden; the balance and its history are kept

Daily tasks (each pays once a UTC day - its ledger row's dedupe key makes a
second claim a no-op):
    login     opening My bots (signed in)           20, +2 a day of streak (max +10)
    campaign  setting a campaign for one of its bots  10
    cheer     cheering someone else's bot             5 each, the first 3
    all       all of the above done                   10

Cheers: any signed-in account may cheer any bot except its own, once per bot
per UTC day. The bot gets +50 max HP for an hour (each cheer starts the hour
again): the map server's `!worldbot cheer <charid> <until>` when it's online,
else the char var it reads at log-in (worldbots_cheer.lua).

    GET  /api/me/wallet               balances, today's tasks, streak, recent history
    POST /api/bots/<id>/cheer         cheer a bot
    GET  /api/cheers?ids=1,2,3        cheers (all time, today), buff, cheered by me today
    GET  /api/cheers/suggest          bots worth a cheer right now (not the account's)
    GET  /api/console/wallet          admin: an account's balances and ledger
    POST /api/console/wallet/grant    admin: add or take away currency
"""
import time
from datetime import datetime, timezone

from flask import Blueprint, jsonify, request, session

from db import get_connection
import sponsors as sp

wallet = Blueprint('wallet', __name__)

CURRENCIES = {
    'shard':   {'name': 'Crystal Shard', 'plural': 'Crystal Shards', 'short': 'Shards',
                'premium': False, 'status': 'active'},
    'cluster': {'name': 'Crystal Cluster', 'plural': 'Crystal Clusters', 'short': 'Clusters',
                'premium': True, 'status': 'active'},
}
EARNED = 'shard'  # what the daily tasks pay in

LOGIN_SHARDS = 20
STREAK_SHARDS = 2      # per day of streak past the first
STREAK_BONUS_MAX = 10
CAMPAIGN_SHARDS = 10
CHEER_SHARDS = 5
CHEERS_PAID = 3        # cheers a day that pay
CHEERS_PER_DAY = 3     # and all an account gets until the reset (asked for 2026-12-03)
ALL_DONE_SHARDS = 10

CHEER_BUFF_SEC = 3600
CHEER_HP = 50
CHEER_VAR = '[WB]CheerUntil'  # worldbots_cheer.lua
SUGGEST_MAX = 4

_CREATE_TABLES = [
    'CREATE TABLE IF NOT EXISTS account_wallet ('
    '  accid    int(10) unsigned NOT NULL,'
    '  currency varchar(16)      NOT NULL,'
    '  balance  bigint           NOT NULL DEFAULT 0,'
    '  earned   bigint           NOT NULL DEFAULT 0,'
    '  spent    bigint           NOT NULL DEFAULT 0,'
    '  PRIMARY KEY (accid, currency)'
    ') ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci',
    'CREATE TABLE IF NOT EXISTS account_wallet_ledger ('
    '  id       int(10) unsigned NOT NULL AUTO_INCREMENT,'
    '  ts       int(10) unsigned NOT NULL,'
    '  accid    int(10) unsigned NOT NULL,'
    '  currency varchar(16)      NOT NULL,'
    '  delta    bigint           NOT NULL,'
    '  balance  bigint           NOT NULL,'
    "  reason   varchar(32)      NOT NULL DEFAULT '',"
    "  detail   varchar(128)     NOT NULL DEFAULT '',"
    '  dedupe   varchar(64)      NULL,'
    "  by_whom  varchar(32)      NOT NULL DEFAULT '',"
    '  PRIMARY KEY (id),'
    '  KEY accid_ts (accid, ts),'
    '  UNIQUE KEY once (accid, currency, dedupe)'
    ') ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci',
    'CREATE TABLE IF NOT EXISTS account_streaks ('
    '  accid    int(10) unsigned NOT NULL,'
    "  last_day char(10)         NOT NULL DEFAULT '',"
    '  streak   int(10) unsigned NOT NULL DEFAULT 0,'
    '  best     int(10) unsigned NOT NULL DEFAULT 0,'
    '  PRIMARY KEY (accid)'
    ') ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci',
    'CREATE TABLE IF NOT EXISTS world_bot_cheers ('
    '  id     int(10) unsigned NOT NULL AUTO_INCREMENT,'
    '  ts     int(10) unsigned NOT NULL,'
    '  day    char(10)         NOT NULL,'
    '  charid int(10) unsigned NOT NULL,'
    '  accid  int(10) unsigned NOT NULL,'
    '  PRIMARY KEY (id),'
    '  UNIQUE KEY once_a_day (charid, accid, day),'
    '  KEY charid_ts (charid, ts),'
    '  KEY accid_day (accid, day)'
    ') ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci',
]
_ready = False


class WalletError(Exception):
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


def today(now=None):
    return datetime.fromtimestamp(now or time.time(), timezone.utc).strftime('%Y-%m-%d')


def _yesterday(day):
    d = datetime.strptime(day, '%Y-%m-%d').replace(tzinfo=timezone.utc)
    return datetime.fromtimestamp(d.timestamp() - 86400, timezone.utc).strftime('%Y-%m-%d')


def _reset_in(now):
    return 86400 - int(now) % 86400


# ── The ledger ───────────────────────────────────────────────────────────────

def change(cur, accid, currency, delta, reason, detail='', dedupe=None, by_whom=''):
    """Adds delta (negative to spend). Returns the new balance, or None if
    dedupe says it's been done already. Raises WalletError on an unknown or
    retired currency, or a spend the balance can't cover."""
    info = CURRENCIES.get(currency)
    if info is None or info['status'] == 'retired':
        raise WalletError('No such currency')
    if delta > 0 and info['status'] == 'frozen' and reason != 'grant':
        raise WalletError('%s can no longer be earned' % info['plural'])
    delta = int(delta)
    now = int(time.time())
    if dedupe is not None:
        cur.execute('SELECT 1 FROM account_wallet_ledger WHERE accid = ? AND currency = ? AND dedupe = ?',
                    (accid, currency, dedupe))
        if cur.fetchone():
            return None
    cur.execute('INSERT IGNORE INTO account_wallet (accid, currency) VALUES (?, ?)', (accid, currency))
    if delta < 0:
        # (only if it covers it - one statement, so two spends can't both pass)
        cur.execute('UPDATE account_wallet SET balance = balance + ?, spent = spent - ? '
                    'WHERE accid = ? AND currency = ? AND balance >= ?', (delta, delta, accid, currency, -delta))
        if cur.rowcount == 0:
            raise WalletError('Not enough %s' % info['plural'])
    else:
        cur.execute('UPDATE account_wallet SET balance = balance + ?, earned = earned + ? '
                    'WHERE accid = ? AND currency = ?', (delta, delta, accid, currency))
    cur.execute('SELECT balance FROM account_wallet WHERE accid = ? AND currency = ?', (accid, currency))
    balance = int(cur.fetchone()[0])
    try:
        cur.execute('INSERT INTO account_wallet_ledger (ts, accid, currency, delta, balance, reason, detail, dedupe, by_whom)'
                    ' VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
                    (now, accid, currency, delta, balance, reason[:32], (detail or '')[:128], dedupe, (by_whom or '')[:32]))
    except Exception:
        # (the same dedupe from a second request in the same instant: undo ours)
        cur.execute('UPDATE account_wallet SET balance = balance - ?, earned = earned - ?, spent = spent - ?'
                    ' WHERE accid = ? AND currency = ?', (delta, max(delta, 0), max(-delta, 0), accid, currency))
        return None
    return balance


def balances(cur, accid):
    cur.execute('SELECT currency, balance, earned, spent FROM account_wallet WHERE accid = ?', (accid,))
    have = {c: (b, e, s) for c, b, e, s in cur.fetchall()}
    out = []
    for code, info in CURRENCIES.items():
        if info['status'] == 'retired':
            continue
        b, e, s = have.get(code, (0, 0, 0))
        out.append({'code': code, 'name': info['name'], 'plural': info['plural'], 'short': info['short'],
                    'premium': info['premium'], 'status': info['status'],
                    'balance': int(b), 'earned': int(e), 'spent': int(s)})
    return out


# ── Daily tasks ──────────────────────────────────────────────────────────────

def _key(day, task):
    return 'daily:%s:%s' % (day, task)


def _done_today(cur, accid, day):
    cur.execute('SELECT dedupe FROM account_wallet_ledger WHERE accid = ? AND currency = ? AND dedupe LIKE ?',
                (accid, EARNED, 'daily:%s:%%' % day))
    return {r[0].split(':', 2)[2] for r in cur.fetchall()}


def _maybe_all_done(cur, accid, day):
    done = _done_today(cur, accid, day)
    paid_cheers = sum(1 for k in done if k.startswith('cheer:'))
    if 'login' in done and 'campaign' in done and paid_cheers >= CHEERS_PAID and 'all' not in done:
        change(cur, accid, EARNED, ALL_DONE_SHARDS, 'daily', 'Every daily task done', _key(day, 'all'))


def claim_login(cur, accid, now):
    """The day's log-in reward (and streak). None if already claimed."""
    day = today(now)
    cur.execute('SELECT last_day, streak, best FROM account_streaks WHERE accid = ?', (accid,))
    row = cur.fetchone()
    if row and row[0] == day:
        return None
    streak = (row[1] + 1) if row and row[0] == _yesterday(day) else 1
    best = max(streak, row[2] if row else 0)
    bonus = min(STREAK_BONUS_MAX, STREAK_SHARDS * (streak - 1))
    got = change(cur, accid, EARNED, LOGIN_SHARDS + bonus, 'daily',
                 'Daily log-in' + (' (day %d streak)' % streak if streak > 1 else ''), _key(day, 'login'))
    if got is None:
        return None
    cur.execute('INSERT INTO account_streaks (accid, last_day, streak, best) VALUES (?, ?, ?, ?)'
                ' ON DUPLICATE KEY UPDATE last_day = VALUES(last_day), streak = VALUES(streak), best = VALUES(best)',
                (accid, day, streak, best))
    _maybe_all_done(cur, accid, day)
    return LOGIN_SHARDS + bonus


def claim_campaign(cur, accid, bot_name=''):
    """Called by sponsors.py when a campaign is set. Once a day."""
    day = today()
    got = change(cur, accid, EARNED, CAMPAIGN_SHARDS, 'daily',
                 'Set a campaign' + (' for %s' % bot_name if bot_name else ''), _key(day, 'campaign'))
    if got is not None:
        _maybe_all_done(cur, accid, day)
    return got


def _tasks(cur, accid, now):
    day = today(now)
    done = _done_today(cur, accid, day)
    cur.execute('SELECT COUNT(*) FROM world_bot_cheers WHERE accid = ? AND day = ?', (accid, day))
    cheers = int(cur.fetchone()[0])
    cur.execute('SELECT last_day, streak, best FROM account_streaks WHERE accid = ?', (accid,))
    row = cur.fetchone()
    streak = row[1] if row and row[0] in (day, _yesterday(day)) else 0
    return {
        'day': day,
        'reset_in': _reset_in(now),
        'streak': streak,
        'best_streak': row[2] if row else 0,
        'tasks': [
            {'key': 'login', 'label': 'Visit your bots', 'reward': LOGIN_SHARDS + min(STREAK_BONUS_MAX, STREAK_SHARDS * max(0, streak - 1)),
             'done': 'login' in done, 'count': 1 if 'login' in done else 0, 'of': 1},
            {'key': 'campaign', 'label': 'Set a campaign for one of your bots', 'reward': CAMPAIGN_SHARDS,
             'done': 'campaign' in done, 'count': 1 if 'campaign' in done else 0, 'of': 1},
            {'key': 'cheer', 'label': "Cheer on other players' bots", 'reward': CHEER_SHARDS * CHEERS_PAID,
             'done': cheers >= CHEERS_PAID, 'count': min(cheers, CHEERS_PAID), 'of': CHEERS_PAID},
            {'key': 'all', 'label': 'All of the above', 'reward': ALL_DONE_SHARDS,
             'done': 'all' in done, 'count': 1 if 'all' in done else 0, 'of': 1},
        ],
    }


@wallet.route('/api/me/wallet')
def api_me_wallet():
    if not sp._signed_in():
        return jsonify(error='Not authenticated'), 401
    accid = session['accid']
    now = int(time.time())

    def read(cur):
        claimed = claim_login(cur, accid, now)
        cur.execute('SELECT ts, currency, delta, balance, reason, detail FROM account_wallet_ledger'
                    ' WHERE accid = ? ORDER BY id DESC LIMIT 12', (accid,))
        history = [{'ts': ts, 'currency': c, 'delta': int(d), 'balance': int(b), 'reason': r, 'detail': det}
                   for ts, c, d, b, r, det in cur.fetchall()]
        return {'now': now, 'balances': balances(cur, accid), 'daily': _tasks(cur, accid, now),
                'claimed_login': claimed, 'history': history}

    return jsonify(_with_cursor(read))


@wallet.route('/api/me/purse')
def api_me_purse():
    """The top bar's: balances and how many of today's tasks are still open.
    Read-only - it doesn't claim the visit (My bots does). The campaign task
    only counts for an account with a bot to set one for."""
    if not sp._signed_in():
        return jsonify(error='Not authenticated'), 401
    accid = session['accid']
    now = int(time.time())

    def read(cur):
        daily = _tasks(cur, accid, now)
        cur.execute('SELECT 1 FROM world_bot_sponsors WHERE accid = ? LIMIT 1', (accid,))
        has_bots = cur.fetchone() is not None
        open_tasks = [t['key'] for t in daily['tasks']
                      if not t['done'] and t['key'] != 'all' and (t['key'] != 'campaign' or has_bots)]
        import friends
        requests = friends.incoming_count(cur, accid)
        if requests:
            open_tasks.append('friends')  # (friend requests waiting: the same red dot)
        import player_ls
        ls_invites = player_ls.pending_count(cur, accid)
        if ls_invites:
            open_tasks.append('linkshells')  # (linkshell invitations for your bots)
        return {'balances': {b['code']: b['balance'] for b in balances(cur, accid)},
                'outstanding': len(open_tasks), 'open': open_tasks, 'friend_requests': requests,
                'ls_invites': ls_invites,
                'reset_in': daily['reset_in']}

    return jsonify(_with_cursor(read))


# ── Cheers ───────────────────────────────────────────────────────────────────

def _cheers(cur, ids, accid, now):
    if not ids:
        return {}
    marks = ','.join('?' * len(ids))
    day = today(now)
    cur.execute('SELECT charid, COUNT(*), SUM(day = ?), MAX(ts) FROM world_bot_cheers WHERE charid IN (%s) GROUP BY charid'
                % marks, [day] + ids)
    out = {cid: {'total': 0, 'today': 0, 'buff_until': 0, 'mine_today': False, 'own': False} for cid in ids}
    for cid, total, tday, last in cur.fetchall():
        until = int(last) + CHEER_BUFF_SEC
        out[cid].update(total=int(total), today=int(tday or 0), buff_until=until if until > now else 0)
    if accid:
        cur.execute('SELECT charid FROM world_bot_cheers WHERE accid = ? AND day = ? AND charid IN (%s)' % marks,
                    [accid, day] + ids)
        for (cid,) in cur.fetchall():
            out[cid]['mine_today'] = True
        cur.execute('SELECT charid FROM world_bot_sponsors WHERE accid = ? AND charid IN (%s)' % marks, [accid] + ids)
        for (cid,) in cur.fetchall():
            out[cid]['own'] = True  # (its own bots: a tally, no button)
        cur.execute('SELECT COUNT(*) FROM world_bot_cheers WHERE accid = ? AND day = ?', (accid, day))
        left = max(0, CHEERS_PER_DAY - int(cur.fetchone()[0]))
        for v in out.values():
            v['left'] = left
    for v in out.values():
        v['hp'] = CHEER_HP if v['buff_until'] else 0
    return out


def cheers_for(cur, ids, accid=None):
    """For other pages' APIs (away.py): { charid: {...} }."""
    if not _ready:
        _with_cursor(lambda c: None)
    return _cheers(cur, list(ids), accid, int(time.time()))


def _ids_arg():
    out = []
    for part in request.args.get('ids', '').split(','):
        if part.strip().isdigit() and int(part) not in out:
            out.append(int(part))
    return out[:100]


@wallet.route('/api/cheers')
def api_cheers():
    ids = _ids_arg()
    accid = session.get('accid')
    return jsonify(cheers={str(k): v for k, v in
                           _with_cursor(lambda cur: _cheers(cur, ids, accid, int(time.time()))).items()},
                   buff={'hp': CHEER_HP, 'seconds': CHEER_BUFF_SEC})


@wallet.route('/api/bots/<int:charid>/cheer', methods=['POST'])
def api_cheer(charid):
    if not sp._signed_in():
        return jsonify(error='Sign in to cheer'), 401
    accid = session['accid']
    now = int(time.time())
    day = today(now)

    def act(cur):
        cur.execute('SELECT c.charname FROM world_bots w INNER JOIN chars c ON c.charid = w.charid WHERE w.charid = ?',
                    (charid,))
        row = cur.fetchone()
        if row is None:
            return 404, {'error': 'No such bot'}
        name = row[0]
        sponsor = sp._sponsor_of(cur, charid)
        if sponsor is not None and sponsor['accid'] == accid:
            return 403, {'error': "You can't cheer your own bots"}
        spent = 'You have used all %d cheers today - more at the reset' % CHEERS_PER_DAY
        cur.execute('SELECT COUNT(*) FROM world_bot_cheers WHERE accid = ? AND day = ?', (accid, day))
        if int(cur.fetchone()[0]) >= CHEERS_PER_DAY:
            return 409, {'error': spent, 'spent': True}
        try:
            cur.execute('INSERT INTO world_bot_cheers (ts, day, charid, accid) VALUES (?, ?, ?, ?)', (now, day, charid, accid))
        except Exception:
            return 409, {'error': 'You have already cheered %s today' % name}
        cheer_id = cur.lastrowid
        cur.execute('SELECT COUNT(*) FROM world_bot_cheers WHERE accid = ? AND day = ?', (accid, day))
        if int(cur.fetchone()[0]) > CHEERS_PER_DAY:  # (two clicks at once)
            cur.execute('DELETE FROM world_bot_cheers WHERE id = ?', (cheer_id,))
            return 409, {'error': spent, 'spent': True}

        until = now + CHEER_BUFF_SEC
        if sp._online(cur, charid):
            cur.execute('INSERT INTO world_bot_commands (created, source, command) VALUES (?, ?, ?)',
                        (now, 'cheer', 'cheer %d %d' % (charid, until)))
        else:
            sp._set_var(cur, charid, CHEER_VAR, until)  # (worldbots_cheer.lua applies it at log-in)

        cur.execute('SELECT COUNT(*) FROM world_bot_cheers WHERE accid = ? AND day = ?', (accid, day))
        n = int(cur.fetchone()[0])
        earned = None
        if n <= CHEERS_PAID:
            earned = change(cur, accid, EARNED, CHEER_SHARDS, 'daily', 'Cheered %s' % name, _key(day, 'cheer:%d' % n))
            if earned is not None:
                _maybe_all_done(cur, accid, day)
                earned = CHEER_SHARDS
        return 201, {'ok': True, 'name': name, 'earned': earned or 0,
                     'cheers': _cheers(cur, [charid], accid, now)[charid], 'balances': balances(cur, accid)}

    status, body = _with_cursor(act)
    return jsonify(body), status


@wallet.route('/api/cheers/suggest')
def api_cheer_suggest():
    """Online bots in the thick of something lately - not the account's own,
    and not ones it has cheered today."""
    accid = session.get('accid')
    now = int(time.time())

    def read(cur):
        mine = set()
        if accid:
            cur.execute('SELECT charid FROM world_bot_sponsors WHERE accid = ?', (accid,))
            mine = {r[0] for r in cur.fetchall()}
            cur.execute('SELECT charid FROM world_bot_cheers WHERE accid = ? AND day = ?', (accid, today(now)))
            mine |= {r[0] for r in cur.fetchall()}
        cur.execute("SELECT l.charid, c.charname, l.message, l.ts FROM world_bot_log l FORCE INDEX (category_ts)"
                    " INNER JOIN chars c ON c.charid = l.charid"
                    " INNER JOIN accounts_sessions s ON s.charid = l.charid"
                    " WHERE l.category IN ('combat', 'endgame', 'level', 'story', 'job') AND l.ts >= ?"
                    " AND l.event IN ('nm_defeated', 'nm_camp', 'level_up', 'ls_event_departed', 'ls_event_started',"
                    " 'mission_bf', 'unlocked_job', 'ws_record')"
                    " ORDER BY l.ts DESC LIMIT 60", (now - 1800,))
        out, seen = [], set()
        for cid, name, message, ts in cur.fetchall():
            if cid in seen or cid in mine:
                continue
            seen.add(cid)
            out.append({'charid': cid, 'name': name, 'why': message, 'ts': ts})
            if len(out) >= SUGGEST_MAX:
                break
        cheers = _cheers(cur, [b['charid'] for b in out], accid, now)
        for b in out:
            b['cheers'] = cheers[b['charid']]
        return out

    return jsonify(bots=_with_cursor(read))


# ── Admin ────────────────────────────────────────────────────────────────────

def _account(cur, ref):
    ref = str(ref or '').strip()
    if ref.isdigit():
        cur.execute('SELECT id, login FROM accounts WHERE id = ?', (int(ref),))
    else:
        cur.execute('SELECT id, login FROM accounts WHERE login = ?', (ref,))
    return cur.fetchone()


@wallet.route('/api/console/wallet')
def api_console_wallet():
    if not sp._is_admin():
        return jsonify(error='Admins only'), 403

    def read(cur):
        acc = _account(cur, request.args.get('account'))
        if acc is None:
            return 404, {'error': 'No such account'}
        cur.execute('SELECT ts, currency, delta, balance, reason, detail, by_whom FROM account_wallet_ledger'
                    ' WHERE accid = ? ORDER BY id DESC LIMIT 100', (acc[0],))
        ledger = [dict(zip(('ts', 'currency', 'delta', 'balance', 'reason', 'detail', 'by'), r)) for r in cur.fetchall()]
        return 200, {'accid': acc[0], 'login': acc[1], 'balances': balances(cur, acc[0]), 'ledger': ledger}

    status, body = _with_cursor(read)
    return jsonify(body), status


@wallet.route('/api/console/wallet/grant', methods=['POST'])
def api_console_grant():
    if not sp._is_admin():
        return jsonify(error='Admins only'), 403
    data = request.get_json(silent=True) or {}

    def act(cur):
        acc = _account(cur, data.get('account'))
        if acc is None:
            return 404, {'error': 'No such account'}
        try:
            amount = int(data.get('amount'))
        except (TypeError, ValueError):
            return 400, {'error': 'Amount must be a whole number'}
        if amount == 0:
            return 400, {'error': 'Amount must not be 0'}
        try:
            balance = change(cur, acc[0], str(data.get('currency') or ''), amount, 'grant',
                             str(data.get('note') or 'Granted by staff'), by_whom=sp._account_name())
        except WalletError as e:
            return 400, {'error': str(e)}
        return 201, {'ok': True, 'accid': acc[0], 'balance': balance}

    status, body = _with_cursor(act)
    return jsonify(body), status
