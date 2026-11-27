"""A bot's bags at a glance (the live view's inventory): how full each one is,
what's taking the room, and what its next clear-out will remove - so its
sponsor can see the space problem and act on it (asked for 2026-11-25:
"inventories filling up ... multiple copies of low level equipment, crystals,
junk not sold").

The "will go" marks follow the map server's own rules (botinventory.cpp:
ClearOutBotStorage, disposables, crystalReserve, SellBotItems) - keep them in
step:
  * junk-tagged: gone (sold if it's worth it, else thrown away), every bag
  * a spare copy of a piece: one is kept (two of rings, earrings and weapons
    for either hand); not augmented pieces, ammunition, or anything its
    sponsor keeps (a "keep" tag or a gear set)
  * ammunition no job it plays can use
  * crystals: a crafter (any craft past 5) keeps a stack of each element in
    its inventory, nobody else any

    GET /api/bots/<charid>/bags
"""
from collections import Counter, defaultdict

from flask import Blueprint, abort, jsonify

from db import get_connection

bags = Blueprint('bags', __name__)

CONTAINERS = [(0, 'Inventory', 'inventory'), (7, 'Mog Case', 'case'), (5, 'Mog Satchel', 'satchel'),
              (6, 'Mog Sack', 'sack')] + [(loc, 'Wardrobe' + (' %d' % n if n > 1 else ''), 'wardrobe' + (str(n) if n > 1 else ''))
                                         for n, loc in enumerate((8, 10, 11, 12, 13, 14, 15, 16), 1)]
GIL = 65535
CRYSTALS = range(4096, 4104)   # Fire .. Dark (crystalReserve); clusters are 4104..4111
FLAG_RARE, FLAG_EX = 0x8000, 0x4000
SLOT_AMMO_MASK = 1 << 3
EAR, RING, MAIN, SUB = (1 << 11) | (1 << 12), (1 << 13) | (1 << 14), 1 << 0, 1 << 1
TAG_JUNK, TAG_KEEP = 1, 2
AUGMENTED = 0x02
CATEGORIES = ['gear', 'ammo', 'crystals', 'materials', 'usable', 'rare', 'other']


def _keep_copies(slot_mask):
    pairs = (slot_mask & EAR) == EAR or (slot_mask & RING) == RING or (slot_mask & (MAIN | SUB)) == (MAIN | SUB)
    return 2 if pairs else 1


@bags.route('/api/bots/<int:charid>/bags')
def api_bot_bags(charid):
    conn = get_connection()
    cur = conn.cursor()
    try:
        cur.execute('SELECT 1 FROM world_bots WHERE charid = ?', (charid,))
        if cur.fetchone() is None:
            abort(404)
        cur.execute('SELECT inventory, `case`, satchel, sack, wardrobe, wardrobe2, wardrobe3, wardrobe4, wardrobe5, wardrobe6,'
                    ' wardrobe7, wardrobe8 FROM char_storage WHERE charid = ?', (charid,))
        row = cur.fetchone() or [0] * 12
        size = dict(zip(['inventory', 'case', 'satchel', 'sack', 'wardrobe', 'wardrobe2', 'wardrobe3', 'wardrobe4',
                         'wardrobe5', 'wardrobe6', 'wardrobe7', 'wardrobe8'], (int(v or 0) for v in row)))

        cur.execute('SELECT ci.location, ci.slot, ci.itemId, ci.quantity, ci.extra, ib.flags, ib.stackSize, ib.name,'
                    ' e.slot, e.jobs, (SELECT COUNT(*) FROM item_usable u WHERE u.itemid = ci.itemId)'
                    ' FROM char_inventory ci JOIN item_basic ib ON ib.itemid = ci.itemId'
                    ' LEFT JOIN item_equipment e ON e.itemId = ci.itemId'
                    ' WHERE ci.charid = ? AND ci.itemId <> ?', (charid, GIL))
        items = cur.fetchall()
        cur.execute('SELECT containerid, slotid FROM char_equip WHERE charid = ?', (charid,))
        worn = {(r[0], r[1]) for r in cur.fetchall()}
        cur.execute('SELECT itemid, tag FROM world_bot_item_tags WHERE charid = ?', (charid,))
        tags = dict(cur.fetchall())
        cur.execute('SELECT DISTINCT itemid FROM world_bot_gearsets WHERE charid = ? AND itemid > 0', (charid,))
        in_sets = {r[0] for r in cur.fetchall()}
        cur.execute('SELECT COUNT(*) FROM char_skills WHERE charid = ? AND skillid BETWEEN 49 AND 56 AND value >= 50', (charid,))
        crafter = cur.fetchone()[0] > 0
        # The jobs it plays (botinventory.cpp plannedJobs): main, sub, careers, its sponsor's picks.
        cur.execute('SELECT mjob, sjob FROM char_stats WHERE charid = ?', (charid,))
        jobs = {j for j in (cur.fetchone() or (0, 0)) if j}
        cur.execute('SELECT career_job FROM world_bots WHERE charid = ?', (charid,))
        jobs |= {r[0] for r in cur.fetchall() if r[0]}
        cur.execute("SELECT value FROM char_vars WHERE charid = ? AND varname IN ('[WB]Career2', 'WB_S_MAIN', 'WB_S_SUB')", (charid,))
        jobs |= {r[0] for r in cur.fetchall() if 0 < r[0] < 23}
        job_mask = sum(1 << (j - 1) for j in jobs)
        # Its sponsor's bag rules (botinventory.cpp bagRule).
        cur.execute("SELECT varname, value FROM char_vars WHERE charid = ? AND varname LIKE 'WB\\_R\\_%'", (charid,))
        rules = {k: int(v) for k, v in cur.fetchall()}
        crys_rule = rules.get('WB_R_CRYS', 0)
        crystal_stacks = {1: 0, 2: 1, 3: 2}.get(crys_rule, 1 if crafter else 0)
        keep_spares = rules.get('WB_R_SPARE', 0) == 1
        keep_ammo = rules.get('WB_R_AMMO', 0) == 1

        # Copies of each piece: worn first, then wardrobes, then the rest (the one kept is the one it uses).
        order = sorted(items, key=lambda r: (0 if (r[0], r[1]) in worn else 1 if r[0] >= 8 else 2, r[0], r[1]))
        copies = Counter()
        crystal_kept = Counter()
        goes = {}
        for loc, slot, iid, qty, extra, flags, stack, name, eslot, ejobs, usable in order:
            key = '%d:%d' % (loc, slot)
            if (loc, slot) in worn:
                copies[iid] += 1
                continue
            keep = tags.get(iid) == TAG_KEEP or iid in in_sets
            if tags.get(iid) == TAG_JUNK:
                goes[key] = 'junk'
            elif keep:
                continue
            elif iid in CRYSTALS and loc == 0:
                if crystal_kept[iid] >= crystal_stacks:
                    goes[key] = 'crystal'
                else:
                    crystal_kept[iid] += 1
            elif eslot is not None and eslot == SLOT_AMMO_MASK:
                if not keep_ammo and not (ejobs & job_mask) and not flags & (FLAG_RARE | FLAG_EX):
                    goes[key] = 'ammo'
                elif not keep_spares and not flags & FLAG_RARE:
                    copies[iid] += 1  # (two stacks of ammunition or bait kept)
                    if copies[iid] > 2:
                        goes[key] = 'spare'
            elif eslot is not None:
                augmented = bool(extra) and len(extra) >= 12 and extra[0] == AUGMENTED
                if not augmented and not flags & FLAG_RARE and not keep_spares:
                    copies[iid] += 1
                    if copies[iid] > _keep_copies(eslot):
                        goes[key] = 'spare'

        summary = defaultdict(lambda: {'slots': 0, 'goes': 0})
        containers = []
        held = defaultdict(int)
        for loc, slot, iid, qty, extra, flags, stack, name, eslot, ejobs, usable in items:
            held[loc] += 1
            if flags & (FLAG_RARE | FLAG_EX):
                cat = 'rare'
            elif iid in range(4096, 4112):
                cat = 'crystals'
            elif eslot is not None:
                cat = 'ammo' if eslot == SLOT_AMMO_MASK else 'gear'
            elif usable:
                cat = 'usable'
            elif (stack or 1) > 1:
                cat = 'materials'
            else:
                cat = 'other'
            summary[cat]['slots'] += 1
            if '%d:%d' % (loc, slot) in goes:
                summary[cat]['goes'] += 1
        for loc, label, col in CONTAINERS:
            if size.get(col) or held.get(loc):
                containers.append({'id': loc, 'name': label, 'used': held.get(loc, 0), 'size': size.get(col, 0)})

        reasons = Counter(goes.values())
        return jsonify(containers=containers, crafter=crafter,
                       rules={'crys': crys_rule, 'spare': rules.get('WB_R_SPARE', 0), 'ammo': rules.get('WB_R_AMMO', 0),
                              'outgrown': rules.get('WB_R_OUTGROWN', 0)},
                       categories=[{'key': c, **summary[c]} for c in CATEGORIES if summary[c]['slots']],
                       goes=goes, reasons=dict(reasons), total_goes=len(goes))
    finally:
        cur.close()
        conn.close()
