"""
Monster data as the map server loads it: data/zones/<zone>/mobs.yaml
(templates - species, jobs, behaviours, stats, loot - and spawns keyed by mob
id, each naming a template and optionally overriding parts of it). The old
mob_spawn_points / mob_groups / mob_droplist tables are no longer what the
engine reads, so the website reads the YAML too (src/map/utils/zoneutils.cpp
InsertMobs / buildDropList).

Loot chances are drop_rate names (data/enums/drop_rate.yaml, per 1000) or a
plain percentage.
"""

import os
import re
import threading

import yaml

_DATA = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', '..', 'data')
_ZONES = os.path.join(_DATA, 'zones')

_Loader = getattr(yaml, 'CSafeLoader', yaml.SafeLoader)
_lock = threading.Lock()
_zones = {}        # zone id -> parsed mobs.yaml (or {})
_folders = None    # zone id -> folder name
_drop_rates = None  # name -> per-1000


def _norm(name):
    return re.sub(r'[^a-z0-9]+', '_', (name or '').lower()).strip('_')


def _folder_map(cur):
    global _folders
    if _folders is None:
        cur.execute('SELECT zoneid, name FROM zone_settings')
        present = set(os.listdir(_ZONES)) if os.path.isdir(_ZONES) else set()
        _folders = {int(z): _norm(n) for z, n in cur.fetchall() if _norm(n) in present}
    return _folders


def drop_rates():
    global _drop_rates
    if _drop_rates is None:
        try:
            with open(os.path.join(_DATA, 'enums', 'drop_rate.yaml'), encoding='utf-8') as f:
                _drop_rates = {k: int(v) for k, v in (yaml.load(f, Loader=_Loader).get('values') or {}).items()}
        except (OSError, yaml.YAMLError, AttributeError):
            _drop_rates = {'ultra_rare': 1, 'super_rare': 5, 'very_rare': 10, 'rare': 50, 'uncommon': 100,
                           'common': 150, 'very_common': 240, 'always': 1000}
    return _drop_rates


def zone_mobs(cur, zone_id):
    """The zone's parsed mobs.yaml: {'templates': {...}, 'spawns': {id: {...}}}."""
    with _lock:
        if zone_id in _zones:
            return _zones[zone_id]
    folder = _folder_map(cur).get(zone_id)
    data = {}
    if folder:
        path = os.path.join(_ZONES, folder, 'mobs.yaml')
        try:
            with open(path, encoding='utf-8') as f:
                data = yaml.load(f, Loader=_Loader) or {}
        except (OSError, yaml.YAMLError):
            data = {}
    data.setdefault('templates', {})
    data['spawns'] = {int(k): v for k, v in (data.get('spawns') or {}).items() if v}
    with _lock:
        _zones[zone_id] = data
    return data


def _merge(base, over):
    """Deep merge: a spawn's own fields override its template's."""
    if not isinstance(base, dict) or not isinstance(over, dict):
        return over if over is not None else base
    out = dict(base)
    for key, value in over.items():
        out[key] = _merge(base.get(key), value)
    return out


def mob(cur, mob_id):
    """(spawn, template merged with the spawn's overrides, template name, zone id) or None."""
    zone_id = (mob_id >> 12) & 0xFFF
    zone = zone_mobs(cur, zone_id)
    spawn = zone['spawns'].get(mob_id)
    if not spawn or not spawn.get('template'):
        return None
    template = zone['templates'].get(spawn['template']) or {}
    overrides = {k: v for k, v in spawn.items() if k not in ('template', 'at', 'level', 'script', 'region', 'roam')}
    return spawn, _merge(template, overrides), spawn['template'], zone_id


def chance_per_1000(chance):
    if isinstance(chance, (int, float)):
        return float(chance) * 10.0  # a percentage
    return float(drop_rates().get(str(chance), 0))


def levels(spawn):
    lv = spawn.get('level')
    if isinstance(lv, (list, tuple)) and lv:
        return int(lv[0]), int(lv[-1])
    if isinstance(lv, (int, float)):
        return int(lv), int(lv)
    return 0, 0
