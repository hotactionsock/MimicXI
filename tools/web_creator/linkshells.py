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
import json
import os
import time

from flask import Blueprint, jsonify

import bots as bots_module
from db import get_connection

LIVE_EVENTS_PATH = os.path.abspath(os.path.join(os.path.dirname(__file__), '..', '..', 'cache', 'endgame_live.json'))

linkshells = Blueprint('linkshells', __name__)

# Multi-pattern, season-seeded linkshell name pools (must match worldbots_linkshell.lua verbatim).
EG_NAMES_EU = [
    'Aegis', 'KnightsOfAltana', 'Valhalla', 'Sovereign', 'TheVanguard', 'Avalon', 'OrderOfZilart',
    'Requiem', 'CrownGuard', 'Excalibur', 'Elysium', 'TheTemplars', 'KeepersOfSky', 'Bastion',
    'Pendragon', 'Sanctum', 'LordsOfAery', 'ThePaladins', 'Galahad', 'Rhapsody', 'Monarch',
    'DawnOfRuAun', 'Covenant', 'Highguard', 'Camelot', 'TheArchons', 'Scepter', 'Paragon', 'Imperial',
]
EG_NAMES_NA = [
    'Nemesis', 'MidnightWatch', 'TheRevenants', 'Calamity', 'Apex', 'Dominion', 'IronFrontier',
    'Obsidian', 'Vendetta', 'Purgatory', 'Oblivion', 'BaneOfKings', 'TheForsaken', 'Outriders',
    'Overdrive', 'Blacklisted', 'Havoc', 'SonsOfAery', 'Reckoning', 'TheCorsairs', 'Valkyrie',
    'Nightfall', 'Maelstrom', 'Rapture', 'Bloodmoon', 'Dreadnought', 'Renegades', 'Aftermath', 'Catalyst',
]
EG_NAMES_JP = [
    'Akatsuki', 'SouthernCross', 'Kurogane', 'Tsukuyomi', 'Shinigami', 'RisingTide', 'Raiden',
    'Kagero', 'Ragnarok', 'Amano', 'Shogunate', 'Mikazuki', 'KazeNoKuni', 'TheRonin',
    'Amaterasu', 'Hayabusa', 'Kitsune', 'Oboro', 'Tengu', 'Hoshizora', 'PacificRim',
    'TasmanGuard', 'OutbackCrew', 'CoralReef', 'StarOfEdo', 'Muramasa', 'Banzai', 'Yokai', 'Kenshin',
]
EG_NAMES_BRIDGE = [
    'Solstice', 'Eclipse', 'Tempest', 'Mirage', 'Horizon', 'Dawnbreakers', 'OasisOrder',
    'Sunfire', 'TheNomads', 'Zenith', 'Meridian', 'Equinox', 'DunesOfGold', 'AstralGuard',
    'PhoenixRise', 'Sandstorm', 'Crescent', 'Vespera', 'Aurelia', 'Citadel', 'Sirocco',
    'Alchemist', 'Halcyon', 'Vanguardia', 'Solaris', 'Zephyr', 'Saffron', 'Monolith', 'Aether',
]
SOCIAL_NAMES = [
    'ValkurmSurvivors', 'PullingTrains', 'RaisePlease', 'SneakAndInvis', 'AFKInJeuno',
    'BouncingMandys', 'CrabCampers', 'DunesVeterans', 'LinkPlease', 'NoobsInc',
    'ChocoboRiders', 'WarpPlease', 'SubjobQuest', 'AirshipMissed', 'GilFinders',
    'ReraiseUp', 'CampingLeaping', 'WaitingOnBoat', 'VanaTourists', 'MogGardeners',
    'TrainToZone', 'OutOfMP', 'ProvokeReady', 'SkillchainPro', 'RestForMP',
    'MogHouseCrew', 'TarutaruTeaClub', 'MhauraFerry', 'SelbinaSunset', 'JeunoLounge',
    'AirshipDeck', 'KazhamTikiBar', 'PortsideBrew', 'NorgHideout', 'SanctuaryInn',
    'BastokFoundry', 'SanDOriaPub', 'WindurstBistro', 'WhitegateTea', 'RabaoOasis',
    'TavnaziaRefuge', 'AlZahbiBazaar', 'NashmauDock', 'RuludeTerrace', 'ChocoboStables',
    'SandoriaBakery', 'MetalworksBar', 'PortBastokPier', 'SarutaCamp', 'BibikiBeach',
    'Wanderlust', 'Hearthfire', 'Wayfarers', 'Daybreak', 'Sunseekers',
    'Fireflies', 'Driftwood', 'Starfall', 'Moonbeam', 'Breezeway',
    'Campfire', 'Wildflower', 'Stargazers', 'Pathfinders', 'Storytellers',
    'Hearthstone', 'Evergreen', 'Sunlit', 'Cloudwalk', 'Riverbend',
    'Lanternlight', 'Meadowlark', 'Tidepool', 'Windchime', 'Duskfall',
    'WindsOfSaruta', 'TheMoogles', 'FriendsOfVana', 'SonsOfBastok', 'RangersOfRonfaure',
    'GoblinBazaar', 'TheChocobos', 'TailsOfTaru', 'KeepersOfTheInn', 'KnightsOfDunes',
    'GuildOfCrafters', 'ChildrenOfAltana', 'MatesOfMhaura', 'FishersOfSelbina', 'TheGalkas',
    'ElvaanExiles', 'MithraTroupe', 'HumeTravelers', 'RidersOfTheWind', 'TheMandragoras',
    'CactuarClub', 'TonberryFolks',
]
LS_SPHERES = [0, -5, 9, 1, -8, 11, 3, -6]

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


_meta_cache = {'at': 0.0, 'testers': 0, 'season': 1, 'kinds': {}}


# Player-founded linkshells (shop.py; worldbots_linkshell.lua packName): a
# typed name in WB_LS_<id>_NM1..NM4, 5 letters each, base 53 (A-Z 1..26, a-z 27..52).
NAME_BASE, NAME_PER, NAME_VARS = 53, 5, 4


def pack_name(text):
    out = []
    for i in range(NAME_VARS):
        v, mul = 0, 1
        for ch in text[i * NAME_PER:(i + 1) * NAME_PER]:
            v += ((ord(ch) - 64) if 'A' <= ch <= 'Z' else (ord(ch) - 96 + 26)) * mul
            mul *= NAME_BASE
        out.append(v)
    return out


def unpack_name(values):
    text = []
    for v in values:
        if not v or v <= 0:
            break
        for _ in range(NAME_PER):
            c = v % NAME_BASE
            v //= NAME_BASE
            if c == 0:
                break
            text.append(chr(c + 64) if c <= 26 else chr(c - 26 + 96))
    return ''.join(text) or None


def forget_meta():
    """A name or founder just changed (shop.py): read them again."""
    _meta_cache['at'] = 0


def _shell_meta():
    """Cached WB_TESTERS_LS, WB_SEASON, WB_LS_<id>_KIND map, typed names and
    founding accounts (60s TTL)."""
    if time.time() - _meta_cache['at'] >= 60:
        try:
            conn = get_connection()
            try:
                cur = conn.cursor()
                cur.execute(
                    "SELECT name, value FROM server_variables "
                    "WHERE name IN ('WB_TESTERS_LS', 'WB_SEASON') OR name LIKE 'WB_LS_%_KIND'"
                    " OR name LIKE 'WB_LS_%_NM_' OR name LIKE 'WB_LS_%_PL'"
                )
                kinds, packed, player = {}, {}, {}
                testers, season = 0, 1
                for name, val in cur.fetchall():
                    parts = name.split('_')
                    if len(parts) == 4 and parts[2].isdigit() and parts[3].startswith('NM'):
                        packed.setdefault(int(parts[2]), {})[parts[3]] = int(val or 0)
                        continue
                    if len(parts) == 4 and parts[2].isdigit() and parts[3] == 'PL':
                        if val:
                            player[int(parts[2])] = int(val)
                        continue
                    if name == 'WB_TESTERS_LS':
                        testers = int(val or 0)
                    elif name == 'WB_SEASON':
                        season = max(1, int(val or 1))
                    elif name.endswith('_KIND'):
                        try:
                            kinds[int(name.split('_')[2])] = int(val or 0)
                        except (ValueError, IndexError):
                            pass
                names = {}
                for sid, vs in packed.items():
                    n = unpack_name([vs.get('NM%d' % (i + 1), 0) for i in range(NAME_VARS)])
                    if n:
                        names[sid] = n
                _meta_cache.update({'testers': testers, 'season': season, 'kinds': kinds,
                                    'names': names, 'player': player})
            finally:
                conn.close()
        except Exception:
            pass
        _meta_cache['at'] = time.time()
    return _meta_cache


def _testers_shell():
    return _shell_meta()['testers']


def linkshell_name(ls_id):
    meta = _shell_meta()
    if ls_id and ls_id == meta['testers']:
        return 'Testers'  # (worldbots_linkshell.lua names it the same)
    sid = max(1, int(ls_id or 1))
    if meta.get('names', {}).get(sid):
        return meta['names'][sid]  # (typed by the player who founded it)
    season = meta['season']
    if meta['kinds'].get(sid, 0) == 1:
        off = LS_SPHERES[(sid - 32) % len(LS_SPHERES)]
        if off in (0, 1):
            pool = EG_NAMES_EU
        elif -8 <= off <= -5:
            pool = EG_NAMES_NA
        elif 8 <= off <= 11:
            pool = EG_NAMES_JP
        else:
            pool = EG_NAMES_BRIDGE
        return pool[((sid - 1) * 5 + (season - 1) * 11) % len(pool)]
    return SOCIAL_NAMES[((sid - 1) * 7 + (season - 1) * 19) % len(SOCIAL_NAMES)]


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
                          'player': bool(_shell_meta().get('player', {}).get(ls_id)),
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


APPRAISAL_PARTS = ('coverage', 'history', 'power', 'personality', 'gel')


def _unpack_appraisal(packed_s, packed_g):
    """WB_LSAPS_ = coverage + 101*history + 101^2*power + 101^3*personality,
    WB_LSAPG_ = gel + 101*total + 101^2*bar (worldbots_linkshell.lua storeAppraisal)."""
    if not packed_s and not packed_g:
        return None
    parts = []
    for _ in range(4):
        parts.append(packed_s % 101)
        packed_s //= 101
    gel, packed_g = packed_g % 101, packed_g // 101
    total, bar = packed_g % 101, packed_g // 101
    return dict(zip(APPRAISAL_PARTS, parts + [gel]), total=total, bar=bar)


def _applicants(cur, ls_id, profiles):
    """Bots that have applied to this (endgame) linkshell: WB_LSAP_<charid> =
    its id, WB_LSAPT_ = when, WB_LSAPC_ = who courted it, WB_LSAPS_/_G = its
    appraisal (worldbots_linkshell.lua)."""
    cur.execute("SELECT name, value FROM server_variables WHERE name LIKE 'WB!_LSAP%' ESCAPE '!'")
    fields = {}
    for name, value in cur.fetchall():
        head, _, tail = name.rpartition('_')
        if tail.isdigit() and head in ('WB_LSAP', 'WB_LSAPT', 'WB_LSAPC', 'WB_LSAPS', 'WB_LSAPG', 'WB_LSAPN', 'WB_LSAPJ'):
            fields.setdefault(int(tail), {})[head] = value
    out = []
    for c, f in fields.items():
        p = profiles.get(c)
        if f.get('WB_LSAP') == ls_id and p:
            courted = f.get('WB_LSAPC') or 0
            out.append({'charid': c, 'name': p['name'], 'main_abbr': p['main_abbr'], 'main_level': p['main_level'],
                        'race': p.get('race'), 'face': p.get('face'), 'online': p['online'], 'zone': p.get('zone'),
                        'applied': f.get('WB_LSAPT', 0),
                        'courted_by': profiles[courted]['name'] if courted in profiles else None,
                        'scores': _unpack_appraisal(f.get('WB_LSAPS', 0), f.get('WB_LSAPG', 0))})
            if out[-1]['scores'] and f.get('WB_LSAPN'):
                out[-1]['scores']['need'] = f['WB_LSAPN'] - 2
            out[-1]['applying_as'] = _applying_as(f.get('WB_LSAPJ', 0) % 32, f.get('WB_LSAPJ', 0) // 32)
    out.sort(key=lambda r: r['applied'])
    details = _app_details(cur, [r['charid'] for r in out])
    for r in out:
        r['details'] = details.get(r['charid'])
    return out


def _applying_as(job_id, level):
    """The job an application is to play (WB_LSAPJ_ / the log's s_job, s_jlv)."""
    return {'job': _APP_JOBS[job_id - 1], 'level': level} if 0 < job_id <= len(_APP_JOBS) and level else None


DECISIONS_SHOWN = 12
DECISIONS_DAYS = 14
_APP_JOBS = ['WAR', 'MNK', 'WHM', 'BLM', 'RDM', 'THF', 'PLD', 'DRK', 'BST', 'BRD', 'RNG', 'SAM', 'NIN', 'DRG',
             'SMN', 'BLU', 'COR', 'PUP', 'DNC', 'SCH', 'GEO', 'RUN']


def _app_details(cur, charids):
    """What an application is judged on, as it stands now (for anyone to
    read on the linkshell page): its jobs at 75 (and 70+), its best job, its
    HNM record (victories WB_EGW_, HNM items [WB]HnmLoot, LS events
    attended WB_LSA_) and its temperament (WB_P_*, 0..100)."""
    ids = sorted({c for c in charids if c})
    if not ids:
        return {}
    marks = ','.join('?' * len(ids))
    out = {c: {'jobs75': [], 'jobs70': [], 'best': None, 'wins': 0, 'hnm_items': 0, 'events': 0, 'traits': {}} for c in ids}
    cur.execute('SELECT charid, %s FROM char_jobs WHERE charid IN (%s)' % (', '.join(j.lower() for j in _APP_JOBS), marks), ids)
    for row in cur.fetchall():
        d = out[row[0]]
        levels = list(zip(_APP_JOBS, (int(v or 0) for v in row[1:])))
        d['jobs75'] = [j for j, lv in levels if lv >= 75]
        d['jobs70'] = ['%s %d' % (j, lv) for j, lv in levels if 70 <= lv < 75]
        best = max(levels, key=lambda x: x[1]) if levels else None
        d['best'] = {'job': best[0], 'level': best[1]} if best and best[1] else None
    names = ['WB_EGW_%d' % c for c in ids] + ['WB_LSA_%d' % c for c in ids]
    cur.execute('SELECT name, value FROM server_variables WHERE name IN (%s)' % ','.join('?' * len(names)), names)
    for name, value in cur.fetchall():
        head, _, tail = name.rpartition('_')
        out[int(tail)]['wins' if head == 'WB_EGW' else 'events'] = int(value or 0)
    traits = {'WB_P_CMP': 'competitive', 'WB_P_LOY': 'loyal', 'WB_P_RCK': 'reckless', 'WB_P_GRD': 'greedy'}
    cur.execute("SELECT charid, varname, value FROM char_vars WHERE charid IN (%s) AND varname IN ('[WB]HnmLoot', %s)"
                % (marks, ','.join("'%s'" % t for t in traits)), ids)
    for c, var, value in cur.fetchall():
        if var == '[WB]HnmLoot':
            out[c]['hnm_items'] = int(value or 0)
        else:
            out[c]['traits'][traits[var]] = int(value or 0)
    return out


def _decisions(cur, ls_id, profiles):
    """Its recent decisions on applications (the linkshell log: 'accepted' by
    the reviewer, 'rejected' on the applicant), newest first."""
    # (FORCE INDEX: the linkshell rows by time - never a scan of the whole log)
    cur.execute("SELECT l.ts, l.charid, l.event, l.data FROM world_bot_log l FORCE INDEX (category_ts) "
                "WHERE l.category = 'linkshell' AND l.ts >= ? AND l.event IN ('accepted', 'rejected') "
                "AND (l.data LIKE ? OR l.data LIKE ?) ORDER BY l.ts DESC LIMIT ?",
                (int(time.time()) - DECISIONS_DAYS * 86400, '%%"linkshell":%d,%%' % ls_id, '%%"linkshell":%d}%%' % ls_id,
                 DECISIONS_SHOWN))
    out = []
    for ts, charid, event, data in cur.fetchall():
        try:
            d = json.loads(data or '{}')
        except ValueError:
            d = {}
        who = d.get('accepted') if event == 'accepted' else charid
        by = charid if event == 'accepted' else d.get('by')
        p = profiles.get(who)
        if p is None:
            continue
        out.append({'ts': ts, 'accepted': event == 'accepted', 'charid': who, 'name': p['name'],
                    'main_abbr': p['main_abbr'], 'main_level': p['main_level'],
                    'by': 'its sponsor' if d.get('by_sponsor') else profiles[by]['name'] if by in profiles else None,
                    'reason': d.get('reason'), 'role': d.get('role'),
                    'applying_as': _applying_as(d.get('s_job') or 0, d.get('s_jlv') or 0),
                    'scores': dict(zip(APPRAISAL_PARTS, (d.get(k) for k in ('s_cov', 's_his', 's_pow', 's_per', 's_gel'))),
                                   total=d.get('s_total'), bar=d.get('s_bar'), need=d.get('s_need')) if 's_total' in d else None})
    details = _app_details(cur, [r['charid'] for r in out])
    for r in out:
        r['details'] = details.get(r['charid'])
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
    # (FORCE INDEX: through the ~20k linkshell rows by time, not backwards through the
    # whole multi-million-row log by id - that took ~9s)
    cur.execute("SELECT l.ts, l.event, l.message, c.charname FROM world_bot_log l FORCE INDEX (category_ts) "
                "LEFT JOIN chars c ON c.charid = l.charid "
                "WHERE l.category = 'linkshell' AND l.event LIKE 'bank!_%' ESCAPE '!' AND l.data LIKE ? "
                "ORDER BY l.ts DESC, l.id DESC LIMIT ?",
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


_TRAIT_VARS = {
    'WB_P_SOC': 'sociable',
    'WB_P_CMP': 'competitive',
    'WB_P_LOY': 'loyal',
    'WB_P_RCK': 'reckless',
    'WB_P_GRD': 'greedy',
}

_EG_TANKS   = {'PLD', 'NIN'}
_EG_HEALERS = {'WHM', 'RDM', 'SCH'}
_EG_SUPPORT = {'BRD', 'COR', 'RDM'}


def _load_member_traits(cur, charids):
    """Batch-load WB_P_* personality traits for a set of charids."""
    ids = sorted(set(int(c) for c in charids if c))
    out = {}
    if not ids:
        return out
    var_names = tuple(_TRAIT_VARS.keys())
    var_ph = ','.join('?' * len(var_names))
    for i in range(0, len(ids), 400):
        chunk = ids[i:i + 400]
        ph = ','.join('?' * len(chunk))
        cur.execute(
            f'SELECT charid, varname, value FROM char_vars WHERE varname IN ({var_ph}) AND charid IN ({ph})',
            var_names + tuple(chunk),
        )
        for cid, vname, val in cur.fetchall():
            out.setdefault(cid, {})[_TRAIT_VARS[vname]] = int(val or 50)
    return out


_NEED_ROLES = ('tank', 'healer', 'support', 'damage')
_NEED_PITCH = {'tank': 'Tanks (PLD/NIN/RUN)', 'healer': 'Healers (WHM/SCH)', 'support': 'Support (RDM/BRD/COR/GEO)',
               'damage': 'Damage dealers'}


def _role_needs(cur, ids):
    """{ls_id: {role: need}} - how short each endgame shell is of each role,
    as the game reckons it (worldbots_linkshell.lua publishNeeds,
    WB_LS_<id>_NEED: base 20, need + 10 per role). > 0 = wanted."""
    ids = list(ids)
    if not ids:
        return {}
    names = ['WB_LS_%d_NEED' % i for i in ids]
    cur.execute('SELECT name, value FROM server_variables WHERE name IN (%s)' % ','.join('?' * len(names)), names)
    out = {}
    for name, packed in cur.fetchall():
        ls_id = int(name.split('_')[2])
        needs = {}
        for role in _NEED_ROLES:
            needs[role] = packed % 20 - 10
            packed //= 20
        out[ls_id] = needs
    return out


def _shell_flair(shell, profiles, traits_map, raid_win=None, needs=None):
    """Generate a personality-driven vibe badge, charter blurb, and recruitment pitch."""
    ls_id = shell['id']
    kind = shell['kind']
    mids = list(shell['members'].keys())
    m_profs = [profiles[c] for c in mids if c in profiles]

    # Collective personality averages across members
    sums = {k: 0 for k in _TRAIT_VARS.values()}
    cnts = {k: 0 for k in _TRAIT_VARS.values()}
    for c in mids:
        t = traits_map.get(c)
        if t:
            for k, v in t.items():
                sums[k] += v
                cnts[k] += 1
    avg = {k: (sums[k] / cnts[k] if cnts[k] else 50.0) for k in sums}
    ranked = sorted(avg.items(), key=lambda kv: abs(kv[1] - 50.0), reverse=True)
    top_k, top_v = ranked[0]
    high = top_v >= 50.0

    # Role census for endgame recruitment callouts
    tanks = sum(1 for p in m_profs if p.get('main_abbr') in _EG_TANKS)
    healers = sum(1 for p in m_profs if p.get('main_abbr') in _EG_HEALERS)
    support = sum(1 for p in m_profs if p.get('main_abbr') in _EG_SUPPORT)
    avg_lvl = (sum(p.get('mlvl', 1) for p in m_profs) / len(m_profs)) if m_profs else 1

    if kind == 'endgame':
        reg = (raid_win or {}).get('region') or 'EU'
        if ls_id == _testers_shell():
            return {
                'vibe': 'Test Bench',
                'charter': 'Dedicated proving shell used to stress-test endgame bosses, battlefields, and raid AI.',
                'seeking': 'Volunteers & brave guinea pigs',
            }

        # Pick vibe + charter from collective temperament & regional sphere
        eg_styles = [
            (
                'Hardcore HNM' if top_k == 'competitive' and high else f'{reg} Vanguard',
                f'An ambitious {reg} endgame force laser-focused on King HNM claim races, Tu\'Lia Gods, and fast Dynamis clears.',
                'Glory Hounds & Competitive 75s',
            ),
            (
                'Fearless Claimers' if top_k == 'reckless' and high else 'Claim Racers',
                f'Aggressive {reg}-hours raiders who pull hard, thrive on contested HNM windows, and never back down from a rival shell.',
                'Daredevils & Thrill-Seekers',
            ),
            (
                'Sky & Kirin' if top_k == 'loyal' and high else 'Steady Council',
                f'A disciplined {reg} shell built on steady Sky pop farming, Kirin rotations, and a fair, attendance-backed loot council.',
                'Steadfast Friends & Loyal Veterans',
            ),
            (
                'Tactical Raiders' if top_k == 'reckless' and not high else 'Precision Ops',
                f'Methodical {reg} strategists who prep Reraise, food, and crisp Magic Bursts before engaging high-tier HNMs and KSNM99s.',
                'Careful Planners & Team Players',
            ),
            (
                'Relic & Loot' if top_k == 'greedy' and high else 'Treasure Hunters',
                f'Driven {reg} endgame hunters chasing Abjurations, Dynamis Relic AF2, and rare HNM drops with a well-stocked shell bank.',
                'Ambitious Gear Hunters & Gil Hoarders',
            ),
            (
                'Raiding Family' if top_k == 'sociable' and high else f'{reg} Alliance',
                f'A lively {reg} endgame crew that mixes serious Sky and Dynamis progression with cross-shell alliances and camaraderie.',
                'Social Butterflies & Generous Hearts',
            ),
        ]
        # Deterministic pick anchored to strongest trait first, then shell id for variety
        if top_k == 'competitive' and high:
            vibe, charter, pers = eg_styles[0]
        elif top_k == 'reckless' and high:
            vibe, charter, pers = eg_styles[1]
        elif top_k == 'loyal' and high:
            vibe, charter, pers = eg_styles[2]
        elif top_k == 'reckless' and not high:
            vibe, charter, pers = eg_styles[3]
        elif top_k == 'greedy' and high:
            vibe, charter, pers = eg_styles[4]
        else:
            vibe, charter, pers = eg_styles[ls_id % len(eg_styles)]

        # What it's short of, as the game reckons it when it reviews
        # applications (its members' endgame mains against the role shares):
        # the most-wanted roles first. None published yet: the old guess.
        if needs:
            wanted = sorted((r for r in _NEED_ROLES if needs.get(r, 0) > 0), key=lambda r: -needs[r])
            role_pitch = ', '.join(_NEED_PITCH[r] for r in wanted[:2]) if wanted else 'only standout Lv 75s - every role is covered'
        else:
            guess = []
            if healers < max(2, len(m_profs) // 6):
                guess.append('Healers (WHM/SCH)')
            if tanks < max(2, len(m_profs) // 7):
                guess.append('Tanks (PLD/NIN/RUN)')
            if support < max(2, len(m_profs) // 7):
                guess.append('Support (RDM/BRD/COR/GEO)')
            role_pitch = ', '.join(guess[:2]) if guess else 'geared Lv 75 mains'
        return {
            'vibe': vibe,
            'charter': charter,
            'seeking': f'{pers} — especially {role_pitch}',
        }

    # Social shells: rich variety of casual/adventure/craft/party vibes
    soc_styles = [
        (
            'Tavern Hangout',
            'A lively social pearl for adventurers of every level — expect spontaneous EXP parties, nation missions, and town banter.',
            'Social Butterflies & Easygoing Souls',
        ),
        (
            'Thrill Seekers',
            'Bold dungeon crawlers and NM hunters who love risky camps, Promyvion runs, and pulling one mob too many.',
            'Daredevils & Fearless Adventurers',
        ),
        (
            'Close-Knit Circle',
            'A loyal band of regulars who level side-by-side, share spare gear in the bank, and never leave a mate waiting on a Raise.',
            'Steadfast Friends & Generous Hearts',
        ),
        (
            'Chill & Cozy',
            'Zero drama, zero pressure — craft at the guild, browse the bazaar, or hop into a relaxed levelling party whenever you like.',
            'Easygoing Souls & Careful Planners',
        ),
        (
            'Gil & Craft Hub',
            'Artisans, AH flippers, and bazaar regulars swapping synth tips, farming NM drops, and funding each other\'s upgrades.',
            'Gil Hoarders, Crafters & Traders',
        ),
        (
            'Party-First Crew',
            'Always LFP — a high-energy levelling shell built around fast skillchains, Dunes-to-Sky grinds, and helping newcomers catch up.',
            'Glory Hounds & Active Partiers',
        ),
        (
            'Quiet Refuge',
            'A low-key pearl for independent adventurers who like soloing or small duos, with friendly faces around when it counts.',
            'Lone Wolves & Self-Starters',
        ),
        (
            'Mission Runners',
            'Story-driven explorers knocking out Nation Ranks, Zilart, CoP, and ToAU quests together across Vana\'diel.',
            'Careful Planners & Steadfast Friends',
        ),
    ]
    if top_k == 'sociable' and high:
        idx = 0 if ls_id % 2 == 0 else 5
    elif top_k == 'reckless' and high:
        idx = 1
    elif top_k == 'loyal' and high:
        idx = 2
    elif top_k == 'greedy' and high:
        idx = 4
    elif top_k == 'sociable' and not high:
        idx = 6
    elif top_k == 'competitive' and not high:
        idx = 3
    elif avg_lvl >= 55:
        idx = 7
    else:
        idx = ls_id % len(soc_styles)

    vibe, charter, pers = soc_styles[idx]
    return {'vibe': vibe, 'charter': charter, 'seeking': pers}


@linkshells.route('/api/linkshells')
def api_linkshells():
    def load(cur):
        shells, profiles, totals = _load_all(cur)
        scores = bots_module.achievement_scores(cur)['scores']
        rows = [_summary(s, profiles, totals, cur, scores) for s in shells.values()]
        rows = [r for r in rows if r['members'] >= 2]
        all_mids = [cid for r in rows for cid in shells[r['id']]['members'].keys()]
        traits_map = _load_member_traits(cur, all_mids)
        # (endgame shells: their raid hours - worldbots_tz.lua)
        eg = [r['id'] for r in rows if r['kind'] == 'endgame']
        if eg:
            names = ['WB_LS_%d_%s' % (i, k) for i in eg for k in ('WIN_START', 'WIN_LEN', 'WIN_TZ')]
            cur.execute('SELECT name, value FROM server_variables WHERE name IN (%s)' % ','.join('?' * len(names)), tuple(names))
            v = dict(cur.fetchall())
            for r in rows:
                if r['kind'] == 'endgame':
                    i = r['id']
                    r['raid_window'] = raid_window(v.get('WB_LS_%d_WIN_START' % i), v.get('WB_LS_%d_WIN_LEN' % i), v.get('WB_LS_%d_WIN_TZ' % i))
                    r['live_event'] = _load_live_event(i)
                    member_dicts = [profiles[cid] for cid in shells[i]['members'] if cid in profiles]
                    pv = _pop_vault(cur, i, [], member_dicts) or {}
                    r['sky_ready'] = {
                        'gods': [g['name'] for g in pv.get('gods', []) if g.get('ready')],
                        'seals_ready': pv.get('seals_ready', 0),
                        'kirin_ready': pv.get('kirin_ready', False),
                    }
        role_needs = _role_needs(cur, [r['id'] for r in rows if r['kind'] == 'endgame'])
        for r in rows:
            r['flair'] = _shell_flair(shells[r['id']], profiles, traits_map, r.get('raid_window'), role_needs.get(r['id']))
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
        traits_map = _load_member_traits(cur, shell['members'].keys())
        out['flair'] = _shell_flair(shell, profiles, traits_map, (out['endgame'] or {}).get('raid_window'),
                                    _role_needs(cur, [ls_id]).get(ls_id) if endgame_shell else None)
        out['member_list'] = members
        out['loot'] = loot_council(cur, {m['charid']: m for m in members}) if endgame_shell else None
        out['prospects'] = None if endgame_shell else _prospects(cur, shell, shells, profiles)
        out['applicants'] = _applicants(cur, ls_id, profiles) if endgame_shell else []
        out['decisions'] = _decisions(cur, ls_id, profiles) if endgame_shell else []
        out['bank'] = bank_of(cur, ls_id)
        try:
            out['highlights'] = _hnm_highlights(cur, ls_id, {m['charid']: m for m in members}) if endgame_shell else []
        except Exception:
            out['highlights'] = []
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
HIGHLIGHTS_SHOWN = 8


def _hnm_highlights(cur, ls_id, members):
    """Its HNM kills (an event of its that ended "took <an HNM on the
    ticker's list>"), newest first: the boss, when, how many went, what the
    council handed out (no crystals), and the camera's clip of it if one was
    caught (clips.py). 2026-12-06: "can we also get hnm kill as highlights on
    the LS page"."""
    import ticker
    hnm = ticker._settings().get('hnm') or set()
    best = ticker._settings().get('items') or set()
    cur.execute("SELECT l.ts, l.event, l.data FROM world_bot_log l FORCE INDEX (category_ts) "
                "WHERE l.category = 'endgame' AND l.event IN ('ls_event_started', 'ls_event_ended') "
                "AND l.data LIKE ? ORDER BY l.ts DESC, l.id DESC LIMIT 2000", ('%%"ls":%d%%' % ls_id,))
    rows = []
    for ts, event, data in cur.fetchall():
        try:
            d = json.loads(data)
        except (TypeError, ValueError):
            continue
        if d.get('ls') == ls_id:
            rows.append((ts, event, d))
    rows.reverse()
    starts, kills = {}, []
    for ts, event, d in rows:
        key = d.get('key') or '?'
        if event == 'ls_event_started':
            starts[key] = (ts, d.get('members'))
            continue
        began, went = starts.pop(key, (None, None))
        outcome = d.get('outcome') or ''
        if outcome.startswith('took ') and ticker._norm(outcome[5:]) in hnm:
            kills.append({'name': outcome[5:], 'ts': ts, 'started': began, 'members': went, 'drops': [], 'clip': None})
    kills = kills[-HIGHLIGHTS_SHOWN:][::-1]
    ids = list(members.keys())
    if not kills or not ids:
        return kills
    marks = ','.join('?' * len(ids))
    oldest = min(k['started'] or k['ts'] - 3600 for k in kills)
    cur.execute("SELECT l.ts, l.charid, l.data FROM world_bot_log l FORCE INDEX (category_ts) "
                "WHERE l.category IN ('endgame', 'linkshell') AND l.event = 'ls_loot_awarded' "
                "AND l.charid IN (%s) AND l.ts >= ? ORDER BY l.ts" % marks, ids + [oldest])
    loot = []
    for ts, cid, data in cur.fetchall():
        try:
            d = json.loads(data)
        except (TypeError, ValueError):
            d = {}
        item = d.get('item') or ''
        if item and 'Crystal' not in item and 'Cluster' not in item:
            loot.append((ts, {'charid': cid, 'name': members.get(cid, {}).get('name', '?'), 'item': item, 'item_id': d.get('item_id')}))
    clips = []
    try:
        cur.execute("SELECT id, charid, ts, title, file, thumb, seconds FROM world_bot_clips "
                    "WHERE event = 'nm_defeated' AND charid IN (%s) AND ts >= ? ORDER BY ts" % marks, ids + [oldest])
        clips = cur.fetchall()
    except Exception:
        clips = []  # (no table yet: the clipper hasn't run)
    for k in kills:
        lo, hi = (k['started'] or k['ts'] - 3600), k['ts'] + 120
        # (the boss's own drops and the ticker's famous items first)
        drops = [x for t, x in loot if lo <= t <= hi]
        boss = ticker._norm(k['name']).split()[0]
        drops.sort(key=lambda x: 0 if ticker._norm(x['item']) in best else
                   3 if ticker._norm(x['item']).startswith('seal of') else
                   1 if boss in ticker._norm(x['item']) else 2)
        k['drops'] = drops[:6]
        for cid_, cid, ts, title, file, thumb, seconds in clips:
            if lo <= ts <= hi:
                k['clip'] = {'charid': cid, 'name': members.get(cid, {}).get('name', '?'), 'title': title,
                             'url': '/clips/' + file, 'thumb': ('/clips/' + thumb) if thumb else None, 'seconds': seconds}
                break
    return kills


def _event_history(cur, ls_id, members):
    """Its endgame events, newest first: what, when, how many, how it ended,
    and what the loot council handed out in it."""
    import json
    # (any key order: an ended line has "ls" last - '"ls":30}' - and the
    # old '"ls":30,' match missed every one; the JSON check below is exact)
    # (ls_event_* are 'endgame' rows: read just those, by time - see bank_of)
    cur.execute("SELECT l.ts, l.event, l.data FROM world_bot_log l FORCE INDEX (category_ts) "
                "WHERE l.category = 'endgame' AND l.event IN ('ls_event_started', 'ls_event_ended') "
                "AND l.data LIKE ? ORDER BY l.ts DESC, l.id DESC LIMIT 600", ('%%"ls":%d%%' % ls_id,))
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
        cur.execute("SELECT l.ts, l.charid, l.data, l.event FROM world_bot_log l FORCE INDEX (category_ts) "
                    "WHERE l.category IN ('endgame', 'linkshell') AND l.event IN ('ls_loot_awarded', 'ls_loot_unclaimed') "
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
    """Each member: the endgame drops & abjurations meant for its job (a GM's order,
    or open) that it doesn't have yet, annotated with Bot Wishes ([WB]Wish1..5) and
    Sponsor Picks (WB_S_HNMWISH_*)."""
    import loot_priority
    cat = loot_priority._catalogue(cur)
    ids = list(members.keys())
    held = {}
    wishes = {}
    sponsors = {}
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
        cur.execute("SELECT charid, varname, value FROM char_vars WHERE charid IN (%s) AND (varname LIKE '[WB]Wish%%' OR varname LIKE 'WB_S_HNMWISH_%%')" % marks, ids)
        for cid, varname, val in cur.fetchall():
            if not val:
                continue
            if varname.startswith('[WB]Wish'):
                wishes.setdefault(cid, set()).add(int(val))
            elif varname.startswith('WB_S_HNMWISH_'):
                sponsors.setdefault(cid, set()).add(int(val))
    abj_map = loot_priority.abjurations()
    out = []
    for cid, m in members.items():
        # Its endgame jobs (_endgame: mains at ENDGAME_LEVEL+), not whatever it's
        # levelling right now - Fallen, a MNK/PUP, was down as chasing WHM gear.
        jobs_of = [j['abbr'] for j in m.get('eg_jobs') or []] or [m.get('main_abbr')]
        mine = held.get(cid, set())
        my_wishes = wishes.get(cid, set())
        my_sponsors = sponsors.get(cid, set())
        wants = []
        seen_items = set()
        for job, b, d in ((job, b, d) for job in jobs_of for b in cat for d in b['drops']):
                if d['item_id'] in seen_items:
                    continue
                if job in d['never'] or (d['jobs'] and job not in d['jobs']) or d['item_id'] in mine:
                    continue
                pair = abj_map.get(d['item_id'], ()) if d['kind'] == 'abjuration' else ()
                if d['kind'] == 'abjuration' and any(a in mine for a in pair if a):
                    continue
                if d['order'] and job not in d['order']:
                    continue  # (meant for other jobs)
                place = d['order'].index(job) + 1 if d['order'] else None
                is_wish = (d['item_id'] in my_wishes) or any(a in my_wishes for a in pair if a)
                is_sponsor = (d['item_id'] in my_sponsors) or any(a in my_sponsors for a in pair if a)
                seen_items.add(d['item_id'])
                wants.append({'item_id': d['item_id'], 'name': d['name'], 'boss': b['name'], 'place': place,
                              'makes': d['makes'], 'wish': is_wish, 'sponsor': is_sponsor, 'for': job})
        wants.sort(key=lambda w: (not w['sponsor'], not w['wish'], w['place'] is None, w['place'] or 0, w['boss']))
        out.append({'charid': cid, 'name': m['name'], 'job': '/'.join(j for j in jobs_of if j), 'wants': wants})
    out.sort(key=lambda r: (-len(r['wants']), r['name']))
    return out


def _gear_only(cur, events, loot):
    """The loot lists show gear only - equipment and abjurations. Dynamis
    currency, crystals, materials and pop items took up most of the room
    (user, 2026-12-03). Each event keeps a count of what was left out."""
    import loot_priority
    names = {l.get('item') for e in events for l in e.get('loot') or []}
    names |= {h.get('item') for h in (loot or {}).get('history') or []}
    names.discard(None)
    gear = set()
    if names:
        keys = {loot_priority._item_key(n): n for n in names}
        cur.execute('SELECT b.name FROM item_basic b INNER JOIN item_equipment e ON e.itemId = b.itemid '
                    'WHERE b.name IN (%s)' % ','.join('?' * len(keys)), list(keys))
        gear = {keys[r[0]] for r in cur.fetchall() if r[0] in keys}
    is_gear = lambda n: n in gear or 'abjuration' in (n or '').lower()
    for e in events:
        all_loot = e.get('loot') or []
        e['loot'] = [l for l in all_loot if is_gear(l.get('item'))]
        e['other_drops'] = len(all_loot) - len(e['loot'])
    if loot is not None:
        loot['history'] = [h for h in loot.get('history') or [] if is_gear(h.get('item'))]


def _drops_held(cur, ids, loot):
    """How many members already have each loot-council drop: {item_id: count}."""
    items = {d['item_id'] for b in (loot or {}).get('bosses', []) for d in b['drops'] if d.get('item_id')}
    if not ids or not items:
        return {}
    cur.execute('SELECT itemId, COUNT(DISTINCT charid) FROM char_inventory WHERE charid IN (%s) AND itemId IN (%s) '
                'GROUP BY itemId' % (','.join('?' * len(ids)), ','.join('?' * len(items))), list(ids) + list(items))
    return {str(int(i)): int(n) for i, n in cur.fetchall()}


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
        loot = loot_council(cur, by_id)
        events = _event_history(cur, ls_id, by_id)
        _gear_only(cur, events, loot)
        return {
            'id': ls_id,
            'name': shell['name'],
            'color': linkshell_color(cur, ls_id),
            'endgame': _endgame(cur, ls_id, members, shells),
            'events': events,
            'loot': loot,
            'wanted': _gear_wanted(cur, by_id),
            'held': _drops_held(cur, list(by_id), loot),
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
    # Sea (Al'Taieu / Hu'Xzoi / Ru'Hmet) Jailers.
    ('Jailer of Temperance', "Grand Palace of Hu'Xzoi", None, 'Lv 75, gear 62+, 6-12 - drops Second Virtue'),
    ('Jailer of Faith', "The Garden of Ru'Hmet", None, 'Lv 75, gear 62+, 6-12, HQ Euvhi Organ - drops First Virtue'),
    ('Jailer of Hope', "Al'Taieu", None, 'Lv 75, gear 62+, 6-12, First Virtue + HQ Phuabo Organ'),
    ('Jailer of Justice', "Al'Taieu", None, 'Lv 75, gear 62+, 6-12, Second Virtue + HQ Xzomit Organ'),
    ('Jailer of Prudence', "Al'Taieu", None, 'Lv 75, gear 62+, 6-12, Third Virtue + HQ Hpemde Organ'),
    ('Jailer of Love', "Al'Taieu", None, 'Lv 75, gear 65+, alliance of 12-18, Fourth/Fifth/Sixth Virtues'),
    # ToAU Kings.
    ('Cerberus', 'Mount Zhayolm', None, 'Lv 75, gear 65+, alliance of 12-18'),
    ('Khimaira', 'Caedarva Mire', None, 'Lv 75, gear 65+, alliance of 12-18'),
    ('Hydra', 'Wajaom Woodlands', None, 'Lv 75, gear 65+, alliance of 12-18'),
    # ZNM (worldbots_endgame.lua ZNM_LIST, in its order): Sanraku's pop free to
    # a member with the seals; each drops a trophy that turns into its seal.
    ('Vulpangue', 'Wajaom Woodlands', None, 'ZNM tier 1: Lv 75, gear 55+, 6-12'),
    ('Chamrosh', 'Mamook', None, 'ZNM tier 1: Lv 75, gear 55+, 6-12'),
    ('Cheese Hoarder Gigiroon', 'Alzadaal Undersea Ruins', None, 'ZNM tier 1: Lv 75, gear 55+, 6-12'),
    ('Iriz Ima', 'Wajaom Woodlands', None, 'ZNM tier 2: Lv 75, gear 58+, 9-18, Maroon Seal'),
    ('Lividroot Amooshah', 'Bhaflau Thickets', None, 'ZNM tier 2: Lv 75, gear 58+, 9-18, Maroon Seal'),
    ('Iriri Samariri', 'Mamook', None, 'ZNM tier 2: Lv 75, gear 58+, 9-18, Maroon Seal'),
    ('Armed Gears', 'Alzadaal Undersea Ruins', None, 'ZNM tier 3: Lv 75, gear 58+, 9-18, Apple Green Seal'),
    ('Gotoh Zha the Redolent', 'Wajaom Woodlands', None, 'ZNM tier 3: Lv 75, gear 58+, 9-18, Apple Green Seal'),
    ('Dea', 'Bhaflau Thickets', None, 'ZNM tier 3: Lv 75, gear 58+, 9-18, Apple Green Seal'),
    ('Tinnin', 'Wajaom Woodlands', None, 'ZNM tier 4: Lv 75, gear 62+, an alliance of 12-18, Charcoal Grey Seal + Deep Purple Seal + Chestnut-colored Seal'),
    ('Brass Borer', 'Mount Zhayolm', None, 'ZNM tier 1: Lv 75, gear 55+, 6-12'),
    ('Claret', 'Mount Zhayolm', None, 'ZNM tier 1: Lv 75, gear 55+, 6-12'),
    ('Ob', 'Alzadaal Undersea Ruins', None, 'ZNM tier 1: Lv 75, gear 55+, 6-12'),
    ('Anantaboga', 'Mount Zhayolm', None, 'ZNM tier 2: Lv 75, gear 58+, 9-18, Cerise Seal'),
    ('Reacton', 'Halvung', None, 'ZNM tier 2: Lv 75, gear 58+, 9-18, Cerise Seal'),
    ('Dextrose', 'Halvung', None, 'ZNM tier 2: Lv 75, gear 58+, 9-18, Cerise Seal'),
    ('Nosferatu', 'Aydeewa Subterrane', None, 'ZNM tier 3: Lv 75, gear 58+, 9-18, Salmon-colored Seal'),
    ('Khromasoul Bhurborlor', 'Mount Zhayolm', None, 'ZNM tier 3: Lv 75, gear 58+, 9-18, Salmon-colored Seal'),
    ('Achamoth', 'Halvung', None, 'ZNM tier 3: Lv 75, gear 58+, 9-18, Salmon-colored Seal'),
    ('Sarameya', 'Mount Zhayolm', None, 'ZNM tier 4: Lv 75, gear 62+, an alliance of 12-18, Purplish Grey Seal + Gold-colored Seal + Copper-colored Seal'),
    ('Velionis', 'Arrapago Reef', None, 'ZNM tier 1: Lv 75, gear 55+, 6-12'),
    ("Lil' Apkallu", 'Arrapago Reef', None, 'ZNM tier 1: Lv 75, gear 55+, 6-12'),
    ('Chigre', 'Aydeewa Subterrane', None, 'ZNM tier 1: Lv 75, gear 55+, 6-12'),
    ('Wulgaru', 'Alzadaal Undersea Ruins', None, 'ZNM tier 2: Lv 75, gear 58+, 9-18, Pine Green Seal'),
    ('Zareehkl the Jubilant', 'Arrapago Reef', None, 'ZNM tier 2: Lv 75, gear 58+, 9-18, Pine Green Seal'),
    ('Verdelet', 'Caedarva Mire', None, 'ZNM tier 2: Lv 75, gear 58+, 9-18, Pine Green Seal'),
    ('Mahjlaef the Paintorn', 'Caedarva Mire', None, 'ZNM tier 3: Lv 75, gear 58+, 9-18, Amber-colored Seal'),
    ('Experimental Lamia', 'Caedarva Mire', None, 'ZNM tier 3: Lv 75, gear 58+, 9-18, Amber-colored Seal'),
    ('Nuhn', 'Arrapago Reef', None, 'ZNM tier 3: Lv 75, gear 58+, 9-18, Amber-colored Seal'),
    ('Tyger', 'Caedarva Mire', None, 'ZNM tier 4: Lv 75, gear 62+, an alliance of 12-18, Taupe-colored Seal + Fallow-colored Seal + Sienna-colored Seal'),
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
    'znm_vulpangue': ('Vulpangue', ['Karura Hachigane', 'Sylphid Epee']),
    'znm_chamrosh': ('Chamrosh', ['Eratos Cape', "Dragoon's Earring"]),
    'znm_gigiroon': ('Cheese Hoarder Gigiroon', ['Armadillo Cuisses', 'Beast Slayer']),
    'znm_iriz_ima': ('Iriz Ima', ['Ferrara', 'Avocat Pigaches']),
    'znm_amooshah': ('Lividroot Amooshah', ['Nobushi Kyahan', 'Reikyo Hairpin']),
    'znm_iriri_samariri': ('Iriri Samariri', ['Toad Mittens', 'Paddock Trousers']),
    'znm_armed_gears': ('Armed Gears', ['Earth Grip', 'Thunder Grip']),
    'znm_gotoh_zha': ('Gotoh Zha the Redolent', ['Water Grip', 'Light Grip']),
    'znm_dea': ('Dea', ['Fire Grip', 'Dark Grip']),
    'znm_tinnin': ('Tinnin', ['Hydra Fang', 'Hydra Scale']),
    'znm_brass_borer': ('Brass Borer', ['Ritterhentzes', 'Lion Tamer']),
    'znm_claret': ('Claret', ['Kerykeion', 'Almah Torque']),
    'znm_ob': ('Ob', ['Guignol Earring', 'Steam Jacket']),
    'znm_anantaboga': ('Anantaboga', ['Trilling Dagger', 'Hacchonenbutsu Dangozashi']),
    'znm_reacton': ('Reacton', ['Magic Strap', 'Reacton Arm']),
    'znm_dextrose': ('Dextrose', ['Achilles Spear', 'Ruby Seraweels']),
    'znm_nosferatu': ('Nosferatu', ['Earth Grip', 'Wind Grip']),
    'znm_bhurborlor': ('Khromasoul Bhurborlor', ['Ice Grip', 'Dark Grip']),
    'znm_achamoth': ('Achamoth', ['Ice Grip', 'Thunder Grip']),
    'znm_sarameya': ('Sarameya', ['Cerberus Claw', 'Cerberus Hide']),
    'znm_velionis': ('Velionis', ['White Joker', "Corsair's Belt"]),
    'znm_lil_apkallu': ("Lil' Apkallu", ['Numerist Pumps', 'Hakke Habaki']),
    'znm_chigre': ('Chigre', ['Insect Ring', 'Blood Ring']),
    'znm_wulgaru': ('Wulgaru', ['Riot Shield', 'Hissho Hachimaki']),
    'znm_zareehkl': ('Zareehkl the Jubilant', ['Zareehkl Scythe', 'Zareehkl Jambiya']),
    'znm_verdelet': ('Verdelet', ['Solitaire Cape', 'Muse Tariqah']),
    'znm_mahjlaef': ('Mahjlaef the Paintorn', ['Fire Grip', 'Thunder Grip']),
    'znm_experimental_lamia': ('Experimental Lamia', ['Water Grip', 'Earth Grip']),
    'znm_nuhn': ('Nuhn', ['Light Grip', 'Wind Grip']),
    'znm_tyger': ('Tyger', ['Khimaira Horn', 'Khimaira Mane']),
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
    # (Loot events are 'endgame'/'linkshell' rows: read those by time rather than every
    # log row of every member - that took ~5s.)
    cur.execute("SELECT data, ts FROM world_bot_log FORCE INDEX (category_ts) WHERE category IN ('endgame', 'linkshell') "
                "AND event = 'ls_loot_priority' AND charid IN (%s) "
                "ORDER BY ts DESC, id DESC LIMIT 200" % marks, ids)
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

    # The order is the council's ranking from the kill that set it - its winner
    # was awarded the drop straight after, and stayed first on it (PacificRim's
    # Roc: Leblanc and Blackwoodx). "Next in line" leaves out whoever has been
    # awarded the item since, or holds one now, and re-sorts remaining members
    # using their live [WB]HnmLoot share count so recent winners rotate to the back.
    if orders:
        since = min(o['ts'] for o in orders.values())
        cur.execute("SELECT charid, data, ts FROM world_bot_log FORCE INDEX (category_ts) WHERE category IN ('endgame', 'linkshell') "
                    "AND event = 'ls_loot_awarded' AND ts >= ? AND charid IN (%s)" % marks, [since] + ids)
        awarded = {}
        for cid, data, ts in cur.fetchall():
            try:
                d = json.loads(data)
                item = int(d.get('item_id') or d.get('item') or 0)
            except (TypeError, ValueError):
                continue
            awarded.setdefault(item, []).append((cid, ts))
        items = sorted({k[1] for k in orders})
        holds = set()
        cur.execute('SELECT DISTINCT charid, itemId FROM char_inventory WHERE charid IN (%s) AND itemId IN (%s)'
                    % (marks, ','.join('?' * len(items))), ids + items)
        for cid, item in cur.fetchall():
            holds.add((cid, int(item)))
        for (boss, item), o in orders.items():
            done = {cid for cid, ts in awarded.get(item, []) if ts >= o['ts']}
            kept = []
            for r in o['ranked']:
                if r['charid'] in done or (r['charid'], item) in holds:
                    continue
                r['had'] = had.get(r['charid'], r['had'])
                kept.append(r)
            kept.sort(key=lambda r: (
                r['had'],
                0 if r['wish'] else 1,
                r['gm'] if r['gm'] is not None else 50,
                -(r['fit'] if r['fit'] is not None else 0.0),
                -r['value'],
            ))
            o['ranked'] = kept

    bosses = []
    for key, (name, _) in ENDGAME_DROPS.items():
        drops = []
        for item_id, item_name in drop_items(cur, key):
            o = orders.get((key, item_id))
            drops.append({'item_id': item_id, 'name': item_name, 'ranked': o['ranked'] if o else [],
                          'ts': o['ts'] if o else None,
                          'wishers': [members[c]['name'] for c, w in wishes.items() if w.get(key) == item_id and c in members]})
        bosses.append({'key': key, 'name': name, 'drops': drops})

    cur.execute("SELECT l.ts, l.charid, l.data, l.event FROM world_bot_log l FORCE INDEX (category_ts) "
                "WHERE l.category IN ('endgame', 'linkshell') AND l.event IN ('ls_loot_awarded', 'ls_loot_unclaimed') "
                "AND l.charid IN (%s) ORDER BY l.ts DESC, l.id DESC LIMIT 40" % marks, ids)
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
PLAN_NAMES = {0: "Leader's pick", 1: 'NM hunt', 2: 'HNM', 3: 'KSNM', 4: 'Dynamis', 5: 'Sky', 6: 'ZNM'}  # endgame.PLAN_NAMES
BANK_ACCOUNTS = (('gil', 'GIL'), ('bills', 'BILLS'), ('coins', 'COINS'), ('shells', 'SHELLS'))

_sky_pop_item_ids = None
SKY_POP_DEF = [
    ('Byakko', 'gem_of_the_west', 'autumnstone', 'seal_of_byakko'),
    ('Genbu',  'gem_of_the_north', 'winterstone', 'seal_of_genbu'),
    ('Seiryu', 'gem_of_the_east', 'springstone', 'seal_of_seiryu'),
    ('Suzaku', 'gem_of_the_south', 'summerstone', 'seal_of_suzaku'),
]
SKY_TRIGGER_DEF = [
    ('Chunk of Diorite', 'chunk_of_diorite'),
    ("Ro'Maeve Spring Water", 'ro_maeve_spring_water'),
    ('Curtana', 'curtana'),
]


def _resolve_sky_pop_ids(cur):
    global _sky_pop_item_ids
    if _sky_pop_item_ids is not None:
        return _sky_pop_item_ids
    keys = set()
    for _, g, s, sl in SKY_POP_DEF:
        keys.update((g, s, sl))
    for _, tk in SKY_TRIGGER_DEF:
        keys.add(tk)
    out = {}
    for k in keys:
        cur.execute('SELECT itemid FROM item_basic WHERE name = ? LIMIT 1', (k,))
        row = cur.fetchone()
        if not row and k == 'ro_maeve_spring_water':
            cur.execute("SELECT itemid FROM item_basic WHERE name LIKE '%%spring_water%%' LIMIT 1")
            row = cur.fetchone()
        if row:
            out[k] = int(row[0])
    _sky_pop_item_ids = out
    return out


def _pop_vault(cur, ls_id, allies, members):
    ids = _resolve_sky_pop_ids(cur)
    if not ids:
        return None
    ls_ids = [ls_id] + [a['id'] for a in allies]
    var_names = []
    for sid in ls_ids:
        for iid in ids.values():
            var_names.append('WB_LSPV_%d_%d' % (sid, iid))
            var_names.append('WB_LSPVF_%d_%d' % (sid, iid))
    vals = {}
    for i in range(0, len(var_names), 400):
        chunk = var_names[i:i + 400]
        cur.execute('SELECT name, value FROM server_variables WHERE name IN (%s)' % ','.join('?' * len(chunk)), tuple(chunk))
        vals.update(dict(cur.fetchall()))
    name_by_cid = {m['charid']: m['name'] for m in members}

    def count_and_farmer(item_key):
        iid = ids.get(item_key)
        if not iid:
            return 0, None
        total, farmer = 0, None
        for sid in ls_ids:
            total += max(0, int(vals.get('WB_LSPV_%d_%d' % (sid, iid), 0) or 0))
            fc = int(vals.get('WB_LSPVF_%d_%d' % (sid, iid), 0) or 0)
            if fc and farmer is None:
                farmer = name_by_cid.get(fc)
        return total, farmer

    gods = []
    seals_ready = 0
    for gname, gkey, skey, slkey in SKY_POP_DEF:
        gc, _ = count_and_farmer(gkey)
        sc, _ = count_and_farmer(skey)
        slc, _ = count_and_farmer(slkey)
        if slc > 0:
            seals_ready += 1
        gods.append({'name': gname, 'gem_count': gc, 'stone_count': sc, 'seal_count': slc, 'ready': gc > 0 and sc > 0})
    triggers = []
    for label, tkey in SKY_TRIGGER_DEF:
        tc, tf = count_and_farmer(tkey)
        triggers.append({'name': label, 'count': tc, 'farmer': tf})
    return {'gods': gods, 'triggers': triggers, 'seals_ready': seals_ready, 'kirin_ready': seals_ready == 4}


# ZNMs (worldbots_endgame.lua ZNM_LIST / Z.GIVES): each chain's tiers - the
# ZNMs, and the seal (key item) its trophy turns into at Sanraku. Three tier 3
# seals open the tier 4; the three tier 4 seals are Pandemonium Warden's.
ZNM_SEALS = {
    'Maroon': 998, 'Apple Green': 999, 'Charcoal Grey': 1000, 'Deep Purple': 1001, 'Chestnut': 1002,
    'Lilac': 1003, 'Cerise': 1004, 'Salmon': 1005, 'Purplish Grey': 1006, 'Gold': 1007,
    'Copper': 1008, 'Bright Blue': 1009, 'Pine Green': 1010, 'Amber': 1011, 'Fallow': 1012,
    'Taupe': 1013, 'Sienna': 1014, 'Lavender': 1015,
}
ZNM_CHAINS = [
    ('Tinnin', [
        (1, [('Vulpangue', 'Maroon'), ('Chamrosh', 'Maroon'), ('Cheese Hoarder Gigiroon', 'Maroon')]),
        (2, [('Iriz Ima', 'Apple Green'), ('Lividroot Amooshah', 'Apple Green'), ('Iriri Samariri', 'Apple Green')]),
        (3, [('Armed Gears', 'Charcoal Grey'), ('Gotoh Zha the Redolent', 'Deep Purple'), ('Dea', 'Chestnut')]),
        (4, [('Tinnin', 'Lilac')]),
    ]),
    ('Sarameya', [
        (1, [('Brass Borer', 'Cerise'), ('Claret', 'Cerise'), ('Ob', 'Cerise')]),
        (2, [('Anantaboga', 'Salmon'), ('Reacton', 'Salmon'), ('Dextrose', 'Salmon')]),
        (3, [('Nosferatu', 'Purplish Grey'), ('Khromasoul Bhurborlor', 'Gold'), ('Achamoth', 'Copper')]),
        (4, [('Sarameya', 'Bright Blue')]),
    ]),
    ('Tyger', [
        (1, [('Velionis', 'Pine Green'), ("Lil' Apkallu", 'Pine Green'), ('Chigre', 'Pine Green')]),
        (2, [('Wulgaru', 'Amber'), ('Zareehkl the Jubilant', 'Amber'), ('Verdelet', 'Amber')]),
        (3, [('Mahjlaef the Paintorn', 'Fallow'), ('Experimental Lamia', 'Taupe'), ('Nuhn', 'Sienna')]),
        (4, [('Tyger', 'Lavender')]),
    ]),
]


def _key_items_held(blob, ids):
    """Which of these key item ids a chars.keyitems blob holds (8 tables of a
    512-bit owned list then a 512-bit seen list - mmo.h keyitems_table_t)."""
    blob = bytes(blob or b'')
    out = set()
    for k in ids:
        table, idx = divmod(k, 512)
        off = table * 128 + idx // 8
        if off < len(blob) and (blob[off] >> (idx % 8)) & 1:
            out.add(k)
    return out


def _znm_progress(cur, ls_id, members):
    """Seals held by the members, chain by chain, and the linkshell's ZNM kills -
    how close it is to Pandemonium Warden (whose pop takes the three tier 4 seals)."""
    ids = [m['charid'] for m in members]
    held = {}
    if ids:
        cur.execute('SELECT charid, keyitems FROM chars WHERE charid IN (%s)' % ','.join('?' * len(ids)), tuple(ids))
        for cid, blob in cur.fetchall():
            held[cid] = _key_items_held(blob, ZNM_SEALS.values())
    names = {m['charid']: m['name'] for m in members}

    def holders(seal):
        return sorted(names.get(c, '?') for c, ks in held.items() if ZNM_SEALS[seal] in ks)

    kills = {}
    cur.execute('SELECT name FROM linkshells WHERE linkshellid = ?', (ls_id,))
    row = cur.fetchone()
    if row:
        prefix = "%s's " % row[0]
        cur.execute("SELECT message FROM world_bot_log FORCE INDEX(category_ts) WHERE category = 'endgame'"
                    " AND event = 'ls_event_ended' AND message LIKE ?", (prefix + '% ended: took %',))
        for (message,) in cur.fetchall():
            nm = (message or '').split(' ended: took ', 1)[-1].strip()
            kills[nm.lower()] = kills.get(nm.lower(), 0) + 1

    chains, tops = [], []
    for chain, tiers in ZNM_CHAINS:
        out_tiers = []
        for tier, nms in tiers:
            seals = []
            for _, seal in nms:
                if seal not in [x['name'] for x in seals]:
                    h = holders(seal)
                    seals.append({'name': seal, 'holders': len(h), 'who': h[:6]})
            out_tiers.append({'tier': tier,
                              'nms': [{'name': n, 'kills': kills.get(n.lower(), 0)} for n, _ in nms],
                              'seals': seals})
        # (one member with all three tier 3 seals can call the tier 4 out)
        t3 = [ZNM_SEALS[s] for _, s in tiers[2][1]]
        sets = sum(1 for ks in held.values() if all(k in ks for k in t3))
        top = tiers[3][1][0][1]
        tops.append(top)
        chains.append({'name': chain, 'tiers': out_tiers, 't4_sets': sets})
    pw_ids = [ZNM_SEALS[t] for t in tops]
    pw_sets = sum(1 for ks in held.values() if all(k in ks for k in pw_ids))
    pw = {'seals': [{'name': t, 'holders': len(holders(t))} for t in tops],
          'sets': pw_sets, 'have': sum(1 for t in tops if holders(t)), 'open': False}
    return {'chains': chains, 'pw': pw}


def _load_live_event(ls_id):
    try:
        with open(LIVE_EVENTS_PATH, 'r', encoding='utf-8') as f:
            data = json.load(f)
        if time.time() - (data.get('ts') or 0) > 180:
            return None
        ev = (data.get('events') or {}).get(str(ls_id))
        if isinstance(ev, dict):
            if not isinstance(ev.get('roster'), list):
                ev['roster'] = []
            if not isinstance(ev.get('target_gear'), list):
                ev['target_gear'] = []
            else:
                for g in ev['target_gear']:
                    if isinstance(g, dict) and not isinstance(g.get('want'), list):
                        g['want'] = []
        return ev
    except Exception:
        return None


def _unpack_mains(packed):
    out = []
    while packed > 0:
        if packed % 32:
            out.append(bots_module._abbr(packed % 32))
        packed //= 32
    return out


# Its raid window (worldbots_tz.lua, published by worldbots_endgame.lua
# postSessions): server time (UK) and its members' own, and which crowd.
REGION_NAMES = {0: 'EU', 1: 'EU', 9: 'JP', 10: 'Oceania', 8: 'SE Asia', -3: 'South America', 3: 'Gulf', 11: 'NZ', 5: 'South Asia'}


def _hhmm(hour):
    hour = hour % 24
    return '%02d:%02d' % (int(hour), int(round((hour % 1) * 60)) % 60)


def raid_window(start10, length, tz50):
    if not start10 and not length:
        return None
    start  = (start10 or 0) / 10.0
    length = length or 0
    offset = (tz50 or 50) - 50
    region = REGION_NAMES.get(offset) or ('NA' if -8 <= offset <= -5 else 'other')
    return {'start': _hhmm(start), 'end': _hhmm(start + length), 'hours': length, 'offset': offset, 'region': region,
            'local_start': _hhmm(start + offset), 'local_end': _hhmm(start + length + offset)}


_RELIC_NAMES = {
    15070: 'Aegis', 18264: 'Spharai', 18270: 'Mandau', 18276: 'Excalibur',
    18282: 'Ragnarok', 18288: 'Guttler', 18294: 'Bravura', 18300: 'Gungnir',
    18306: 'Apocalypse', 18312: 'Kikoku', 18318: 'Amanomurakumo', 18324: 'Mjollnir',
    18330: 'Claustrum', 18336: 'Annihilator', 18342: 'Gjallarhorn', 18348: 'Yoichinoyumi',
}
_RELIC_STAGE_COSTS = [15, 40, 90, 180, 320]


def _endgame(cur, ls_id, members, shells):
    """Adds each member's endgame fields (hnm, mains, best main level, standing,
    called) and returns the linkshell's (bank, event, allies, counts)."""
    now = int(time.time())
    names = ['WB_LS_%d_%s' % (ls_id, k) for _, k in BANK_ACCOUNTS] + \
            ['WB_LS_%d_%s' % (ls_id, k) for k in ('EVT', 'EVT_AT', 'EVT_TGT', 'EVT_ALLY',
                                                  'SESS1_AT', 'SESS1_PLAN', 'SESS2_AT', 'SESS2_PLAN', 'SESS_AT',
                                                  'SESS1_TGT', 'EGKS', 'EGDYN', 'WIN_START', 'WIN_LEN', 'WIN_TZ',
                                                  'REL_CID', 'REL_ITEM', 'REL_STG', 'REL_DONE')] + \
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

    kind = v.get('WB_LS_%d_EVT' % ls_id, 0)
    live = _load_live_event(ls_id)
    live_roster_ids = {r.get('charid') for r in (live.get('roster') or []) if isinstance(r, dict)} if live else set()

    # Each member's job levels: its endgame jobs are its mains at ENDGAME_LEVEL+
    # (what the leader can field it on - worldbots_endgame.lua candidates), not
    # whatever it happens to be levelling right now.
    levels = {}
    ids = [m['charid'] for m in members]
    if ids:
        cols = bots_module.JOB_COLUMNS
        cur.execute('SELECT charid, %s FROM char_jobs WHERE charid IN (%s)'
                    % (', '.join('`%s`' % c for c in cols), ','.join('?' * len(ids))), ids)
        for row in cur.fetchall():
            levels[row[0]] = {bots_module._abbr(i + 1): (lv or 0) for i, lv in enumerate(row[1:])}

    for m in members:
        c = m['charid']
        m['hnm'] = v.get('WB_LSH_%d' % c, 0) == 1
        m['mains'] = _unpack_mains(v.get('WB_MAINS_%d' % c, 0))
        m['mains_level'] = v.get('WB_MLV_%d' % c, 0)
        lv = levels.get(c, {})
        mains = [{'abbr': j, 'level': lv.get(j, 0)} for j in m['mains']]
        m['eg_jobs'] = sorted([j for j in mains if j['level'] >= ENDGAME_LEVEL], key=lambda j: -j['level'])
        # (none yet: the main it's furthest along, to show what it's working towards)
        m['best_main'] = max(mains, key=lambda j: j['level']) if mains else None
        if live_roster_ids:
            m['called'] = c in live_roster_ids
        elif kind > 0 or live:
            m['called'] = v.get('WB_LSC_%d' % c, 0) > 0
        else:
            m['called'] = False
        m['days_in'] = int(max(0, now - (m['joined'] or now)) // 86400)
        m['events_attended'] = v.get('WB_LSA_%d' % c, 0)
        m['standing'] = round(max(0, now - (m['joined'] or now)) / 86400 + 2 * m['events_attended'], 1)

    event = None
    if kind or live:
        ally = v.get('WB_LS_%d_EVT_ALLY' % ls_id, 0)
        event = {'type': EVENT_NAMES.get(kind, 'Event'), 'at': v.get('WB_LS_%d_EVT_AT' % ls_id, 0),
                 'target': v.get('WB_LS_%d_EVT_TGT' % ls_id, 0),
                 'ally': shells[ally]['name'] if ally in shells else None,
                 'called': sum(1 for m in members if m['called'])}
        if live:
            event.update({
                'name': live.get('name') or event['type'],
                'phase': live.get('phase'),
                'zone_name': live.get('zone_name'),
                'muster_zone_name': live.get('muster_zone_name'),
                'ally': live.get('ally_name') or event['ally'],
                'gathered': live.get('gathered'),
                'roster': live.get('roster') or [],
                'target_gear': live.get('target_gear') or [],
                'called': len(live.get('roster') or []) or event['called'],
            })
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
    window = raid_window(v.get('WB_LS_%d_WIN_START' % ls_id), v.get('WB_LS_%d_WIN_LEN' % ls_id), v.get('WB_LS_%d_WIN_TZ' % ls_id))
    tgt = v.get('WB_LS_%d_SESS1_TGT' % ls_id, 0)
    if nights and 0 < tgt <= len(ENDGAME_NMS):
        nights[0]['target'] = ENDGAME_NMS[tgt - 1][0]
    bank_dict = {name: v.get('WB_LS_%d_%s' % (ls_id, key), 0) for name, key in BANK_ACCOUNTS}
    rel_cid = v.get('WB_LS_%d_REL_CID' % ls_id, 0)
    rel_item = v.get('WB_LS_%d_REL_ITEM' % ls_id, 0)
    rel_stg = v.get('WB_LS_%d_REL_STG' % ls_id, 0)
    rel_done = v.get('WB_LS_%d_REL_DONE' % ls_id, 0)
    relic_project = None
    if rel_cid > 0 and rel_item > 0:
        m_by_id = {m['charid']: m['name'] for m in members}
        next_cost = _RELIC_STAGE_COSTS[min(rel_stg, len(_RELIC_STAGE_COSTS) - 1)]
        curr_have = (bank_dict.get('bills', 0) + bank_dict.get('coins', 0) + bank_dict.get('shells', 0))
        relic_project = {
            'charid': rel_cid,
            'member_name': m_by_id.get(rel_cid, 'Member #%d' % rel_cid),
            'item_id': rel_item,
            'item_name': _RELIC_NAMES.get(rel_item, 'Relic Weapon'),
            'stage': rel_stg,
            'next_cost': next_cost,
            'currency_have': curr_have,
            'completed': rel_done,
        }
    elif rel_done > 0:
        relic_project = {'completed': rel_done}
    return {
        'bank': bank_dict,
        'relic_project': relic_project,
        'event': event,
        'pop_vault': _pop_vault(cur, ls_id, allies, members),
        'znm': _znm_progress(cur, ls_id, members),
        'nights': nights,
        'raid_window': window,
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


WORLD_EVENT_PATH = os.path.join(os.path.dirname(LIVE_EVENTS_PATH), 'world_event.json')


@linkshells.route('/api/world-event')
def api_world_event():
    """Active modular seasonal / weekly mini world event (worldbots_events.lua)."""
    try:
        with open(WORLD_EVENT_PATH, 'r', encoding='utf-8') as f:
            data = json.load(f)
        return jsonify(data)
    except Exception:
        return jsonify({'ts': int(time.time()), 'season': 1, 'ends_at': 0, 'event': None})


@linkshells.route('/api/endgame/hnm-windows')
def api_endgame_hnm_windows():
    """Live King HNM / Sky / Sea spawn windows + active linkshell rivalries & races."""
    def load(cur):
        names = ['WB_EGNM_%d_%s' % (i, k) for i in range(1, len(ENDGAME_NMS) + 1) for k in ('ST', 'DUE')]
        cur.execute('SELECT name, value FROM server_variables WHERE name IN (%s)' % ','.join('?' * len(names)), tuple(names))
        v = dict(cur.fetchall())

        # Active live events by boss key so we can show who is actively camping/fighting it.
        active_by_key = {}
        try:
            with open(LIVE_EVENTS_PATH, 'r', encoding='utf-8') as f:
                ldata = json.load(f)
            if time.time() - (ldata.get('ts') or 0) <= 180:
                for lsid_s, ev in (ldata.get('events') or {}).items():
                    k = ev.get('key')
                    if k:
                        ls_id = int(lsid_s)
                        active_by_key.setdefault(k, []).append({
                            'ls_id': ls_id,
                            'name': linkshell_name(ls_id),
                            'color': linkshell_color(cur, ls_id),
                            'phase': ev.get('phase', 'prepping'),
                            'roster_count': len(ev.get('roster')) if isinstance(ev.get('roster'), list) else 0,
                        })
        except Exception:
            pass

        windows = []
        for idx, (nm_name, nm_zone, nm_hq, _) in enumerate(ENDGAME_NMS, 1):
            st = NM_STATES.get(v.get('WB_EGNM_%d_ST' % idx, 0), 'unknown')
            due = v.get('WB_EGNM_%d_DUE' % idx) or None
            nm_key = nm_name.lower().replace(' ', '_').replace("'", '')
            windows.append({
                'key': nm_key,
                'name': nm_hq if st == 'hq' and nm_hq else nm_name,
                'zone': nm_zone or '',
                'state': st,
                'due': due,
                'campers': active_by_key.get(nm_key, []),
            })
        # Sort: up/hq first, then due soonest, then rest
        order = {'hq': 0, 'up': 1, 'due': 2, 'ph': 3, 'unknown': 4}
        windows.sort(key=lambda w: (order.get(w['state'], 5), w['due'] or 9999999999, w['name']))

        # Recent HNM/NM races between rival linkshells (last 48h).
        since = int(time.time()) - 48 * 3600
        cur.execute(
            "SELECT ts, message FROM world_bot_log WHERE event = 'ls_race' AND ts >= ? ORDER BY id DESC LIMIT 12",
            (since,),
        )
        races = [{'ts': int(ts), 'message': msg} for ts, msg in cur.fetchall()]
        return {'now': int(time.time()), 'windows': windows, 'races': races}

    return jsonify(_with_cursor(load))


@linkshells.route('/api/endgame/kills')
def api_endgame_kills():
    """Recent Boss Kill Recap cards (endgame event wins + their loot council drops)."""
    def load(cur):
        since = int(time.time()) - 7 * 86400
        cur.execute(
            "SELECT id, ts, message, data FROM world_bot_log "
            "WHERE event = 'ls_event_ended' AND ts >= ? "
            "AND (message LIKE '%took %' OR message LIKE '%battlefield is over%' OR message LIKE '%currency into the bank%') "
            "ORDER BY id DESC LIMIT 20",
            (since,),
        )
        raw_kills = cur.fetchall()
        cur.execute(
            "SELECT ts, charid, message, data FROM world_bot_log "
            "WHERE event = 'ls_loot' AND ts >= ? ORDER BY id DESC LIMIT 80",
            (since,),
        )
        loot_rows = []
        for ts, cid, msg, data in cur.fetchall():
            try:
                d = json.loads(data) if data else {}
            except ValueError:
                d = {}
            loot_rows.append({'ts': int(ts), 'charid': cid, 'message': msg, 'ls': d.get('linkshell'), 'item': d.get('item_name') or d.get('item')})

        cards = []
        for _, ts, msg, data in raw_kills:
            try:
                d = json.loads(data) if data else {}
            except ValueError:
                d = {}
            ls_id = int(d.get('linkshell') or 0)
            drops = [l for l in loot_rows if (ls_id and l['ls'] == ls_id) and abs(l['ts'] - ts) <= 600][:6]
            cards.append({
                'ts': int(ts),
                'ls_id': ls_id,
                'ls_name': linkshell_name(ls_id) if ls_id else '',
                'ls_color': linkshell_color(cur, ls_id) if ls_id else '',
                'message': msg,
                'key': d.get('key', ''),
                'members': d.get('members', 0),
                'drops': [{'message': l['message'], 'charid': l['charid']} for l in drops],
            })
        return {'kills': cards[:12]}

    return jsonify(_with_cursor(load))


_raid_cheers = {}  # "lsId:eventKey" -> count


@linkshells.route('/api/endgame/cheers')
def api_endgame_cheers():
    return jsonify({'cheers': dict(_raid_cheers)})


@linkshells.route('/api/endgame/cheer', methods=['POST'])
def api_endgame_cheer():
    from flask import request as req
    body = req.get_json(silent=True) or {}
    ls_id = int(body.get('ls_id') or 0)
    ev_key = str(body.get('key') or 'event')[:40]
    if ls_id <= 0:
        return jsonify({'error': 'missing ls_id'}), 400
    k = f'{ls_id}:{ev_key}'
    _raid_cheers[k] = _raid_cheers.get(k, 0) + 1
    if len(_raid_cheers) > 200:
        _raid_cheers.clear()
        _raid_cheers[k] = 1
    return jsonify({'key': k, 'count': _raid_cheers[k]})
