"""The live stream of a watched bot (the 3D viewer's feed).

The map server (src/map/utils/botwatch.cpp UpdateBotStream) sends, four times
a second for every bot being watched, a JSON datagram to 127.0.0.1:54231:

    {"t":"f", "c":charid, "ms":epoch_ms, "z":zone,
     "me":{"hp","mhp","mp","mmp","tp"},
     "e":[[id, kind, x, y, z, rot, hpp, animation, status, speed, target], ...],
     "l":[{"id","k","n","sz","m","eq":[head,body,hands,legs,feet,main,sub,ranged],"lv"}, ...]}

kind: 0 the bot, 1 a character, 2 a monster, 3 a pet / trust / ally. "l"
carries the look of anything new or changed (and everything every ten
seconds). Combat goes out as it happens: {"t":"e", "c":charid, "r":record}
- the battle record the live view's log already reads (battle_log.py).

Here: one thread receives them, keeps each bot's latest frame, looks and
recent events, and /api/bots/<id>/stream relays them to browsers as
Server-Sent Events. Watching through the stream keeps the bot watched
(world_bot_watch), as the live view's polling does.
"""

import collections
import json
import os
import socket
import threading
import time

from flask import Blueprint, Response, abort, stream_with_context

from db import get_connection

PORT          = int(os.environ.get('MIMIC_BOT_STREAM_PORT', '54231'))
WATCH_SEC     = 30   # (bots.py WATCH_SEC)
TOUCH_SEC     = 10   # re-mark it watched this often while a stream is open
EVENTS_KEPT   = 120
FRAME_WAIT    = 1.0  # seconds a stream waits for news before a keep-alive
STREAM_MAX_S  = 60 * 60
STALE_SEC     = 10 * 60  # a bot's stream data, kept this long after its last frame

botstream = Blueprint('botstream', __name__)


class _Bot:
    __slots__ = ('frame', 'looks', 'events', 'seq')

    def __init__(self):
        self.frame  = None
        self.looks  = {}
        self.events = collections.deque(maxlen=EVENTS_KEPT)  # (seq, record)
        self.seq    = 0


_bots = {}
_cond = threading.Condition()
_started = False
_status = {'listening': False, 'error': None, 'datagrams': 0, 'last': None}


def _receive():
    try:
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        sock.bind(('127.0.0.1', PORT))
    except OSError as exc:  # (another copy of the site has it)
        _status['error'] = str(exc)
        return
    _status['listening'] = True
    while True:
        try:
            data, _ = sock.recvfrom(65535)
            msg = json.loads(data.decode('utf-8', 'replace'))
        except (OSError, ValueError):
            continue
        cid = msg.get('c')
        if not cid:
            continue
        with _cond:
            bot = _bots.get(cid)
            if bot is None:
                bot = _bots[cid] = _Bot()
            bot.seq += 1
            if msg.get('t') == 'f':
                for look in msg.get('l') or []:
                    bot.looks[look.get('id')] = look
                if bot.frame and bot.frame.get('z') != msg.get('z'):
                    bot.looks = {l.get('id'): l for l in msg.get('l') or []}  # (zoned: a new crowd)
                bot.frame = msg
            elif msg.get('t') == 'e':
                bot.events.append((bot.seq, msg.get('r')))
            _status['datagrams'] += 1
            _status['last'] = time.time()
            # (bots nobody's streamed lately: forgotten, every few thousand)
            if _status['datagrams'] % 5000 == 0:
                cutoff = (time.time() - STALE_SEC) * 1000
                for old_id in [k for k, b in _bots.items() if b.frame and b.frame.get('ms', 0) < cutoff]:
                    del _bots[old_id]
            _cond.notify_all()


def start():
    global _started
    if _started:
        return
    _started = True
    threading.Thread(target=_receive, name='botstream', daemon=True).start()


def _touch(charid):
    conn = None
    try:
        conn = get_connection()
        cur = conn.cursor()
        cur.execute('INSERT INTO world_bot_watch (charid, until_ts) VALUES (?, ?) '
                    'ON DUPLICATE KEY UPDATE until_ts = VALUES(until_ts)', (charid, int(time.time()) + WATCH_SEC))
        conn.commit()
    except Exception:  # (the stream goes on; the next touch tries again)
        pass
    finally:
        if conn is not None:
            conn.close()


def _is_bot(charid):
    conn = get_connection()
    try:
        cur = conn.cursor()
        cur.execute('SELECT 1 FROM world_bots WHERE charid = ?', (charid,))
        return cur.fetchone() is not None
    finally:
        conn.close()


def _sse(kind, payload):
    return 'event: {}\ndata: {}\n\n'.format(kind, json.dumps(payload, separators=(',', ':')))


@botstream.route('/api/bots/<int:charid>/stream')
def api_bot_stream(charid):
    if not _is_bot(charid):
        abort(404)
    # Its sponsor (or a GM) only - xim_view.py may_watch.
    from xim_view import may_watch
    if not may_watch(charid):
        abort(403)
    start()
    _touch(charid)

    def gen():
        began = touched = time.time()
        # (only what happens from now: the backlog of old actions would play
        # out of context, before anything around it is there)
        with _cond:
            sent_seq = _bots[charid].seq if charid in _bots else 0
        sent_frame = None
        first = True
        yield 'retry: 2000\n\n'
        while time.time() - began < STREAM_MAX_S:
            with _cond:
                _cond.wait(FRAME_WAIT)
                bot = _bots.get(charid)
                frame = bot.frame if bot else None
                looks = list(bot.looks.values()) if (bot and first and frame) else None
                events = [r for s, r in bot.events if s > sent_seq] if bot else []
                seq = bot.seq if bot else 0
            if looks is not None:
                yield _sse('looks', looks)
                first = False
            for r in events:
                yield _sse('event', r)
            if frame is not None and frame is not sent_frame:
                sent_frame = frame
                yield _sse('frame', frame)
            elif not events:
                yield ': keep-alive\n\n'
            sent_seq = max(sent_seq, seq)
            if time.time() - touched >= TOUCH_SEC:
                touched = time.time()
                _touch(charid)

    resp = Response(stream_with_context(gen()), mimetype='text/event-stream')
    resp.headers['Cache-Control'] = 'no-cache'
    resp.headers['X-Accel-Buffering'] = 'no'
    return resp


@botstream.route('/api/botstream/status')
def api_stream_status():
    with _cond:
        bots = {cid: {'age': round(time.time() - (b.frame or {}).get('ms', 0) / 1000.0, 1) if b.frame else None,
                      'looks': len(b.looks), 'events': len(b.events)} for cid, b in _bots.items()}
    return dict(_status, port=PORT, bots=bots)
