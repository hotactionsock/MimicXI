"""The tester bots (scripts/globals/worldbots_testers.lua): a level 75 group
kept only for testing. They're left out of everything competitive - the
achievements (and their rarity), the Hall of Fame, the leaderboards.

The game lists them as server variables WB_TESTER_<i> = charid.
"""
import time

_CACHE_SEC = 60
_cache = {'at': 0.0, 'ids': frozenset()}


def tester_ids(cur):
    """The testers' charids (a frozenset), cached for a minute."""
    now = time.time()
    if now - _cache['at'] >= _CACHE_SEC:
        cur.execute(r"SELECT value FROM server_variables WHERE name REGEXP '^WB_TESTER_[0-9]+$' AND value > 0")
        _cache['ids'] = frozenset(int(r[0]) for r in cur.fetchall())
        _cache['at'] = now
    return _cache['ids']


def is_tester(cur, charid):
    return charid is not None and int(charid) in tester_ids(cur)
