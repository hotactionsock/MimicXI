"""A sponsor's say over a bot's things: item tags and gear sets.

  * Tags: "junk" (sold - on the Auction House when that nets more than a
    vendor pays, else to a vendor; straight to a vendor when its listings are
    full) or "keep" (do not remove: never sold, listed or thrown away).
  * Gear sets: per job and set (idle, TP, weapon skill, the casting sets,
    weapons), the item for an equip slot. Slots left empty are the bot's own
    choice; items in a set are kept like "keep".

Stored in world_bot_item_tags / world_bot_gearsets (sql/world_bot_sponsor_gear.sql),
which the map server reads (src/map/utils/botinventory.cpp, sponsor prefs) at
most every 30 seconds per bot - an online bot is also nudged to look over its
gear straight away ("!worldbot sponsor <id> regear").

    GET  /api/bots/<charid>/sponsor/gear     its items (with tags) and its sponsor's gear sets
    POST /api/bots/<charid>/sponsor/gear     {"kind": "tag", "item": id, "tag": "junk"|"keep"|"none"}
                                             {"kind": "set", "job": "MNK", "set": "engaged", "slot": 4, "item": id|0}
"""
import time

from flask import Blueprint, jsonify, request, session

import sponsors as S

sponsor_gear = Blueprint('sponsor_gear', __name__)

TAGS = {'junk': 1, 'keep': 2}
TAG_NAMES = {v: k for k, v in TAGS.items()}

# Equip slots (SLOTTYPE, src/map/item_container.h order): the bit in
# item_equipment.slot is 1 << slot.
SLOTS = [
    (0, 'Main'), (1, 'Sub'), (2, 'Ranged'), (3, 'Ammo'), (4, 'Head'), (9, 'Neck'), (11, 'Ear 1'), (12, 'Ear 2'),
    (5, 'Body'), (6, 'Hands'), (13, 'Ring 1'), (14, 'Ring 2'), (15, 'Back'), (10, 'Waist'), (7, 'Legs'), (8, 'Feet'),
]
SLOT_NAMES = dict(SLOTS)
WEAPON_SLOTS = {0, 1, 2, 3}

# The sets each job's bots swap between (worldbots_gear.lua ARCHETYPES and
# JOB_ARCHETYPE), plus "weapons" (not swapped mid-fight: worn for the job).
SET_LABELS = {
    'weapons': 'Weapons', 'idle': 'Idle', 'engaged': 'TP (engaged)', 'ws': 'Weapon skill',
    'precast': 'Fast cast', 'cure': 'Cure', 'nuke': 'Nuke', 'enfeeble': 'Enfeeble',
}
ARCHETYPE_SETS = {
    'melee':  ['weapons', 'idle', 'engaged', 'ws'],
    'tank':   ['weapons', 'idle', 'engaged', 'ws', 'precast', 'cure'],
    'healer': ['weapons', 'idle', 'engaged', 'ws', 'precast', 'cure', 'enfeeble', 'nuke'],
    'nuker':  ['weapons', 'idle', 'engaged', 'precast', 'nuke', 'enfeeble', 'cure'],
    'hybrid': ['weapons', 'idle', 'engaged', 'ws', 'precast', 'cure', 'enfeeble', 'nuke'],
}
JOB_ARCHETYPE = {
    'WAR': 'melee', 'MNK': 'melee', 'THF': 'melee', 'DRK': 'melee', 'SAM': 'melee', 'DRG': 'melee',
    'DNC': 'melee', 'RNG': 'melee', 'COR': 'melee', 'BST': 'melee', 'BLU': 'melee', 'PUP': 'melee',
    'PLD': 'tank', 'NIN': 'tank', 'RUN': 'tank',
    'WHM': 'healer',
    'BLM': 'nuker', 'SCH': 'nuker', 'SMN': 'nuker', 'GEO': 'nuker',
    'RDM': 'hybrid', 'BRD': 'hybrid',
}

# Every bag a bot owns (bots.py CONTAINERS): where an item sits, for the list.
BAG_NAMES = {0: 'Inventory', 7: 'Mog Case', 5: 'Mog Satchel', 6: 'Mog Sack', 8: 'Wardrobe', 10: 'Wardrobe 2',
             11: 'Wardrobe 3', 12: 'Wardrobe 4', 13: 'Wardrobe 5', 14: 'Wardrobe 6', 15: 'Wardrobe 7',
             16: 'Wardrobe 8', 1: 'Mog Safe', 9: 'Mog Safe 2', 2: 'Storage', 4: 'Mog Locker'}
GIL_ITEM_ID = 65535

S._CREATE_TABLES.extend([
    'CREATE TABLE IF NOT EXISTS world_bot_item_tags ('
    '  charid int(10) unsigned     NOT NULL,'
    '  itemid smallint(5) unsigned NOT NULL,'
    '  tag    tinyint(3) unsigned  NOT NULL,'
    '  PRIMARY KEY (charid, itemid)'
    ') ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci',
    'CREATE TABLE IF NOT EXISTS world_bot_gearsets ('
    '  charid  int(10) unsigned     NOT NULL,'
    '  job     tinyint(3) unsigned  NOT NULL,'
    '  setname varchar(12)          NOT NULL,'
    '  slot    tinyint(3) unsigned  NOT NULL,'
    '  itemid  smallint(5) unsigned NOT NULL,'
    '  PRIMARY KEY (charid, job, setname, slot)'
    ') ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci',
])


def _label(raw):
    return ' '.join(w[:1].upper() + w[1:] for w in (raw or '').replace('_', ' ').split())


def _may_direct(cur, charid):
    """None if the signed-in account may direct this bot, else an error response."""
    if not S._signed_in():
        return jsonify(error='Not signed in'), 401
    if not S._is_bot(cur, charid):
        return jsonify(error='No such bot'), 404
    sponsor = S._sponsor_of(cur, charid)
    if not S._is_admin() and (sponsor is None or sponsor['accid'] != session['accid']):
        return jsonify(error="You don't sponsor this bot"), 403
    return None


def _items(cur, charid):
    """What the bot owns, one row per item (all bags together)."""
    cur.execute('SELECT containerid, slotid FROM char_equip WHERE charid = ?', (charid,))
    equipped = {(r[0], r[1]) for r in cur.fetchall()}

    cur.execute('SELECT itemid, tag FROM world_bot_item_tags WHERE charid = ?', (charid,))
    tags = dict(cur.fetchall())

    cur.execute(
        'SELECT ci.location, ci.slot, ci.itemId, ci.quantity, ib.name, ie.slot, ie.jobs, ie.level, '
        '       (ib.flags & 0x8000) <> 0, (ib.flags & 0x4000) <> 0, ci.extra '
        'FROM char_inventory ci '
        'LEFT JOIN item_basic ib ON ib.itemid = ci.itemId '
        'LEFT JOIN item_equipment ie ON ie.itemId = ci.itemId '
        'WHERE ci.charid = ? AND ci.itemId != ? ORDER BY ci.location, ci.slot', (charid, GIL_ITEM_ID))
    items = {}
    import bazaar as bazaar_module  # (augment labels: set up by app.py)
    for loc, slot, item_id, qty, name, slots, jobs, level, rare, ex, extra in cur.fetchall():
        e = items.get(item_id)
        if e is None:
            e = items[item_id] = {
                'item_id': item_id, 'name': _label(name) or 'Item #%d' % item_id, 'quantity': 0, 'bags': [],
                'slots': int(slots or 0), 'jobs': int(jobs or 0), 'level': int(level or 0),
                'rare_ex': bool(rare or ex), 'equipped': False, 'tag': TAG_NAMES.get(tags.get(item_id)),
                'augments': [],
            }
        # Each augmented copy's augments ({'STR': '+3', ...}) - copies of one
        # item can carry different ones.
        if extra and slots and bazaar_module.augment_stats:
            augs = bazaar_module.augment_stats(cur, extra)
            if augs and augs not in e['augments']:
                e['augments'].append(augs)
        e['quantity'] += int(qty or 1)
        bag = BAG_NAMES.get(loc, 'Bag %d' % loc)
        if bag not in e['bags']:
            e['bags'].append(bag)
        e['equipped'] = e['equipped'] or (loc, slot) in equipped

    # Gear first (by slot), then the rest by name.
    return sorted(items.values(), key=lambda e: (e['slots'] == 0, e['name']))


def _sets(cur, charid):
    cur.execute('SELECT job, setname, slot, itemid FROM world_bot_gearsets WHERE charid = ?', (charid,))
    out = {}
    for job, setname, slot, item_id in cur.fetchall():
        abbr = S.JOB_ABBR[job] if 0 < job < len(S.JOB_ABBR) else str(job)
        out.setdefault(abbr, {}).setdefault(setname, {})[str(slot)] = item_id
    return out


@sponsor_gear.route('/api/bots/<int:charid>/sponsor/gear')
def api_sponsor_gear(charid):
    def load(cur):
        denied = _may_direct(cur, charid)
        if denied:
            return denied
        cur.execute('SELECT mjob FROM char_stats WHERE charid = ?', (charid,))
        row = cur.fetchone()
        main = S.JOB_ABBR[row[0]] if row and 0 < row[0] < len(S.JOB_ABBR) else None
        return jsonify(
            main_job=main,
            jobs=[{'job': j, 'bit': S.JOB_ABBR.index(j), 'sets': [{'id': s, 'name': SET_LABELS[s]}
                                                                for s in ARCHETYPE_SETS[JOB_ARCHETYPE[j]]]}
                  for j in S.PLAYABLE_JOBS],
            slots=[{'id': sid, 'name': name, 'weapon': sid in WEAPON_SLOTS} for sid, name in SLOTS],
            items=_items(cur, charid),
            sets=_sets(cur, charid),
        )

    return S._with_cursor(load)


def _record(cur, charid, action, detail, online):
    """History row, and a nudge for an online bot to look over its gear now."""
    now = int(time.time())
    command_id = 0
    if online:
        sponsor = S._sponsor_of(cur, charid)
        role = 'sponsor' if sponsor is not None and sponsor['accid'] == session['accid'] else 'admin'
        cur.execute('INSERT INTO world_bot_commands (created, source, command) VALUES (?, ?, ?)',
                    (now, ('sponsor:' + S._account_name())[:32], 'sponsor %d regear by %s' % (charid, role)))
        command_id = cur.lastrowid
    cur.execute('INSERT INTO world_bot_sponsor_actions (ts, accid, account, charid, action, detail, command_id)'
                ' VALUES (?, ?, ?, ?, ?, ?, ?)',
                (now, session['accid'], S._account_name(), charid, action, detail[:255], command_id))


@sponsor_gear.route('/api/bots/<int:charid>/sponsor/gear', methods=['POST'])
def api_sponsor_gear_set(charid):
    if not request.is_json:
        return jsonify(error='Send JSON'), 415
    data = request.get_json(silent=True) or {}

    def act(cur):
        denied = _may_direct(cur, charid)
        if denied:
            return denied
        try:
            item_id = int(data.get('item') or 0)
        except (TypeError, ValueError):
            return jsonify(error='Pick an item'), 400

        owned = {e['item_id']: e for e in _items(cur, charid)}
        online = S._online(cur, charid)
        kind = data.get('kind')

        if kind == 'tag':
            tag = str(data.get('tag', ''))
            item = owned.get(item_id)
            if item is None:
                return jsonify(error="It doesn't have that item"), 400
            if tag == 'none':
                cur.execute('DELETE FROM world_bot_item_tags WHERE charid = ? AND itemid = ?', (charid, item_id))
                detail = 'Cleared the tag on %s' % item['name']
            elif tag in TAGS:
                cur.execute('INSERT INTO world_bot_item_tags (charid, itemid, tag) VALUES (?, ?, ?)'
                            ' ON DUPLICATE KEY UPDATE tag = VALUES(tag)', (charid, item_id, TAGS[tag]))
                detail = 'Marked %s as %s' % (item['name'], 'junk' if tag == 'junk' else 'do not remove')
            else:
                return jsonify(error='Tags are junk, keep or none'), 400
            _record(cur, charid, 'tag', detail, online)
            return jsonify(ok=True, detail=detail)

        if kind == 'set':
            job = str(data.get('job', '')).upper()
            setname = str(data.get('set', ''))
            if job not in S.PLAYABLE_JOBS:
                return jsonify(error='Pick a job'), 400
            if setname not in ARCHETYPE_SETS[JOB_ARCHETYPE[job]]:
                return jsonify(error="%s bots don't use that set" % job), 400
            try:
                slot = int(data.get('slot'))
            except (TypeError, ValueError):
                return jsonify(error='Pick a slot'), 400
            # Weapons go in any set but the weapon skill one (a swap there
            # would zero the TP it's about to use - botinventory.cpp
            # equipSetWeapons); the Weapons set is weapons only.
            if slot not in SLOT_NAMES or (setname == 'weapons' and slot not in WEAPON_SLOTS) or                (setname == 'ws' and slot in WEAPON_SLOTS):
                return jsonify(error='That slot is not part of this set'), 400
            job_id = S.JOB_ABBR.index(job)

            if item_id == 0:
                cur.execute('DELETE FROM world_bot_gearsets WHERE charid = ? AND job = ? AND setname = ? AND slot = ?',
                            (charid, job_id, setname, slot))
                detail = '%s %s: %s back to its own choice' % (job, SET_LABELS[setname], SLOT_NAMES[slot])
            else:
                item = owned.get(item_id)
                if item is None:
                    return jsonify(error="It doesn't have that item"), 400
                if not item['slots'] & (1 << slot):
                    return jsonify(error="%s doesn't go in %s" % (item['name'], SLOT_NAMES[slot])), 400
                if not item['jobs'] & (1 << (job_id - 1)):
                    return jsonify(error="%s can't wear %s" % (job, item['name'])), 400
                cur.execute('INSERT INTO world_bot_gearsets (charid, job, setname, slot, itemid) VALUES (?, ?, ?, ?, ?)'
                            ' ON DUPLICATE KEY UPDATE itemid = VALUES(itemid)', (charid, job_id, setname, slot, item_id))
                detail = '%s %s: %s in %s' % (job, SET_LABELS[setname], item['name'], SLOT_NAMES[slot])
            _record(cur, charid, 'gearset', detail, online)
            return jsonify(ok=True, detail=detail)

        return jsonify(error='Unknown change'), 400

    return S._with_cursor(act)
