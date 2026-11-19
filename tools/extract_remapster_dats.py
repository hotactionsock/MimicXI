#!/usr/bin/env python3
"""Extract zone map images from a Remapster DAT pack (the client-side map
replacement, e.g. remapster-dats-pack-1-2-2048.zip) into the website's maps/
folder, for the live bot view (tools/web_creator/site/watch.html).

Fills in the maps tools/fetch_zone_maps.py can't get: every texture in the
pack is named "<prefix> m_<zoneid>_<floor>", and becomes <zoneid>_<floor>.png
- the same naming the site already uses. Maps already in the folder are
skipped unless you pass --overwrite.

    python tools/extract_remapster_dats.py PACK.zip                 # missing maps only
    python tools/extract_remapster_dats.py PACK.zip --zones 9,184   # just these zone ids
    python tools/extract_remapster_dats.py PACK.zip --dry-run       # report only

The pack has no world coordinates, so new maps are uncalibrated: line them up
on mapcal.html (admin account) before the live view can place bots on them.

Texture DATs: a 0xA1 texture is DXT3 (BC2); 0xB1 is 8-bit palettized with a
BGRA palette, its rows stored bottom-up. FFXI palette alpha tops out at
0x80, so it's doubled to full opacity.
"""

import argparse
import os
import re
import sys
import zipfile

from PIL import Image

HERE      = os.path.dirname(os.path.abspath(__file__))
SITE_MAPS = os.path.join(HERE, 'web_creator', 'site', 'maps')

NAME_RE = re.compile(r'm_(\d+)_(\d+)')
SITE_RE = re.compile(r'^(\d+)_(\d+)\.(png|jpg|jpeg|webp)$', re.IGNORECASE)

FLAG_AT  = 48    # texture flag byte (after the two 16-byte chunk headers)
NAME_AT  = 49    # 16-byte texture name
BMP_AT   = 65    # 40-byte BITMAPINFOHEADER
DATA_AT  = 105   # format-specific data


def u32(data, at):
    return int.from_bytes(data[at:at + 4], 'little')


def texture_name(data):
    return data[NAME_AT:NAME_AT + 16].decode('latin1')


def decode(data):
    flag   = data[FLAG_AT]
    width  = u32(data, BMP_AT + 4)
    height = u32(data, BMP_AT + 8)
    bits   = int.from_bytes(data[BMP_AT + 14:BMP_AT + 16], 'little')

    if flag == 0xA1:
        fourcc = data[DATA_AT:DATA_AT + 4]
        if fourcc != b'3TXD':
            raise ValueError(f'unsupported compressed texture {fourcc!r}')
        start = DATA_AT + 12
        size  = width * height
        return Image.frombytes('RGBA', (width, height), data[start:start + size], 'bcn', 2)

    if flag == 0xB1 and bits == 8:
        palette_at = DATA_AT + 8
        palette    = data[palette_at:palette_at + 1024]
        start      = palette_at + 1024
        indices    = data[start:start + width * height]

        rgba = bytearray(1024)
        for i in range(256):
            b, g, r, a = palette[i * 4:i * 4 + 4]
            rgba[i * 4:i * 4 + 4] = bytes((r, g, b, min(255, a * 2)))

        image = Image.frombytes('P', (width, height), indices)
        image.putpalette(bytes(rgba), rawmode='RGBA')
        return image.convert('RGBA').transpose(Image.Transpose.FLIP_TOP_BOTTOM)

    raise ValueError(f'unsupported texture flag 0x{flag:02X} ({bits} bpp)')


def existing_maps(folder):
    found = set()
    for name in os.listdir(folder):
        m = SITE_RE.match(name)
        if m:
            found.add((int(m.group(1)), int(m.group(2))))
    return found


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument('pack', help='the Remapster DAT pack (.zip), or a folder of its DATs (e.g. Ashita polplugins/DATs)')
    parser.add_argument('--out', default=SITE_MAPS, help='maps folder (default: the website\'s)')
    parser.add_argument('--zones', help='comma-separated zone ids to extract')
    parser.add_argument('--overwrite', action='store_true', help='replace maps already in the folder')
    parser.add_argument('--dry-run', action='store_true', help='report what would be extracted')
    args = parser.parse_args()

    zones = {int(z) for z in args.zones.split(',')} if args.zones else None
    os.makedirs(args.out, exist_ok=True)
    have = existing_maps(args.out)

    # A zip pack, or a folder the pack was extracted into (only the DATs
    # holding a map texture count - the rest of an overlay is skipped quietly).
    if os.path.isdir(args.pack):
        entries = [os.path.join(root, n) for root, _, names in os.walk(args.pack) for n in names if n.upper().endswith('.DAT')]
        def head_of(entry):
            with open(entry, 'rb') as f:
                return f.read(DATA_AT)
        def read(entry):
            with open(entry, 'rb') as f:
                return f.read()
        quiet = True
    else:
        pack = zipfile.ZipFile(args.pack)
        entries = [e for e in pack.namelist() if e.upper().endswith('.DAT')]
        def head_of(entry):
            with pack.open(entry) as f:
                return f.read(DATA_AT)
        read = pack.read
        quiet = False
    wanted = {}
    for entry in entries:
        head = head_of(entry)
        m = NAME_RE.search(texture_name(head)) if len(head) >= NAME_AT + 16 else None
        if not m:
            if not quiet:
                print(f'skip {entry}: no map name ({texture_name(head)!r})')
            continue
        key = (int(m.group(1)), int(m.group(2)))
        if zones is not None and key[0] not in zones:
            continue
        if key in have and not args.overwrite:
            continue
        wanted[key] = entry

    print(f'{len(wanted)} map(s) to extract')
    failed = 0
    for (zone, floor), entry in sorted(wanted.items()):
        target = os.path.join(args.out, f'{zone}_{floor}.png')
        if args.dry_run:
            print(f'  {zone}_{floor}.png  <- {entry}')
            continue
        try:
            decode(read(entry)).save(target, optimize=True)
            print(f'  {zone}_{floor}.png  <- {entry}')
        except ValueError as error:
            failed += 1
            print(f'  FAILED {entry}: {error}')

    if wanted and not args.dry_run:
        print('New maps are uncalibrated - line them up on mapcal.html.')
    return 1 if failed else 0


if __name__ == '__main__':
    sys.exit(main())
