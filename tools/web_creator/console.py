"""World bot console - run !worldbot commands from the website, not in game.

Commands go into the `world_bot_commands` table; the map server polls it every
couple of seconds, runs each one exactly as if a GM had typed it, and writes
back what it printed (src/map/utils/botconsole.h,
scripts/globals/worldbots_console.lua). Admins only (accounts.priv >= 5).

    /console.html                     the console page (site/console.html)
    POST /api/console/commands        {"command": "online all"} -> the new command
                                      (delete commands also need "confirm": true)
    GET  /api/console/commands        the latest commands, newest first (?limit, max 100)
    GET  /api/console/commands/<id>   one command, with its output
"""
import re
import time

from flask import Blueprint, jsonify, request, session

from db import get_connection

console = Blueprint('console', __name__)

MAX_COMMAND_LEN = 255
PENDING_EXPIRY_SEC = 10 * 60  # the map server expires older pending commands (botconsole.cpp)

# Same as sql/world_bot_commands.sql, so the page works on a database that
# hasn't had that file imported yet. The map server creates it too.
_CREATE_TABLE = (
    'CREATE TABLE IF NOT EXISTS world_bot_commands ('
    '  id       int(10) unsigned NOT NULL AUTO_INCREMENT,'
    '  created  int(10) unsigned NOT NULL,'
    "  source   varchar(32)      NOT NULL DEFAULT '',"
    '  command  varchar(255)     NOT NULL,'
    "  status   varchar(8)       NOT NULL DEFAULT 'pending',"
    '  started  int(10) unsigned NOT NULL DEFAULT 0,'
    '  finished int(10) unsigned NOT NULL DEFAULT 0,'
    '  output   text             NULL,'
    '  PRIMARY KEY (id),'
    '  KEY status (status)'
    ') ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci'
)
_table_ready = False

_COLUMNS = 'id, created, source, command, status, started, finished, output'
_PREFIX = re.compile(r'^\s*!?worldbot\b\s*', re.IGNORECASE)


def normalize(text):
    """'!worldbot online all' / 'worldbot online all' / 'online all' -> 'online all'."""
    return ' '.join(_PREFIX.sub('', text or '').split())


def is_destructive(command):
    """Commands that can't be undone - the page asks before sending them."""
    return command.split(' ', 1)[0].lower() == 'delete'


def _row(r):
    return {
        'id':       r[0],
        'created':  r[1],
        'source':   r[2],
        'command':  r[3],
        'status':   r[4],
        'started':  r[5],
        'finished': r[6],
        'output':   r[7] or '',
    }


def _with_cursor(fn):
    global _table_ready
    conn = get_connection()
    cur = conn.cursor()
    try:
        if not _table_ready:
            cur.execute(_CREATE_TABLE)
            _table_ready = True
        return fn(cur)
    finally:
        cur.close()
        conn.close()


def _admin_error():
    if 'accid' not in session:
        return jsonify(error='Not signed in'), 401
    if not session.get('is_admin', False):
        return jsonify(error='Admins only'), 403
    return None


@console.route('/api/console/commands', methods=['POST'])
def api_console_queue():
    denied = _admin_error()
    if denied:
        return denied
    # JSON only: a plain cross-site form can't send it, so another site can't
    # queue commands with an admin's cookie.
    if not request.is_json:
        return jsonify(error='Send JSON'), 415

    data = request.get_json(silent=True) or {}
    command = normalize(str(data.get('command', '')))
    if not command:
        return jsonify(error='Type a command, e.g. "online all"'), 400
    if len(command) > MAX_COMMAND_LEN:
        return jsonify(error='That command is too long'), 400
    if is_destructive(command) and data.get('confirm') is not True:
        return jsonify(error='Delete commands need confirming', needs_confirm=True), 409

    source = str(session.get('username') or session['accid'])[:32]
    now = int(time.time())

    def queue(cur):
        cur.execute('INSERT INTO world_bot_commands (created, source, command) VALUES (?, ?, ?)', (now, source, command))
        new_id = cur.lastrowid
        cur.execute('SELECT ' + _COLUMNS + ' FROM world_bot_commands WHERE id = ?', (new_id,))
        return _row(cur.fetchone())

    return jsonify(_with_cursor(queue)), 201


@console.route('/api/console/commands')
def api_console_list():
    denied = _admin_error()
    if denied:
        return denied
    try:
        limit = max(1, min(int(request.args.get('limit', 30)), 100))
    except ValueError:
        limit = 30

    def latest(cur):
        cur.execute('SELECT ' + _COLUMNS + ' FROM world_bot_commands ORDER BY id DESC LIMIT ?', (limit,))
        return [_row(r) for r in cur.fetchall()]

    return jsonify({'now': int(time.time()), 'pending_expiry': PENDING_EXPIRY_SEC, 'commands': _with_cursor(latest)})


@console.route('/api/console/commands/<int:command_id>')
def api_console_get(command_id):
    denied = _admin_error()
    if denied:
        return denied

    def one(cur):
        cur.execute('SELECT ' + _COLUMNS + ' FROM world_bot_commands WHERE id = ?', (command_id,))
        r = cur.fetchone()
        return _row(r) if r else None

    row = _with_cursor(one)
    if row is None:
        return jsonify(error='No such command'), 404
    return jsonify(row)
