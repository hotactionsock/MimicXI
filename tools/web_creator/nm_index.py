"""Notorious monsters a sponsor can send a bot after (the NM campaign search).

Built once from the zone data the map server loads (data/zones/<zone>/mobs.yaml):
every template typed notorious - not battlefield, event, fished or called mobs,
and not forced-pop ones a bot has no way to pop - with its spawns in an
open-world zone (city, outdoors, dungeon). A "scripted" spawn is kept when the
zone's scripts put it on a respawn timer (Argus and Leech King take turns,
1-2 hours each): only scripted NMs with no timer are forced pops. An NM with several spawn points
(Leaping Lizzy) is one entry; its id is its lowest spawn id, and the map server
counts any spawn point of the same name (botutils::GetBotNMTarget).
"""
import os
import re
import threading

import yaml

_DATA = os.path.normpath(os.path.join(os.path.dirname(__file__), '..', '..', 'data', 'zones'))
_SCRIPTS = os.path.normpath(os.path.join(os.path.dirname(__file__), '..', '..', 'scripts', 'zones'))
_TIMER_CALLS = ('setRespawnTime', 'updateNMSpawnPoint')
_OPEN_WORLD = {'city', 'outdoors', 'dungeon'}
_NOT_HUNTABLE = {'battlefield', 'event', 'fished', 'called'}

_lock = threading.Lock()
_index = None  # [{'id', 'name', 'zone_id', 'zone', 'min', 'max', 'key', 'drops'}]
_items = None  # item id -> {'item_id', 'name', 'key', 'nms': [{nm..., 'chance'}]}
_all = None    # every huntable mob with drops, NMs included ('nm' True/False) - the wishlist's search
_all_items = None  # item id -> as _items, from any of them ('nms' holds mobs, each with 'nm')

# Drop chance words in the zone data, best first (for sorting and labels).
CHANCES = ['always', 'very_common', 'common', 'uncommon', 'rare', 'very_rare', 'super_rare', 'ultra_rare']

try:
    _Loader = yaml.CSafeLoader
except AttributeError:  # no libyaml: slower, same result
    _Loader = yaml.SafeLoader


def _as_list(value):
    if value is None:
        return []
    return value if isinstance(value, list) else [value]


# Drop rates per mille, by chance word (data/enums/drop_rate.yaml).
_RATES = {'always': 1000, 'very_common': 240, 'common': 150, 'uncommon': 100,
          'rare': 50, 'very_rare': 10, 'super_rare': 5, 'ultra_rare': 1}


def _chance_word(per_mille):
    """The chance word nearest a rate (per mille), at or below it."""
    for word in CHANCES:
        if per_mille >= _RATES[word]:
            return word
    return CHANCES[-1]


def _drops_of(template):
    """A template's drop table: [(item name, chance word)]. An entry is one
    item ({chance, item}), or a group dropping one of several ({chance,
    one_of}): a list (equal shares) or {item: weight} - each item's chance is
    the group's times its share (Mee Deggi: always one of Impact Knuckles 95 /
    Ochimusha Kote 5 -> the Kote is "rare")."""
    out = []
    for d in _as_list((template.get('loot') or {}).get('drops')):
        if not isinstance(d, dict):
            continue
        chance = d.get('chance') or 'common'
        if d.get('item'):
            out.append((d['item'], chance))
            continue
        group = d.get('one_of')
        if isinstance(group, list):
            group = {item: 1 for item in group if item}
        if not isinstance(group, dict) or not group:
            continue
        total = sum(w for w in group.values() if isinstance(w, (int, float))) or len(group)
        for item, weight in group.items():
            share = (weight if isinstance(weight, (int, float)) else 1) / total
            out.append((item, _chance_word(_RATES.get(chance, 150) * share)))
    return out


def _timed_by_script(folder):
    """Names of the zone's mobs its scripts put on a respawn timer: a mob script
    of its own that sets one, or a line naming ID.mob.<NAME> that does."""
    zone_dir = None
    if os.path.isdir(_SCRIPTS):
        for d in os.listdir(_SCRIPTS):
            if d.lower() == folder.lower():
                zone_dir = os.path.join(_SCRIPTS, d)
                break
    if zone_dir is None:
        return set()

    timed = set()
    for root, _, files in os.walk(zone_dir):
        for f in files:
            if not f.endswith('.lua'):
                continue
            try:
                text = open(os.path.join(root, f), encoding='utf-8', errors='ignore').read()
            except OSError:
                continue
            if not any(call in text for call in _TIMER_CALLS):
                continue
            if os.path.basename(root) == 'mobs':
                timed.add(f[:-4].lower())  # its own script sets a timer (for itself or a sibling)
            for line in text.splitlines():
                if any(call in line for call in _TIMER_CALLS):
                    for name in re.findall(r'ID\.mob\.([A-Z0-9_]+)', line):
                        timed.add(name.lower())
    return timed


def _build(zone_ids, want_all=False):
    out = []
    for folder in sorted(os.listdir(_DATA)):
        zone_id = zone_ids.get(folder.lower())
        mobs_path = os.path.join(_DATA, folder, 'mobs.yaml')
        zone_path = os.path.join(_DATA, folder, 'zone.yaml')
        if zone_id is None or not os.path.exists(mobs_path) or not os.path.exists(zone_path):
            continue
        with open(zone_path, encoding='utf-8') as f:
            zone = yaml.load(f, Loader=_Loader) or {}
        if not set(_as_list(zone.get('type'))) & _OPEN_WORLD:
            continue
        with open(mobs_path, encoding='utf-8') as f:
            mobs = yaml.load(f, Loader=_Loader) or {}

        nms = {}
        drops = {}
        notorious_of = {}
        timed = None
        for name, t in (mobs.get('templates') or {}).items():
            t = t or {}
            types = set(_as_list(t.get('type')))
            spawn_types = set(_as_list(((t.get('attributes') or {}).get('spawn') or {}).get('type')))
            notorious = 'notorious' in types
            if types & _NOT_HUNTABLE or not (notorious or want_all):
                continue
            if not notorious and ('scripted' in spawn_types or not _drops_of(t)):
                continue  # (an ordinary mob: only ones that spawn by themselves, and drop something)
            if notorious and 'scripted' in spawn_types:
                if timed is None:
                    timed = _timed_by_script(folder)
                if name.lower() not in timed:
                    continue  # a forced pop
            if True:
                nms[name] = None
                notorious_of[name] = notorious
                # Its drop table: [(item name, chance word)].
                drops[name] = _drops_of(t)

        for mob_id, spawn in (mobs.get('spawns') or {}).items():
            spawn = spawn or {}
            name = spawn.get('template')
            if name not in nms or not isinstance(mob_id, int):
                continue
            level = _as_list(spawn.get('level')) or [0, 0]
            lo, hi = int(level[0]), int(level[-1])
            entry = nms[name]
            if entry is None:
                nms[name] = {'id': mob_id, 'name': name.replace('_', ' '), 'zone_id': zone_id,
                             'zone': folder.replace('_', ' ').title(), 'min': lo, 'max': hi,
                             'drops': drops.get(name, []), 'nm': notorious_of.get(name, True)}
            else:
                entry['id'] = min(entry['id'], mob_id)
                entry['min'] = min(entry['min'], lo)
                entry['max'] = max(entry['max'], hi)

        out.extend(e for e in nms.values() if e)

    for e in out:
        e['key'] = e['name'].lower()
    out.sort(key=lambda e: (e['min'], e['name']))
    return out


def index(cur):
    """Every huntable NM (built on first use; restart the site after data changes)."""
    global _index
    with _lock:
        if _index is None:
            cur.execute('SELECT zoneid, name FROM zone_settings')
            zone_ids = {(name or '').lower(): zid for zid, name in cur.fetchall()}
            _index = _build(zone_ids)
        return _index


def all_mobs(cur):
    """Every huntable mob that drops something, NMs included (built on first use)."""
    global _all
    with _lock:
        if _all is None:
            cur.execute('SELECT zoneid, name FROM zone_settings')
            zone_ids = {(name or '').lower(): zid for zid, name in cur.fetchall()}
            _all = _build(zone_ids, want_all=True)
        return _all


def all_items(cur):
    """Every item any huntable mob drops, with the mobs that drop it (NM or not)."""
    global _all_items
    mobs = all_mobs(cur)
    with _lock:
        if _all_items is None:
            names = sorted({item for e in mobs for item, _ in e['drops']})
            ids = {}
            for i in range(0, len(names), 500):
                chunk = names[i:i + 500]
                cur.execute('SELECT itemid, name FROM item_basic WHERE name IN (%s)' % ','.join('?' * len(chunk)), tuple(chunk))
                ids.update({name: item_id for item_id, name in cur.fetchall()})
            built = {}
            for e in mobs:
                for item, chance in e['drops']:
                    item_id = ids.get(item)
                    if item_id is None:
                        continue
                    entry = built.setdefault(item_id, {'item_id': item_id, 'name': _item_label(item), 'key': _item_label(item).lower(), 'nms': []})
                    entry['nms'].append({'id': e['id'], 'name': e['name'], 'zone_id': e['zone_id'], 'zone': e['zone'],
                                         'min': e['min'], 'max': e['max'], 'chance': chance, 'nm': e['nm']})
            for entry in built.values():
                entry['nms'].sort(key=lambda n: (CHANCES.index(n['chance']) if n['chance'] in CHANCES else 99, n['min']))
            _all_items = built
        return _all_items


def search_all_items(cur, query, limit=15, per_item=8):
    """As search_items, from any mob (the wishlist): "shikaree" -> the ring and who drops it."""
    q = ' '.join(str(query or '').lower().replace('_', ' ').split())
    if len(q) < 2:
        return []
    hits = [e for e in all_items(cur).values() if q in e['key']]
    hits.sort(key=lambda e: (not e['key'].startswith(q), e['name']))
    return [{'item_id': e['item_id'], 'name': e['name'], 'nms': e['nms'][:per_item], 'more': max(0, len(e['nms']) - per_item)}
            for e in hits[:limit]]


def drops_any(cur, mob_id, item_id):
    """Does this mob (any of its spawn points' entry, NM or not) drop this item?"""
    entry = all_items(cur).get(item_id)
    return entry is not None and any(n['id'] == mob_id for n in entry['nms'])


def find_any(cur, mob_id):
    for e in all_mobs(cur):
        if e['id'] == mob_id:
            return e
    return None


def _item_label(raw):
    words = (raw or '').replace('_', ' ').split()
    return ' '.join(w[:1].upper() + w[1:] for w in words)


def items(cur):
    """Every item an NM drops, with the NMs that drop it (built on first use)."""
    global _items
    nms = index(cur)
    with _lock:
        if _items is None:
            names = sorted({item for e in nms for item, _ in e['drops']})
            ids = {}
            for i in range(0, len(names), 500):
                chunk = names[i:i + 500]
                cur.execute('SELECT itemid, name FROM item_basic WHERE name IN (%s)' % ','.join('?' * len(chunk)), tuple(chunk))
                ids.update({name: item_id for item_id, name in cur.fetchall()})

            built = {}
            for e in nms:
                for item, chance in e['drops']:
                    item_id = ids.get(item)
                    if item_id is None:
                        continue
                    entry = built.setdefault(item_id, {'item_id': item_id, 'name': _item_label(item), 'key': _item_label(item).lower(), 'nms': []})
                    entry['nms'].append({'id': e['id'], 'name': e['name'], 'zone_id': e['zone_id'], 'zone': e['zone'],
                                         'min': e['min'], 'max': e['max'], 'chance': chance})
            for entry in built.values():
                entry['nms'].sort(key=lambda n: (CHANCES.index(n['chance']) if n['chance'] in CHANCES else 99, n['min']))
            _items = built
        return _items


def search_items(cur, query, limit=15):
    """Items NMs drop whose name contains query ("bounding" -> Bounding Boots),
    each with the NMs that drop it, likeliest first."""
    q = ' '.join(str(query or '').lower().replace('_', ' ').split())
    if len(q) < 2:
        return []
    hits = [e for e in items(cur).values() if q in e['key']]
    hits.sort(key=lambda e: (not e['key'].startswith(q), e['name']))
    return [{k: v for k, v in e.items() if k != 'key'} for e in hits[:limit]]


def drops_item(cur, mob_id, item_id):
    """Does this NM (any of its spawn points' entry) drop this item?"""
    entry = items(cur).get(item_id)
    return entry is not None and any(n['id'] == mob_id for n in entry['nms'])


def search(cur, query, limit=20):
    """NMs whose name contains query, ignoring case ("leaping" -> Leaping Lizzy).
    Names starting with it come first, then lowest level."""
    q = ' '.join(str(query or '').lower().replace('_', ' ').split())
    if len(q) < 2:
        return []
    hits = [e for e in index(cur) if q in e['key']]
    hits.sort(key=lambda e: (not e['key'].startswith(q), e['min'], e['name']))
    return [{k: v for k, v in e.items() if k not in ('key', 'drops')} for e in hits[:limit]]


def find(cur, mob_id):
    for e in index(cur):
        if e['id'] == mob_id:
            return e
    return None
