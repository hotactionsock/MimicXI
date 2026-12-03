"""The 3D live view (Xim) for sponsors: /xim/?mode=live&bot=<charid>.

The client (Xim, built from K:\\Xim\\source - a browser FFXI renderer, GPL v3)
draws the bot's surroundings from the game's own data files, so a viewer's
browser needs them. They are never served as files: the browser asks for
each one by an encrypted name, through a session only a signed-in sponsor of
the bot (or a GM) can open, and gets it back encrypted (ChaCha20) - Xim
decrypts it in memory, and its cache holds only ciphertext. Requests are
rate-limited per account. (A deterrent, not a vault: whatever a browser can
draw, a determined viewer can capture.)

    GET /xim/...                      the client (index.html, xim.js, ...)
    GET /api/xim/session?bot=<id>     {token, key, bot} - signed in, sponsor or GM
    GET /api/xim/a/<token>/<blob>     one asset; blob = nonce(16) + ChaCha20(name), base64url
"""

import base64
import hashlib
import hmac
import os
import secrets
import threading
import time

from cryptography.hazmat.primitives.ciphers import Cipher, algorithms
from flask import Blueprint, Response, abort, current_app, jsonify, request, send_from_directory, session

from db import get_connection

XIM_DIST = os.environ.get('MIMIC_XIM_DIST', r'K:\Xim\source\build\dist\js\productionExecutable')
if not os.path.isdir(XIM_DIST):
    XIM_DIST = r'K:\Xim\source\build\dist\js\developmentExecutable'
FFXI_DIR = os.environ.get('MIMIC_FFXI_DIR', r'G:\Games\FFXI\SquareEnix\FINAL FANTASY XI')

TOKEN_SEC        = 6 * 60 * 60
BYTES_PER_HOUR   = 3 * 1024 ** 3   # per account (a first visit is a few hundred MB)
CLIENT_FILES     = {'index.html', 'xim.js', 'main.css', 'env.json', 'mimic-live.js', 'favicon.ico'}

xim_view = Blueprint('xim_view', __name__)

_tokens = {}    # token -> {accid, bot, exp}
_usage = {}     # accid -> [(ts, bytes)]
_lock = threading.Lock()


_own = None


def _own_addresses():
    """This machine's own LAN addresses (a page opened here by its LAN IP)."""
    global _own
    if _own is None:
        import socket
        try:
            _own = set(socket.gethostbyname_ex(socket.gethostname())[2])
        except OSError:
            _own = set()
    return _own


def _local_request():
    """This machine itself, straight in (not through a tunnel or proxy - those
    add a forwarding header): the GM's own testing."""
    if request.remote_addr not in ('127.0.0.1', '::1') and request.remote_addr not in _own_addresses():
        return False
    return not any(h in request.headers for h in ('X-Forwarded-For', 'X-Real-IP', 'Forwarded', 'CF-Connecting-IP'))


def may_watch(charid):
    """A signed-in sponsor of this bot, a GM - or this machine itself."""
    if _local_request() or session.get('is_admin'):
        return True
    accid = session.get('accid')
    if not accid:
        return False
    conn = get_connection()
    try:
        cur = conn.cursor()
        cur.execute('SELECT accid FROM world_bot_sponsors WHERE charid = ?', (charid,))
        row = cur.fetchone()
        return bool(row and row[0] == accid)
    finally:
        conn.close()


def _key_for(accid):
    # Stable per account (Xim's cache - ciphertext - stays readable to it
    # next visit); never sent to anyone else.
    secret = current_app.secret_key
    if isinstance(secret, str):
        secret = secret.encode()
    return hmac.new(secret, b'xim-asset-key:' + str(accid).encode(), hashlib.sha256).digest()


def _chacha(key, nonce16, data):
    return Cipher(algorithms.ChaCha20(key, nonce16), mode=None).encryptor().update(data)


# ── The client ───────────────────────────────────────────────────────────────

@xim_view.route('/xim/')
def xim_index():
    return send_from_directory(XIM_DIST, 'index.html')


@xim_view.route('/xim/<path:name>')
def xim_client(name):
    # Only the client's own files - never the game's (those: /api/xim/a).
    if name not in CLIENT_FILES:
        abort(404)
    resp = send_from_directory(XIM_DIST, name)
    resp.headers['Cache-Control'] = 'no-cache'
    return resp


# ── A viewing session ────────────────────────────────────────────────────────

@xim_view.route('/api/xim/may')
def api_xim_may():
    """May this visitor watch this bot in 3D? (watch.html: its button)"""
    try:
        bot = int(request.args.get('bot', '0'))
    except ValueError:
        bot = 0
    return jsonify({'ok': bool(bot) and may_watch(bot)})


@xim_view.route('/api/xim/session')
def api_xim_session():
    try:
        bot = int(request.args.get('bot', '0'))
    except ValueError:
        abort(400)
    if not bot:
        abort(400)
    if not may_watch(bot):
        signed_in = 'accid' in session
        return jsonify({'error': 'only its sponsor can watch this bot' if signed_in else 'sign in to watch your bot'}), 403
    accid = session.get('accid') or 0  # (0: this machine, testing)
    token = secrets.token_urlsafe(24)
    now = time.time()
    with _lock:
        for t in [t for t, v in _tokens.items() if v['exp'] < now]:
            del _tokens[t]
        _tokens[token] = {'accid': accid, 'bot': bot, 'exp': now + TOKEN_SEC}
    return jsonify({'token': token, 'key': base64.b64encode(_key_for(accid)).decode(), 'bot': bot})


def _resolve(name):
    """A requested game file's real path, or None: game data (.DAT, the
    client's resource DLL) under the install, or Xim's own tables."""
    name = name.replace('\\', '/').lstrip('/')
    if '..' in name.split('/') or ':' in name:
        return None
    if name.startswith('landsandboat/'):
        base = XIM_DIST
    elif name.upper().endswith('.DAT') or name == 'FFXiMain.dll':
        base = FFXI_DIR
    else:
        return None
    path = os.path.normpath(os.path.join(base, name))
    if not path.startswith(os.path.normpath(base)) or not os.path.isfile(path):
        return None
    return path


@xim_view.route('/api/xim/a/<token>/<blob>')
def api_xim_asset(token, blob):
    now = time.time()
    with _lock:
        sess = _tokens.get(token)
    if not sess or sess['exp'] < now:
        abort(403)
    key = _key_for(sess['accid'])
    try:
        raw = base64.urlsafe_b64decode(blob + '=' * (-len(blob) % 4))
        name = _chacha(key, raw[:16], raw[16:]).decode('utf-8')
    except Exception:
        abort(400)
    path = _resolve(name)
    if path is None:
        abort(404)

    size = os.path.getsize(path)
    with _lock:
        used = [(t, b) for t, b in _usage.get(sess['accid'], []) if now - t < 3600]
        if sum(b for _, b in used) + size > BYTES_PER_HOUR:
            _usage[sess['accid']] = used
            return Response('slow down', status=429)
        used.append((now, size))
        _usage[sess['accid']] = used

    with open(path, 'rb') as f:
        data = f.read()
    nonce = b'\x00\x00\x00\x00' + os.urandom(12)  # (block counter 0, random nonce)
    resp = Response(nonce + _chacha(key, nonce, data), mimetype='application/octet-stream')
    resp.headers['Cache-Control'] = 'no-store'
    return resp
