"""
Battle log for the live view (watch.html): turns the combat records a watched
bot's snapshot carries ("battle" - captured engine-side from the packets the
game would have sent its client, src/map/utils/botwatch.cpp) into the lines
the in-game log would print:

    Andromeda hits the Goblin Thug for 45 points of damage.
    Andromeda uses Raging Fists. The Goblin Thug takes 210 points of damage.
    Goblin Thug casts Cure. Goblin Thug recovers 30 HP.

Message wording comes from the message ids' templates documented in
src/map/enums/msg_basic.h (read once); names of weapon skills, spells, job
abilities, monster skills, items and status effects from the database.

Also makes the bot's "thoughts" readable: zone and zone-line ids become
zone names (humanize_thought).
"""

import os
import re

_HEADER = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..', 'src', 'map', 'enums', 'msg_basic.h')
_LINE_RE = re.compile(r'^\s*\w+\s*=\s*(\d+)\s*,\s*//\s*(.+?)\s*$')
_LUA_ENUM = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..', 'scripts', 'enum', 'msg.lua')
_LUA_LINE_RE = re.compile(r'^\s*\w+\s*=\s*(\d+)\s*,\s*--\s*(.+?)\s*$')

_templates = None  # message id -> template text
_names     = None  # kind -> {id: name}

# ActionCategory (src/map/enums/action/category.h)
CAT_WS, CAT_MAGIC, CAT_ITEM, CAT_ABILITY = 3, 4, 5, 6
CAT_WS_START, CAT_MAGIC_START, CAT_ITEM_START, CAT_ABILITY_START = 7, 8, 9, 10
CAT_MOBSKILL, CAT_RANGED_START, CAT_PETSKILL, CAT_DANCE, CAT_RUNE = 11, 12, 13, 14, 15
_START_CATS = (CAT_WS_START, CAT_MAGIC_START, CAT_ITEM_START, CAT_ABILITY_START, CAT_RANGED_START)


# Where msg_basic.h's comment leaves out what the client prints (the client
# fills these in from its own message table).
# <amount2> = the message's second number. The chains are sent (points, chain
# number) - charutils.cpp - but read chain number first.
_TEMPLATE_FIXES = {
    565: '<target> obtains <amount> gil.',  # gil shared out after a kill (charutils.cpp)
    419: '<target> learns <spell>!',        # a Blue Mage's new spell (blueutils.cpp) - the header has "(nullptr)"
    34:  '<player> does not have enough MP to cast <spell>.',  # (the header: "(nullptr)" for the spell)
    35:  '<player> lacks the ninja tools to cast <spell>.',
    253: 'EXP chain #<amount2>! <player> gains <amount> experience points.',
    372: 'Limit chain #<amount2>! <player> gains <amount> limit points.',
    735: 'Capacity chain #<amount2>! <player> gains <amount> capacity points.',
    # The header writes ".." where the client fills in the ability's name or a
    # number (Curing Waltz: "uses .. <target> recovers .. HP.").
    # Sent with the killer as the actor and the one who fell as the target
    # ("Lyna was defeated by the Tundra Tiger", not the other way round).
    97:  '<target> was defeated by <attacker>.',
    14:  "<player>'s attack is countered by <target>. <amount> of <player>'s shadows absorbs the damage and disappears.",
    31:  "<amount> of <target>'s shadows absorb the damage and disappear.",
    79:  'Debug: <target> uses Double Attack (<amount>%).',
    80:  'Debug: <target> uses Triple Attack (<amount>%).',
    100: '<player> uses <ability>.',
    101: '<player> uses <ability>.',
    102: '<player> uses <ability>. <target> recovers <amount> HP.',
    103: '<player> uses <ability>. <target> recovers <amount> HP.',
    108: "<player> uses <ability>. The pet's powers increase!",
    109: "<mob> uses <ability>. The pet's powers increase!",
    136: "<player> uses <ability>. <target> is now under <player>'s control.",
    137: '<player> uses <ability>. <player> fails to charm <target>.',
    255: 'DEBUG: <amount>% chance of success.',
    317: '<player> uses <ability>. <target> takes <amount> points of damage.',
    324: '<player> uses <ability>, but misses <target>.',
    420: '<player> uses <ability>. The total comes to <amount>! <target> receives the effect of <ability>.',
    421: '<target> receives the effect of <ability>.',
    422: '<player> uses <ability>. The total comes to <amount>! No effect on <target>.',
    424: '<player> uses Double-Up. The total for <ability> increases to <amount>! <target> receives the effect of <ability>.',
    425: '<player> uses Double-Up. The total for <ability> increases to <amount>! No effect on <target>.',
    426: '<player> uses Double-Up. Bust! <target> loses the effect of <ability>.',
    427: '<target> loses the effect of <ability>.',
    525: '<ability> can only be performed during battle.',
    603: 'Additional effect: Treasure Hunter effectiveness against <target> increases to <amount>.',
    606: "<target> absorbs <player>'s counter. <target> recovers <amount> HP.",
}


def _load_templates():
    global _templates
    if _templates is None:
        _templates = {}
        try:
            with open(_HEADER, encoding='utf-8', errors='ignore') as f:
                for line in f:
                    m = _LINE_RE.match(line)
                    if m:
                        _templates.setdefault(int(m.group(1)), m.group(2))
        except OSError:
            pass

        # scripts/enum/msg.lua's xi.msg.basic documents more of them (204 "is
        # no longer <status>"...): fills the header's gaps.
        try:
            with open(_LUA_ENUM, encoding='utf-8', errors='ignore') as f:
                inside = False
                for line in f:
                    if line.startswith('xi.msg.basic ='):
                        inside = True
                    elif inside and line.startswith('}'):
                        break
                    elif inside:
                        m = _LUA_LINE_RE.match(line)
                        if m:
                            _templates.setdefault(int(m.group(1)), m.group(2))
        except OSError:
            pass

        _templates.update(_TEMPLATE_FIXES)
    return _templates


# Status effects as the game words "<target> is <status>" / "is no longer
# <status>" (status_effects ids). Others fall back to their name ("is no
# longer affected by Bio").
STATUS_ADJECTIVES = {
    1: 'weakened', 2: 'asleep', 3: 'poisoned', 4: 'paralyzed', 5: 'blinded', 6: 'silenced', 7: 'petrified',
    8: 'diseased', 9: 'cursed', 10: 'stunned', 11: 'bound', 12: 'weighed down', 13: 'slowed', 14: 'charmed',
    15: 'doomed', 16: 'amnesic', 17: 'charmed', 19: 'asleep', 20: 'cursed', 21: 'addled', 22: 'intimidated',
    28: 'terrorized', 29: 'mute', 31: 'plagued', 193: 'asleep',
}

# xi::SkillType (build/generated/data/enums/skill_type.h) as the game names them.
SKILL_NAMES = {
    1: 'Hand-to-Hand', 2: 'Dagger', 3: 'Sword', 4: 'Great Sword', 5: 'Axe', 6: 'Great Axe', 7: 'Scythe',
    8: 'Polearm', 9: 'Katana', 10: 'Great Katana', 11: 'Club', 12: 'Staff', 22: 'Automaton Melee',
    23: 'Automaton Archery', 24: 'Automaton Magic', 25: 'Archery', 26: 'Marksmanship', 27: 'Throwing',
    28: 'Guarding', 29: 'Evasion', 30: 'Shield', 31: 'Parrying', 32: 'Divine Magic', 33: 'Healing Magic',
    34: 'Enhancing Magic', 35: 'Enfeebling Magic', 36: 'Elemental Magic', 37: 'Dark Magic', 38: 'Summoning Magic',
    39: 'Ninjutsu', 40: 'Singing', 41: 'String Instrument', 42: 'Wind Instrument', 43: 'Blue Magic',
    44: 'Geomancy', 45: 'Handbell', 48: 'Fishing', 49: 'Woodworking', 50: 'Smithing', 51: 'Goldsmithing',
    52: 'Clothcraft', 53: 'Leathercraft', 54: 'Bonecraft', 55: 'Alchemy', 56: 'Cooking', 57: 'Synergy',
    58: 'Chocobo Riding', 59: 'Chocobo Digging',
}

# Skill messages (charutils / synthutils): the skill by id, the amount in tenths or a level.
SKILL_MESSAGES = {
    38:  "{who}'s {skill} skill rises {tenths} points.",
    53:  "{who}'s {skill} skill reaches level {level}.",
    310: "{who}'s {skill} skill drops {tenths} points!",
}

# Name placeholders a plain battle message (0x029 / 0x02D) fills from its data:
# the first data value is then that thing's id, and a number comes from the second.
_NAME_KINDS = (('<item>', 'item'), ('<name of item>', 'item'), ('<spell>', 'spell'),
               ('<ability>', 'ability'), ('<skill>', 'ws'))


_ROMAN = re.compile(r'^(i{1,3}|iv|vi{0,3}|ix|x)$')   # cure_ii -> Cure II, not Cure Ii
_UPPER_WORDS = {'hp', 'mp', 'tp', 'uc'}             # mp_drainkiss -> MP Drainkiss
_SMALL_WORDS = {'of', 'on', 'the'}                  # gates_of_hades -> Gates of Hades


def _label(raw):
    out = []
    for i, w in enumerate((raw or '').replace('_', ' ').split()):
        low = w.lower()
        if low in _UPPER_WORDS or (i > 0 and _ROMAN.match(low)):
            out.append(w.upper())
        elif i > 0 and low in _SMALL_WORDS:
            out.append(low)
        else:
            out.append(w[:1].upper() + w[1:])
    return ' '.join(out)


def _load_names(cur):
    global _names
    if _names is None:
        names = {}
        queries = {
            'ws':       'SELECT weaponskillid, name FROM weapon_skills',
            'spell':    'SELECT spellid, name FROM spell_list',
            'ability':  'SELECT abilityId, name FROM abilities',
            'mobskill': 'SELECT mob_skill_id, mob_skill_name FROM mob_skills',
            'item':     'SELECT itemid, name FROM item_basic',
            'status':   'SELECT id, name FROM status_effects',
        }
        for kind, sql in queries.items():
            try:
                cur.execute(sql)
                names[kind] = {int(r[0]): _label(r[1]) for r in cur.fetchall() if r[1]}
            except Exception:
                names[kind] = {}
        _names = names
    return _names


def _action_kind(cmd):
    if cmd in (CAT_WS, CAT_WS_START):
        return 'ws'
    if cmd in (CAT_MAGIC, CAT_MAGIC_START):
        return 'spell'
    if cmd in (CAT_ITEM, CAT_ITEM_START):
        return 'item'
    if cmd in (CAT_ABILITY, CAT_ABILITY_START, CAT_DANCE, CAT_RUNE, CAT_PETSKILL):
        return 'ability'
    if cmd == CAT_MOBSKILL:
        return 'mobskill'
    return None


def _who(name, entity_id=0, friendly=False):
    """As the game names it: monsters get 'the' ('the Goblin Thug');
    adventurers and their pets - an automaton, a wyvern (friendly: the
    record's af/tf/f flag) - don't."""
    if not name:
        return 'someone'
    return 'the ' + name if (entity_id or 0) >= 0x1000000 and not friendly else name


_ACTOR_RE = re.compile(r'<(?:attacker|caster|player|user|entity|actor|mob|defender)>')


def _fill(template, actor, target, amount, action, status, amount2=None, status_id=None):
    """Fills a msg_basic.h template. The first number placeholder takes
    amount; a second (rare: 'from # to #') takes amount2."""
    # Articles come with the names (_who); the template's own "The <x>" goes.
    text = re.sub(r'\b[Tt]he (?=<)', '', template)
    # Two characters named the same way and no <target> ("<entity> uses
    # <ability> on <entity>." - Provoke): the second is the target, not the
    # actor again ("Noctis uses Provoke on Noctis").
    if '<target>' not in text and '<defender>' in text and '<attacker>' in text:
        text = text.replace('<defender>', '<target>')  # (spikes: "Striking <defender>'s armor causes <attacker> to...")
    elif '<target>' not in text:
        found = list(_ACTOR_RE.finditer(text))
        if len(found) >= 2:
            last = found[-1]
            text = text[:last.start()] + '<target>' + text[last.end():]
    for ph in ('<attacker>', '<caster>', '<player>', '<user>', '<entity>', '<actor>', '<mob>', '<defender>'):
        text = text.replace(ph, actor)
    text = text.replace('<target>', target)
    for ph in ('<ability>', '<skill>', '<spell>', '<item>', '<name of item>'):
        text = text.replace(ph, action)
    # "is <status>" / "is no longer <status>" read as the game prints them,
    # with an adjective ("is no longer stunned"); other statuses go by name.
    adjective = STATUS_ADJECTIVES.get(status_id) if status_id is not None else None
    for lead in ('is no longer ', 'is '):
        for ph in ('<status effect>', '<status>'):
            if lead + ph in text:
                text = text.replace(lead + ph, lead + adjective if adjective else
                                    ('is no longer affected by ' if lead == 'is no longer ' else 'is afflicted with ') + status)
    for ph in ('<status effect>', '<status>'):
        text = text.replace(ph, status)

    # An explicit <amount2> (_TEMPLATE_FIXES) takes the second number; otherwise
    # number placeholders take the first, then the second, in order.
    if '<amount2>' in text:
        text = text.replace('<amount2>', '{:,}'.format(amount2 if amount2 is not None else 0))
        text = text.replace('<amount>', '{:,}'.format(amount))
    numbers = iter(['{:,}'.format(amount), '{:,}'.format(amount2 if amount2 is not None else amount)])
    text = re.sub(r'<amount>|<number>|<n>|<level>|##|(?<!chain )#', lambda m: next(numbers, m.group(0)), text)
    text = re.sub(r'<([^>]+)>', r'\1', text)  # leftover placeholders (rare messages)
    text = text.replace('<br>', ' ').replace('his/her', 'their').replace('him/her', 'them')
    # Each sentence starts with a capital ("... Zack. The Orcish Neckchopper takes ...").
    return re.sub(r'(^|[.!?]\s+)([a-z])', lambda m: m.group(1) + m.group(2).upper(), text)


def _line(message_id, actor, target, value, action, names, value2=None):
    template = _load_templates().get(int(message_id or 0))
    if not template:
        return None
    value = int(value or 0)
    status = names['status'].get(value, 'an effect')
    return _fill(template, actor, target, value, action or 'an action', status, value2, value)


def render(cur, records, bot_id):
    """Snapshot battle records -> [{s, ts, cls, text}], one per printed line.
    cls: battle-self (the bot), battle-ally (other adventurers), battle-foe
    (monsters - and pets, which share their id range)."""
    if not records:
        return []

    names = _load_names(cur)
    out = []
    for rec in records:
        seq, ts = rec.get('s'), rec.get('t')
        actor_id = rec.get('a') or 0
        friendly = bool(rec.get('af'))
        actor = _who(rec.get('an'), actor_id, friendly)
        cls = 'battle-self' if actor_id == bot_id else ('battle-ally' if (0 < actor_id < 0x1000000 or friendly) else 'battle-foe')

        # Skill-ups: data = the skill's id, data2 = the gain in tenths
        # ("Tidus's Great Sword skill rises 0.3 points.") or the new level.
        if rec.get('k') == 'm' and rec.get('msg') in SKILL_MESSAGES:
            skill = SKILL_NAMES.get(int(rec.get('d') or 0), 'combat')
            amount = int(rec.get('d2') or 0)
            fmt = SKILL_MESSAGES[rec.get('msg')]
            text = fmt.format(who=_who(rec.get('tn'), rec.get('tid'), bool(rec.get('tf'))), skill=skill,
                              tenths='{:.1f}'.format(amount / 10.0), level=amount)
            out.append({'s': str(seq), 'ts': ts, 'cls': cls, 'text': text[:1].upper() + text[1:]})
            continue

        if rec.get('k') == 'm':
            # "<player> uses <item>": the first data value is the item's id,
            # so it's named, and any number comes from the second.
            template = _load_templates().get(int(rec.get('msg') or 0)) or ''
            kind = next((k for ph, k in _NAME_KINDS if ph in template), None)
            value, value2, action = rec.get('d'), rec.get('d2'), None
            if kind:
                action = names[kind].get(int(value or 0)) or (names['mobskill'].get(int(value or 0)) if kind == 'ws' else None)
                value, value2 = value2, None
            text = _line(rec.get('msg'), actor, _who(rec.get('tn'), rec.get('tid'), bool(rec.get('tf'))), value, action, names, value2)
            if text:
                out.append({'s': str(seq), 'ts': ts, 'cls': cls, 'text': text})
            continue

        cmd = rec.get('cmd')
        kind = _action_kind(cmd)
        targets = rec.get('tg') or []

        # Start packets carry the spell / skill / item id in the first result's value.
        action_id = rec.get('arg') or 0
        if cmd in _START_CATS and targets and targets[0].get('r'):
            action_id = targets[0]['r'][0][1]
        action = names.get(kind, {}).get(int(action_id)) if kind else None
        if kind == 'ws' and not action:
            action = names['mobskill'].get(int(action_id))

        n = 0
        for target in targets:
            target_name = _who(target.get('n'), target.get('id'), bool(target.get('f')))
            for res in target.get('r') or []:
                # [message, value, miss, proc message, proc value, reaction message, reaction value]
                for message, value in ((res[0], res[1]), (res[3], res[4]), (res[5], res[6])):
                    if not message:
                        continue
                    text = _line(message, actor, target_name, value, action, names)
                    if text:
                        out.append({'s': '{}.{}'.format(seq, n), 'ts': ts, 'cls': cls, 'text': text})
                        n += 1
    return out


# ── Thoughts: names, not ids ─────────────────────────────────────────────────

_LINE_ID_RE = re.compile(r'\b(?:zone )?line (\d{5,})\b')
_ZONE_RE    = re.compile(r'\bzone (\d+)\b')
_ARROW_RE   = re.compile(r'(->\s*)(\d+)\b')


def humanize_thought(text, zone_names, line_dest):
    """'could not reach zone line 808595578' -> 'could not reach the way to
    Jugner Forest'; 'route: zone 2 -> 104' -> 'route: Carpenters' Landing ->
    Jugner Forest'. line_dest: zone line id -> destination zone id (the bot's
    current zone's lines)."""
    def line_name(m):
        dest = line_dest.get(int(m.group(1)))
        return 'the way to {}'.format(zone_names.get(dest, 'another area')) if dest is not None else 'a way out'

    text = _LINE_ID_RE.sub(line_name, text)
    text = _ZONE_RE.sub(lambda m: zone_names.get(int(m.group(1)), 'zone ' + m.group(1)), text)
    return _ARROW_RE.sub(lambda m: m.group(1) + zone_names.get(int(m.group(2)), m.group(2)), text)
