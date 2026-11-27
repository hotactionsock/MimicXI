"""Bots planning their own gear upgrades (asked for 2026-11-25: "bots should
look at WS/Idle/TP sets and plan to upgrade their sets - easiest first
(AH/Common enemy) then with Endgame LS events").

A worker thread in the website: every PASS_SEC, up to PER_PASS online bots
whose plan is older than REPLAN_SEC get one. For its main job and the sets
that matter to it (melee: TP and its best weapon skill; tank: tanking;
healer: curing; nuker: nuking; all: idle a little), the gear planner's sums
(planner.py, gear_calc.py) find, slot by slot, the best piece it could get by
an easy route, and how much it adds:
  * the Auction House - listed now, at a price it can spare
    (BUY_SHARE of its gil at most)
  * a common monster or a huntable NM that drops it, at a level it can take on
Each is scored by its gain over the effort (a sure drop beats a rare one; an
NM is more work than the AH), and the best few go to the bot as its own plan
(!worldbot upgrades: WB_A_BUY<n> buy orders, WB_A<n> farm targets) - which it
acts on when its sponsor hasn't asked it for anything (worldbots_ah.lua,
worldbots_campaign.lua selfUpgrade). Endgame drops (HNMs, pop NMs) are its
linkshell's business - not here.
"""
import threading
import time
import traceback

from db import get_connection
import gear_calc as G
import planner as P

PASS_SEC = 120
PER_PASS = 4
REPLAN_SEC = 3 * 3600
MIN_LEVEL = 10
BUY_SHARE = 0.4
MIN_GAIN = 1.0          # % - smaller upgrades aren't worth a trip
BUYS, FARMS = 3, 3
FARM_LEVEL_OVER = 3
EFFORT = {'always': 1, 'very_common': 1, 'common': 1.5, 'uncommon': 2.5, 'rare': 5, 'very_rare': 10, 'super_rare': 20, 'ultra_rare': 40}
NM_EFFORT = 3
SITS = {'melee': [('tp', 0.6), ('ws', 0.4)], 'tank': [('tank', 0.7), ('tp', 0.3)], 'healer': [('cure', 0.8), ('idle', 0.2)],
        'nuker': [('nuke', 0.8), ('idle', 0.2)], 'hybrid': [('tp', 0.4), ('nuke', 0.3), ('cure', 0.3)]}
ARCH = {'WAR': 'melee', 'MNK': 'melee', 'THF': 'melee', 'DRK': 'melee', 'SAM': 'melee', 'DRG': 'melee', 'DNC': 'melee',
        'BST': 'melee', 'BLU': 'melee', 'PUP': 'melee', 'RNG': 'melee', 'COR': 'melee', 'PLD': 'tank', 'NIN': 'tank',
        'RUN': 'tank', 'WHM': 'healer', 'BLM': 'nuker', 'SCH': 'nuker', 'SMN': 'nuker', 'GEO': 'nuker', 'RDM': 'hybrid',
        'BRD': 'hybrid'}

# The Sky (worldbots_endgame.lua): the Gods whose pop chain starts with an item
# a member can farm - Diorite (Aura Statues) for Ullikummi's Autumnstone
# (Byakko), Ro'Maeve Spring Water (Aura Pots) for the Ollas' Winterstone (Genbu).
SKY_BASE = {'Byakko': 2388, 'Genbu': 1195}
# ...and the two whose chain starts with an NM hunt it can take on with
# linkshell mates (worldbots_campaign.lua SKY_FARM_ITEMS): Steam Cleaner,
# brought up from the Detectors (Seiryu); Brigandish Blade, popped with a
# Curtana picked up in the Palace (Suzaku). God -> (mob id, item id).
SKY_HUNT = {'Seiryu': (17502569, 1418), 'Suzaku': (17502568, 1420)}
SKY_ITEMS = set(SKY_BASE.values()) | {item for _, item in SKY_HUNT.values()}
SKY_LEVEL = 75
SKY_FARM_OVER = 9  # worldbots_campaign.lua SKY_FARM_OVER: with linkshell mates along

_started = False


def plan_bot(cur, charid):
    """[('b', item, max gil)...], [('f', mob, item)...] - its plan, best first."""
    import gear_tab as T
    cur.execute('SELECT mjob, sjob, mlvl FROM char_stats WHERE charid = ?', (charid,))
    row = cur.fetchone()
    if not row or row[2] < MIN_LEVEL:
        return [], []
    job, sub, lvl = row
    cur.execute('SELECT quantity FROM char_inventory WHERE charid = ? AND itemId = 65535', (charid,))
    g = cur.fetchone()
    gil = int(g[0]) if g else 0
    arch = ARCH.get(P.JOB_ABBR[job], 'melee')
    drops = T.nm_index.source_items(cur)
    ah = T._ah(cur)
    best = {}  # item id -> (score, route tuple, gain)
    ws_key = None
    for kind, share in SITS[arch]:
        if kind == 'ws' and not ws_key:
            continue  # (no weapon skill yet)
        args = {'job': job, 'sub': sub or 0, 'situation': ws_key if kind == 'ws' else kind}
        try:
            p = P._setup(cur, charid, args)
        except P.PlanError:
            continue
        if ws_key is None:
            ws_keys = [s['key'] for s in p['situations'] if s['key'].startswith('ws:')]
            ws_key = ws_keys[-1] if ws_keys else ''  # (its best: the planner lists them weakest first)
        items_db, gear = p['items'], p['gear']
        job_bit = 1 << (job - 1)
        for slot in G.ARMOUR_SLOTS:
            positions = P.PAIR.get(slot, (slot,))
            if slot in (12, 14):
                continue  # (pairs: once, from their first slot)
            if any(pos in p['pinned'] for pos in positions):
                continue  # (its sponsor chose this slot)
            for iid, it in G.items(cur).items():
                if not (it['slot'] & (1 << slot)) or not (it['jobs'] & job_bit) or it['level'] > lvl or not it['mods'] \
                        or iid in p['owned_real']:
                    continue
                routes = []
                listed, low, _ = ah.get(iid, (0, None, None))
                if listed and low and low <= gil * BUY_SHARE and not it['flags'] & 0x4000:
                    routes.append((1.0 + low / max(1, gil), ('b', iid, int(low * 1.1))))
                src = drops.get(iid)
                for n in (src or {}).get('nms', [])[:4]:
                    if n['name'] == 'Kirin' and n.get('scripted') and lvl >= SKY_LEVEL:
                        # Kirin: popped with all four Gods' seals - its part, the
                        # prep for every one of them (the farms and the hunts).
                        for b in SKY_BASE.values():
                            for m in drops.get(b, {}).get('nms', [])[:1]:
                                if not m.get('nm') and m['min'] <= lvl + SKY_FARM_OVER:
                                    routes.append((EFFORT.get(m['chance'], 10) * 3, ('f', m['id'], b)))
                        for mob, item in SKY_HUNT.values():
                            routes.append((EFFORT['rare'] * NM_EFFORT * 1.5, ('f', mob, item)))
                        continue
                    hunt = SKY_HUNT.get(n['name']) if n.get('scripted') else None
                    if hunt and lvl >= SKY_LEVEL:
                        routes.append((EFFORT['rare'] * NM_EFFORT, ('f', hunt[0], hunt[1])))
                        continue
                    base = SKY_BASE.get(n['name']) if n.get('scripted') else None
                    if base and lvl >= SKY_LEVEL:
                        # A God's drop: its linkshell fights it (worldbots_endgame.lua) -
                        # its part, the farmable pop item at the bottom of the chain.
                        for m in drops.get(base, {}).get('nms', [])[:2]:
                            if not m.get('nm') and m['min'] <= lvl + SKY_FARM_OVER:  # (it brings a party: worldbots_campaign.lua)
                                routes.append((EFFORT.get(m['chance'], 10) * 2, ('f', m['id'], base)))
                        continue
                    if n.get('scripted') or n['min'] > lvl + FARM_LEVEL_OVER:
                        continue
                    effort = EFFORT.get(n['chance'], 3) * (NM_EFFORT if n.get('nm') else 1)
                    routes.append((effort, ('f', n['id'], iid)))
                if not routes:
                    continue
                v = max(p['value']({**gear, pos: iid})[0] for pos in positions)
                gain = (v - p['v']) / p['v'] * 100 if p['v'] > 0 else 0
                if gain < MIN_GAIN:
                    continue
                for effort, route in routes:
                    score = gain * share / effort
                    # (Sky prep: one entry per pop item, not per gear piece - Kirin's
                    # Osode alone wants all four Gods' prep)
                    k = route if route[0] == 'f' and route[2] in SKY_ITEMS else iid
                    if k not in best or score > best[k][0]:
                        best[k] = (score, route, gain)
    ranked = sorted(best.values(), key=lambda x: -x[0])
    buys = [r for _, r, _ in ranked if r[0] == 'b'][:BUYS]
    farms = [r for _, r, _ in ranked if r[0] == 'f'][:FARMS]
    return buys, farms


def _pass():
    conn = get_connection()
    cur = conn.cursor()
    try:
        cur.execute("SELECT s.charid FROM accounts_sessions s JOIN world_bots w USING(charid)"
                    " LEFT JOIN char_vars v ON v.charid = s.charid AND v.varname = 'WB_A_AT'"
                    " WHERE COALESCE(v.value, 0) < ? ORDER BY COALESCE(v.value, 0) LIMIT ?",
                    (int(time.time()) - REPLAN_SEC, PER_PASS))
        for (charid,) in cur.fetchall():
            buys, farms = plan_bot(cur, charid)
            parts = ['b:%d:%d' % (i, m) for _, i, m in buys] + ['f:%d:%d' % (mob, i) for _, mob, i in farms]
            cur.execute('INSERT INTO world_bot_commands (created, source, command) VALUES (?, ?, ?)',
                        (int(time.time()), 'upgrades', ('upgrades %d %s' % (charid, ' '.join(parts))).strip()[:255]))
    finally:
        cur.close()
        conn.close()


def _loop():
    time.sleep(30)
    while True:
        try:
            _pass()
        except Exception:
            traceback.print_exc()
        time.sleep(PASS_SEC)


def start():
    """Once per website process (app.py)."""
    global _started
    if not _started:
        _started = True
        threading.Thread(target=_loop, name='upgrade-planner', daemon=True).start()
