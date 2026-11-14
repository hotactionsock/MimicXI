"""Keeping the bots' activity log (world_bot_log) small without losing anything.

Two parts:

1. Lifetime tallies (world_bot_tally) - every all-time number the site works
   out from the log (achievements, profile stats, story facts, all-time
   leaderboards), kept per bot and brought up to date incrementally: each
   refresh reads only the rows logged since the last one (world_bot_tally_meta
   'tally_id'). Readers use these instead of adding up the whole log. Keys:
     all                        every row: n, first_ts
     ev:<event>                 every event: n, first/last ts and id
     sum:<event>:<field>        a number in the event's data, summed (s)
     cnt:<name>                 rows matching a condition (CONDITIONS)
     seen:<kind>:<value>        each distinct value seen (zones visited, NMs
                                beaten, players who hired it, jobs unlocked):
                                n times, first/last id
     last:<name>                the latest of some events, its detail in v
     zk:<zone id>               kills per zone (hunt_summary): s = kills
   A charid reused by a new bot (its 'created' event) starts afresh, as
   migration 076 did for the log; tallies of deleted bots are pruned.

2. The archive (world_bot_log_archive, compressed InnoDB, same columns and
   ids): rows older than ARCHIVE_AFTER_DAYS move there once both the tallies
   and the Hall of Fame have read them, copied and counted before they're
   deleted from the live table. Nothing is thrown away; feeds page into it.

maintain(cur) does both (throttled); the website runs it in the background
(start_background) and readers call refresh(cur) first so they're current.
    python bot_log_store.py            catch up now (tallies, then archive)
"""
import json
import threading
import time

import hall_of_fame

ARCHIVE_AFTER_DAYS = 14     # weekly leaderboards read the live table: keep > 7
CHUNK              = 100000 # rows per tally step
MOVE_CHUNK         = 20000  # rows per archive step
REFRESH_EVERY_SEC  = 5      # readers: at most this often per process
ARCHIVE_EVERY_SEC  = 60 * 60
LOCK               = 'wb_log_store'

SUMS = [  # (event, data field)
    ('hunt_summary', 'kills'),
    ('hunt_summary', 'exp'),
    ('sold', 'gil'),
    ('ah_sold', 'price'),
    ('craft_done', 'synths'),
]
CONDITIONS = {
    'synth_hq':    "event = 'synth' AND JSON_VALUE(data, '$.hq') > 0",
    'gold_casket': "event = 'casket' AND JSON_VALUE(data, '$.chest') = 4",
    'casket_plus': "event = 'casket' AND JSON_VALUE(data, '$.items') LIKE '%+1%'",
}
# Kills per zone (achievements: zone mastery): key prefix, event, zone field, summed field.
ZONE_SUMS = [('zk', 'hunt_summary', 'zone_id', 'kills')]

# Bump when a tally family is added: refresh() then backfills the new ones
# once over everything already counted, archive included (_backfill).
TALLY_VERSION = 2
SEEN = [  # (kind, event, data field)
    ('zone', 'arrived', 'zone_id'),
    ('nm', 'nm_defeated', 'nm'),
    ('hired', 'hired', 'player'),
    ('unlocked', 'unlocked_job', 'job'),
]
LAST = {  # name: (events, detail kept)
    'died':    (('died',), "JSON_VALUE(l.data, '$.foe')"),
    'nm':      (('nm_camp', 'nm_defeated', 'nm_ended'),
                "JSON_OBJECT('event', l.event, 'nm', JSON_VALUE(l.data, '$.nm'), 'item', JSON_VALUE(l.data, '$.item'))"),
    'created': (('created',), 'l.data'),
}

_CREATE = [
    'CREATE TABLE IF NOT EXISTS world_bot_tally ('
    '  charid INT UNSIGNED NOT NULL, k VARCHAR(100) NOT NULL,'
    '  n BIGINT NOT NULL DEFAULT 0, s DOUBLE NOT NULL DEFAULT 0,'
    '  first_ts INT UNSIGNED NOT NULL DEFAULT 0, last_ts INT UNSIGNED NOT NULL DEFAULT 0,'
    '  first_id BIGINT UNSIGNED NOT NULL DEFAULT 0, last_id BIGINT UNSIGNED NOT NULL DEFAULT 0,'
    '  v TEXT NULL,'
    '  PRIMARY KEY (charid, k), KEY k (k)'
    ') ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci',
    'CREATE TABLE IF NOT EXISTS world_bot_tally_meta (k VARCHAR(64) NOT NULL PRIMARY KEY, v BIGINT NOT NULL)',
    'CREATE TABLE IF NOT EXISTS world_bot_log_archive ('
    '  id BIGINT UNSIGNED NOT NULL, charid INT UNSIGNED NOT NULL, ts INT UNSIGNED NOT NULL,'
    '  zone_id SMALLINT UNSIGNED NOT NULL DEFAULT 0, category VARCHAR(16) NOT NULL, event VARCHAR(32) NOT NULL,'
    '  message VARCHAR(255) NOT NULL, data TEXT NOT NULL,'
    '  PRIMARY KEY (id), KEY charid_id (charid, id), KEY ts (ts)'
    ') ENGINE=InnoDB ROW_FORMAT=COMPRESSED KEY_BLOCK_SIZE=8 DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci',
]

_UPSERT = (' ON DUPLICATE KEY UPDATE v = IF(VALUES(last_id) > last_id, VALUES(v), v), n = n + VALUES(n), s = s + VALUES(s),'
           ' first_ts = LEAST(first_ts, VALUES(first_ts)), last_ts = GREATEST(last_ts, VALUES(last_ts)),'
           ' first_id = LEAST(first_id, VALUES(first_id)), last_id = GREATEST(last_id, VALUES(last_id))')
_COLS = 'INSERT INTO world_bot_tally (charid, k, n, s, first_ts, last_ts, first_id, last_id, v) '

_ready = False
_last_refresh = 0.0
_last_archive = 0.0


def ensure(cur):
    global _ready
    if not _ready:
        for sql in _CREATE:
            cur.execute(sql)
        _ready = True


def _meta(cur, key):
    cur.execute('SELECT v FROM world_bot_tally_meta WHERE k = ?', (key,))
    row = cur.fetchone()
    return int(row[0]) if row else 0


def _set_meta(cur, key, value):
    cur.execute('INSERT INTO world_bot_tally_meta (k, v) VALUES (?, ?) ON DUPLICATE KEY UPDATE v = VALUES(v)', (key, value))


def _locked(cur, fn):
    cur.execute('SELECT GET_LOCK(?, 30)', (LOCK,))
    if not (cur.fetchone() or [0])[0]:
        return None
    try:
        return fn()
    finally:
        cur.execute('SELECT RELEASE_LOCK(?)', (LOCK,))


# ── Tallies ──────────────────────────────────────────────────────────────────

def _tally_chunk(cur, lo, hi):
    # A charid that became a new bot in this chunk: forget the old one's
    # tallies and archived rows, and count only from its 'created' on.
    cur.execute("SELECT charid, MAX(id) FROM world_bot_log WHERE id > ? AND id <= ? AND event = 'created' GROUP BY charid", (lo, hi))
    reborn = {int(c): int(i) for c, i in cur.fetchall()}
    for charid in reborn:
        cur.execute('DELETE FROM world_bot_tally WHERE charid = ?', (charid,))
        cur.execute('DELETE FROM world_bot_log_archive WHERE charid = ?', (charid,))

    where, params = 'id > ? AND id <= ?', [lo, hi]
    if reborn:
        where += ' AND id >= (CASE charid ' + ' '.join('WHEN ? THEN ?' for _ in reborn) + ' ELSE 0 END)'
        for c, i in reborn.items():
            params += [c, i]
    params = tuple(params)

    def run(select):
        cur.execute(_COLS + select + _UPSERT, params)

    span = 'MIN(ts), MAX(ts), MIN(id), MAX(id), NULL'
    run("SELECT charid, 'all', COUNT(*), 0, " + span + ' FROM world_bot_log WHERE ' + where + ' GROUP BY charid')
    run("SELECT charid, CONCAT('ev:', event), COUNT(*), 0, " + span + ' FROM world_bot_log WHERE ' + where + ' GROUP BY charid, event')
    for event, field in SUMS:
        cur.execute(_COLS + "SELECT charid, ?, COUNT(*), COALESCE(SUM(JSON_VALUE(data, ?)), 0), " + span +
                    ' FROM world_bot_log WHERE event = ? AND ' + where + ' GROUP BY charid' + _UPSERT,
                    ('sum:{}:{}'.format(event, field), '$.' + field, event) + params)
    for name, cond in CONDITIONS.items():
        cur.execute(_COLS + 'SELECT charid, ?, COUNT(*), 0, ' + span +
                    ' FROM world_bot_log WHERE (' + cond + ') AND ' + where + ' GROUP BY charid' + _UPSERT,
                    ('cnt:' + name,) + params)
    _zone_sums(cur, 'world_bot_log', where, params, span)
    for kind, event, field in SEEN:
        cur.execute(_COLS + "SELECT charid, CONCAT(?, LEFT(JSON_VALUE(data, ?), 80)), COUNT(*), 0, " + span +
                    ' FROM world_bot_log WHERE event = ? AND JSON_VALUE(data, ?) IS NOT NULL AND ' + where +
                    " GROUP BY charid, LEFT(JSON_VALUE(data, ?), 80)" + _UPSERT,
                    ('seen:{}:'.format(kind), '$.' + field, event, '$.' + field) + params + ('$.' + field,))
    for name, (events, detail) in LAST.items():
        marks = ','.join('?' for _ in events)
        cur.execute(_COLS + "SELECT l.charid, ?, 1, 0, l.ts, l.ts, l.id, l.id, " + detail +
                    ' FROM world_bot_log l JOIN (SELECT charid, MAX(id) AS mid FROM world_bot_log WHERE event IN (' + marks +
                    ') AND ' + where + ' GROUP BY charid) m ON m.mid = l.id' + _UPSERT,
                    ('last:' + name,) + tuple(events) + params)


def _zone_sums(cur, table, where, params, span):
    for prefix, event, zone_field, field in ZONE_SUMS:
        cur.execute(_COLS + "SELECT charid, CONCAT(?, JSON_VALUE(data, ?)), COUNT(*), COALESCE(SUM(JSON_VALUE(data, ?)), 0), " + span +
                    ' FROM ' + table + ' WHERE event = ? AND JSON_VALUE(data, ?) IS NOT NULL AND ' + where +
                    ' GROUP BY charid, JSON_VALUE(data, ?)' + _UPSERT,
                    (prefix + ':', '$.' + zone_field, '$.' + field, event, '$.' + zone_field) + params + ('$.' + zone_field,))


def _backfill(cur):
    """Tally families added since this database's tallies were built (version
    1 -> 2: zk:<zone>, cnt:casket_plus): counted once over every row already
    tallied - the archive and the live table up to 'tally_id'."""
    if _meta(cur, 'tally_version') >= TALLY_VERSION:
        return
    upto = _meta(cur, 'tally_id')
    span = 'MIN(ts), MAX(ts), MIN(id), MAX(id), NULL'
    for table in ('world_bot_log_archive', 'world_bot_log'):
        cur.execute('SELECT COALESCE(MIN(id), 0), COALESCE(MAX(id), 0) FROM ' + table + ' WHERE id <= ?', (upto,))
        lo, hi = cur.fetchone()
        at = int(lo) - 1
        while at < int(hi):
            nxt = min(int(hi), at + CHUNK)
            where, params = 'id > ? AND id <= ?', (at, nxt)
            cur.execute('START TRANSACTION')
            try:
                _zone_sums(cur, table, where, params, span)
                cur.execute(_COLS + "SELECT charid, 'cnt:casket_plus', COUNT(*), 0, " + span + ' FROM ' + table +
                            ' WHERE (' + CONDITIONS['casket_plus'] + ') AND ' + where + ' GROUP BY charid' + _UPSERT, params)
                cur.execute('COMMIT')
            except Exception:
                cur.execute('ROLLBACK')
                raise
            at = nxt
    _set_meta(cur, 'tally_version', TALLY_VERSION)


def refresh(cur, force=False):
    """Brings the tallies up to the newest row. Cheap when nothing's new."""
    global _last_refresh
    ensure(cur)
    if not force and time.time() - _last_refresh < REFRESH_EVERY_SEC:
        return
    _last_refresh = time.time()

    def work():
        _backfill(cur)
        done = _meta(cur, 'tally_id')
        cur.execute('SELECT COALESCE(MAX(id), 0) FROM world_bot_log')
        top = int(cur.fetchone()[0])
        while done < top:
            upto = min(top, done + CHUNK)
            cur.execute('START TRANSACTION')
            try:
                _tally_chunk(cur, done, upto)
                _set_meta(cur, 'tally_id', upto)
                cur.execute('COMMIT')
            except Exception:
                cur.execute('ROLLBACK')
                raise
            done = upto
        # Bots deleted since: their tallies go too (their log rows already have).
        cur.execute('DELETE t FROM world_bot_tally t LEFT JOIN world_bots w ON w.charid = t.charid WHERE w.charid IS NULL')

    _locked(cur, work)


# ── Archive ──────────────────────────────────────────────────────────────────

def _hall_read_up_to(cur):
    """The lowest row every Hall of Fame track has read (0 if any hasn't started)."""
    hall_of_fame._ensure(cur)
    lowest = None
    for track in hall_of_fame._TRACKS:
        cur.execute('SELECT v FROM world_bot_hall_meta WHERE k = ?', ('{}_s{}'.format(track, hall_of_fame.SEASON),))
        row = cur.fetchone()
        value = int(row[0]) if row else 0
        lowest = value if lowest is None else min(lowest, value)
    return lowest or 0


def archive(cur, now=None):
    """Moves rows older than ARCHIVE_AFTER_DAYS (already tallied and read by the
    Hall of Fame) to world_bot_log_archive. Returns how many moved."""
    ensure(cur)
    cutoff = int(now or time.time()) - ARCHIVE_AFTER_DAYS * 86400

    def work():
        cur.execute('SELECT COALESCE(MAX(id), 0) FROM world_bot_log WHERE ts < ?', (cutoff,))
        old = int(cur.fetchone()[0])
        upto = min(old, _meta(cur, 'tally_id'), _hall_read_up_to(cur))
        cur.execute('SELECT COALESCE(MIN(id), 0) FROM world_bot_log')
        lo = int(cur.fetchone()[0]) - 1
        moved = 0
        while lo < upto:
            hi = min(upto, lo + MOVE_CHUNK)
            cur.execute('START TRANSACTION')
            try:
                cur.execute('SELECT COUNT(*) FROM world_bot_log WHERE id > ? AND id <= ?', (lo, hi))
                want = int(cur.fetchone()[0])
                cur.execute('INSERT IGNORE INTO world_bot_log_archive (id, charid, ts, zone_id, category, event, message, data) '
                            'SELECT id, charid, ts, zone_id, category, event, message, data FROM world_bot_log '
                            'WHERE id > ? AND id <= ?', (lo, hi))
                cur.execute('SELECT COUNT(*) FROM world_bot_log_archive WHERE id > ? AND id <= ?', (lo, hi))
                have = int(cur.fetchone()[0])
                if have < want:
                    raise RuntimeError('archive copy short: {} of {} rows in ({}, {}]'.format(have, want, lo, hi))
                cur.execute('DELETE FROM world_bot_log WHERE id > ? AND id <= ?', (lo, hi))
                cur.execute('COMMIT')
            except Exception:
                cur.execute('ROLLBACK')
                raise
            moved += want
            lo = hi
        _set_meta(cur, 'archived_id', max(_meta(cur, 'archived_id'), upto))

        # Deleted bots' archived rows go, as their live ones do (botlog.cpp).
        cur.execute('DELETE a FROM world_bot_log_archive a LEFT JOIN world_bots w ON w.charid = a.charid WHERE w.charid IS NULL')
        return moved

    return _locked(cur, work) or 0


def maintain(cur):
    """Tallies now; the archive at most every ARCHIVE_EVERY_SEC."""
    global _last_archive
    hall_of_fame.refresh(cur)  # so the Hall has read what we'd archive
    refresh(cur, force=True)
    if time.time() - _last_archive >= ARCHIVE_EVERY_SEC:
        _last_archive = time.time()
        archive(cur)


def start_background(get_connection, every_sec=60):
    """A daemon thread keeping the tallies and archive up to date."""
    def loop():
        while True:
            try:
                conn = get_connection()
                cur = conn.cursor()
                try:
                    maintain(cur)
                finally:
                    cur.close()
                    conn.close()
            except Exception as e:  # keep going; log and try next time
                print('[bot_log_store] maintenance failed:', e)
            time.sleep(every_sec)

    t = threading.Thread(target=loop, name='bot-log-store', daemon=True)
    t.start()
    return t


# ── Reading ──────────────────────────────────────────────────────────────────

def tallies(cur, charid=None, prefixes=None):
    """{charid: {k: {'n', 's', 'first_ts', 'last_ts', 'first_id', 'last_id', 'v'}}}, current."""
    refresh(cur)
    sql, params = 'SELECT charid, k, n, s, first_ts, last_ts, first_id, last_id, v FROM world_bot_tally WHERE 1=1', []
    if charid is not None:
        sql += ' AND charid = ?'
        params.append(charid)
    if prefixes:
        sql += ' AND (' + ' OR '.join('k LIKE ?' for _ in prefixes) + ')'
        params += [p + '%' for p in prefixes]
    cur.execute(sql, tuple(params))
    out = {}
    for c, k, n, s, fts, lts, fid, lid, v in cur.fetchall():
        out.setdefault(c, {})[k] = {'n': int(n), 's': s, 'first_ts': fts, 'last_ts': lts, 'first_id': fid, 'last_id': lid, 'v': v}
    return out


def n(t, key):
    return t.get(key, {}).get('n', 0)


def s(t, key):
    v = t.get(key, {}).get('s', 0) or 0
    return int(v) if float(v).is_integer() else v


def seen(t, kind):
    """[(value, row)] for seen:<kind>:*."""
    prefix = 'seen:{}:'.format(kind)
    return [(k[len(prefix):], row) for k, row in t.items() if k.startswith(prefix)]


def first_ts(t):
    return t.get('all', {}).get('first_ts') or None


if __name__ == '__main__':
    from db import get_connection
    conn = get_connection()
    cur = conn.cursor()
    t0 = time.time()
    hall_of_fame.refresh(cur)
    refresh(cur, force=True)
    print('tallies up to row', _meta(cur, 'tally_id'), 'in %.1fs' % (time.time() - t0))
    print('archived', archive(cur), 'rows')
