"""Bot linkshells (scripts/globals/worldbots_linkshell.lua): social ones -
circles of friends - and endgame ones (HNM linkshells: a main at 70+, built
around the jobs and roles they need). A bot can be in one of each.

The game keeps them as server variables:
    WB_LS_NEXT         the next linkshell number
    WB_LS_<id>_LEAD    its leader's charid (0 = broken up)
    WB_LS_<id>_AT      when it was founded
    WB_LS_<id>_KIND    1 = endgame (0 = social)
    WB_LSM_<charid>    the social linkshell a bot belongs to (0 = none)
    WB_LSJ_<charid>    when it joined
    WB_LSO_<charid>    the linkshell it's an officer of (0 = none)
    WB_LSE_ / WB_LSEJ_ / WB_LSEO_   the same for its endgame linkshell
and names each one from its number - the word lists below must match the Lua.

    /linkshells.html, /linkshell.html?id=N    the pages (site/)
    GET /api/linkshells                       every linkshell, biggest first
    GET /api/linkshells/<id>                  members, leader, potential members and recent goings-on
"""
import time

from flask import Blueprint, jsonify

import bots as bots_module
from db import get_connection

linkshells = Blueprint('linkshells', __name__)

# Must match worldbots_linkshell.lua.
ADJECTIVES = [
    'Silver', 'Crimson', 'Azure', 'Golden', 'Hidden', 'Wandering', 'Lucky', 'Quiet',
    'Starlit', 'Iron', 'Amber', 'Velvet', 'Frost', 'Ember', 'Twilight', 'Merry',
    'Brave', 'Gentle', 'Wild', 'Misty', 'Copper', 'Jade', 'Hollow', 'Swift',
    'Ivory', 'Rusty', 'Moonlit', 'Lost', 'Sunny', 'Stormy', 'Tiny', 'Grand',
    'Noble', 'Sleepy', 'Thorny', 'Cobalt', 'Scarlet', 'Mossy', 'Distant', 'Humble',
]
NOUNS = [
    'Lantern', 'Chocobo', 'Crystal', 'Compass', 'Tarutaru', 'Moogle', 'Galka', 'Hearth',
    'Banner', 'Tonberry', 'Voyage', 'Kettle', 'Harbor', 'Feather', 'Anvil', 'Meadow',
    'Wanderers', 'Company', 'Circle', 'Guild', 'Lodge', 'Order', 'Fellows', 'Rangers',
    'Pilgrims', 'Raptors', 'Goblins', 'Cactuar', 'Sprites', 'Wyverns', 'Tavern', 'Caravan',
    'Beacon', 'Garden', 'Pathway', 'Rapids', 'Summit', 'Tidings', 'Embers', 'Crest',
]

ACTIVITY_SHOWN = 40
# What a linkshell's page shows from its members' stories: their linkshell
# and friendship news, and the big moments (levels, campaigns, NM kills).
ACTIVITY_CATEGORIES = ('linkshell', 'social', 'level', 'campaign', 'endgame')
ACTIVITY_EVENTS = ('nm_defeated',)  # from other categories


# Its colour in game: the real linkshell's (the linkshells table, via
# WB_LS_<id>_ENG), else the one it will get - the same palette as
# worldbots_linkshell.lua colorOf (bright 4-bit RGB, by its number).
PALETTE = [
    (15, 6, 6), (6, 12, 15), (6, 15, 8), (15, 12, 4), (12, 7, 15), (4, 15, 14),
    (15, 8, 12), (10, 15, 4), (15, 10, 6), (8, 9, 15), (15, 15, 8), (14, 6, 15),
]


def _css(r, g, b):
    return '#%02x%02x%02x' % (r * 17, g * 17, b * 17)


def linkshell_color(cur, ls_id):
    """The linkshell's colour as CSS (#rrggbb), as it shows in game."""
    cur.execute('SELECT value FROM server_variables WHERE name = ?', ('WB_LS_%d_ENG' % ls_id,))
    row = cur.fetchone()
    if row and row[0]:
        cur.execute('SELECT color FROM linkshells WHERE linkshellid = ?', (row[0],))
        c = cur.fetchone()
        if c and c[0] is not None:
            v = int(c[0])
            return _css(v & 0xF, (v >> 4) & 0xF, (v >> 8) & 0xF)  # a<<12 | b<<8 | g<<4 | r
    r, g, b = PALETTE[(max(1, ls_id) - 1) % len(PALETTE)]
    return _css(r, g, b)


_testers_ls = {'at': 0.0, 'id': 0}


def _testers_shell():
    """The testers' linkshell (WB_TESTERS_LS - worldbots_testers.lua), cached a minute."""
    if time.time() - _testers_ls['at'] >= 60:
        try:
            conn = get_connection()
            try:
                cur = conn.cursor()
                cur.execute("SELECT value FROM server_variables WHERE name = 'WB_TESTERS_LS'")
                row = cur.fetchone()
                _testers_ls['id'] = int(row[0]) if row else 0
            finally:
                conn.close()
        except Exception:
            pass
        _testers_ls['at'] = time.time()
    return _testers_ls['id']


def linkshell_name(ls_id):
    if ls_id and ls_id == _testers_shell():
        return 'Testers'  # (worldbots_linkshell.lua names it the same)
    k = max(0, (ls_id or 1) - 1)
    n = len(ADJECTIVES)
    adj = k % n
    noun = (k // n + 13 * adj) % len(NOUNS)
    return ADJECTIVES[adj] + NOUNS[noun]


# Membership variables by kind (worldbots_linkshell.lua K).
KIND_VARS = {'social': ('LSM', 'LSJ', 'LSO'), 'endgame': ('LSE', 'LSEJ', 'LSEO')}
RECRUIT_VARS = {'social': 'LSRC', 'endgame': 'LSERC'}  # 1 = a recruit, on probation


def _registry(cur, kind=None):
    """{id: {'id', 'name', 'kind', 'leader', 'founded', 'members': {charid: joined}, 'officers'}}
    for linkshells still going (kind: 'social' / 'endgame' - None for both)."""
    cur.execute("SELECT name, value FROM server_variables WHERE name LIKE 'WB_LS%'")
    shells = {}
    var = {k: {} for vs in KIND_VARS.values() for k in vs}
    for k in RECRUIT_VARS.values():
        var[k] = {}
    for name, value in cur.fetchall():
        parts = name.split('_')
        # WB_LS_<id>_LEAD / _AT / _KIND
        if len(parts) == 4 and parts[1] == 'LS' and parts[2].isdigit():
            shell = shells.setdefault(int(parts[2]), {'leader': 0, 'founded': 0, 'kind': 0})
            if parts[3] == 'LEAD':
                shell['leader'] = value
            elif parts[3] == 'AT':
                shell['founded'] = value
            elif parts[3] == 'KIND':
                shell['kind'] = value
        # WB_LSM_<charid> / WB_LSJ_ / WB_LSO_ and the endgame WB_LSE_ / WB_LSEJ_ / WB_LSEO_
        elif len(parts) == 3 and parts[2].isdigit() and parts[1] in var:
            var[parts[1]][int(parts[2])] = value

    out = {}
    for ls_id, shell in shells.items():
        k = 'endgame' if shell['kind'] == 1 else 'social'
        if shell['leader'] > 0 and (kind is None or kind == k):
            out[ls_id] = {'id': ls_id, 'name': linkshell_name(ls_id), 'kind': k, 'leader': shell['leader'],
                          'founded': shell['founded'], 'members': {}, 'officers': set(), 'recruits': set()}
    for k, (mem, join, off) in KIND_VARS.items():
        for charid, ls_id in var[mem].items():
            shell = out.get(ls_id)
            if shell and shell['kind'] == k:
                shell['members'][charid] = var[join].get(charid, 0)
                if var[off].get(charid) == ls_id:
                    shell['officers'].add(charid)
                elif var[RECRUIT_VARS[k]].get(charid) == 1:
                    shell['recruits'].add(charid)
    return out


def linkshell_of(cur, charid, kind='social'):
    """The bot's linkshell (social, or kind='endgame') as {'id', 'name', 'kind', 'leader',
    'rank' (Leader / Officer / Member), 'color'} (or None) - for its page."""
    mem, _, off = KIND_VARS['endgame' if kind == 'endgame' else 'social']
    cur.execute('SELECT value FROM server_variables WHERE name = ?', ('WB_%s_%d' % (mem, charid),))
    row = cur.fetchone()
    if not row or not row[0]:
        return None
    ls_id = row[0]
    cur.execute('SELECT value FROM server_variables WHERE name = ?', ('WB_LS_%d_LEAD' % ls_id,))
    lead = cur.fetchone()
    if not lead or not lead[0]:
        return None
    cur.execute('SELECT value FROM server_variables WHERE name = ?', ('WB_%s_%d' % (off, charid),))
    officer = cur.fetchone()
    cur.execute('SELECT value FROM server_variables WHERE name = ?', ('WB_%s_%d' % (RECRUIT_VARS['endgame' if kind == 'endgame' else 'social'], charid),))
    recruit = cur.fetchone()
    leader  = lead[0] == charid
    rank    = ('Leader' if leader else 'Officer' if officer and officer[0] == ls_id
               else 'Recruit' if recruit and recruit[0] == 1 else 'Member')
    return {'id': ls_id, 'name': linkshell_name(ls_id), 'kind': 'endgame' if kind == 'endgame' else 'social',
            'leader': leader, 'rank': rank, 'color': linkshell_color(cur, ls_id)}


# ── Potential members ──
# The same rules worldbots_linkshell.lua uses (keep them in step), read from the
# stored feelings (char vars WB_R_<other>, x10) rather than only online bots'.
JOIN_FRIEND     = 35   # joining by itself: a good friend inside...
JOIN_LIKED      = 10   # ...and on good terms with enough members...
JOIN_LIKED_BY   = 5
JOIN_LEADER     = 20   # ...or with the leader
JOIN_SOCIABLE   = 20   # loners don't go looking
INVITE_LIKE     = 20   # invited: the leader or an officer likes them this much...
INVITE_LIKE_EG  = 8    # ...or this much, an endgame linkshell recruiting a 50+
INVITE_RIVAL    = -30  # never someone a member feels this badly about
INVITE_SOCIABLE = 10   # loners mostly turn invitations down
ENDGAME_LEVEL   = 50
NO_CAP          = 100000  # linkshells have no member limit (worldbots_linkshell.lua)
CLOSE_AT        = 0.6  # "close": this far towards the nearest way in
CLOSE_SHOWN     = 12


def _size_cap(avg_level):
    return NO_CAP


def _feelings(cur):
    """({(a, b): how a feels about b}, {charid: sociable 0..100})."""
    cur.execute(r"SELECT charid, varname, value FROM char_vars WHERE varname LIKE 'WB\_R\_%' OR varname = 'WB_P_SOC'")
    aff, soc = {}, {}
    for charid, var, value in cur.fetchall():
        if var == 'WB_P_SOC':
            soc[charid] = value
        elif not var.startswith('WB_RN_'):
            try:
                aff[(charid, int(var[5:]))] = value / 10
            except ValueError:
                pass
    return aff, soc


def _prospects(cur, shell, shells, profiles):
    """Bots not in a linkshell who meet this one's criteria, or are getting close."""
    aff, soc = _feelings(cur)

    def mutual(a, b):
        return (aff.get((a, b), 0) + aff.get((b, a), 0)) / 2

    def name(c):
        return profiles[c]['name'] if c in profiles else 'someone'

    members = [m for m in shell['members'] if m in profiles]
    if not members:
        return {'list': [], 'full': False, 'cap': 0}
    leader  = shell['leader']
    staff   = [m for m in members if m == leader or m in shell['officers']]
    avg     = sum(profiles[m]['main_level'] for m in members) / len(members)
    endgame = avg >= ENDGAME_LEVEL
    cap     = _size_cap(avg)
    taken   = {c for s in shells.values() if s.get('kind', 'social') == shell.get('kind', 'social') for c in s['members']}
    liked_by = min(JOIN_LIKED_BY, max(1, -(-len(members) // 2)))

    out = []
    for c, p in profiles.items():
        if c in taken:
            continue
        feel = sorted(((mutual(c, m), m) for m in members), reverse=True)
        worst = feel[-1]
        if worst[0] <= INVITE_RIVAL:
            continue  # someone inside can't stand them
        best_friend = feel[0]
        liked   = sum(1 for f, _ in feel if f >= JOIN_LIKED)
        lead    = mutual(c, leader)
        sociable = soc.get(c, 50)
        by_staff = max(((mutual(c, m), m) for m in staff), default=(0, 0))
        high    = p['main_level'] >= ENDGAME_LEVEL
        invite_need = INVITE_LIKE_EG if (endgame and high) else INVITE_LIKE

        can_join   = best_friend[0] >= JOIN_FRIEND and (liked >= liked_by or lead >= JOIN_LEADER) and sociable >= JOIN_SOCIABLE
        can_invite = by_staff[0] >= invite_need
        # How far along the nearest way in is (1 = there).
        join_prog = min(best_friend[0] / JOIN_FRIEND, max(liked / liked_by, lead / JOIN_LEADER)) if sociable >= JOIN_SOCIABLE else 0
        progress  = max(0.0, min(1.0, max(join_prog, by_staff[0] / invite_need)))
        ready = can_join or can_invite
        if not ready and progress < CLOSE_AT:
            continue

        def who(m):
            return ('leader ' if m == leader else 'officer ' if m in shell['officers'] else '') + name(m)

        why = []
        if best_friend[0] >= 10:
            why.append('gets on with %s (%d)' % (who(best_friend[1]), round(best_friend[0])))
        if by_staff[0] >= 8 and by_staff[1] != best_friend[1]:
            why.append('%s likes them (%d)' % (who(by_staff[1]), round(by_staff[0])))
        if liked > 1:
            why.append('on good terms with %d of %d members' % (liked, len(members)))
        if endgame and high:
            why.append('endgame recruit')

        # What would get them in: the nearer of the two ways.
        needs = None
        if not ready:
            if by_staff[0] / invite_need >= join_prog:
                needs = 'the leader or an officer to like them %d+ (now %d)' % (invite_need, round(by_staff[0]))
            elif best_friend[0] < JOIN_FRIEND:
                needs = 'a close friend inside, %d+ (now %d)' % (JOIN_FRIEND, round(best_friend[0]))
            else:
                needs = 'to get on with %d members, or the leader at %d+' % (liked_by, JOIN_LEADER)

        out.append({
            'charid': c, 'name': p['name'], 'main_abbr': p['main_abbr'], 'main_level': p['main_level'],
            'race': p['race'], 'face': p['face'], 'online': p['online'], 'zone': p['zone'],
            'ready': ready, 'progress': round(progress, 2),
            'route': 'invite' if can_invite else 'join' if can_join else None,
            'why': why, 'needs': needs,
            'loner': sociable < JOIN_SOCIABLE,
            'shy': sociable < INVITE_SOCIABLE,
        })

    out.sort(key=lambda r: (not r['ready'], -r['progress'], r['name']))
    ready = [r for r in out if r['ready']]
    close = [r for r in out if not r['ready']][:CLOSE_SHOWN]
    return {'list': ready + close, 'full': len(members) >= cap, 'cap': cap}


EG_LEVEL   = 70  # a main at this level: eligible for an endgame linkshell (worldbots_linkshell.lua EG_LEVEL)
EG_SIZE    = NO_CAP  # (no member limit)


def _eg_prospects(cur, shell, shells, profiles):
    """Eligible bots (a main at EG_LEVEL+, WB_MLV_<charid>) not in an endgame
    linkshell yet - who could apply here, or be recruited."""
    cur.execute("SELECT name, value FROM server_variables WHERE name LIKE 'WB!_MLV!_%' ESCAPE '!' AND value >= ?", (EG_LEVEL,))
    best = {}
    for name, value in cur.fetchall():
        tail = name[len('WB_MLV_'):]
        if tail.isdigit():
            best[int(tail)] = value
    taken = {c for s in shells.values() if s.get('kind') == 'endgame' for c in s['members']}
    out = []
    for c, level in best.items():
        p = profiles.get(c)
        if p is None or c in taken:
            continue
        out.append({'charid': c, 'name': p['name'], 'main_abbr': p['main_abbr'], 'main_level': p['main_level'],
                    'race': p['race'], 'face': p['face'], 'online': p['online'], 'zone': p['zone'],
                    'ready': True, 'progress': 1.0, 'route': 'apply',
                    'why': ['a main at %d - can apply, or be recruited' % level], 'needs': None, 'loner': False, 'shy': False})
    out.sort(key=lambda r: (not r['online'], -r['main_level'], r['name']))
    return {'list': out[:30], 'full': len(shell['members']) >= EG_SIZE, 'cap': EG_SIZE}


def _applicants(cur, ls_id, profiles):
    """Bots that have applied to this (endgame) linkshell: WB_LSAP_<charid> = its id, WB_LSAPT_ = when."""
    cur.execute("SELECT name, value FROM server_variables WHERE name LIKE 'WB!_LSAP%' ESCAPE '!'")
    shell_of, at = {}, {}
    for name, value in cur.fetchall():
        tail = name.rsplit('_', 1)[-1]
        if not tail.isdigit():
            continue
        if name.startswith('WB_LSAPT_'):
            at[int(tail)] = value
        else:
            shell_of[int(tail)] = value
    out = []
    for c, sid in shell_of.items():
        p = profiles.get(c)
        if sid == ls_id and p:
            out.append({'charid': c, 'name': p['name'], 'main_abbr': p['main_abbr'], 'main_level': p['main_level'],
                        'online': p['online'], 'applied': at.get(c, 0)})
    out.sort(key=lambda r: r['applied'])
    return out


BANK_LEDGER_SHOWN = 30


def bank_of(cur, ls_id):
    """Its bank (worldbots_lsbank.lua): gil, items, and the ledger (newest first)."""
    cur.execute("SELECT name, value FROM server_variables WHERE name = ? OR name LIKE ? ESCAPE '!'",
                ('WB_LS_%d_GIL' % ls_id, 'WB!_LSB!_%d!_%%' % ls_id))
    gil, slots = 0, {}
    for name, value in cur.fetchall():
        if name.endswith('_GIL'):
            gil = value
            continue
        key = name[len('WB_LSB_%d_' % ls_id):]
        if key[:1] in ('I', 'Q', 'T') and key[1:].isdigit():
            slots.setdefault(int(key[1:]), {})[key[0]] = value
    ids = [v['I'] for v in slots.values() if v.get('I') and v.get('Q')]
    names = {}
    if ids:
        cur.execute('SELECT itemid, name FROM item_basic WHERE itemid IN (%s)' % ','.join('?' * len(ids)), ids)
        names = {i: n.replace('_', ' ').title() for i, n in cur.fetchall()}
    items = [{'item_id': v['I'], 'name': names.get(v['I'], '#%d' % v['I']), 'qty': v['Q'], 'at': v.get('T', 0)}
             for _, v in sorted(slots.items()) if v.get('I') and v.get('Q')]
    cur.execute("SELECT l.ts, l.event, l.message, c.charname FROM world_bot_log l LEFT JOIN chars c ON c.charid = l.charid "
                "WHERE l.category = 'linkshell' AND l.event LIKE 'bank!_%' ESCAPE '!' AND l.data LIKE ? ORDER BY l.id DESC LIMIT ?",
                ('%%"linkshell":%d,%%' % ls_id, BANK_LEDGER_SHOWN * 3))
    ledger = []
    for ts, event, message, who in cur.fetchall():
        ledger.append({'ts': ts, 'event': event, 'message': message, 'who': who})
        if len(ledger) >= BANK_LEDGER_SHOWN:
            break
    return {'gil': gil, 'items': items, 'ledger': ledger}


def _summary(shell, profiles, totals, cur=None, scores=None):
    members = [m for m in shell['members'] if m in profiles]
    scores = scores or {}
    leader = profiles.get(shell['leader'])
    return {
        'id':           shell['id'],
        'name':         shell['name'],
        'kind':         shell.get('kind', 'social'),
        'color':        linkshell_color(cur, shell['id']) if cur is not None else None,
        'founded':      shell['founded'],
        'leader':       {'charid': leader['charid'], 'name': leader['name']} if leader else None,
        'members':      len(members),
        'online':       sum(1 for m in members if profiles[m]['online']),
        # Combined: the members' current levels, and every level across all their jobs.
        'combined_level': sum(profiles[m]['main_level'] for m in members),
        'combined_total': sum(totals.get(m, (0, 0))[0] for m in members),
        # Its members' achievement scores together (bots.achievement_scores).
        'achievement_score': sum(scores.get(m, 0) for m in members),
    }


def _load_all(cur):
    shells = _registry(cur)
    profiles = {p['charid']: p for p in bots_module._bot_profiles(cur)}
    _, totals = bots_module._best_jobs(cur)
    return shells, profiles, totals


def _with_cursor(fn):
    conn = get_connection()
    cur = conn.cursor()
    try:
        return fn(cur)
    finally:
        cur.close()
        conn.close()


RIVAL_AT = 40  # bad blood at which two linkshells are declared rivals (worldbots_linkshell.lua)


def rivalries(cur, shells):
    """Bad blood between linkshells: [{'a', 'b', 'value', 'declared'}], worst first
    (server vars WB_LSR_<lo>_<hi>, WB_LSRD_<lo>_<hi> - worldbots_linkshell.lua)."""
    cur.execute(r"SELECT name, value FROM server_variables WHERE name REGEXP '^WB_LSRD?_[0-9]+_[0-9]+$'")
    values, declared = {}, set()
    for name, value in cur.fetchall():
        parts = name.split('_')
        key = (int(parts[2]), int(parts[3]))
        if parts[1] == 'LSRD':
            if value == 1:
                declared.add(key)
        else:
            values[key] = value
    out = []
    for (a, b), value in values.items():
        if a in shells and b in shells and (value > 0 or (a, b) in declared):
            out.append({'a': a, 'b': b, 'value': int(value), 'declared': (a, b) in declared})
    out.sort(key=lambda r: (not r['declared'], -r['value']))
    return out


@linkshells.route('/api/linkshells')
def api_linkshells():
    def load(cur):
        shells, profiles, totals = _load_all(cur)
        scores = bots_module.achievement_scores(cur)['scores']
        rows = [_summary(s, profiles, totals, cur, scores) for s in shells.values()]
        rows = [r for r in rows if r['members'] >= 2]
        rows.sort(key=lambda r: (r['kind'] != 'endgame', -r['achievement_score'], -r['members'], r['name']))
        return {'linkshells': rows}

    return jsonify(_with_cursor(load))


@linkshells.route('/api/linkshells/<int:ls_id>')
def api_linkshell(ls_id):
    def load(cur):
        shells, profiles, totals = _load_all(cur)
        shell = shells.get(ls_id)
        if shell is None:
            return None

        scores = bots_module.achievement_scores(cur)['scores']
        out = _summary(shell, profiles, totals, cur, scores)
        members = []
        for charid, joined in shell['members'].items():
            p = profiles.get(charid)
            if p is None:
                continue
            members.append({
                'charid':     charid,
                'name':       p['name'],
                'main_abbr':  p['main_abbr'],
                'main_level': p['main_level'],
                'race':       p['race'],
                'face':       p['face'],
                'online':     p['online'],
                'zone':       p['zone'],
                'joined':     joined,
                'leader':     charid == shell['leader'],
                'officer':    charid in shell['officers'],
                'recruit':    charid in shell.get('recruits', ()),
                'total_level': totals.get(charid, (0, 0))[0],
                'achievement_score': scores.get(charid, 0),
            })
        members.sort(key=lambda m: (not m['leader'], not m['officer'], not m['online'], -m['main_level'], m['name']))
        endgame_shell = shell['kind'] == 'endgame'
        out['endgame'] = _endgame(cur, ls_id, members, shells) if endgame_shell else None
        out['member_list'] = members
        out['loot'] = loot_council(cur, {m['charid']: m for m in members}) if endgame_shell else None
        out['prospects'] = _eg_prospects(cur, shell, shells, profiles) if endgame_shell else _prospects(cur, shell, shells, profiles)
        out['applicants'] = _applicants(cur, ls_id, profiles) if endgame_shell else []
        out['bank'] = bank_of(cur, ls_id)
        out['rivals'] = [{'id': o, 'name': shells[o]['name'], 'color': linkshell_color(cur, o),
                          'value': r['value'], 'declared': r['declared']}
                         for r in rivalries(cur, shells) if ls_id in (r['a'], r['b'])
                         for o in [r['b'] if r['a'] == ls_id else r['a']] if r['declared'] or r['value'] >= 10][:6]

        ids = [m['charid'] for m in members]
        out['activity'] = []
        if ids:
            marks = ', '.join('?' for _ in ids)
            cats = ', '.join('?' for _ in ACTIVITY_CATEGORIES)
            evs = ', '.join('?' for _ in ACTIVITY_EVENTS)
            cur.execute(
                'SELECT l.id, l.charid, l.ts, l.zone_id, l.category, l.event, l.message, l.data, c.charname'
                ' FROM world_bot_log l LEFT JOIN chars c ON c.charid = l.charid'
                ' WHERE l.charid IN (' + marks + ') AND (l.category IN (' + cats + ') OR l.event IN (' + evs + ')) AND l.ts >= ?'
                ' ORDER BY l.id DESC LIMIT ?',
                tuple(ids) + ACTIVITY_CATEGORIES + ACTIVITY_EVENTS + (shell['founded'] or 0, ACTIVITY_SHOWN))
            out['activity'] = [bots_module._event_row(r) for r in cur.fetchall()]
        return out

    data = _with_cursor(load)
    if data is None:
        return jsonify(error='No such linkshell'), 404
    return jsonify(data)


EVENTS_SHOWN = 30


def _event_history(cur, ls_id, members):
    """Its endgame events, newest first: what, when, how many, how it ended,
    and what the loot council handed out in it."""
    import json
    # (any key order: an ended line has "ls" last - '"ls":30}' - and the
    # old '"ls":30,' match missed every one; the JSON check below is exact)
    cur.execute("SELECT l.ts, l.event, l.data FROM world_bot_log l WHERE l.event IN ('ls_event_started', 'ls_event_ended') "
                "AND l.data LIKE ? ORDER BY l.id DESC LIMIT 600", ('%%"ls":%d%%' % ls_id,))
    rows = []
    for ts, event, data in cur.fetchall():
        try:
            d = json.loads(data)
        except (TypeError, ValueError):
            continue
        if d.get('ls') == ls_id:
            rows.append((ts, event, d))
    rows.reverse()  # oldest first, to pair each start with its end

    events, open_ = [], {}
    for ts, event, d in rows:
        key = d.get('key') or '?'
        if event == 'ls_event_started':
            open_[key] = {'key': key, 'kind': EVENT_NAMES.get(d.get('kind'), 'Event'), 'started': ts,
                          'members': d.get('members'), 'ended': None, 'outcome': None}
        else:
            ev = open_.pop(key, None) or {'key': key, 'kind': EVENT_NAMES.get(d.get('kind'), 'Event'),
                                          'started': None, 'members': None}
            ev['ended'], ev['outcome'] = ts, d.get('outcome')
            events.append(ev)
    events += list(open_.values())  # (under way)
    events.sort(key=lambda e: e['ended'] or e['started'] or 0, reverse=True)
    events = events[:EVENTS_SHOWN]

    names = {k: v[0] for k, v in ENDGAME_DROPS.items()}
    ids = list(members.keys())
    loot = []
    if ids and events:
        marks = ','.join('?' * len(ids))
        oldest = min((e['started'] or e['ended'] or 0) for e in events)
        cur.execute("SELECT l.ts, l.charid, l.data, l.event FROM world_bot_log l WHERE l.event IN ('ls_loot_awarded', 'ls_loot_unclaimed') "
                    "AND l.charid IN (%s) AND l.ts >= ? ORDER BY l.ts" % marks, ids + [oldest])
        for ts, cid, data, event in cur.fetchall():
            try:
                d = json.loads(data)
            except (TypeError, ValueError):
                d = {}
            loot.append((ts, {'charid': cid, 'name': members.get(cid, {}).get('name', '?'), 'item': d.get('item'),
                              'item_id': d.get('item_id'), 'unclaimed': event == 'ls_loot_unclaimed'}))
    for e in events:
        e['name'] = names.get(e['key'], e['key'].replace('_', ' ').title())
        # (the boss it actually fought - its HQ form, King Behemoth, is the
        # same plan: "took King Behemoth")
        if (e['outcome'] or '').startswith('took '):
            e['name'] = e['outcome'][5:]
        # (only one that set out: called off before it started, nothing fell)
        if e['started']:
            hi = (e['ended'] or int(time.time())) + 120
            e['loot'] = [x for t, x in loot if e['started'] <= t <= hi]
        else:
            e['loot'] = []
        e['won'] = bool(e['loot'])  # (the council only hands out a boss it beat)
        if e['key'] == 'dynamis' and e['started']:
            _dynamis_drops(cur, e, members)
    return events


# The Dynamis zones (worldbots_endgame.lua endgame.DYNAMIS): zone id -> name.
DYNAMIS_ZONES = {
    185: "Dynamis - San d'Oria", 186: 'Dynamis - Bastok', 187: 'Dynamis - Windurst', 188: 'Dynamis - Jeuno',
    134: 'Dynamis - Beaucedine', 135: 'Dynamis - Xarcabard', 39: 'Dynamis - Valkurm', 40: 'Dynamis - Buburimu',
    41: 'Dynamis - Qufim', 42: 'Dynamis - Tavnazia',
}
# Not worth listing among a run's drops (they fall from everything).
DYNAMIS_DROPS_SKIP = ('Crystal', 'Cluster')


def _dynamis_drops(cur, e, members):
    """A Dynamis run's drops: there's no loot council in Dynamis - what falls
    goes to whoever the treasure pool gives it - so what its members obtained
    inside, during the run. Names the run by its zone ("Dynamis - Jeuno")."""
    import json
    ids = list(members.keys())
    if not ids:
        return
    hi    = (e['ended'] or int(time.time())) + 60
    marks = ','.join('?' * len(ids))
    zones = ','.join(str(z) for z in DYNAMIS_ZONES)
    cur.execute("SELECT l.ts, l.charid, l.zone_id, l.data FROM world_bot_log l WHERE l.event = 'obtained' "
                "AND l.charid IN (%s) AND l.zone_id IN (%s) AND l.ts BETWEEN ? AND ? ORDER BY l.ts" % (marks, zones),
                ids + [e['started'], hi])
    zone_seen = {}
    for ts, cid, zone_id, data in cur.fetchall():
        zone_seen[zone_id] = zone_seen.get(zone_id, 0) + 1
        try:
            d = json.loads(data)
        except (TypeError, ValueError):
            d = {}
        item = d.get('item') or ''
        if not item or any(item.endswith(s) for s in DYNAMIS_DROPS_SKIP):
            continue
        e['loot'].append({'charid': cid, 'name': members.get(cid, {}).get('name', '?'), 'item': item,
                          'item_id': d.get('item_id'), 'unclaimed': False})
    if zone_seen:
        e['name'] = DYNAMIS_ZONES[max(zone_seen, key=zone_seen.get)]
    else:
        # (no drops: where they went in, from their arrivals)
        cur.execute("SELECT l.zone_id, COUNT(*) FROM world_bot_log l WHERE l.event = 'arrived' AND l.charid IN (%s) "
                    "AND l.zone_id IN (%s) AND l.ts BETWEEN ? AND ? GROUP BY l.zone_id ORDER BY 2 DESC LIMIT 1" % (marks, zones),
                    ids + [e['started'] - 300, hi])
        row = cur.fetchone()
        if row:
            e['name'] = DYNAMIS_ZONES.get(row[0], e['name'])


def _gear_wanted(cur, members):
    """Each member: the endgame drops meant for its job (a GM's order, or open)
    that it doesn't have yet - what it's chasing."""
    import loot_priority
    cat = loot_priority._catalogue(cur)
    ids = list(members.keys())
    held = {}
    if ids:
        marks = ','.join('?' * len(ids))
        items = {d['item_id'] for b in cat for d in b['drops']}
        abj = loot_priority.abjurations()
        armour = {a for i in items if i in abj for a in abj[i] if a}
        want = list(items | armour)
        if want:
            cur.execute('SELECT charid, itemId FROM char_inventory WHERE charid IN (%s) AND itemId IN (%s)'
                        % (marks, ','.join('?' * len(want))), ids + want)
            for cid, item in cur.fetchall():
                held.setdefault(cid, set()).add(int(item))
    out = []
    for cid, m in members.items():
        job = m.get('main_abbr')
        mine = held.get(cid, set())
        wants = []
        for b in cat:
            for d in b['drops']:
                if job in d['never'] or (d['jobs'] and job not in d['jobs']) or d['item_id'] in mine:
                    continue
                if d['kind'] == 'abjuration':
                    pair = loot_priority.abjurations().get(d['item_id'], ())
                    if any(a in mine for a in pair if a):
                        continue
                if d['order'] and job not in d['order']:
                    continue  # (meant for other jobs)
                place = d['order'].index(job) + 1 if d['order'] else None
                wants.append({'item_id': d['item_id'], 'name': d['name'], 'boss': b['name'], 'place': place,
                              'makes': d['makes']})
        wants.sort(key=lambda w: (w['place'] is None, w['place'] or 0, w['boss']))
        out.append({'charid': cid, 'name': m['name'], 'job': job, 'wants': wants})
    out.sort(key=lambda r: (-len(r['wants']), r['name']))
    return out


@linkshells.route('/api/linkshells/<int:ls_id>/events')
def api_linkshell_events(ls_id):
    """Its own Events page: endgame summary, events, the loot council and
    what each member is chasing."""
    def load(cur):
        shells, profiles, totals = _load_all(cur)
        shell = shells.get(ls_id)
        if shell is None:
            return None
        members = []
        for charid, joined in shell['members'].items():
            p = profiles.get(charid)
            if p is None:
                continue
            members.append({'charid': charid, 'name': p['name'], 'main_abbr': p['main_abbr'],
                            'main_level': p['main_level'], 'race': p['race'], 'face': p['face'],
                            'online': p['online'], 'zone': p['zone'], 'joined': joined,
                            'leader': charid == shell['leader'], 'officer': charid in shell['officers']})
        by_id = {m['charid']: m for m in members}
        return {
            'id': ls_id,
            'name': shell['name'],
            'color': linkshell_color(cur, ls_id),
            'endgame': _endgame(cur, ls_id, members, shells),
            'events': _event_history(cur, ls_id, by_id),
            'loot': loot_council(cur, by_id),
            'wanted': _gear_wanted(cur, by_id),
        }

    data = _with_cursor(load)
    if data is None:
        return jsonify(error='No such linkshell'), 404
    return jsonify(data)


# ── Endgame (scripts/globals/worldbots_endgame.lua) ─────────────────────────
# The HNM roster, standing, the bank, the next event and allies - server
# variables the map server keeps (see that file's header for the names).

ENDGAME_LEVEL = 66
EVENT_NAMES = {1: 'Endgame NM', 2: 'Dynamis', 3: 'KSNM', 4: 'HNM', 5: 'KSNM (18)'}
# The NM board: worldbots_endgame.lua endgame.NMS, in its order - name, zone,
# HQ form, what it takes (shown as its requirement).
ENDGAME_NMS = [
    ('King Arthro', 'Jugner Forest', None, 'Lv 60+, 3-6'),
    ('Roc', 'Sauromugue Champaign', None, 'Lv 70+, gear 55+, 6'),
    ('Serket', 'Garlaige Citadel', None, 'Lv 70+, gear 55+, 6'),
    ('Guivre', 'Kuftal Tunnel', None, 'Lv 75, gear 62+, 6'),
    ('Charybdis', 'Sea Serpent Grotto', None, 'Lv 70+, 3-6'),
    ('Simurgh', 'Rolanberry Fields', None, 'Lv 70+, gear 55+, 6'),
    ('Adamantoise', 'Valley of Sorrows', 'Aspidochelone', 'Lv 75, gear 62+, an alliance of 12-18 (outsiders make up the numbers)'),
    ('Behemoth', "Behemoth's Dominion", 'King Behemoth', 'Lv 75, gear 62+, an alliance of 12-18 (outsiders make up the numbers)'),
    ('Fafnir', "Dragon's Aery", 'Nidhogg', 'Lv 75, gear 62+, an alliance of 12-18 (outsiders make up the numbers)'),
    ('King Vinegarroon', 'Western Altepa Desert', None, 'Lv 75, gear 62+, 6, earth weather'),
    # The Sky: the Gods, Kirin, then the gem and stone NMs that drop their pop items.
    ('Byakko', "Ru'Aun Gardens", None, 'Lv 75, gear 62+, 6, Gem of the West + Autumnstone'),
    ('Genbu', "Ru'Aun Gardens", None, 'Lv 75, gear 62+, 6, Gem of the North + Winterstone'),
    ('Seiryu', "Ru'Aun Gardens", None, 'Lv 75, gear 62+, 6, Gem of the East + Springstone'),
    ('Suzaku', "Ru'Aun Gardens", None, 'Lv 75, gear 62+, 6, Gem of the South + Summerstone'),
    ('Kirin', "The Shrine of Ru'Avitau", None, 'Lv 75, gear 62+, an alliance of 18 (outsiders make up the numbers), the four seals'),
    ('Despot', "Ru'Aun Gardens", None, 'Lv 75, gear 55+, 6 - drops Gem of the West'),
    ('Ullikummi', "The Shrine of Ru'Avitau", None, 'Lv 75, gear 55+, 6, Chunk of Diorite - drops Autumnstone'),
    ('Zipacna', "Ve'Lugannon Palace", None, 'Lv 75, gear 55+, 6 - drops Gem of the North'),
    ('The Ollas', "The Shrine of Ru'Avitau", None, "Lv 75, gear 55+, 4-6, Ro'Maeve Spring Water - drops Winterstone"),
    ('Steam Cleaner', "Ve'Lugannon Palace", None, 'Lv 75, gear 55+, 6, from the Detectors - drops Gem of the East'),
    ('Mother Globe', "The Shrine of Ru'Avitau", None, 'Lv 75, gear 55+, 6 - drops Springstone'),
    ('Brigandish Blade', "Ve'Lugannon Palace", None, 'Lv 75, gear 55+, 6, Curtana - drops Gem of the South'),
    ('Faust', "The Shrine of Ru'Avitau", None, 'Lv 75, gear 55+, 6 - drops Summerstone'),
]
NM_STATES = {1: 'up', 2: 'hq_up', 3: 'due', 4: 'pops_now', 5: 'unknown', 6: 'weather', 7: 'pop_items'}
FEAS_PER_VAR = 7  # (worldbots_endgame.lua publishFeasibility: 4 bits a code, 7 to a variable - EGF, EGF2...)

# Each endgame boss's drops the loot council hands out (worldbots_endgame.lua
# endgame.NMS drops - keep in step): key -> (name, [item names]).
ENDGAME_DROPS = {
    'king_arthro':      ('King Arthro', ['Velocious Belt', 'Magic Cuisses']),
    'roc':              ('Roc', ['Dryad Staff', 'Crimson Blade']),
    'serket':           ('Serket', ['Serket Ring', 'Triple Dagger', 'Serket Shield']),
    'charybdis':        ('Charybdis', ['Joyeuse']),
    'simurgh':          ('Simurgh', ['Arcana Breaker', 'Trotter Boots']),
    'adamantoise':      ('Adamantoise', ['Sipar', 'Heavy Cuirass']),
    'behemoth':         ('Behemoth', ['Defending Ring', 'Pixie Earring']),
    'fafnir':           ('Fafnir', ['Ridill', 'Balmung', 'Hrotti', 'Aegishjalmr', 'Andvaranauts']),
    'king_vinegarroon': ('King Vinegarroon', ["Ace's Helm"]),
    'byakko':           ('Byakko', ["Byakko's Haidate", "Byakko's Axe"]),
    'genbu':            ('Genbu', ["Genbu's Shield", "Genbu's Kabuto"]),
    'seiryu':           ('Seiryu', ["Seiryu's Sword", "Seiryu's Kote"]),
    'suzaku':           ('Suzaku', ["Suzaku's Sune-Ate", "Suzaku's Scythe"]),
    'kirin':            ('Kirin', ["Kirin's Pole", "Kirin's Osode"]),
    'despot':           ('Despot', ['Scarecrow Scythe']),
    'ullikummi':        ('Ullikummi', ['Ulfhedinn Axe']),
    'zipacna':          ('Zipacna', ['Ushikirimaru']),
    'olla':             ('the Ollas', ['Skofnung']),
    'steam_cleaner':    ('Steam Cleaner', ['Indra Katars']),
    'mother_globe':     ('Mother Globe', ['Shiranui']),
    'faust':            ('Faust', ['Tonbo-Giri']),
}
# The Sky's hierarchy (worldbots_endgame.lua endgame.NMS pops / gives): what
# each God takes to pop, and where that comes from - the planner's route text.
SKY_NEEDS = {
    'byakko': 'Gem of the West (Despot) + Autumnstone (Ullikummi, popped with Diorite from Aura Statues)',
    'genbu':  "Gem of the North (Zipacna) + Winterstone (the Ollas, popped with Ro'Maeve Spring Water from Aura Pots)",
    'seiryu': 'Gem of the East (Steam Cleaner, from the Detectors) + Springstone (Mother Globe)',
    'suzaku': "Gem of the South (Brigandish Blade, popped with a Curtana from Ve'Lugannon Palace) + Summerstone (Faust)",
    'kirin':  'the four seals, one from each God (an alliance of 18)',
}
_drop_ids = {}


def _item_key(name):
    import re
    return re.sub(r'[^a-z0-9]+', '_', name.lower().replace("'", '')).strip('_')


def drop_items(cur, key):
    """[(item_id, name)] for a boss's drops."""
    if key not in _drop_ids:
        out = []
        for name in ENDGAME_DROPS.get(key, (None, []))[1]:
            cur.execute('SELECT itemid FROM item_basic WHERE name = ? LIMIT 1', (_item_key(name),))
            row = cur.fetchone()
            if row:
                out.append((int(row[0]), name))
        _drop_ids[key] = out
    return _drop_ids[key]


def drop_item_ids(key):
    conn = get_connection()
    try:
        return {i for i, _ in drop_items(conn.cursor(), key)}
    finally:
        conn.close()


def loot_council(cur, members):
    """The linkshell's Events tab: its members' HNM shares and sponsor picks,
    the council's latest priority order for each boss drop, and who got what."""
    import json
    ids = list(members.keys())
    if not ids:
        return {'bosses': [], 'history': [], 'shares': []}
    marks = ','.join('?' * len(ids))
    cur.execute("SELECT charid, varname, value FROM char_vars WHERE charid IN (%s) AND "
                r"(varname = '[WB]HnmLoot' OR varname LIKE 'WB\_S\_HNMWISH\_%%')" % marks, ids)
    had, wishes = {}, {}
    for cid, var, value in cur.fetchall():
        if var == '[WB]HnmLoot':
            had[cid] = int(value)
        elif int(value) > 0:
            wishes.setdefault(cid, {})[var[len('WB_S_HNMWISH_'):]] = int(value)

    # The council's latest order per drop (ls_loot_priority, newest first).
    cur.execute("SELECT data, ts FROM world_bot_log WHERE event = 'ls_loot_priority' AND charid IN (%s) "
                "ORDER BY id DESC LIMIT 200" % marks, ids)
    orders = {}
    for data, ts in cur.fetchall():
        try:
            d = json.loads(data)
        except (TypeError, ValueError):
            continue
        k = (d.get('boss'), d.get('item'))
        if k[0] and k not in orders and d.get('order'):
            ranked = []
            for part in d['order'].split(','):
                bits = part.split(':')
                if len(bits) in (5, 6, 7) and bits[0].isdigit():
                    cid = int(bits[0])
                    ranked.append({'charid': cid, 'name': members.get(cid, {}).get('name', '?'), 'job': bits[1],
                                   'had': int(bits[2]), 'wish': bits[3] == '1', 'value': float(bits[4]),
                                   'fit': float(bits[5]) if len(bits) >= 6 else None,
                                   'gm': int(bits[6]) if len(bits) == 7 and bits[6] != '0' else None})
            orders[k] = {'ts': ts, 'ranked': ranked}

    bosses = []
    for key, (name, _) in ENDGAME_DROPS.items():
        drops = []
        for item_id, item_name in drop_items(cur, key):
            o = orders.get((key, item_id))
            drops.append({'item_id': item_id, 'name': item_name, 'ranked': o['ranked'] if o else [],
                          'ts': o['ts'] if o else None,
                          'wishers': [members[c]['name'] for c, w in wishes.items() if w.get(key) == item_id and c in members]})
        bosses.append({'key': key, 'name': name, 'drops': drops})

    cur.execute("SELECT l.ts, l.charid, l.data, l.event FROM world_bot_log l WHERE l.event IN ('ls_loot_awarded', 'ls_loot_unclaimed') "
                "AND l.charid IN (%s) ORDER BY l.id DESC LIMIT 40" % marks, ids)
    history = []
    for ts, cid, data, event in cur.fetchall():
        try:
            d = json.loads(data)
        except (TypeError, ValueError):
            d = {}
        history.append({'ts': ts, 'charid': cid, 'name': members.get(cid, {}).get('name', '?'),
                        'item': d.get('item'), 'item_id': d.get('item_id'), 'mob': d.get('mob'),
                        'unclaimed': event == 'ls_loot_unclaimed'})

    shares = sorted(({'charid': c, 'name': m['name'], 'job': m.get('main_abbr'), 'had': had.get(c, 0)}
                     for c, m in members.items()), key=lambda r: (-r['had'], r['name']))
    return {'bosses': bosses, 'history': history, 'shares': shares}
FEAS_WHY = {0: None, 1: 'already taken or done lately', 2: 'needs an alliance of 18', 3: 'levels too low',
            4: 'gear too weak', 5: 'not enough members or healing', 6: 'not up in time', 7: 'out of reach',
            8: 'not enough gil for the hourglass', 9: 'needs its pop items'}
PLAN_NAMES = {0: "Leader's pick", 1: 'NM hunt', 2: 'HNM', 3: 'KSNM', 4: 'Dynamis'}  # endgame.PLAN_NAMES
BANK_ACCOUNTS = (('gil', 'GIL'), ('bills', 'BILLS'), ('coins', 'COINS'), ('shells', 'SHELLS'))


def _unpack_mains(packed):
    out = []
    while packed > 0:
        if packed % 32:
            out.append(bots_module._abbr(packed % 32))
        packed //= 32
    return out


def _endgame(cur, ls_id, members, shells):
    """Adds each member's endgame fields (hnm, mains, best main level, standing,
    called) and returns the linkshell's (bank, event, allies, counts)."""
    now = int(time.time())
    names = ['WB_LS_%d_%s' % (ls_id, k) for _, k in BANK_ACCOUNTS] + \
            ['WB_LS_%d_%s' % (ls_id, k) for k in ('EVT', 'EVT_AT', 'EVT_TGT', 'EVT_ALLY',
                                                  'SESS1_AT', 'SESS1_PLAN', 'SESS2_AT', 'SESS2_PLAN', 'SESS_AT',
                                                  'SESS1_TGT', 'EGKS', 'EGDYN')] + \
            ['WB_LS_%d_%s' % (ls_id, 'EGF' if c == 1 else 'EGF%d' % c) for c in range(1, (len(ENDGAME_NMS) + FEAS_PER_VAR - 1) // FEAS_PER_VAR + 1)] +             ['WB_EGNM_%d_%s' % (i, k) for i in range(1, len(ENDGAME_NMS) + 1) for k in ('ST', 'DUE')]
    for m in members:
        names += ['%s%d' % (k, m['charid']) for k in ('WB_LSH_', 'WB_LSA_', 'WB_LSC_', 'WB_MAINS_', 'WB_MLV_')]
    cur.execute("SELECT name, value FROM server_variables WHERE name LIKE 'WB_LSALLY_%'")
    allies = []
    for name, value in cur.fetchall():
        if value != 1:
            continue
        try:
            a, b = (int(x) for x in name[len('WB_LSALLY_'):].split('_'))
        except ValueError:
            continue
        other = b if a == ls_id else a if b == ls_id else None
        if other and other in shells:
            allies.append({'id': other, 'name': shells[other]['name'], 'color': linkshell_color(cur, other)})
    v = {}
    for i in range(0, len(names), 400):
        chunk = names[i:i + 400]
        cur.execute('SELECT name, value FROM server_variables WHERE name IN (%s)' % ','.join('?' * len(chunk)), tuple(chunk))
        v.update(dict(cur.fetchall()))

    for m in members:
        c = m['charid']
        m['hnm'] = v.get('WB_LSH_%d' % c, 0) == 1
        m['mains'] = _unpack_mains(v.get('WB_MAINS_%d' % c, 0))
        m['mains_level'] = v.get('WB_MLV_%d' % c, 0)
        m['called'] = v.get('WB_LSC_%d' % c, 0) > 0
        m['standing'] = round(max(0, now - (m['joined'] or now)) / 86400 + 2 * v.get('WB_LSA_%d' % c, 0), 1)

    kind = v.get('WB_LS_%d_EVT' % ls_id, 0)
    event = None
    if kind:
        ally = v.get('WB_LS_%d_EVT_ALLY' % ls_id, 0)
        event = {'type': EVENT_NAMES.get(kind, 'Event'), 'at': v.get('WB_LS_%d_EVT_AT' % ls_id, 0),
                 'target': v.get('WB_LS_%d_EVT_TGT' % ls_id, 0),
                 'ally': shells[ally]['name'] if ally in shells else None,
                 'called': sum(1 for m in members if m['called'])}
    # Its posted endgame nights (worldbots_endgame.lua endgame.sessions).
    nights = []
    one_off = v.get('WB_LS_%d_SESS_AT' % ls_id, 0)
    for i in (1, 2):
        at = v.get('WB_LS_%d_SESS%d_AT' % (ls_id, i), 0)
        if at:
            nights.append({'at': at, 'plan': PLAN_NAMES.get(v.get('WB_LS_%d_SESS%d_PLAN' % (ls_id, i), 0), 'Endgame'),
                           'one_off': at == one_off})
    # The NM board: each endgame NM's state, and whether this linkshell could take it.
    nms = []
    for i, (name, zone, hq, needs) in enumerate(ENDGAME_NMS, start=1):
        chunk, pos = (i - 1) // FEAS_PER_VAR + 1, (i - 1) % FEAS_PER_VAR
        feas = v.get('WB_LS_%d_%s' % (ls_id, 'EGF' if chunk == 1 else 'EGF%d' % chunk))  # (stored + 1)
        code = ((feas - 1) // (16 ** pos)) % 16 if feas else None
        nms.append({'name': name, 'zone': zone, 'hq': hq, 'needs': needs,
                    'state': NM_STATES.get(v.get('WB_EGNM_%d_ST' % i, 0), 'unknown'),
                    'due': v.get('WB_EGNM_%d_DUE' % i) or None,
                    'feasible': code == 0 if code is not None else None,
                    'why': FEAS_WHY.get(code) if code else None})
    # Dynamis and the KSNMs: whether it could run one now (and if not, why).
    for key, name, needs in (('EGDYN', 'Dynamis', '3+, a healer, the hourglass'), ('EGKS', 'KSNM', '4-6, a tank and a healer')):
        code = v.get('WB_LS_%d_%s' % (ls_id, key))
        code = code - 1 if code else None
        nms.append({'name': name, 'zone': None, 'hq': None, 'needs': needs, 'state': 'event', 'due': None,
                    'feasible': code == 0 if code is not None else None, 'why': FEAS_WHY.get(code) if code else None})
    tgt = v.get('WB_LS_%d_SESS1_TGT' % ls_id, 0)
    if nights and 0 < tgt <= len(ENDGAME_NMS):
        nights[0]['target'] = ENDGAME_NMS[tgt - 1][0]
    return {
        'bank': {name: v.get('WB_LS_%d_%s' % (ls_id, key), 0) for name, key in BANK_ACCOUNTS},
        'event': event,
        'nights': nights,
        'nms': nms,
        'allies': allies,
        'hnm': sum(1 for m in members if m['hnm']),
        'ready': sum(1 for m in members if max(m['mains_level'], m['main_level']) >= ENDGAME_LEVEL),
    }


# ── Linkshell appeal in game ─────────────────────────────────────────────────
# Each linkshell's achievement score goes to the game as WB_LS_<id>_SCORE
# (and the best of them as WB_LS_SCOREMAX): bots choosing a linkshell lean
# towards the stronger ones (worldbots_linkshell.lua considerJoining).

def publish_scores(cur):
    scores = bots_module.achievement_scores(cur)['scores']
    shells = _registry(cur)
    best = 0
    for ls_id, shell in shells.items():
        total = sum(scores.get(m, 0) for m in shell['members'])
        best = max(best, total)
        cur.execute('INSERT INTO server_variables (name, value) VALUES (?, ?) ON DUPLICATE KEY UPDATE value = VALUES(value)',
                    ('WB_LS_%d_SCORE' % ls_id, int(total)))
    cur.execute('INSERT INTO server_variables (name, value) VALUES (?, ?) ON DUPLICATE KEY UPDATE value = VALUES(value)',
                ('WB_LS_SCOREMAX', int(best)))

    # Each bot's own points (WB_AP_<charid>, best as WB_AP_MAX): linkshells court
    # high scorers and poach them from weaker shells (worldbots_linkshell.lua talent).
    rows = [('WB_AP_%d' % cid, int(pts)) for cid, pts in scores.items() if pts]
    if rows:
        cur.executemany('INSERT INTO server_variables (name, value) VALUES (?, ?) ON DUPLICATE KEY UPDATE value = VALUES(value)', rows)
        cur.execute('INSERT INTO server_variables (name, value) VALUES (?, ?) ON DUPLICATE KEY UPDATE value = VALUES(value)',
                    ('WB_AP_MAX', int(max(p for _, p in rows))))


def start_publisher(get_conn, every_sec=300):
    import threading
    import time

    def loop():
        while True:
            try:
                conn = get_conn()
                try:
                    publish_scores(conn.cursor())
                finally:
                    conn.close()
            except Exception as e:  # keep going; try next time
                print('[linkshells] publishing scores failed:', e)
            time.sleep(every_sec)

    t = threading.Thread(target=loop, name='linkshell-scores', daemon=True)
    t.start()
    return t


MOVEMENT_DAYS_MAX = 30
MOVEMENT_SHOWN = 60


@linkshells.route('/api/linkshells/movement')
def api_linkshell_movement():
    """Who joined, left and moved between linkshells lately (the linkshell
    log events): ?days=N (default 7). Founding members aren't joiners, and a
    bot lured from one shell to another is a mover, not a leaver."""
    import json

    from flask import request
    try:
        days = max(1, min(MOVEMENT_DAYS_MAX, int(request.args.get('days', 7))))
    except ValueError:
        days = 7
    since = int(time.time()) - days * 86400

    def load(cur):
        cur.execute("SELECT l.ts, l.charid, c.charname, l.event, l.data FROM world_bot_log l "
                    "JOIN chars c ON c.charid = l.charid "
                    "WHERE l.category = 'linkshell' AND l.event IN ('founded', 'joined', 'left', 'poached') AND l.ts >= ? "
                    "ORDER BY l.ts DESC, l.id DESC", (since - 60,))
        rows = []
        for ts, charid, name, event, data in cur.fetchall():
            try:
                d = json.loads(data) if data else {}
            except ValueError:
                d = {}
            rows.append((ts, charid, name, event, d))

        founded = {}  # linkshell -> founding time (its founders' joins aren't news)
        for ts, _, _, event, d in rows:
            if event == 'founded' and d.get('linkshell'):
                founded[d['linkshell']] = ts

        def shell(ls_id, fallback=None):
            if not ls_id:
                return {'id': None, 'name': fallback or '?'}
            return {'id': ls_id, 'name': linkshell_name(ls_id), 'color': linkshell_color(cur, ls_id)}

        names = {}

        def who(charid):
            if charid and charid not in names:
                cur.execute('SELECT charname FROM chars WHERE charid = ?', (charid,))
                r = cur.fetchone()
                names[charid] = r[0] if r else None
            return names.get(charid)

        joiners, leavers, movers = [], [], []
        for ts, charid, name, event, d in rows:
            if ts < since:
                continue
            bot = {'charid': charid, 'name': name}
            ls_id = d.get('linkshell')
            if event == 'joined':
                if ls_id in founded and abs(ts - founded[ls_id]) <= 5:
                    continue
                inviter = d.get('invited_by')
                joiners.append({'ts': ts, 'bot': bot, 'to': shell(ls_id, d.get('name')),
                                'invited_by': {'charid': inviter, 'name': who(inviter)} if inviter else None})
            elif event == 'poached':
                inviter = d.get('invited_by')
                movers.append({'ts': ts, 'bot': bot, 'from': shell(d.get('from'), d.get('from_name')),
                               'to': shell(ls_id, d.get('name')),
                               'invited_by': {'charid': inviter, 'name': who(inviter)} if inviter else None})
            elif event == 'left':
                reason = d.get('reason') or ''
                if reason.startswith('lured away'):
                    continue  # (a mover)
                leavers.append({'ts': ts, 'bot': bot, 'from': shell(ls_id, d.get('name')), 'reason': reason,
                                'kicked': reason.startswith('removed by')})

        return {'days': days, 'joiners': joiners[:MOVEMENT_SHOWN], 'leavers': leavers[:MOVEMENT_SHOWN],
                'movers': movers[:MOVEMENT_SHOWN],
                'counts': {'joiners': len(joiners), 'leavers': len(leavers), 'movers': len(movers)}}

    return jsonify(_with_cursor(load))


@linkshells.route('/api/endgame/drops')
def api_endgame_drops():
    """Each endgame boss and the drops its loot council hands out (for a
    sponsor's priority pick)."""
    def load(cur):
        import loot_priority
        return {'bosses': [{'key': b['key'], 'name': b['name'],
                            'drops': [{'item_id': d['item_id'],
                                       'name': d['name'] + (' (becomes %s)' % d['makes'] if d['makes'] else '')}
                                      for d in b['drops']]}
                           for b in loot_priority._catalogue(cur)]}
    return jsonify(_with_cursor(load))
