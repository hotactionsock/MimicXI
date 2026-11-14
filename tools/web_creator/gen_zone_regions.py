"""Writes zone_regions.json - zone id -> conquest region name - from the map
server's own table (src/map/utils/zoneutils.cpp GetCurrentRegion), for the
achievements' "every zone of a region" families (achievements.py).

    .venv/Scripts/python gen_zone_regions.py      re-run after zoneutils.cpp changes
"""
import json
import os
import re

from db import get_connection

ROOT = os.path.normpath(os.path.join(os.path.dirname(__file__), '..', '..'))
SRC = os.path.join(ROOT, 'src', 'map', 'utils', 'zoneutils.cpp')
OUT = os.path.join(os.path.dirname(__file__), 'zone_regions.json')

# REGION_TYPE -> how the site names it.
REGION_NAMES = {
    'RONFAURE': 'Ronfaure', 'ZULKHEIM': 'Zulkheim', 'NORVALLEN': 'Norvallen', 'GUSTABERG': 'Gustaberg',
    'DERFLAND': 'Derfland', 'SARUTABARUTA': 'Sarutabaruta', 'KOLSHUSHU': 'Kolshushu', 'ARAGONEU': 'Aragoneu',
    'FAUREGANDI': 'Fauregandi', 'VALDEAUNIA': 'Valdeaunia', 'QUFIMISLAND': 'Qufim Island', 'LITELOR': "Li'Telor",
    'KUZOTZ': 'Kuzotz', 'VOLLBOW': 'Vollbow', 'ELSHIMO_LOWLANDS': 'Elshimo Lowlands', 'ELSHIMO_UPLANDS': 'Elshimo Uplands',
    'TULIA': "Tu'Lia", 'MOVALPOLOS': 'Movalpolos', 'TAVNAZIA': 'Tavnazian Archipelago', 'SANDORIA': "San d'Oria",
    'BASTOK': 'Bastok', 'WINDURST': 'Windurst', 'JEUNO': 'Jeuno', 'DYNAMIS': 'Dynamis', 'TAVNAZIAN_MARQ': 'Tavnazian Marquisate',
    'PROMYVION': 'Promyvion', 'LUMORIA': 'Lumoria', 'LIMBUS': 'Limbus', 'WEST_AHT_URHGAN': 'West Aht Urhgan',
    'MAMOOL_JA_SAVAGE': 'Mamool Ja Savagelands', 'HALVUNG': 'Halvung', 'ARRAPAGO': 'Arrapago Islands',
    'ALZADAAL': 'Alzadaal', 'RONFAURE_FRONT': 'Ronfaure Front', 'NORVALLEN_FRONT': 'Norvallen Front',
    'GUSTABERG_FRONT': 'Gustaberg Front', 'DERFLAND_FRONT': 'Derfland Front', 'SARUTA_FRONT': 'Sarutabaruta Front',
    'ARAGONEAU_FRONT': 'Aragoneu Front', 'FAUREGANDI_FRONT': 'Fauregandi Front', 'VALDEAUNIA_FRONT': 'Valdeaunia Front',
    'ABYSSEA': 'Abyssea', 'THE_THRESHOLD': 'The Threshold', 'ABDHALJS': 'Abdhaljs', 'ADOULIN_ISLANDS': 'Adoulin Islands',
    'EAST_ULBUKA': 'East Ulbuka',
}


def norm(name):
    return re.sub(r'[^a-z0-9]', '', name.lower())


def main():
    text = open(SRC, encoding='utf-8').read()
    start = text.index('GetCurrentRegion(const xi::ZoneId zoneId)')
    body = text[start:text.index('\n}', start)]

    cur = get_connection().cursor()
    cur.execute('SELECT zoneid, name FROM zone_settings')
    ids = {norm(name or ''): zid for zid, name in cur.fetchall()}

    out, pending, missing = {}, [], []
    for line in body.splitlines():
        m = re.search(r'case xi::ZoneId::(\w+):', line)
        if m:
            pending.append(m.group(1))
            continue
        m = re.search(r'return REGION_TYPE::(\w+);', line)
        if m:
            for zone in pending:
                zid = ids.get(norm(zone)) or ids.get(norm(zone.replace('S', '_S', 1)))
                if zid is None:
                    missing.append(zone)
                else:
                    out[str(zid)] = REGION_NAMES.get(m.group(1), m.group(1).title())
            pending = []

    json.dump(out, open(OUT, 'w'), indent=0, sort_keys=True)
    print('zones:', len(out), 'unmatched:', missing)


if __name__ == '__main__':
    main()
