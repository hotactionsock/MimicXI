"""Bots an account creates for itself, sponsored by it from the start.

Beside its own characters (/api/create), a signed-in account can make up to
sponsors.BOTS_PER_ACCOUNT world bots (asked for 2026-11-25). Each is an
ordinary world bot - its own BOT_ account, the same AI, the same population -
that the account directs through the usual sponsor controls (sponsors.py). It
picks the bot's look, starting job, nation and a personality (the five traits
in worldbots_relations.lua). Retiring one ends the sponsorship: the bot stays
in the world as an unsponsored bot and the slot is free again.

The bot is made by the map server (!worldbot createfor, scripts/commands/
worldbot.lua) through world_bot_commands, like every console command; its
last output line is "CREATED <charid>" (online, personality set there) or
"CREATED <charid> OFFLINE" (personality written here) or "CREATE_FAILED ...".

    GET  /api/me/bots                       the account's bots, its limit, the personality presets
    POST /api/me/bots                       {"name","race","face","size","job","nation","personality"|"traits"}
    GET  /api/me/bots/pending/<command_id>  a creation that took longer than the POST waited
    POST /api/me/bots/<charid>/retire       release it to the world
"""
import json
import random
import re
import time

from flask import Blueprint, jsonify, request, session

import sponsors as sp

bot_create = Blueprint('bot_create', __name__)

WAIT_SEC = 20  # the POST waits this long for the map server (it polls every couple of seconds)
ACTION_CREATE = 'create'
ACTION_RETIRE = 'retire'
_RESULT = re.compile(r'^(CREATED (\d+)( OFFLINE)?|CREATE_FAILED (.*))$', re.M)

# worldbots_relations.lua TRAITS, in order (the createfor command's order).
TRAITS = [('sociable', 'WB_P_SOC'), ('competitive', 'WB_P_CMP'), ('loyal', 'WB_P_LOY'),
          ('reckless', 'WB_P_RCK'), ('greedy', 'WB_P_GRD')]
TRAIT_KEYS = [k for k, _ in TRAITS]
PERSONALITY_SET_VAR = 'WB_P_SET'
JITTER = 8  # each preset value +/- this, so two "Social" bots aren't twins

PRESETS = {
    'casual':      {'label': 'Casual', 'blurb': 'Plays at its own pace; not out to win anything.',
                    'traits': {'sociable': 55, 'competitive': 20, 'loyal': 50, 'reckless': 35, 'greedy': 35}},
    'social':      {'label': 'Social', 'blurb': 'Joins linkshells, parties often and sticks with its friends.',
                    'traits': {'sociable': 90, 'competitive': 40, 'loyal': 80, 'reckless': 35, 'greedy': 30}},
    'competitive': {'label': 'Competitive', 'blurb': 'Chases endgame shells, notorious monsters and records.',
                    'traits': {'sociable': 50, 'competitive': 90, 'loyal': 55, 'reckless': 50, 'greedy': 50}},
    'merchant':    {'label': 'Merchant', 'blurb': 'Watches the auction house, crafts and keeps a bazaar.',
                    'traits': {'sociable': 45, 'competitive': 45, 'loyal': 45, 'reckless': 20, 'greedy': 90}},
    'daredevil':   {'label': 'Daredevil', 'blurb': 'Takes tougher camps and bigger risks than it should.',
                    'traits': {'sociable': 55, 'competitive': 65, 'loyal': 40, 'reckless': 90, 'greedy': 45}},
    'random':      {'label': 'Random', 'blurb': 'Rolled like any other bot in the world.', 'traits': None},
}
PRESET_ORDER = ['casual', 'social', 'competitive', 'merchant', 'daredevil', 'random']


def _clamp(v):
    return max(0, min(100, int(round(v))))


def _traits_from(data):
    """The five trait values asked for, or None for a rolled personality.
    Raises ValueError with a message for the player."""
    custom = data.get('traits')
    if isinstance(custom, dict):
        try:
            return [_clamp(float(custom[k])) for k in TRAIT_KEYS]
        except (KeyError, TypeError, ValueError):
            raise ValueError('Give all five personality values (0-100).')

    preset = PRESETS.get(str(data.get('personality') or 'random'))
    if preset is None:
        raise ValueError('Pick a personality.')
    if preset['traits'] is None:
        return None
    return [_clamp(preset['traits'][k] + random.randint(-JITTER, JITTER)) for k in TRAIT_KEYS]


def _int(data, key):
    try:
        return int(data.get(key))
    except (TypeError, ValueError):
        return None


def _validate(data):
    name = str(data.get('name', '')).strip()
    race, face, size, job, nation = (_int(data, k) for k in ('race', 'face', 'size', 'job', 'nation'))
    if not (3 <= len(name) <= 15) or not name.isalpha() or not name.isascii():
        return None, 'Name must be 3-15 letters only.'
    if race is None or not 1 <= race <= 8:
        return None, 'Pick a race.'
    if face is None or not 0 <= face <= 23:
        return None, 'Pick a face.'
    if size is None or not 0 <= size <= 2:
        return None, 'Pick a size.'
    if job is None or not 1 <= job <= 6:
        return None, 'Pick a starting job.'
    if nation is None or not 0 <= nation <= 2:
        return None, 'Pick a starting nation.'
    try:
        traits = _traits_from(data)
    except ValueError as e:
        return None, str(e)
    return {'name': name[0].upper() + name[1:].lower(), 'race': race, 'face': face, 'size': size,
            'job': job, 'nation': nation, 'traits': traits}, None


def _finish(cur, accid, command_id):
    """Reads a createfor command's result and, once it's done, sponsors the
    bot. Returns (http status, body)."""
    cur.execute('SELECT status, output FROM world_bot_commands WHERE id = ?', (command_id,))
    row = cur.fetchone()
    cur.execute('SELECT detail FROM world_bot_sponsor_actions WHERE command_id = ? AND accid = ? AND action = ?',
                (command_id, accid, ACTION_CREATE))
    asked = cur.fetchone()
    if row is None or asked is None:
        return 404, {'error': 'No such creation.'}

    status, output = row
    if status in ('pending', 'running'):
        return 202, {'pending': True, 'command_id': command_id}

    m = None
    for m in _RESULT.finditer(output or ''):
        pass  # (the last result line)
    if m is None or m.group(4) is not None:
        reason = (m.group(4) if m else None) or 'the server did not create it'
        if 'taken' in reason:
            return 409, {'error': 'That name is already taken.'}
        return 502, {'error': 'Bot creation failed: %s.' % reason}

    charid = int(m.group(2))
    offline = m.group(3) is not None
    detail = json.loads(asked[0] or '{}')

    # Sponsored by its creator (once: a repeated poll finds the row there).
    if sp._sponsor_of(cur, charid) is None:
        cur.execute('INSERT INTO world_bot_sponsors (accid, charid, granted_by, granted_at, kind) VALUES (?, ?, ?, ?, ?)',
                    (accid, charid, sp._account_name(), int(time.time()), sp.KIND_CREATED))
        cur.execute('UPDATE world_bot_sponsor_actions SET charid = ? WHERE command_id = ? AND action = ?',
                    (charid, command_id, ACTION_CREATE))
        traits = detail.get('traits')
        if offline and traits:
            for (_, var), value in zip(TRAITS, traits):
                sp._set_var(cur, charid, var, value)
            sp._set_var(cur, charid, PERSONALITY_SET_VAR, 1)

    return 201, {'ok': True, 'charid': charid, 'name': detail.get('name'), 'online': not offline}


@bot_create.route('/api/me/bots')
def api_my_bots():
    presets = [{'key': k, 'label': PRESETS[k]['label'], 'blurb': PRESETS[k]['blurb'], 'traits': PRESETS[k]['traits']}
               for k in PRESET_ORDER]
    if not sp._signed_in():
        return jsonify(bots=[], limit=sp.BOTS_PER_ACCOUNT, presets=presets, traits=TRAIT_KEYS)
    bots, limit = sp._with_cursor(lambda cur: (sp.sponsored_bots(cur, session['accid']), sp.bot_limit(cur, session['accid'])))
    return jsonify(bots=bots, limit=limit, presets=presets, traits=TRAIT_KEYS)


@bot_create.route('/api/me/bots', methods=['POST'])
def api_create_bot():
    if not sp._signed_in():
        return jsonify(error='Not authenticated'), 401
    asked, error = _validate(request.get_json(silent=True) or {})
    if error:
        return jsonify(error=error), 400
    accid = session['accid']

    def queue(cur):
        limit = sp.bot_limit(cur, accid)
        if sp.sponsor_count(cur, accid) >= limit:
            return 409, {'error': 'You already have %d bots - retire one first%s.' % (
                limit, '' if limit >= sp.BOTS_HARD_CAP else ', or buy another slot in the shop')}
        cur.execute('SELECT 1 FROM chars WHERE charname = ?', (asked['name'],))
        if cur.fetchone():
            return 409, {'error': 'That name is already taken.'}
        # One creation at a time per account (a second click while waiting).
        cur.execute('SELECT 1 FROM world_bot_sponsor_actions h JOIN world_bot_commands c ON c.id = h.command_id'
                    " WHERE h.accid = ? AND h.action = ? AND c.status IN ('pending', 'running')", (accid, ACTION_CREATE))
        if cur.fetchone():
            return 409, {'error': 'A bot of yours is already being created - give it a moment.'}

        command = 'createfor %s %d %d %d %d %d' % (asked['name'], asked['race'], asked['face'], asked['size'],
                                                    asked['job'], asked['nation'])
        if asked['traits']:
            command += ' ' + ' '.join(str(v) for v in asked['traits'])
        now = int(time.time())
        account = sp._account_name()
        cur.execute('INSERT INTO world_bot_commands (created, source, command) VALUES (?, ?, ?)',
                    (now, ('create:' + account)[:32], command))
        command_id = cur.lastrowid
        cur.execute('INSERT INTO world_bot_sponsor_actions (ts, accid, account, charid, action, detail, command_id)'
                    ' VALUES (?, ?, ?, 0, ?, ?, ?)',
                    (now, accid, account, ACTION_CREATE,
                     json.dumps({'name': asked['name'], 'traits': asked['traits']})[:255], command_id))
        return 0, command_id

    status, body = sp._with_cursor(queue)
    if status:
        return jsonify(body), status

    command_id = body
    deadline = time.time() + WAIT_SEC
    while True:
        status, out = sp._with_cursor(lambda cur: _finish(cur, accid, command_id))
        if status != 202 or time.time() >= deadline:
            return jsonify(out), status
        time.sleep(1)


@bot_create.route('/api/me/bots/pending/<int:command_id>')
def api_create_bot_pending(command_id):
    if not sp._signed_in():
        return jsonify(error='Not authenticated'), 401
    status, out = sp._with_cursor(lambda cur: _finish(cur, session['accid'], command_id))
    return jsonify(out), status


@bot_create.route('/api/me/bots/<int:charid>/retire', methods=['POST'])
def api_retire_bot(charid):
    if not sp._signed_in():
        return jsonify(error='Not authenticated'), 401
    accid = session['accid']

    def retire(cur):
        sponsor = sp._sponsor_of(cur, charid)
        if sponsor is None or sponsor['accid'] != accid:
            return 404, {'error': 'You do not sponsor that bot.'}

        now = int(time.time())
        account = sp._account_name()
        # Released as it is - its jobs and current campaign stay - but nobody
        # holds it online or keeps it from endgame calls any more.
        if sp._online(cur, charid):
            for args in ('hold off', 'noendgame off'):
                cur.execute('INSERT INTO world_bot_commands (created, source, command) VALUES (?, ?, ?)',
                            (now, ('sponsor:' + account)[:32], 'sponsor %d %s by sponsor' % (charid, args)))
        else:
            sp._set_var(cur, charid, 'WB_S_HOLD', 0)
            sp._set_var(cur, charid, 'WB_S_NOEG', 0)
        cur.execute('DELETE FROM world_bot_sponsors WHERE charid = ?', (charid,))
        cur.execute('INSERT INTO world_bot_sponsor_actions (ts, accid, account, charid, action, detail, command_id)'
                    ' VALUES (?, ?, ?, ?, ?, ?, 0)',
                    (now, accid, account, charid, ACTION_RETIRE, 'Released to the world'))
        return 200, {'ok': True}

    status, body = sp._with_cursor(retire)
    return jsonify(body), status
