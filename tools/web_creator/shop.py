"""The Shard shop (asked for 2026-12-03, phase 2 of the account currency -
wallet.py): things an account buys for one of its own bots.

    supplies   Supplies chest  - four draws of food, medicine, scrolls and
                                 crystals for its level
    gear       Gear chest      - one piece of drop-only armour that's an
                                 upgrade for its main job at its level
    rename     Rename          - a new name
    race       Change race     - a new race, face and size

Paying: wallet.change (a ledger row, reason 'shop'); a purchase that can't be
delivered after all is refunded the same way. Every purchase is a row in
account_shop_orders, with what it gave.

Delivering items: to an online bot, `!worldbot give <charid> <item> <qty>`
(it equips what's better); to a resting one, straight into a free slot of its
bags in the database (the map server isn't holding it).

A rename or a race change only happens while the bot rests - the map server
holds an online character's name and look. Resting: done at once. Online: it
waits in world_bot_pending, and a worker applies it the moment the bot
rests (within PENDING_SEC). The Shards are taken at purchase.

    GET  /api/shop            the catalogue, the account's bots, recent orders, pending changes
    POST /api/shop/buy        { item, charid, name? | race?, face?, size? }
"""
import json
import random
import threading
import time
import traceback

from flask import Blueprint, jsonify, request, session

from db import get_connection
import gear_tab as GT
import nm_index
import sponsors as sp
import wallet as W

shop = Blueprint('shop', __name__)

CATALOGUE = {
    'supplies': {'name': 'Supplies chest', 'price': 100, 'currency': 'shard',
                 'what': 'Four finds of food, medicine, warp and reraise scrolls or crystals, picked for its level'},
    'gear':     {'name': 'Gear chest', 'price': 300, 'currency': 'shard',
                 'what': "A piece of hard-to-get armour for its main job - an upgrade on what it wears"},
    'rename':   {'name': 'Rename', 'price': 500, 'currency': 'shard',
                 'what': 'A new name - takes effect when it next rests'},
    'race':     {'name': 'Change race', 'price': 750, 'currency': 'shard',
                 'what': 'A new race, face and size - takes effect when it next rests'},
    'slot':     {'name': 'Extra bot slot', 'price': 1500, 'currency': 'shard', 'account': True,
                 'what': 'Room for one more bot on your account - up to %d' % sp.BOTS_HARD_CAP},
    # Player-founded linkshells (player_ls.py, phase 4)
    'ls_social':  {'name': 'Social linkshell', 'price': 300, 'currency': 'shard', 'linkshell': 'social',
                   'what': "Your bot founds a linkshell under a name you choose; bring in your friends' bots"},
    'ls_endgame': {'name': 'Endgame linkshell', 'price': 1000, 'currency': 'shard', 'linkshell': 'endgame',
                   'what': 'A level 70+ bot founds a raiding shell of its own - its members need a main job at 70+'},
}
ORDER = ['supplies', 'gear', 'rename', 'race', 'slot', 'ls_social', 'ls_endgame']
COMING = []

RACES = {1: 'Hume (male)', 2: 'Hume (female)', 3: 'Elvaan (male)', 4: 'Elvaan (female)',
         5: 'Tarutaru (male)', 6: 'Tarutaru (female)', 7: 'Mithra', 8: 'Galka'}
SIZES = {0: 'Small', 1: 'Medium', 2: 'Large'}

# Supplies: (item id, quantity, lowest level, highest level, weight). Item
# ids from item_basic (2026-12-03); quantities within each stack size.
SUPPLIES = [
    (4112, 1, 1, 40, 4),  (4116, 1, 30, 75, 4), (4120, 1, 55, 75, 3),     # potion, hi-, X-
    (4128, 1, 1, 40, 4),  (4132, 1, 30, 75, 4), (4136, 1, 55, 75, 3),     # ether, hi-, super
    (4148, 6, 1, 50, 3),  (4155, 3, 20, 75, 3),                           # antidote, remedy
    (4181, 1, 1, 75, 4),  (4182, 1, 25, 75, 3),                           # instant warp, instant reraise
    (4172, 1, 20, 60, 2), (4173, 1, 50, 75, 2),                           # reraiser, hi-
    (4145, 1, 40, 75, 2), (4213, 1, 60, 75, 1), (4174, 1, 70, 75, 1),     # elixir, icarus wing, vile elixir
    (4410, 6, 1, 30, 3),  (4413, 6, 1, 40, 3),  (4381, 6, 15, 50, 3),     # roast mushroom, apple pie, meat mithkabob
    (4398, 6, 15, 50, 3), (4414, 6, 20, 60, 3), (4456, 6, 20, 60, 3),     # fish mithkabob, rolanberry pie, boiled crab
    (4421, 6, 30, 75, 3), (5174, 6, 40, 75, 3), (5166, 6, 50, 75, 3),     # melon pie, tavnazian taco, coeurl sub
    (5752, 6, 55, 75, 3), (5743, 1, 50, 75, 2), (4350, 1, 65, 75, 1),     # pot-au-feu, marinara pizza, dragon steak
] + [(c, 12, 1, 75, 1) for c in range(4096, 4104)]                        # the eight crystals
SUPPLY_DRAWS = 4

GEAR_LEVELS_BELOW = 8   # a gear chest's piece: within this many levels under its own
GEAR_TOP = 6            # ... a weighted pick among the best this many

PENDING_SEC = 60
_ready = False

_CREATE_TABLES = [
    'CREATE TABLE IF NOT EXISTS account_shop_orders ('
    '  id       int(10) unsigned NOT NULL AUTO_INCREMENT,'
    '  ts       int(10) unsigned NOT NULL,'
    '  accid    int(10) unsigned NOT NULL,'
    '  charid   int(10) unsigned NOT NULL,'
    '  item     varchar(16)      NOT NULL,'
    '  currency varchar(16)      NOT NULL,'
    '  price    int(10) unsigned NOT NULL,'
    "  status   varchar(12)      NOT NULL DEFAULT 'done',"
    '  result   text             NULL,'
    '  PRIMARY KEY (id),'
    '  KEY accid_ts (accid, ts)'
    ') ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci',
    'CREATE TABLE IF NOT EXISTS world_bot_pending ('
    '  id       int(10) unsigned NOT NULL AUTO_INCREMENT,'
    '  created  int(10) unsigned NOT NULL,'
    '  charid   int(10) unsigned NOT NULL,'
    '  order_id int(10) unsigned NOT NULL,'
    '  kind     varchar(12)      NOT NULL,'
    '  value    text             NOT NULL,'
    "  status   varchar(8)       NOT NULL DEFAULT 'pending',"
    '  applied  int(10) unsigned NOT NULL DEFAULT 0,'
    '  PRIMARY KEY (id),'
    '  KEY status (status)'
    ') ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci',
]


class ShopError(Exception):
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


def _item_names(cur, ids):
    ids = list(set(ids))
    if not ids:
        return {}
    cur.execute('SELECT itemid, name FROM item_basic WHERE itemid IN (%s)' % ','.join('?' * len(ids)), ids)
    return {i: nm_index._item_label(n) for i, n in cur.fetchall()}


def _bot(cur, charid, accid):
    cur.execute('SELECT c.charid, c.charname, cs.mjob, cs.mlvl FROM chars c'
                ' INNER JOIN world_bots w ON w.charid = c.charid'
                ' INNER JOIN world_bot_sponsors s ON s.charid = c.charid AND s.accid = ?'
                ' LEFT JOIN char_stats cs ON cs.charid = c.charid WHERE c.charid = ?', (accid, charid))
    row = cur.fetchone()
    if row is None:
        raise ShopError('That is not one of your bots')
    return {'charid': row[0], 'name': row[1], 'job': row[2] or 1, 'level': row[3] or 1}


# ── What a chest gives ───────────────────────────────────────────────────────

def _roll_supplies(level):
    pool = [s for s in SUPPLIES if s[2] <= level <= s[3]]
    out = []
    for _ in range(SUPPLY_DRAWS):
        total = sum(s[4] for s in pool)
        roll, acc = random.uniform(0, total), 0
        for s in pool:
            acc += s[4]
            if roll <= acc:
                out.append((s[0], s[1]))
                pool = [p for p in pool if p is not s]  # (four different things)
                break
    return out


def _roll_gear(cur, bot):
    """One drop-only armour piece that beats what it wears for its main job,
    within GEAR_LEVELS_BELOW of its level - or None."""
    st = GT._load(cur)
    items = st['items']
    job = GT.JOB_ABBR[bot['job']] if 0 < bot['job'] < len(GT.JOB_ABBR) else 'WAR'
    w = GT._weights(job)
    job_bit = 1 << (bot['job'] - 1)
    all_drops = nm_index.all_items(cur)
    cur.execute('SELECT e.equipslotid, i.itemId FROM char_equip e JOIN char_inventory i'
                ' ON i.charid = e.charid AND i.location = e.containerid AND i.slot = e.slotid WHERE e.charid = ?',
                (bot['charid'],))
    worn = {slot: items.get(iid) for slot, iid in cur.fetchall()}
    cur.execute('SELECT DISTINCT itemId FROM char_inventory WHERE charid = ?', (bot['charid'],))
    owned = {r[0] for r in cur.fetchall()}

    cands, fallback = [], []
    for slot in GT.ARMOUR_SLOTS:
        pair = GT.PAIRS.get(slot, (slot,))
        base = min(GT._score(worn.get(s), w) for s in pair)
        for it in items.values():
            if not (it['slot'] & (1 << slot) and it['jobs'] & job_bit):
                continue
            if not (bot['level'] - GEAR_LEVELS_BELOW <= it['level'] <= bot['level']) or it['id'] in owned:
                continue
            gain = GT._score(it, w) - base
            if gain < GT.MIN_GAIN:
                continue
            entry = all_drops.get(it['id'])
            drop_only = entry and (entry.get('nms') or entry.get('battlefields')) and it['id'] not in st['crafted']
            if drop_only:
                cands.append((gain + (2 if it['rare'] or it['ex'] else 0), it))
            elif (it['rare'] or it['ex']) and it['id'] not in st['crafted']:
                fallback.append((gain, it))  # (Rare/Ex from a quest or vendor: if nothing drops)
    cands = cands or fallback
    if not cands:
        return None
    cands.sort(key=lambda c: -c[0])
    top = cands[:GEAR_TOP]
    pick = random.choices(top, weights=[c[0] for c in top])[0][1]
    return pick


# ── Delivering ───────────────────────────────────────────────────────────────

def _free_slots(cur, charid):
    cur.execute('SELECT inventory FROM char_storage WHERE charid = ?', (charid,))
    row = cur.fetchone()
    size = int(row[0]) if row else 30
    cur.execute('SELECT slot FROM char_inventory WHERE charid = ? AND location = 0', (charid,))
    used = {r[0] for r in cur.fetchall()}
    return [s for s in range(1, size) if s not in used]


def _deliver(cur, bot, things):
    """things: [(item id, qty)]. Raises ShopError if its bags can't take them."""
    free = _free_slots(cur, bot['charid'])
    if len(free) < len(things):
        raise ShopError('%s needs %d free inventory slots for this' % (bot['name'], len(things)))
    now = int(time.time())
    if sp._online(cur, bot['charid']):
        for item, qty in things:
            cur.execute('INSERT INTO world_bot_commands (created, source, command) VALUES (?, ?, ?)',
                        (now, 'shop', 'give %d %d %d' % (bot['charid'], item, qty)))
        return 'given'
    for (item, qty), slot in zip(things, free):
        cur.execute('INSERT INTO char_inventory (charid, location, slot, itemId, quantity) VALUES (?, 0, ?, ?, ?)',
                    (bot['charid'], slot, item, qty))
    return 'in its bags'


# ── Renames and race changes (while it rests) ────────────────────────────────

def _check_name(cur, name, charid):
    name = (name or '').strip()
    if not (3 <= len(name) <= 15) or not name.isalpha() or not name.isascii():
        raise ShopError('Name must be 3-15 letters only')
    name = name[0].upper() + name[1:].lower()
    cur.execute('SELECT charid FROM chars WHERE LOWER(charname) = LOWER(?) AND charid <> ?', (name, charid))
    if cur.fetchone():
        raise ShopError('Someone is already called %s' % name)
    cur.execute("SELECT 1 FROM world_bot_pending WHERE status = 'pending' AND kind = 'rename' AND value LIKE ?",
                ('%%"name": "%s"%%' % name,))
    if cur.fetchone():
        raise ShopError('Someone is already about to be called %s' % name)
    return name


def _check_look(data):
    try:
        race, face, size = int(data.get('race')), int(data.get('face')), int(data.get('size'))
    except (TypeError, ValueError):
        raise ShopError('Pick a race, face and size')
    if race not in RACES or not 0 <= face <= 15 or size not in SIZES:
        raise ShopError('Pick a race, face and size')
    return {'race': race, 'face': face, 'size': size}


def _apply(cur, charid, kind, value):
    if kind == 'rename':
        cur.execute('UPDATE chars SET charname = ? WHERE charid = ?', (value['name'], charid))
    elif kind == 'race':
        cur.execute('UPDATE char_look SET race = ?, face = ?, size = ? WHERE charid = ?',
                    (value['race'], value['face'], value['size'], charid))


def _apply_pending(cur):
    cur.execute("SELECT p.id, p.charid, p.order_id, p.kind, p.value FROM world_bot_pending p"
                " LEFT JOIN accounts_sessions s ON s.charid = p.charid"
                " WHERE p.status = 'pending' AND s.charid IS NULL ORDER BY p.id")
    for pid, charid, order_id, kind, value in cur.fetchall():
        try:
            _apply(cur, charid, kind, json.loads(value))
            cur.execute("UPDATE world_bot_pending SET status = 'done', applied = ? WHERE id = ?", (int(time.time()), pid))
            cur.execute("UPDATE account_shop_orders SET status = 'done' WHERE id = ?", (order_id,))
        except Exception:
            traceback.print_exc()
            cur.execute("UPDATE world_bot_pending SET status = 'failed' WHERE id = ?", (pid,))


def _loop():
    while True:
        try:
            _with_cursor(_apply_pending)
        except Exception:
            traceback.print_exc()
        try:
            import player_ls
            player_ls._with_cursor(player_ls.settle)  # (linkshells founded or joined since)
        except Exception:
            traceback.print_exc()
        time.sleep(PENDING_SEC)


_started = False


def start():
    global _started
    if not _started:
        _started = True
        threading.Thread(target=_loop, name='shop-pending', daemon=True).start()


# ── The API ──────────────────────────────────────────────────────────────────

def _order_row(r, names):
    oid, ts, charid, item, currency, price, status, result, botname = r
    res = json.loads(result) if result else {}
    return {'id': oid, 'ts': ts, 'charid': charid, 'bot': botname, 'item': item,
            'name': CATALOGUE.get(item, {}).get('name', item), 'currency': currency, 'price': price,
            'status': status, 'result': res,
            'items': [{'id': i, 'qty': q, 'name': names.get(i, 'Item %d' % i)} for i, q in res.get('items', [])]}


@shop.route('/api/shop')
def api_shop():
    accid = session.get('accid')

    def read(cur):
        out = {'items': [dict(CATALOGUE[k], key=k) for k in ORDER], 'coming': COMING,
               'races': RACES, 'sizes': SIZES, 'bots': [], 'orders': [], 'pending': [],
               'slots': {'limit': sp.BOTS_PER_ACCOUNT, 'cap': sp.BOTS_HARD_CAP}}
        if not accid:
            return out
        out['slots']['limit'] = sp.bot_limit(cur, accid)
        import friends as F
        pool = F._bots_of(cur, F.friend_accids(cur, accid))
        out['friend_bots'] = [{'charid': b['charid'], 'name': b['name'], 'level': b['level'], 'job': b['job']}
                              for lst in pool.values() for b in lst]
        cur.execute('SELECT c.charid, c.charname, cs.mlvl, l.race, l.face, l.size FROM world_bot_sponsors s'
                    ' INNER JOIN chars c ON c.charid = s.charid LEFT JOIN char_stats cs ON cs.charid = c.charid'
                    ' LEFT JOIN char_look l ON l.charid = c.charid WHERE s.accid = ? ORDER BY c.charname', (accid,))
        out['bots'] = [{'charid': c, 'name': n, 'level': lv, 'race': r, 'face': f, 'size': sz,
                        'online': sp._online(cur, c)} for c, n, lv, r, f, sz in cur.fetchall()]
        cur.execute('SELECT o.id, o.ts, o.charid, o.item, o.currency, o.price, o.status, o.result, c.charname'
                    ' FROM account_shop_orders o LEFT JOIN chars c ON c.charid = o.charid'
                    ' WHERE o.accid = ? ORDER BY o.id DESC LIMIT 10', (accid,))
        rows = cur.fetchall()
        ids = [i for r in rows for i, _ in (json.loads(r[7]) if r[7] else {}).get('items', [])]
        names = _item_names(cur, ids)
        out['orders'] = [_order_row(r, names) for r in rows]
        return out

    return jsonify(_with_cursor(read))


@shop.route('/api/shop/buy', methods=['POST'])
def api_shop_buy():
    if not sp._signed_in():
        return jsonify(error='Sign in to shop'), 401
    accid = session['accid']
    data = request.get_json(silent=True) or {}
    key = str(data.get('item') or '')
    item = CATALOGUE.get(key)
    if item is None:
        return jsonify(error='No such thing in the shop'), 400

    def act(cur):
        if item.get('linkshell'):
            import player_ls
            return player_ls.order_found(cur, accid, key, item, data)
        if key == 'slot':  # (for the account, not a bot)
            sp._with_cursor(lambda c: None)  # (the slots table)
            if sp.bot_limit(cur, accid) >= sp.BOTS_HARD_CAP:
                return 400, {'error': 'You already have room for %d bots - the most there can be' % sp.BOTS_HARD_CAP}
            try:
                W._with_cursor(lambda c: None)
                W.change(cur, accid, item['currency'], -item['price'], 'shop', item['name'])
            except W.WalletError as e:
                return 400, {'error': str(e)}
            limit = sp.add_bot_slot(cur, accid)
            if limit is None:  # (a race with another purchase)
                W.change(cur, accid, item['currency'], item['price'], 'refund', item['name'])
                return 400, {'error': 'You already have room for %d bots' % sp.BOTS_HARD_CAP}
            result = {'limit': limit}
            cur.execute('INSERT INTO account_shop_orders (ts, accid, charid, item, currency, price, status, result)'
                        ' VALUES (?, ?, 0, ?, ?, ?, ?, ?)',
                        (int(time.time()), accid, key, item['currency'], item['price'], 'done', json.dumps(result)))
            return 201, {'ok': True, 'bot': None, 'status': 'done', 'result': result, 'items': [],
                         'balances': W.balances(cur, accid)}
        try:
            charid = int(data.get('charid'))
        except (TypeError, ValueError):
            return 400, {'error': 'Pick one of your bots'}
        try:
            bot = _bot(cur, charid, accid)
            now = int(time.time())
            result, pending = {}, None
            things = []
            if key == 'supplies':
                things = _roll_supplies(bot['level'])
            elif key == 'gear':
                piece = _roll_gear(cur, bot)
                if piece is None:
                    raise ShopError('No drop-only upgrade for %s at level %d right now - nothing was charged'
                                    % (bot['name'], bot['level']))
                things = [(piece['id'], 1)]
            elif key == 'rename':
                pending = ('rename', {'name': _check_name(cur, data.get('name'), charid), 'was': bot['name']})
            elif key == 'race':
                pending = ('race', _check_look(data))
            if things and len(_free_slots(cur, charid)) < len(things):
                raise ShopError('%s needs %d free inventory slots for this' % (bot['name'], len(things)))
            if pending and pending[0] == 'rename':
                cur.execute("SELECT 1 FROM world_bot_pending WHERE charid = ? AND kind = 'rename' AND status = 'pending'", (charid,))
                if cur.fetchone():
                    raise ShopError('%s already has a new name waiting' % bot['name'])

            # Pay, then deliver (a delivery that fails is refunded).
            try:
                W._with_cursor(lambda c: None)
                W.change(cur, accid, item['currency'], -item['price'], 'shop', '%s for %s' % (item['name'], bot['name']))
            except W.WalletError as e:
                raise ShopError(str(e))
            status = 'done'
            try:
                if things:
                    result['delivered'] = _deliver(cur, bot, things)
                    result['items'] = things
            except ShopError:
                W.change(cur, accid, item['currency'], item['price'], 'refund', '%s for %s' % (item['name'], bot['name']))
                raise
            cur.execute('INSERT INTO account_shop_orders (ts, accid, charid, item, currency, price, status, result)'
                        ' VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
                        (now, accid, charid, key, item['currency'], item['price'], status, json.dumps(result)))
            order_id = cur.lastrowid
            if pending:
                result.update(pending[1])
                if sp._online(cur, charid):
                    cur.execute('INSERT INTO world_bot_pending (created, charid, order_id, kind, value) VALUES (?, ?, ?, ?, ?)',
                                (now, charid, order_id, pending[0], json.dumps(pending[1])))
                    status = result['waiting'] = 'waiting'
                else:
                    _apply(cur, charid, pending[0], pending[1])
                cur.execute('UPDATE account_shop_orders SET status = ?, result = ? WHERE id = ?',
                            (status, json.dumps(result), order_id))
            names = _item_names(cur, [i for i, _ in things])
            return 201, {'ok': True, 'bot': bot['name'], 'status': status, 'result': result,
                         'items': [{'id': i, 'qty': q, 'name': names.get(i, 'Item %d' % i)} for i, q in things],
                         'balances': W.balances(cur, accid)}
        except ShopError as e:
            return 400, {'error': str(e)}

    status, body = _with_cursor(act)
    return jsonify(body), status
