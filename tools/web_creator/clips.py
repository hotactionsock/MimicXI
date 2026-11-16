"""
Clips of the live camera's big moments.

MediaMTX keeps a rolling two-hour recording of the camera (tools/stream/
mediamtx.yml: record on the "cam" path) and serves any stretch of it through
its playback server (127.0.0.1:9996, local only). A background thread here
watches the bots' activity log for big moments (CLIP_EVENTS) that happened
to the bot ON CAMERA at the time - the camera_on log says who that was - and,
once the recording has caught up, saves the CLIP_BEFORE..CLIP_AFTER seconds
around it as clips/<id>.mp4 with a thumbnail, listed in world_bot_clips.

    GET /api/clips[?charid=N][&limit=N]   newest first
    GET /clips/<file>                     the video / thumbnail
"""

import json
import os
import subprocess
import threading
import time
import urllib.error
import urllib.request
from datetime import datetime, timezone

from flask import Blueprint, abort, jsonify, request, send_from_directory

from db import get_connection

clips = Blueprint('clips', __name__)

HERE        = os.path.dirname(os.path.abspath(__file__))
CLIP_DIR    = os.path.join(HERE, 'clips')
FFMPEG      = os.path.join(HERE, '..', 'stream', 'bin', 'ffmpeg.exe')
PLAYBACK    = os.environ.get('MIMICXI_PLAYBACK', 'http://127.0.0.1:9996')

# The moments worth a clip, and how each reads. A level-up only every
# LEVEL_STEP levels (they're the most common by far).
CLIP_EVENTS = ('bcnm_won', 'nm_defeated', 'level_up')
LEVEL_STEP  = 5
CLIP_BEFORE = 40      # seconds of the run-up (the fight)
CLIP_AFTER  = 12      # and after (the victory pose, the cheer)
SETTLE_SEC  = 20      # the recording's parts are written each second: wait a little past the end
ARRIVE_SEC  = 14      # a clip starts no sooner than this after the camera got to the bot (zoning in: ~13s till the characters show)
MIN_CLIP    = 15      # shorter than this (the camera only just got there): no clip
SAME_BOT_GAP = 90     # one clip per bot per this long (a kill and a level-up together: the first)
KEEP        = 150     # clips kept; the oldest go (~17 MB each)
TICK_SEC    = 15
SCAN_BACK   = 15 * 60 # on start, look this far back (clips made before a restart are kept)

_lock  = threading.Lock()
_state = {'scanned': 0}


def _ensure_table(cur):
    cur.execute('''CREATE TABLE IF NOT EXISTS world_bot_clips (
        id INT UNSIGNED NOT NULL AUTO_INCREMENT PRIMARY KEY,
        charid INT UNSIGNED NOT NULL,
        ts INT UNSIGNED NOT NULL,
        event VARCHAR(32) NOT NULL,
        title VARCHAR(255) NOT NULL,
        file VARCHAR(64) NOT NULL,
        thumb VARCHAR(64) NOT NULL DEFAULT '',
        seconds SMALLINT UNSIGNED NOT NULL DEFAULT 0,
        log_id INT UNSIGNED NOT NULL DEFAULT 0,
        created INT UNSIGNED NOT NULL,
        KEY (charid, ts), KEY (ts), UNIQUE KEY (log_id)
    ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4''')


def _on_camera_since(cur, charid, ts):
    """When the camera came to this bot, if it was the one on camera at `ts`;
    else None. (The spectator logs camera_on again on each zone-in after it -
    'resumed' - so the shot began at the first of the run.)"""
    cur.execute("SELECT charid, ts FROM world_bot_log WHERE event = 'camera_on' AND ts <= ? ORDER BY id DESC LIMIT 50", (ts,))
    since = None
    for cid, at in cur.fetchall():
        if cid != charid:
            break
        since = at
    return since


def _worth(event, data):
    if event != 'level_up':
        return True
    try:
        level = int(json.loads(data or '{}').get('level') or 0)
    except (ValueError, TypeError):
        return False
    return level > 0 and level % LEVEL_STEP == 0


def _iso(ts):
    return datetime.fromtimestamp(ts, timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')


def _save(log_id, ts, since=None):
    """The recording around ts -> (file, thumb, seconds), or None. Not from
    before the camera reached the bot (`since` + ARRIVE_SEC)."""
    start = ts - CLIP_BEFORE
    if since is not None:
        start = max(start, since + ARRIVE_SEC)
    seconds = ts + CLIP_AFTER - start
    if seconds < MIN_CLIP:
        return None
    os.makedirs(CLIP_DIR, exist_ok=True)
    name = 'clip_%d' % log_id
    video = os.path.join(CLIP_DIR, name + '.mp4')
    url = '%s/get?path=cam&start=%s&duration=%d&format=mp4' % (PLAYBACK, _iso(start), seconds)
    try:
        with urllib.request.urlopen(url, timeout=60) as r, open(video, 'wb') as f:
            while True:
                chunk = r.read(1 << 16)
                if not chunk:
                    break
                f.write(chunk)
    except (urllib.error.URLError, OSError) as e:
        print('[clips] no recording for log %d: %s' % (log_id, e))
        try:
            os.remove(video)
        except OSError:
            pass
        return None
    if os.path.getsize(video) < 200 * 1024:  # (a stretch the recording doesn't cover)
        os.remove(video)
        return None

    # The thumbnail: the moment itself.
    thumb = name + '.jpg'
    try:
        subprocess.run([FFMPEG, '-hide_banner', '-loglevel', 'error', '-y', '-ss', str(max(0, ts - start - 1)), '-i', video,
                        '-frames:v', '1', '-vf', 'scale=480:-2', '-q:v', '4', os.path.join(CLIP_DIR, thumb)],
                       timeout=30, check=True)
    except (subprocess.SubprocessError, OSError):
        thumb = ''
    return name + '.mp4', thumb, seconds


def _prune(cur):
    cur.execute('SELECT id, file, thumb FROM world_bot_clips ORDER BY id DESC LIMIT 1000 OFFSET ?', (KEEP,))
    for cid, video, thumb in cur.fetchall():
        for f in (video, thumb):
            if f:
                try:
                    os.remove(os.path.join(CLIP_DIR, f))
                except OSError:
                    pass
        cur.execute('DELETE FROM world_bot_clips WHERE id = ?', (cid,))


def _tick(cur):
    now = int(time.time())
    with _lock:
        since = _state['scanned'] or now - SCAN_BACK
    until = now - CLIP_AFTER - SETTLE_SEC
    if until <= since:
        return

    cur.execute('SELECT id, ts, charid, event, message, data FROM world_bot_log WHERE ts > ? AND ts <= ? AND event IN (%s) ORDER BY id'
                % ','.join('?' * len(CLIP_EVENTS)), (since, until) + CLIP_EVENTS)
    rows = cur.fetchall()
    with _lock:
        _state['scanned'] = until

    for log_id, ts, charid, event, message, data in rows:
        if not _worth(event, data):
            continue
        since = _on_camera_since(cur, charid, ts)
        if since is None:
            continue
        cur.execute('SELECT 1 FROM world_bot_clips WHERE log_id = ? OR (charid = ? AND ABS(CAST(ts AS SIGNED) - ?) < ?) LIMIT 1',
                    (log_id, charid, ts, SAME_BOT_GAP))
        if cur.fetchone():
            continue
        saved = _save(log_id, ts, since)
        if saved is None:
            continue
        video, thumb, seconds = saved
        cur.execute('INSERT INTO world_bot_clips (charid, ts, event, title, file, thumb, seconds, log_id, created)'
                    ' VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
                    (charid, ts, event, (message or event)[:255], video, thumb, seconds, log_id, int(time.time())))
        print('[clips] saved %s: %s' % (video, message))
    _prune(cur)


def start_clipper(every_sec=TICK_SEC):
    def loop():
        conn = get_connection()
        try:
            _ensure_table(conn.cursor())
        finally:
            conn.close()
        while True:
            conn = get_connection()
            try:
                _tick(conn.cursor())
            except Exception as e:  # keep going; log and try next time
                print('[clips] failed:', e)
            finally:
                conn.close()
            time.sleep(every_sec)

    t = threading.Thread(target=loop, name='camera-clips', daemon=True)
    t.start()
    return t


# ── API ──────────────────────────────────────────────────────────────────────

def clip_list(cur, charid=None, limit=12):
    sql = ('SELECT k.id, k.charid, c.charname, k.ts, k.event, k.title, k.file, k.thumb, k.seconds'
           ' FROM world_bot_clips k JOIN chars c ON c.charid = k.charid')
    args = ()
    if charid:
        sql += ' WHERE k.charid = ?'
        args = (charid,)
    sql += ' ORDER BY k.ts DESC LIMIT ?'
    cur.execute(sql, args + (limit,))
    return [{'id': r[0], 'charid': r[1], 'name': r[2], 'ts': r[3], 'event': r[4], 'title': r[5],
             'url': '/clips/' + r[6], 'thumb': ('/clips/' + r[7]) if r[7] else None, 'seconds': r[8]}
            for r in cur.fetchall()]


@clips.route('/api/clips')
def api_clips():
    try:
        charid = int(request.args.get('charid') or 0) or None
        limit = max(1, min(48, int(request.args.get('limit') or 12)))
    except ValueError:
        return jsonify(error='bad charid or limit'), 400
    conn = get_connection()
    try:
        cur = conn.cursor()
        try:
            return jsonify(clips=clip_list(cur, charid, limit))
        except Exception:  # (no table yet: the clipper hasn't run)
            return jsonify(clips=[])
    finally:
        conn.close()


@clips.route('/clips/<path:name>')
def clip_file(name):
    if '/' in name or '\\' in name or not name.startswith('clip_'):
        abort(404)
    return send_from_directory(CLIP_DIR, name, conditional=True, max_age=86400)
