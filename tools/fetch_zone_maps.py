#!/usr/bin/env python3
"""Download zone map images (Remapster renders) from the AscensionXI wiki,
used with the AscensionXI team's permission, and calibrate them for the live
bot view (tools/web_creator/site/watch.html).

Run it where the website lives - the images go into its maps/ folder, which
is git-ignored:

    python3 tools/fetch_zone_maps.py                 # every zone
    python3 tools/fetch_zone_maps.py --zones 103,104 # just these zone ids
    python3 tools/fetch_zone_maps.py --dry-run       # report, download nothing

Calibration comes for free: each zone page marks its NPCs on the map with
both the pixel position (on a 2048 px image) and the game coordinates (X, Z),
so every map image with two or more spread-out markers gets a least-squares
fit (pixel = a * world + b per axis) written to maps/calibration.json. Images
without markers are still downloaded - line those up by hand on mapcal.html.
Calibrations you made by hand (entries without "source") are kept unless you
pass --overwrite. Multi-floor zones get one entry per floor; set each floor's
height range on mapcal.html so the live view picks the right one.

Polite by default: one request at a time with a pause between them.
"""

import argparse
import html
import json
import os
import re
import struct
import sys
import time
import urllib.parse
import urllib.request

BASE        = 'https://www.ascensionffxi.com'
ZONES_PAGE  = BASE + '/wiki/Zones'
USER_AGENT  = 'MimicXI-zone-maps/1.0 (with the AscensionXI team\'s permission)'
CREDIT      = 'Maps: Remapster, via AscensionXI'
MAX_RMS_PX  = 4.0   # a fit worse than this (pixels) is reported, not saved

HERE      = os.path.dirname(os.path.abspath(__file__))
SITE_MAPS = os.path.join(HERE, 'web_creator', 'site', 'maps')

MARKER_RE = re.compile(
    r'data-npc-image="(?P<image>/maps/(?P<zone>\d+)-(?P<floor>\d+)\.(?P<ext>png|jpg|jpeg|webp))"\s+'
    r'data-npc-size="(?P<size>\d+)"\s+data-npc-px="(?P<px>[-\d.]+)"\s+data-npc-py="(?P<py>[-\d.]+)"'
    r'[^>]*?data-npc-sub="(?P<sub>[^"]*)"')
IMAGE_RE  = re.compile(r'/maps/(\d+)-(\d+)\.(png|jpg|jpeg|webp)')
# The game coordinates in a marker's label: "Zone · X, Z", with " · map N of M"
# after them on zones with several maps.
COORDS_RE = re.compile(r'(-?\d+(?:\.\d+)?)\s*,\s*(-?\d+(?:\.\d+)?)\s*(?:\S\s*map\s+\d+\s+of\s+\d+\s*)?$')


def get(url, binary=False):
    request = urllib.request.Request(url, headers={'User-Agent': USER_AGENT})
    with urllib.request.urlopen(request, timeout=60) as response:
        data = response.read()
    return data if binary else data.decode('utf-8', errors='replace')


def zone_pages():
    page  = get(ZONES_PAGE)
    # Unescape first: an apostrophe is "&#x27;" in the page, and its "#" used
    # to cut every such zone (Carpenters' Landing, Fei'Yin, Ro'Maeve...) out.
    links = set()
    for raw in re.findall(r'href="(/wiki/[^"?]+)"', page):
        link = html.unescape(raw).split('#')[0]
        if link not in ('/wiki/Zones', '/wiki', '/wiki/'):
            links.add(link)
    return sorted(links)


def markers(page):
    """{(zone, floor, ext): {'size': px, 'points': [(world_x, world_z, px, py)]}} plus
    every map image the page shows, even without markers."""
    found = {}
    for m in MARKER_RE.finditer(page):
        coords = COORDS_RE.search(html.unescape(m.group('sub')))
        if not coords:
            continue
        key   = (int(m.group('zone')), int(m.group('floor')), m.group('ext').lower())
        entry = found.setdefault(key, {'size': int(m.group('size')), 'points': set()})
        entry['points'].add((float(coords.group(1)), float(coords.group(2)), float(m.group('px')), float(m.group('py'))))

    for zone, floor, ext in IMAGE_RE.findall(page):
        found.setdefault((int(zone), int(floor), ext.lower()), {'size': 0, 'points': set()})
    return found


def fit(points):
    """(ax, bx, az, bz, rms px) in the markers' pixel space, or None.

    FFXI maps are drawn at one scale with north up, so az = -ax always holds
    (true of every calibration so far): fitting that single scale needs just
    two markers spread out along either axis - e.g. two NPCs side by side."""
    if len(points) < 2:
        return None
    n   = len(points)
    mx  = sum(p[0] for p in points) / n
    mz  = sum(p[1] for p in points) / n
    mpx = sum(p[2] for p in points) / n
    mpy = sum(p[3] for p in points) / n

    spread = sum((x - mx) ** 2 + (z - mz) ** 2 for x, z, _, _ in points)
    if spread < 4.0:  # markers within a yalm or two of each other
        return None
    s = sum((x - mx) * (px - mpx) - (z - mz) * (py - mpy) for x, z, px, py in points) / spread
    if s <= 0:
        return None

    ax, bx = s, mpx - s * mx
    az, bz = -s, mpy + s * mz
    rms = (sum((ax * x + bx - px) ** 2 + (az * z + bz - py) ** 2 for x, z, px, py in points) / n) ** 0.5
    return ax, bx, az, bz, rms


def robust_fit(points):
    """fit(), then again without the worst stragglers (a spawn pin whose
    monster has several spots, or one that wanders): points off by more than
    3x the median residual, and over 6 px, are dropped once."""
    first = fit(points)
    if first is None or len(points) < 5:
        return first
    ax, bx, az, bz, _ = first
    res = [((ax * x + bx - px) ** 2 + (az * z + bz - py) ** 2) ** 0.5 for x, z, px, py in points]
    med = sorted(res)[len(res) // 2]
    kept = [p for p, r in zip(points, res) if r <= max(6.0, 3 * med)]
    return fit(kept) if len(kept) >= 2 else first


# ---- monster spawn pins (/api/spawnmap/<zone>-<group>) ----
#
# Dungeon pages draw their maps in the browser: no markers in the HTML. Their
# monster pins come from /api/spawnmap/<zone>-<group> (group 1, 2, ... - one
# monster kind each), placed on the floor image they belong to, each with the
# monster's ID - and our own spawn data has every monster's position by ID.

ROOT     = os.path.dirname(HERE)
SPAWN_ID = re.compile(r'ID (\d+)')


def our_mob_positions():
    """{mob id: (x, z)} from data/zones/*/mobs.yaml (spawns)."""
    import yaml
    out = {}
    base = os.path.join(ROOT, 'data', 'zones')
    for zone_dir in os.listdir(base):
        path = os.path.join(base, zone_dir, 'mobs.yaml')
        if not os.path.exists(path):
            continue
        with open(path, encoding='utf-8') as handle:
            data = yaml.safe_load(handle) or {}
        for mob_id, spawn in (data.get('spawns') or {}).items():
            at = spawn.get('at') if isinstance(spawn, dict) else None
            if isinstance(at, list) and len(at) >= 3 and (abs(at[0]) > 0.5 or abs(at[2]) > 0.5):
                out[int(mob_id)] = (float(at[0]), float(at[2]))
    return out


def spawnmap_points(zone, positions, delay, max_groups=80):
    """{(zone, floor, ext): {'size': px, 'points': {(x, z, px, py)}}} from the zone's spawn maps."""
    found, misses = {}, 0
    for group in range(1, max_groups + 1):
        try:
            data = json.loads(get('{}/api/spawnmap/{}-{}'.format(BASE, zone, group)))
            misses = 0
        except Exception:  # noqa: BLE001 - a 404 ends the zone's groups (after a few in a row)
            misses += 1
            time.sleep(delay)
            if misses >= 3:
                break
            continue
        time.sleep(delay)
        layers = data.get('floors') or [{'image': data.get('image'), 'size': data.get('size'), 'groups': data.get('groups') or []}]
        for layer in layers:
            m = IMAGE_RE.search(layer.get('image') or '')
            if not m:
                continue
            key = (int(m.group(1)), int(m.group(2)), m.group(3).lower())
            entry = found.setdefault(key, {'size': int(layer.get('size') or 0), 'points': set()})
            for grp in layer.get('groups') or []:
                for pin in grp.get('pins') or []:
                    if pin.get('kind') != 'mob':
                        continue
                    ident = SPAWN_ID.search(pin.get('sub') or '')
                    pos = ident and positions.get(int(ident.group(1)))
                    if pos:
                        entry['points'].add((pos[0], pos[1], float(pin['px']), float(pin['py'])))
    return found


def image_width(data):
    """Pixel width of a PNG (0 if not a PNG or unreadable)."""
    if data[:8] == b'\x89PNG\r\n\x1a\n' and data[12:16] == b'IHDR':
        return struct.unpack('>I', data[16:20])[0]
    return 0


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('--maps-dir', default=SITE_MAPS, help='the website\'s maps/ folder (default: %(default)s)')
    parser.add_argument('--zones', help='comma-separated zone ids to fetch (default: all)')
    parser.add_argument('--delay', type=float, default=0.5, help='seconds between requests (default: %(default)s)')
    parser.add_argument('--refresh', action='store_true', help='download images again even if present')
    parser.add_argument('--overwrite', action='store_true', help='replace hand-made calibrations too')
    parser.add_argument('--dry-run', action='store_true', help='report only; download and write nothing')
    parser.add_argument('--spawnmaps', action='store_true',
                        help='also read monster spawn pins (/api/spawnmap) for zones with maps the NPC markers don\'t calibrate')
    args = parser.parse_args()

    wanted = {int(z) for z in args.zones.split(',')} if args.zones else None
    os.makedirs(args.maps_dir, exist_ok=True)

    cal_path = os.path.join(args.maps_dir, 'calibration.json')
    try:
        with open(cal_path, encoding='utf-8') as handle:
            calibration = json.load(handle)
    except (OSError, ValueError):
        calibration = {}
    calibration.setdefault('zones', {})
    if calibration.get('credit') in (None, '', 'Maps: Remapster'):
        calibration['credit'] = CREDIT

    maps = {}
    pages = zone_pages()
    print('{} wiki pages to look at'.format(len(pages)))
    for i, link in enumerate(pages, 1):
        try:
            page = get(BASE + urllib.parse.quote(link, safe='/%[]\'_-.()'))
        except Exception as err:  # noqa: BLE001 - report and carry on
            print('  ! {}: {}'.format(link, err))
            continue
        for key, entry in markers(page).items():
            if wanted and key[0] not in wanted:
                continue
            merged = maps.setdefault(key, {'size': 0, 'points': set()})
            merged['size'] = merged['size'] or entry['size']
            merged['points'] |= entry['points']
        if i % 25 == 0:
            print('  {}/{} pages, {} map images so far'.format(i, len(pages), len(maps)))
        time.sleep(args.delay)

    # Monster spawn pins, for zones with an image the NPC markers leave
    # uncalibrated (dungeons whose pages draw their maps in the browser).
    if args.spawnmaps:
        positions = our_mob_positions()
        short = sorted({key[0] for key, entry in maps.items() if fit(sorted(entry['points'])) is None})
        print('{} zones to read spawn pins for'.format(len(short)))
        for n, zone in enumerate(short, 1):
            for key, entry in spawnmap_points(zone, positions, args.delay).items():
                merged = maps.setdefault(key, {'size': 0, 'points': set()})
                merged['size'] = merged['size'] or entry['size']
                merged['points'] |= entry['points']
            if n % 10 == 0:
                print('  {}/{} zones read'.format(n, len(short)), flush=True)

    calibrated = manual = uncalibrated = downloaded = 0
    for (zone, floor, ext), entry in sorted(maps.items()):
        name   = '{}_{}.{}'.format(zone, floor, ext)
        target = os.path.join(args.maps_dir, name)

        width = 0
        if os.path.exists(target) and not args.refresh:
            with open(target, 'rb') as handle:
                width = image_width(handle.read(32))
        elif args.dry_run:
            print('  + {}: not here yet - would be downloaded'.format(name))
        else:
            data = get('{}/maps/{}-{}.{}'.format(BASE, zone, floor, ext), binary=True)
            with open(target, 'wb') as handle:
                handle.write(data)
            width = image_width(data)
            downloaded += 1
            time.sleep(args.delay)

        result = robust_fit(sorted(entry['points']))
        zone_entries = calibration['zones'].setdefault(str(zone), [])
        existing = next((e for e in zone_entries if e.get('file') == name), None)

        if result is None or result[4] > MAX_RMS_PX:
            uncalibrated += 1
            why = 'not enough NPC markers' if result is None else 'markers disagree ({:.1f} px)'.format(result[4])
            print('  - {}: downloaded, calibrate by hand on mapcal.html ({})'.format(name, why))
            continue

        # Hand-made calibrations are kept; the wiki's and the auto fit's
        # (web_creator map fit, source "autofit") are replaced by markers.
        if existing and existing.get('source') not in ('ascension', 'autofit') and not args.overwrite:
            manual += 1
            continue

        # Markers are in a size x size pixel space; rescale to the real image.
        scale = (width / entry['size']) if width and entry['size'] else 1.0
        ax, bx, az, bz, rms = result
        new = {'file': name, 'ax': ax * scale, 'bx': bx * scale, 'az': az * scale, 'bz': bz * scale,
               'label': existing.get('label', '') if existing else ('Map {}'.format(floor + 1) if floor else ''),
               'source': 'ascension'}
        for key in ('ymin', 'ymax', 'area', 'area_size'):
            if existing and key in existing:
                new[key] = existing[key]
        if existing:
            zone_entries[zone_entries.index(existing)] = new
        else:
            zone_entries.append(new)
        calibrated += 1

    calibration['zones'] = {z: e for z, e in calibration['zones'].items() if e}
    if not args.dry_run:
        tmp = cal_path + '.tmp'
        with open(tmp, 'w', encoding='utf-8') as handle:
            json.dump(calibration, handle, indent=2, sort_keys=True)
        os.replace(tmp, cal_path)

    print('{} map images: {} calibrated from NPC markers, {} kept your own calibration, {} need calibrating by hand; {} downloaded{}'.format(
        len(maps), calibrated, manual, uncalibrated, downloaded, ' (dry run)' if args.dry_run else ''))
    return 0


if __name__ == '__main__':
    sys.exit(main())
