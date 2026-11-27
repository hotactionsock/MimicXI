"""Fun facts: light-hearted records - none the leaderboards already keep
(bots.py LEADERBOARDS_ALL: NMs and monsters defeated, caskets, defeats, areas,
AH gil...) from what has happened on the server - the
most liked and most disliked bots, the unluckiest NM hunters, the monster that
has killed the most adventurers, the biggest spenders...

Built from the lifetime tallies (world_bot_tally - bot_log_store.py keeps them
current), the bots' feelings for each other (char_vars WB_R_<other>: affinity
x10, -1000..1000) and a few grouped reads of the activity log (live and
archived). Worked out in the background every REFRESH_SEC and served from
memory - a page view never touches the log. Testers and retired bots are left
out.

JSON (public, read-only):
    /api/fun-facts   {'at', 'groups': [{key, label, facts: [{key, title, blurb, entries}]}]}
    each entry: {charid, name, race, face, value, text, detail}
"""

import threading
import time

from flask import Blueprint, jsonify

from db import get_connection
import testers

funfacts = Blueprint('funfacts', __name__)

REFRESH_SEC = 15 * 60
TOP         = 3
FRIENDS_AT  = 500   # affinity x10: a good friend (worldbots_relations.lua FRIENDS_AT 50)
RIVALS_AT   = -500  # ...can't stand them (RIVALS_AT -50)
UNLUCKY_CANDIDATES = 40  # bot/NM pairs checked for the drop, most kills first

_lock  = threading.Lock()
_cache = {'at': 0, 'data': None}

# Simple ones straight from a tally: (group, key, title, blurb, tally key, field, unit)
# field 'n' = a count, 's' = a summed value.
_TALLIES = [
    ('danger', 'raised', 'Back from the brink', 'Raised the most times', 'ev:raised', 'n', 'raise'),
    ('road', 'stuck', 'Wrong turn', 'Got hopelessly stuck the most', 'ev:unstuck', 'n', 'time stuck|times stuck'),
    ('road', 'gave_up', 'The road is long', 'Gave up on the most journeys after dying on the way', 'ev:gave_up_route', 'n', 'journey abandoned|journeys abandoned'),
    ('road', 'warps', 'Teleport enthusiast', 'Most warps taken', 'ev:warp', 'n', 'warp'),
    ('money', 'shopaholic', 'Shopaholic', 'Most auction house purchases', 'ev:ah_bought', 'n', 'purchase'),
    ('money', 'vendor', 'Junk dealer', 'Most gil from selling to shopkeepers', 'sum:sold:gil', 's', 'gil'),
    ('odd', 'hoarder', 'Magpie', 'Picked up the most loot', 'ev:obtained', 'n', 'item'),
    ('odd', 'ws_fumble', 'Butterfingers', 'Most weapon skills that did not go off', 'ev:ws_failed', 'n', 'fumble'),
    ('odd', 'synth_fail', 'Back to the crafting books', 'Most synthesis failures', 'ev:craft_failed', 'n', 'failed synth|failed synths'),
    ('social', 'cheered', 'Crowd favourite', 'Cheered on by others the most', 'ev:celebrated', 'n', 'cheer'),
    ('social', 'feuds', 'Hot-headed', 'Most run-ins with rivals', 'ev:feud', 'n', 'feud'),
]

GROUPS = [
    ('social', 'Friends and foes'),
    ('hunt', 'The hunt'),
    ('danger', 'Danger'),
    ('road', 'On the road'),
    ('money', 'Gil'),
    ('odd', 'Odds and ends'),
]


def _plural(n, unit):
    n = int(round(n))
    if unit == 'gil':
        return '{:,} gil'.format(n)
    one, _, many = unit.partition('|')  # 'hunt abandoned|hunts abandoned': its own plural
    return '{:,} {}'.format(n, one if n == 1 else (many or one + 's'))


class _Who:
    """Names and looks of the active, non-tester bots."""

    def __init__(self, cur):
        skip = testers.tester_ids(cur)
        cur.execute('SELECT c.charid, c.charname, COALESCE(l.race, 0), COALESCE(l.face, 0) FROM world_bots w '
                    'JOIN chars c ON c.charid = w.charid LEFT JOIN char_look l ON l.charid = c.charid')
        self.bots = {int(c): (n, int(r or 0), int(f or 0)) for c, n, r, f in cur.fetchall() if int(c) not in skip}

    def ok(self, charid):
        return int(charid) in self.bots

    def entry(self, charid, value, text, detail=''):
        name, race, face = self.bots[int(charid)]
        return {'charid': int(charid), 'name': name, 'race': race, 'face': face,
                'value': float(value), 'text': text, 'detail': detail}


def _top_tally(cur, who, key, field, unit):
    col = 's' if field == 's' else 'n'
    cur.execute('SELECT charid, {} FROM world_bot_tally WHERE k = ? AND {} > 0 ORDER BY {} DESC LIMIT 60'.format(col, col, col), (key,))
    out = []
    for charid, v in cur.fetchall():
        if who.ok(charid):
            out.append(who.entry(charid, v, _plural(float(v), unit)))
            if len(out) >= TOP:
                break
    return out


def _log_rows(sql_body, params=()):
    """The same grouped read over the live log and the archive (UNION ALL)."""
    return ('SELECT * FROM (SELECT charid, data FROM world_bot_log WHERE ' + sql_body +
            ' UNION ALL SELECT charid, data FROM world_bot_log_archive WHERE ' + sql_body + ') x'), params + params


def _feelings(cur, who):
    cur.execute(r"SELECT CAST(SUBSTRING(varname, 6) AS UNSIGNED) t, charid, value FROM char_vars "
                r"WHERE varname LIKE 'WB\_R\_%' AND (value >= ? OR value <= ?)", (FRIENDS_AT, RIVALS_AT))
    fans, foes = {}, {}
    for target, charid, value in cur.fetchall():
        if not (who.ok(target) and who.ok(charid)) or target == charid:
            continue
        (fans if value >= FRIENDS_AT else foes).setdefault(int(target), []).append(int(charid))

    def top(table, say):
        ranked = sorted(table.items(), key=lambda kv: -len(kv[1]))[:TOP]
        out = []
        for target, people in ranked:
            names = sorted(who.bots[p][0] for p in people)
            shown = ', '.join(names[:4]) + (' and {} more'.format(len(names) - 4) if len(names) > 4 else '')
            out.append(who.entry(target, len(people), say(len(people)), shown))
        return out

    liked    = top(fans, lambda n: _plural(n, 'good friend'))
    disliked = top(foes, lambda n: "{:,} {} can't stand them".format(n, 'bot' if n == 1 else 'bots'))
    return liked, disliked



def _deadliest(cur, who):
    """The monsters that have killed the most bots, and each bot's nemesis."""
    sql, params = _log_rows("category = 'death' AND event = 'died'")
    cur.execute("SELECT charid, JSON_VALUE(data, '$.foe') foe, COUNT(*) n FROM (" + sql + ") y "
                "WHERE JSON_VALUE(data, '$.foe') IS NOT NULL GROUP BY charid, foe", params)
    by_foe, pairs = {}, []
    for charid, foe, n in cur.fetchall():
        if not who.ok(charid) or not foe:
            continue
        by_foe.setdefault(foe, [0, 0])
        by_foe[foe][0] += int(n)
        by_foe[foe][1] += 1
        pairs.append((int(n), int(charid), foe))

    monsters = []
    for foe, (n, victims) in sorted(by_foe.items(), key=lambda kv: -kv[1][0])[:TOP]:
        monsters.append({'name': foe, 'value': n, 'text': '{} - {}'.format(_plural(n, 'kill'), _plural(victims, 'victim'))})

    pairs.sort(reverse=True)
    nemesis = [who.entry(charid, n, 'killed {}'.format(_plural(n, 'time')), 'by {}'.format(foe)) for n, charid, foe in pairs[:TOP]]
    return monsters, nemesis


_RARITY = ['ultra_rare', 'very_rare', 'rare', 'uncommon', 'common', 'very_common', 'always']


def _prize_of(cur, nm, popular):
    """The drop an NM is hunted for: the item bots name most when camping it,
    else its rarest drop (nm_index)."""
    if popular.get(nm):
        return popular[nm]
    try:
        import nm_index
        for e in nm_index.index(cur):
            if e['name'].lower() == nm.lower() and e.get('drops'):
                raw = sorted(e['drops'], key=lambda d: _RARITY.index(d[1]) if d[1] in _RARITY else 99)[0][0]
                return nm_index._item_label(raw)
    except Exception:
        pass
    return None


def _first_obtained(cur, charid, item):
    """When the bot first obtained the item (live log or archive), or None."""
    first = None
    for table in ('world_bot_log', 'world_bot_log_archive'):
        cur.execute("SELECT MIN(ts) FROM " + table + " WHERE charid = ? AND category = 'item' AND event = 'obtained' "
                    "AND JSON_VALUE(data, '$.item') = ?", (charid, item))
        ts = cur.fetchone()[0]
        if ts and (first is None or ts < first):
            first = int(ts)
    return first


def _kills_before(cur, charid, nm, ts):
    """Its kills of that NM up to ts (live log and archive)."""
    n = 0
    for table in ('world_bot_log', 'world_bot_log_archive'):
        cur.execute("SELECT COUNT(*) FROM " + table + " WHERE charid = ? AND event = 'nm_defeated' "
                    "AND JSON_VALUE(data, '$.nm') = ? AND ts <= ?", (charid, nm, ts))
        n += int(cur.fetchone()[0] or 0)
    return n


def _nm_luck(cur, who):
    """(cursed, finally): most kills of a notorious monster without its prize
    ever turning up, and most kills it took before it finally did - the item
    the bot named, or (a hunt with none named: a sponsor's NM campaign, a hunt
    for the kill - Fallen and Mee Deggi) the one bots usually hunt it for."""
    sql, params = _log_rows("category = 'combat' AND event = 'nm_camp'")
    cur.execute("SELECT charid, JSON_VALUE(data, '$.nm') nm, JSON_VALUE(data, '$.item') item, COUNT(*) n FROM (" + sql + ") y "
                "GROUP BY charid, nm, item", params)
    camps = [(int(c), nm, item, int(n)) for c, nm, item, n in cur.fetchall() if nm]

    named, votes = {}, {}
    for c, nm, item, n in camps:
        if item:
            named.setdefault((c, nm), item)
            votes.setdefault(nm, {}).setdefault(item, 0)
            votes[nm][item] += n
    popular = {nm: max(v, key=v.get) for nm, v in votes.items()}

    wanted, prizes = [], {}
    for c, nm in {(c, nm) for c, nm, _, _ in camps if who.ok(c)}:
        item = named.get((c, nm))
        if item is None:
            if nm not in prizes:
                prizes[nm] = _prize_of(cur, nm, popular)
            item = prizes[nm]
        if item:
            wanted.append((c, nm, item))

    # Kills of each: the tally of NMs beaten by name (seen:nm:<name>).
    kills = {}
    names = {nm for _, nm, _ in wanted}
    if names:
        keys = ['seen:nm:' + n[:80] for n in names]
        for i in range(0, len(keys), 500):
            chunk = keys[i:i + 500]
            cur.execute('SELECT charid, k, n FROM world_bot_tally WHERE k IN ({})'.format(','.join('?' * len(chunk))), tuple(chunk))
            for charid, k, n in cur.fetchall():
                kills[(int(charid), k[len('seen:nm:'):])] = int(n)

    ranked = sorted(((kills.get((c, nm[:80]), 0), c, nm, item) for c, nm, item in wanted), reverse=True)
    cursed, done, cursed_bots = [], [], set()
    for n, charid, nm, item in ranked[:UNLUCKY_CANDIDATES]:
        if n <= 0:
            continue
        got_at = _first_obtained(cur, charid, item)
        if got_at is None:
            if charid not in cursed_bots and len(cursed) < TOP:
                cursed_bots.add(charid)
                cursed.append(who.entry(charid, n, 'beat {} {}'.format(nm, _plural(n, 'time')), 'still no {}'.format(item)))
        else:
            took = _kills_before(cur, charid, nm, got_at)
            if took > 1:
                done.append((took, charid, nm, item, got_at))

    done.sort(reverse=True)
    finally_, done_bots = [], set()
    for took, charid, nm, item, got_at in done:
        if charid in done_bots:
            continue
        done_bots.add(charid)
        finally_.append(who.entry(charid, took, 'got {} on the {} kill of {}'.format(item, _ordinal(took), nm),
                                  time.strftime('%d %b %Y', time.localtime(got_at))))
        if len(finally_) >= TOP:
            break
    return cursed, finally_


def _hardest_hitters(cur, who):
    """Its best weapon skill hit ('[WB]WsBest' - worldbots_log.lua wsHit),
    with which weapon skill and on what (its ws_record log line)."""
    cur.execute("SELECT charid, value FROM char_vars WHERE varname = '[WB]WsBest' AND value > 0 ORDER BY value DESC LIMIT 60")
    out = []
    for charid, dmg in cur.fetchall():
        if not who.ok(charid):
            continue
        ws, mob = None, None
        for table in ('world_bot_log', 'world_bot_log_archive'):
            cur.execute("SELECT JSON_VALUE(data, '$.ws'), JSON_VALUE(data, '$.mob') FROM " + table +
                        " WHERE charid = ? AND event = 'ws_record' AND JSON_VALUE(data, '$.damage') = ? ORDER BY ts DESC LIMIT 1", (charid, dmg))
            row = cur.fetchone()
            if row:
                ws, mob = row
                break
        if ws is None:
            cur.execute("SELECT w.name FROM char_vars v JOIN weapon_skills w ON w.weaponskillid = v.value "
                        "WHERE v.charid = ? AND v.varname = '[WB]WsBestId'", (charid,))
            row = cur.fetchone()
            ws = row[0].replace('_', ' ').title() if row else 'a weapon skill'
        out.append(who.entry(charid, dmg, '{:,} damage'.format(int(dmg)), ws + (' on ' + mob if mob else '')))
        if len(out) >= TOP:
            break
    return out


def _top_var(cur, who, var, unit):
    """The bots with the most of a char var (worldbots_quests.lua counters)."""
    cur.execute('SELECT charid, value FROM char_vars WHERE varname = ? AND value > 0 ORDER BY value DESC LIMIT 60', (var,))
    out = []
    for charid, v in cur.fetchall():
        if who.ok(charid):
            out.append(who.entry(charid, v, _plural(float(v), unit)))
            if len(out) >= TOP:
                break
    return out


def _highest_rank(cur, who):
    """The highest rank in its own nation (char_profile), rank points breaking ties."""
    cur.execute('SELECT c.charid, CASE c.nation WHEN 0 THEN p.rank_sandoria WHEN 1 THEN p.rank_bastok ELSE p.rank_windurst END AS r, '
                'p.rank_points, c.nation FROM chars c JOIN char_profile p ON p.charid = c.charid '
                'JOIN world_bots w ON w.charid = c.charid WHERE c.nation <= 2 ORDER BY r DESC, p.rank_points DESC LIMIT 60')
    nations = ["San d'Oria", 'Bastok', 'Windurst']
    out = []
    for charid, rank, points, nation in cur.fetchall():
        if rank and rank > 1 and who.ok(charid):
            out.append(who.entry(charid, rank, 'rank {}'.format(int(rank)), nations[int(nation)]))
            if len(out) >= TOP:
                break
    return out


def _ordinal(n):
    suffix = 'th' if 10 <= n % 100 <= 20 else {1: 'st', 2: 'nd', 3: 'rd'}.get(n % 10, 'th')
    return '{}{}'.format(n, suffix)


def _fact(key, title, blurb, entries, kind='bots'):
    return {'key': key, 'title': title, 'blurb': blurb, 'kind': kind, 'entries': entries}


def build(cur):
    who   = _Who(cur)
    facts = {g: [] for g, _ in GROUPS}

    liked, disliked = _feelings(cur, who)
    facts['social'].append(_fact('liked', 'Most liked', 'Counted as a good friend by the most bots', liked))
    facts['social'].append(_fact('disliked', 'Most disliked', 'The most bots who can\'t stand them', disliked))

    cursed, finally_ = _nm_luck(cur, who)
    facts['hunt'].append(_fact('unlucky', 'Cursed luck', 'Most kills of a notorious monster without the drop it was hunting for', cursed))
    facts['hunt'].append(_fact('finally', 'Finally!', 'The most kills it took before the drop finally turned up', finally_))
    facts['road'].append(_fact('questing', 'Always on an errand', 'The most quests done for the folk of the world', _top_var(cur, who, '[WB]Quests', 'quest')))
    facts['road'].append(_fact('rank', 'Decorated', 'The highest rank in their own nation, earned through its missions', _highest_rank(cur, who)))
    facts['road'].append(_fact('missions', 'In the service of the crown', 'The most missions carried out - nation and storyline', _top_var(cur, who, '[WB]Missions', 'mission')))
    facts['hunt'].append(_fact('ws_best', 'Hardest hitter', 'The biggest weapon skill hit landed', _hardest_hitters(cur, who)))

    monsters, nemesis = _deadliest(cur, who)
    facts['danger'].append(_fact('deadliest', 'Public enemy number one', 'The monsters that have defeated the most adventurers', monsters, kind='monsters'))
    facts['danger'].append(_fact('nemesis', 'A personal grudge', 'Defeated the most times by the same monster', nemesis))


    for group, key, title, blurb, tally, field, unit in _TALLIES:
        facts[group].append(_fact(key, title, blurb, _top_tally(cur, who, tally, field, unit)))

    return {'at': int(time.time()), 'groups': [{'key': g, 'label': label, 'facts': facts[g]} for g, label in GROUPS]}


def _refresh():
    conn = get_connection()
    cur  = conn.cursor()
    try:
        _cache['data'] = build(cur)
        _cache['at']   = time.time()
    finally:
        cur.close()
        conn.close()


def _refresh_in_background():
    if _lock.acquire(blocking=False):
        def run():
            try:
                _refresh()
            except Exception as e:  # (the old facts stay up)
                print('[funfacts] refresh failed: {}'.format(e))
            finally:
                _lock.release()
        threading.Thread(target=run, daemon=True).start()


@funfacts.route('/api/fun-facts')
def api_fun_facts():
    if _cache['data'] is None:
        # First request: build it now (one at a time - the others wait for it).
        with _lock:
            if _cache['data'] is None:
                _refresh()
    elif time.time() - _cache['at'] >= REFRESH_SEC:
        _refresh_in_background()
    return jsonify(_cache['data'])
