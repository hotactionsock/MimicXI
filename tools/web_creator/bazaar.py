"""The augmented bazaar on the website: what's listed, what sold, and a
sponsor's "ask my bot to buy this".

Augmented gear can't go on the Auction House; the bazaar is its market (the
game side: src/map/utils/botauction.cpp, scripts/globals/worldbots_bazaar.lua;
tables in sql/world_bazaar.sql). Every listing keeps the piece's exact bytes
- its augments and the signature of whoever found it.

    GET /api/bazaar                       open listings (?item=, ?slot=, ?job=, ?stat=, ?finder=)
    GET /api/bazaar/sales                 recent sales
    GET /api/bots/<charid>/bazaar         a bot's requests (its sponsor's), listings and buys

Asking a bot to buy is a sponsor action (sponsors.py: action "bazaar").
"""

from flask import Blueprint, jsonify, request

from db import get_connection

bazaar = Blueprint('bazaar', __name__)

# Set by app.py at start: (cursor, extra blob) -> {'STR': '+3', ...}.
augment_stats = None

STATUS = {0: 'listed', 1: 'sold', 2: 'withdrawn', 3: 'expired'}
REQUEST_STATUS = {0: 'waiting', 1: 'bought', 2: 'cancelled', 3: 'gone'}

# Equip slot bits (item_equipment.slot), in the order the site shows them.
SLOTS = [
    (0, 'Main'), (1, 'Sub'), (2, 'Ranged'), (3, 'Ammo'), (4, 'Head'), (5, 'Body'), (6, 'Hands'), (7, 'Legs'),
    (8, 'Feet'), (9, 'Neck'), (10, 'Waist'), (11, 'Ear'), (13, 'Ring'), (15, 'Back'),
]
JOBS = ['WAR', 'MNK', 'WHM', 'BLM', 'RDM', 'THF', 'PLD', 'DRK', 'BST', 'BRD', 'RNG', 'SAM', 'NIN', 'DRG', 'SMN', 'BLU',
        'COR', 'PUP', 'DNC', 'SCH', 'GEO', 'RUN']

_SIG_CHARS = {**{i: str(i - 1) for i in range(1, 11)},
              **{i: chr(ord('A') + i - 11) for i in range(11, 37)},
              **{i: chr(ord('a') + i - 37) for i in range(37, 63)}}


def decode_signature(extra):
    """The name signed on an item (bytes 12-23 of its extra data: 6 bits a
    letter, most significant bit first, as the game packs it -
    src/common/utils.cpp packBitsLE), or ''."""
    if not extra or len(extra) < 24:
        return ''
    bits = int.from_bytes(bytes(extra)[12:24], 'big')
    out = []
    for i in range(15):
        c = (bits >> (96 - 6 * (i + 1))) & 63
        if c == 0 or c == 63 or c not in _SIG_CHARS:
            break
        out.append(_SIG_CHARS[c])
    return ''.join(out)


def _label(raw):
    return ' '.join(w.capitalize() for w in (raw or '').replace('_', ' ').split())


_mod_map_cache = None
_base_stats_cache = {}


def _get_mod_map():
    global _mod_map_cache
    if _mod_map_cache is None:
        import gear_tab
        _mod_map_cache = (gear_tab._mod_names(), gear_tab.STAT_LABEL)
    return _mod_map_cache


def _format_mod(mod_name, val, labels):
    if mod_name == 'DEF':
        return f'DEF:{val}'
    label = labels.get(mod_name, mod_name)
    if mod_name == 'HASTE_GEAR':
        pct = round(val / 100.0)
        return f'{label}{pct:+d}%' if pct else ''
    if mod_name in ('DMG', 'DMGPHYS', 'DMGMAGIC'):
        pct = round(val / 100.0) if abs(val) >= 100 else val
        return f'{label}{pct:+d}%' if pct else ''
    return f'{label}{val:+d}'


def _base_stats_for(cur, item_ids):
    missing = [iid for iid in set(item_ids) if iid not in _base_stats_cache]
    if missing:
        mod_names, labels = _get_mod_map()
        marks = ','.join('?' * len(missing))
        weap = {}
        cur.execute(f'SELECT itemId, dmg, delay FROM item_weapon WHERE itemId IN ({marks})', tuple(missing))
        for iid, dmg, delay in cur.fetchall():
            parts = []
            if dmg:
                parts.append(f'DMG:{int(dmg)}')
            if delay:
                parts.append(f'Delay:{int(delay)}')
            if parts:
                weap[int(iid)] = parts
        mods_by_item = {}
        if mod_names:
            mmarks = ','.join('?' * len(mod_names))
            cur.execute(
                f'SELECT itemId, modId, value FROM item_mods WHERE itemId IN ({marks}) AND modId IN ({mmarks})',
                tuple(missing) + tuple(mod_names.keys()),
            )
            for iid, mid, val in cur.fetchall():
                val = int(val or 0)
                if val != 0:
                    mods_by_item.setdefault(int(iid), []).append((mod_names[int(mid)], val))
        for iid in missing:
            out = list(weap.get(iid, []))
            raw_mods = mods_by_item.get(iid, [])
            # Put DEF first, then HP/MP, then remaining stats.
            prio = {'DEF': 0, 'HP': 1, 'MP': 2}
            raw_mods.sort(key=lambda x: (prio.get(x[0], 10), x[0]))
            for mname, val in raw_mods:
                s = _format_mod(mname, val, labels)
                if s:
                    out.append(s)
            _base_stats_cache[iid] = out
    return {iid: _base_stats_cache.get(iid, []) for iid in item_ids}


def _rows(cur, where, params, order, limit):
    cur.execute(
        'SELECT l.id, l.seller, l.seller_name, l.seller_bot, l.itemid, l.extra, l.finder, l.price, l.listed_at, l.status,'
        ' l.buyer, l.buyer_name, l.closed_at, l.junk, b.name, e.level, e.slot, e.jobs'
        ' FROM world_bazaar_listings l JOIN item_basic b ON b.itemid = l.itemid'
        ' LEFT JOIN item_equipment e ON e.itemId = l.itemid'
        ' WHERE ' + where + ' ORDER BY ' + order + ' LIMIT ?', tuple(params) + (limit,))
    fetched = cur.fetchall()
    base_map = _base_stats_for(cur, [int(r[4]) for r in fetched]) if fetched else {}
    out = []
    for (lid, seller, seller_name, seller_bot, itemid, extra, finder, price, listed_at, status,
         buyer, buyer_name, closed_at, junk, name, level, slot, jobs) in fetched:
        slot, jobs = int(slot or 0), int(jobs or 0)
        out.append({
            'id': lid, 'item_id': itemid, 'name': _label(name), 'level': int(level or 0),
            'slots': [n for bit, n in SLOTS if slot & (1 << bit)],
            'jobs': [j for i, j in enumerate(JOBS) if jobs & (1 << i)],
            'base_stats': base_map.get(int(itemid), []),
            'augments': augment_stats(cur, extra) if augment_stats and extra else {},
            # Unsigned: its seller found it (augmented gear couldn't change hands before the bazaar).
            'finder': finder or decode_signature(extra) or seller_name,
            'seller': {'charid': seller, 'name': seller_name, 'bot': bool(seller_bot)},
            'price': int(price), 'listed_at': int(listed_at), 'status': STATUS.get(status, '?'),
            'buyer': {'charid': buyer, 'name': buyer_name} if buyer else None, 'closed_at': int(closed_at or 0),
            'junk': bool(junk),
        })
    return out


def _with_cursor(fn):
    conn = get_connection()
    try:
        cur = conn.cursor()
        result = fn(cur)
        conn.commit()
        return result
    finally:
        conn.close()


@bazaar.route('/api/bazaar')
def api_bazaar():
    """Open listings, newest first, with optional filters."""
    item = request.args.get('item', type=int)
    slot = request.args.get('slot', '')
    job = request.args.get('job', '').upper()
    stat = request.args.get('stat', '').strip().lower()
    finder = request.args.get('finder', '').strip().lower()

    def load(cur):
        where, params = ['l.status = 0'], []
        if item:
            where.append('l.itemid = ?')
            params.append(item)
        rows = _rows(cur, ' AND '.join(where), params, 'l.listed_at DESC', 500)
        if slot:
            rows = [r for r in rows if slot in r['slots']]
        if job:
            rows = [r for r in rows if job in r['jobs']]
        if stat:
            rows = [r for r in rows if any(stat in k.lower() for k in r['augments'])]
        if finder:
            rows = [r for r in rows if finder in (r['finder'] or '').lower()]
        return rows

    rows = _with_cursor(load)
    return jsonify({'listings': rows, 'slots': [n for _, n in SLOTS], 'jobs': JOBS})


@bazaar.route('/api/bazaar/sales')
def api_bazaar_sales():
    rows = _with_cursor(lambda cur: _rows(cur, 'l.status = 1', [], 'l.closed_at DESC', 100))
    return jsonify({'sales': rows})


@bazaar.route('/api/bots/<int:charid>/bazaar')
def api_bot_bazaar(charid):
    """Its sponsor's requests (waiting first), and what it has listed and bought."""
    def load(cur):
        cur.execute("SELECT varname, value FROM char_vars WHERE charid = ? AND varname LIKE 'WB_BZ%%'", (charid,))
        v = dict(cur.fetchall())
        waiting = []
        for n in range(1, 4):
            listing = v.get('WB_BZ%d_L' % n, 0)
            if listing:
                found = _rows(cur, 'l.id = ?', [listing], 'l.id', 1)
                waiting.append({'n': n, 'listing': listing, 'max_price': v.get('WB_BZ%d_P' % n, 0),
                                'item': found[0] if found else None})
        # Why it hasn't bought yet: its latest note per listing (worldbots_bazaar.lua).
        cur.execute("SELECT message, data FROM world_bot_log WHERE charid = ? AND event = 'bazaar_request_wait'"
                    " ORDER BY ts DESC LIMIT 20", (charid,))
        notes = {}
        import json as _json
        for message, data in cur.fetchall():
            try:
                lid = int(_json.loads(data or '{}').get('listing', 0))
            except (ValueError, TypeError):
                lid = 0
            if lid and lid not in notes:
                notes[lid] = message
        for w in waiting:
            w['note'] = notes.get(w['listing'])
        cur.execute('SELECT r.listing, r.max_price, r.status, r.created_at, r.closed_at, b.name FROM world_bazaar_requests r'
                    ' LEFT JOIN item_basic b ON b.itemid = r.itemid WHERE r.charid = ? AND r.status <> 0'
                    ' ORDER BY r.closed_at DESC LIMIT 20', (charid,))
        past = [{'listing': l, 'max_price': p, 'status': REQUEST_STATUS.get(s, '?'), 'created_at': c, 'closed_at': d,
                 'name': _label(nm)} for l, p, s, c, d, nm in cur.fetchall()]
        listed = _rows(cur, 'l.seller = ? AND l.status = 0', [charid], 'l.listed_at DESC', 50)
        bought = _rows(cur, 'l.buyer = ? AND l.status = 1', [charid], 'l.closed_at DESC', 20)
        sold = _rows(cur, 'l.seller = ? AND l.status = 1', [charid], 'l.closed_at DESC', 20)
        return {'requests': waiting, 'past_requests': past, 'listed': listed, 'bought': bought, 'sold': sold}

    return jsonify(_with_cursor(load))
