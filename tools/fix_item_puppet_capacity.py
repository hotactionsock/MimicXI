"""One-off fix (2026-11-12): automaton heads and frames in item_puppet stored
their elemental capacity in a different nibble order from the attachments
(fire, thunder, ice, water, wind, light, earth, dark instead of fire, ice,
wind, earth, thunder, water, light, dark), so the engine compared an
attachment's Ice cost against the frame's Thunder capacity, and so on.
Reorders the 10 head/frame rows to the attachments' order - which matches
bg-wiki's capacity table for every head and frame - in both the database
and sql/item_puppet.sql. Safe to re-run: it checks each row first.

    python tools/fix_item_puppet_capacity.py
"""
import re
import subprocess

MYSQL = r'C:\Program Files\MariaDB 10.10\bin\mysql.exe'
ARGS = ['-h127.0.0.1', '-P3308', '-uroot', '-pserious1', 'xidb', '-N', '-B']
PARTS = [8193, 8194, 8195, 8196, 8197, 8198, 8224, 8225, 8226, 8227]

# Stored nibble position of each element, in attachment order (fire .. dark).
STORED_AT = [0, 2, 4, 6, 1, 3, 5, 7]

# bg-wiki capacity (fire, ice, wind, earth, thunder, water, light, dark).
WIKI = {
    8193: [2, 2, 2, 0, 2, 2, 2, 0], 8224: [3, 3, 3, 3, 3, 3, 3, 3],
    8194: [3, 2, 2, 2, 0, 3, 0, 0], 8225: [4, 3, 3, 3, 2, 4, 3, 2],
    8195: [3, 3, 2, 2, 0, 0, 2, 0], 8226: [3, 4, 4, 3, 2, 3, 3, 2],
    8196: [0, 2, 0, 0, 3, 2, 3, 2], 8227: [2, 2, 3, 3, 4, 3, 3, 4],
    8197: [0, 2, 0, 3, 3, 2, 3, 0],
    8198: [0, 2, 0, 0, 3, 2, 3, 3],
}


def nibbles(v):
    return [(v >> (4 * k)) & 0xF for k in range(8)]


def pack(n):
    return sum(x << (4 * k) for k, x in enumerate(n))


def fixed(v):
    old = nibbles(v)
    return pack([old[STORED_AT[k]] for k in range(8)])


def query(sql):
    return subprocess.run([MYSQL, *ARGS, '-e', sql], capture_output=True, text=True, check=True).stdout


current = {int(i): int(e) for i, e in (l.split('\t') for l in query(
    'SELECT itemid, element FROM item_puppet WHERE itemid IN (%s)' % ','.join(map(str, PARTS))).strip().splitlines())}

updates = {}
for item, value in sorted(current.items()):
    if nibbles(value) == WIKI[item]:
        print(item, 'already in attachment order')
        continue
    new = fixed(value)
    assert nibbles(new) == WIKI[item], (item, nibbles(value), nibbles(new), WIKI[item])
    updates[item] = (value, new)
    print(item, nibbles(value), '->', nibbles(new))

if updates:
    query('CREATE TABLE IF NOT EXISTS item_puppet_backup_20261112 AS SELECT * FROM item_puppet')
    query(';'.join(f'UPDATE item_puppet SET element = {new} WHERE itemid = {item}' for item, (_, new) in updates.items()))

    path = 'sql/item_puppet.sql'
    text = open(path, encoding='utf-8').read()
    for item, (old, new) in updates.items():
        text, n = re.subn(rf"(\({item},'[^']*',\d+,){old}\)", rf'\g<1>{new})', text)
        assert n == 1, (item, n)
    open(path, 'w', encoding='utf-8').write(text)
    print(f'fixed {len(updates)} rows (backup: item_puppet_backup_20261112)')
