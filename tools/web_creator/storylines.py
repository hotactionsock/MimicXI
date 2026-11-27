"""Storylines for the website: a bot's chapters (its storylines and their
beats) and "Today's events" - one short recap a day, written by Claude from
that day's notable moments (scripts/globals/worldbots_story.lua,
sql/world_bot_story.sql).

    storyline_of(cur, charid)      the profile's Storyline section (bots.py)
    start_daily(get_conn)          the nightly recap job (app.py)

Today's events: once a day (DAILY_HOUR:DAILY_MINUTE server time) every bot
with notable moments that day gets one recap - at most one a day, its top
MAX_BEATS moments by notability - sent as a single Message Batch (half
price; nobody waits on it) to STORY_MODEL. Needs the `anthropic` package and
credentials (ANTHROPIC_API_KEY, or an `ant auth login` profile); without
them the job logs once and does nothing.
"""
import datetime
import json
import os
import threading
import time

from db import get_connection

# Claude Haiku 5.5 to start (cheap: ~$3 a month at 600 bots a day); one
# setting to raise later. STORY_MODEL in the environment overrides it.
STORY_MODEL     = os.environ.get('STORY_MODEL', 'claude-haiku-5-5')
DAILY_HOUR      = 23
DAILY_MINUTE    = 40
MAX_BEATS       = 20       # a recap's moments at most (highest notability first)
MIN_NOTABILITY  = 3        # what makes the profile and the recap
MIN_BEATS       = 2        # fewer notable moments than this: no recap that day
RECAP_MAX_TOKENS = 600
BATCH_POLL_SEC  = 60
BATCH_MAX_WAIT_SEC = 6 * 3600
DONE_VAR        = 'WB_STORY_DAILY_DONE'  # server variable: the last day written (YYYYMMDD)

CHAPTERS_SHOWN  = 8
BEATS_PER_CHAPTER = 8
MOMENTS_SHOWN   = 12
MAX_SOLO_MOMENTS = 3       # big solo milestones (level 75, a BCNM...) among them
MAX_CHEERS_SHOWN = 3       # and cheers

# How notable the everyday log events are (story beats carry their own,
# data.note). Unlisted: not notable.
EVENT_NOTABILITY = {
    'unlocked_job': 3, 'nm_defeated': 3, 'bcnm_won': 4, 'bcnm_lost': 3, 'died': 2, 'raised': 2,
    'friends': 3, 'feud': 4, 'mentoring': 3, 'mentored': 3, 'gathering': 2, 'celebrated': 2,
    'joined': 2, 'ls_loot_awarded': 4, 'ls_loot_unclaimed': 3, 'ls_event_started': 3, 'ls_event_ended': 3,
    'craft_rank_up': 3, 'artifact': 3, 'casket': 2, 'job_gift': 3, 'new_gear': 2,
}


def _notability(category, event, data):
    if category == 'story':
        try:
            return int(data.get('note') or 0)
        except (TypeError, ValueError):
            return 0
    if event == 'level_up':
        level = data.get('level') or 0
        try:
            level = int(level)
        except (TypeError, ValueError):
            level = 0
        return 4 if level >= 75 else 3 if level % 10 == 0 or level in (30, 37, 50, 55, 60, 65, 70) else 1
    if category == 'linkshell' and event == 'joined':
        return 4
    return EVENT_NOTABILITY.get(event, 0)


def _parse(data):
    try:
        d = json.loads(data or '{}')
        return d if isinstance(d, dict) else {}
    except (TypeError, ValueError):
        return {}


# ── The profile's Storyline section ─────────────────────────────────────────

def storyline_of(cur, charid):
    """{today, chapters, moments} - or None before there's anything to show."""
    out = {'today': None, 'chapters': [], 'moments': []}

    try:
        cur.execute('SELECT day, text, beats, ts, title FROM world_bot_story_daily WHERE charid = ? ORDER BY day DESC LIMIT 1', (charid,))
        row = cur.fetchone()
    except Exception:  # (tables not created yet)
        return None
    if row:
        out['today'] = {'day': str(row[0]), 'text': row[1], 'beats': row[2], 'ts': row[3], 'title': row[4]}

    needle = ',%d,' % charid
    cur.execute('SELECT id, kind, owner, cast, stage, title, started, updated, ended, outcome FROM world_bot_story_threads '
                "WHERE owner = ? OR INSTR(CONCAT(',', cast, ','), ?) > 0 ORDER BY ended = 0 DESC, updated DESC LIMIT ?",
                (charid, needle, CHAPTERS_SHOWN))
    threads = cur.fetchall()
    if threads:
        cast_ids = set()
        for t in threads:
            cast_ids.update(int(x) for x in (t[3] or '').split(',') if x.strip().isdigit())
        names = {}
        if cast_ids:
            marks = ','.join('?' * len(cast_ids))
            cur.execute('SELECT charid, charname FROM chars WHERE charid IN (%s)' % marks, list(cast_ids))
            names = {int(c): n for c, n in cur.fetchall()}
        for t in threads:
            tid = t[0]
            like = '%%"thread":%d%%' % tid
            cur.execute("(SELECT id, ts, message, data FROM world_bot_log WHERE category = 'story' AND ts >= ? AND data LIKE ?) "
                        "UNION ALL (SELECT id, ts, message, data FROM world_bot_log_archive WHERE category = 'story' AND ts >= ? AND data LIKE ?) "
                        'ORDER BY id DESC LIMIT ?', (t[6] - 60, like, t[6] - 60, like, BEATS_PER_CHAPTER * 3))
            beats = []
            for _, ts, message, data in cur.fetchall():
                d = _parse(data)
                if d.get('thread') == tid:
                    beats.append({'ts': ts, 'text': message, 'note': d.get('note', 0)})
            beats = beats[:BEATS_PER_CHAPTER]
            beats.reverse()
            out['chapters'].append({
                'id': tid, 'kind': t[1], 'title': t[5] or t[1].replace('_', ' ').title(), 'stage': t[4],
                'started': t[6], 'updated': t[7], 'ended': t[8], 'outcome': t[9],
                'cast': [{'charid': c, 'name': names.get(c, '?')} for c in (int(x) for x in (t[3] or '').split(',') if x.strip().isdigit()) if c != charid],
                'beats': beats,
            })

    # Notable moments lately, newest first: moments with other people in them
    # (story beats outside a chapter, friendships, mentoring, feuds,
    # linkshells...), and only a few of the big solo milestones.
    cur.execute('SELECT ts, category, event, message, data FROM world_bot_log WHERE charid = ? AND ts > ? ORDER BY id DESC LIMIT 600',
                (charid, int(time.time()) - 7 * 86400))
    solo = cheers = 0
    seen = set()
    for ts, category, event, message, data in cur.fetchall():
        d = _parse(data)
        if d.get('thread'):
            continue
        if category == 'story':
            note = _notability(category, event, d)
        elif event in PEOPLE_EVENTS or (category == 'linkshell' and event in ('joined', 'left')):
            note = PEOPLE_EVENTS.get(event, (4,))[0]
        else:
            note = _notability(category, event, d)
            if note < 4 or solo >= MAX_SOLO_MOMENTS:
                continue
            solo += 1
        if event == 'celebrated':
            cheers += 1
            if cheers > MAX_CHEERS_SHOWN:
                continue
        if note >= MIN_NOTABILITY and message not in seen:
            seen.add(message)
            out['moments'].append({'ts': ts, 'text': message, 'note': note})
            if len(out['moments']) >= MOMENTS_SHOWN:
                break

    if not out['today'] and not out['chapters'] and not out['moments']:
        return None
    return out


# ── Today's events: the nightly recap ───────────────────────────────────────
#
# The recap is about people: what passed between the bot and others that day,
# who those others are to it, with the day's fighting and levelling reduced to
# a line of backdrop. A moment with someone in it belongs to everyone in it -
# Electra cheering Firion is Electra's moment too (the ids in its data).

# event: (notability, data keys holding the other bots' ids)
PEOPLE_EVENTS = {
    'friends': (4, ('otherId',)), 'rivals': (4, ('otherId',)), 'feud': (4, ('otherId',)),
    'mentoring': (4, ('mentee_id',)), 'mentored': (4, ('mentor_id',)),
    'celebrated': (3, ('by_ids',)), 'friends_called': (3, ('friend_ids',)),
    'gathering': (3, ()), 'poached': (5, ('invited_by',)), 'ls_loot_awarded': (4, ()),
    'ls_rivalry': (4, ()), 'ls_alliance': (4, ()), 'officer': (4, ()),
    'bcnm_won': (3, ('member_ids',)), 'bcnm_lost': (3, ('member_ids',)),
}
PEOPLE_CATEGORY_EVENTS = {('linkshell', 'joined'): 4, ('linkshell', 'left'): 4, ('party', 'joined'): 2}
MAX_PEOPLE_MOMENTS = 16
MAX_PARTY_LINES    = 3   # 'joined X's party' lines kept a day (the rest are routine)
MAX_CHEERS         = 5   # cheering lines kept a day (they'd crowd out the rest)
JOBS = ['', 'WAR', 'MNK', 'WHM', 'BLM', 'RDM', 'THF', 'PLD', 'DRK', 'BST', 'BRD', 'RNG', 'SAM', 'NIN', 'DRG',
        'SMN', 'BLU', 'COR', 'PUP', 'DNC', 'SCH', 'GEO', 'RUN']

SYSTEM = (
    "You write \"Today's events\": a short journal entry on a character's profile page for a Final Fantasy XI private "
    "server where the adventurers are AI-driven characters with personalities, who form friendships, rivalries, "
    "mentorships, grudges and bonds with each other. Write about the people. What passed between this character and "
    "others today, and what it means to them, is the story; fighting, levels and loot are backdrop - one sentence at "
    "most, or leave them out. 80 to 130 words, third person, past tense, like a chapter in an RPG character's journal: "
    "warm, a little wry, with some feeling. You may give the character, or someone in the entry, one short line of "
    "speech in double quotes if it fits their personality and the moment - a reaction to what happened, never a new "
    "fact. Use only the people, places, items and events given and the relationship notes; never invent meetings, "
    "outcomes or history. Refer to everyone by name and do not use 'he' or 'she' for anyone. Use plain ASCII "
    "(straight quotes, hyphens - no em dashes or other special characters). Reply in exactly this form:\n"
    "Title: <a short chapter title, 2 to 6 words>\n<the entry>"
)


def _day_bounds(day):
    start = datetime.datetime.combine(day, datetime.time.min)
    return int(start.timestamp()), int((start + datetime.timedelta(days=1)).timestamp())


def _ids(value):
    return [int(x) for x in str(value or '').split(',') if x.strip().isdigit()]


def _feeling(a):
    if a >= 60:
        return 'a close friend'
    if a >= 30:
        return 'a friend'
    if a <= -60:
        return 'a bitter rival'
    if a <= -30:
        return 'a rival'
    return 'an acquaintance'


def _relation_word(mine, theirs, parties):
    """What someone is to the bot, from both sides' affinity (-100 .. 100)."""
    out = _feeling(mine) if (mine or parties) else 'someone new'
    if theirs and _feeling(theirs) != _feeling(mine):
        out += ' (though to them, this one is %s)' % _feeling(theirs)
    if parties:
        out += ', %d part%s together' % (parties, 'y' if parties == 1 else 'ies')
    return out


def _gather(cur, day):
    """{charid: {name, job, level, traits, beats: [(ts, text, note)], who: [lines], backdrop: [lines]}}."""
    lo, hi = _day_bounds(day)
    cur.execute('SELECT charid FROM world_bots')
    bots = {int(r[0]) for r in cur.fetchall()}
    try:
        import testers
        bots -= set(testers.tester_ids(cur))
    except Exception:
        pass

    cur.execute('SELECT charid, ts, category, event, message, data FROM world_bot_log WHERE ts >= ? AND ts < ? ORDER BY id', (lo, hi))
    people, others, actions, leaders = {}, {}, {}, {}
    for cid, ts, category, event, message, data in cur.fetchall():
        cid = int(cid)
        d = _parse(data)
        if category == 'story':
            note = _notability(category, event, d)
            involved = [cid] + _ids(d.get('cast'))
        elif (category, event) in PEOPLE_CATEGORY_EVENTS:
            note = PEOPLE_CATEGORY_EVENTS[(category, event)]
            involved = [cid]
            if category == 'party':
                if d.get('leader'):
                    leaders.setdefault(cid, set()).add(d['leader'])
                if sum(1 for m in people.get(cid, []) if "'s party" in m[1]) >= MAX_PARTY_LINES:
                    continue
        elif event in PEOPLE_EVENTS:
            note, keys = PEOPLE_EVENTS[event]
            involved = [cid] + [i for k in keys for i in _ids(d.get(k))]
        else:
            actions.setdefault(cid, []).append((event, message, d))
            continue
        involved = list(dict.fromkeys(involved))
        for i in involved:
            if i not in bots:
                continue
            mine = people.setdefault(i, [])
            if not any(m[1] == message for m in mine):  # (the same line twice: once)
                mine.append((ts, message, note))
            for j in involved:
                if j != i:
                    others.setdefault(i, set()).add(j)

    # Only bots with someone in their day get a recap.
    ids = [c for c, m in people.items() if any(n >= MIN_NOTABILITY for _, _, n in m) and len(m) >= MIN_BEATS]
    if not ids:
        return {}
    marks = ','.join('?' * len(ids))
    cur.execute('SELECT c.charid, c.charname, s.mjob, s.mlvl FROM chars c JOIN char_stats s ON s.charid = c.charid WHERE c.charid IN (%s)' % marks, ids)
    info = {int(c): (n, j, l) for c, n, j, l in cur.fetchall()}
    cur.execute("SELECT charid, varname, value FROM char_vars WHERE charid IN (%s) AND varname IN "
                "('WB_P_SOC', 'WB_P_CMP', 'WB_P_LOY', 'WB_P_RCK', 'WB_P_GRD')" % marks, ids)
    traits = {}
    for c, v, val in cur.fetchall():
        traits.setdefault(int(c), {})[v] = int(val)

    # Party leaders named in the day count as people in it too.
    names = sorted({n for c in ids for n in leaders.get(c, ())})
    if names:
        cur.execute('SELECT charid, charname FROM chars WHERE charname IN (%s)' % ','.join('?' * len(names)), names)
        by_name = {n: int(c) for c, n in cur.fetchall()}
        for c in ids:
            for n in leaders.get(c, ()):
                if by_name.get(n) and by_name[n] != c:
                    others.setdefault(c, set()).add(by_name[n])

    # Who everyone is to the bot (affinity both ways, parties together).
    pairs = {c: sorted(others.get(c, set()) - {c})[:12] for c in ids}
    everyone = sorted({o for v in pairs.values() for o in v})
    other_names, feel = {}, {}
    if everyone:
        cur.execute('SELECT charid, charname FROM chars WHERE charid IN (%s)' % ','.join('?' * len(everyone)), everyone)
        other_names = {int(c): n for c, n in cur.fetchall()}
        holders = sorted(set(ids) | set(everyone))
        wanted = sorted({'WB_R_%d' % o for o in everyone} | {'WB_RN_%d' % o for o in everyone} | {'WB_R_%d' % c for c in ids})
        for i in range(0, len(wanted), 2000):
            chunk = wanted[i:i + 2000]
            cur.execute('SELECT charid, varname, value FROM char_vars WHERE charid IN (%s) AND varname IN (%s)'
                        % (','.join('?' * len(holders)), ','.join('?' * len(chunk))), holders + chunk)
            for c, v, val in cur.fetchall():
                feel[(int(c), v)] = int(val)

    out = {}
    for cid in ids:
        if cid not in info:
            continue
        name, job, level = info[cid]
        moments, cheers = [], 0
        for b in sorted(people[cid], key=lambda b: (-b[2], b[0])):
            if ' cheered ' in b[1]:
                cheers += 1
                if cheers > MAX_CHEERS:
                    continue
            moments.append(b)
        moments = moments[:MAX_PEOPLE_MOMENTS]
        moments.sort(key=lambda b: b[0])
        who = []
        for o in pairs[cid]:
            if o in other_names:
                mine = feel.get((cid, 'WB_R_%d' % o), 0) / 10
                theirs = feel.get((o, 'WB_R_%d' % cid), 0) / 10
                who.append('%s: %s' % (other_names[o], _relation_word(mine, theirs, feel.get((cid, 'WB_RN_%d' % o), 0))))
        out[cid] = {'name': name, 'job': JOBS[job] if 0 < (job or 0) < len(JOBS) else '?', 'level': level,
                    'traits': traits.get(cid, {}), 'beats': moments, 'who': who,
                    'backdrop': _backdrop(actions.get(cid, []))}
    return out


def _backdrop(actions):
    """The day's fighting, levelling and loot, in a few lines."""
    levels, nms, artifact, other = {}, [], [], []
    deaths = 0
    for event, message, d in actions:
        if event == 'level_up':
            job = int(d.get('job') or 0)
            lv = int(d.get('level') or 0)
            lo, hi = levels.get(job, (lv - 1, lv))
            levels[job] = (min(lo, lv - 1), max(hi, lv))
        elif event == 'nm_defeated':
            nms.append(message.split('notorious monster', 1)[-1].strip())
        elif event == 'artifact':
            artifact.append(message.split(':', 1)[-1].strip())
        elif event == 'died':
            deaths += 1
        elif event in ('unlocked_job', 'craft_rank_up', 'job_gift', 'changed_job') and len(other) < 4:
            other.append(message)
    lines = []
    if levels:
        lines.append('Levels: ' + ', '.join('%s %d -> %d' % (JOBS[j] if 0 < j < len(JOBS) else '?', lo, hi) for j, (lo, hi) in levels.items()))
    if nms:
        nms = list(dict.fromkeys(nms))
        lines.append('Notorious monsters defeated (%d): %s%s' % (len(nms), ', '.join(nms[:4]), ' and more' if len(nms) > 4 else ''))
    if artifact:
        lines.append('Artifact gear received: ' + ', '.join(artifact))
    if deaths:
        lines.append('Fell in battle %d time%s' % (deaths, '' if deaths == 1 else 's'))
    return lines + other


def _describe_traits(t):
    words = []
    for var, low, high in (('WB_P_SOC', 'a loner', 'sociable'), ('WB_P_CMP', 'easygoing', 'competitive'),
                           ('WB_P_LOY', 'fickle', 'loyal'), ('WB_P_RCK', 'careful', 'reckless'),
                           ('WB_P_GRD', 'generous', 'greedy')):
        v = t.get(var)
        if v is None:
            continue
        if v >= 70:
            words.append(high)
        elif v <= 30:
            words.append(low)
    return ', '.join(words) or 'even-tempered'


def _prompt(entry):
    name = entry['name']
    lines = ['%s %s' % (time.strftime('%H:%M', time.localtime(ts)), text) for ts, text, _ in entry['beats']]
    parts = ['Character: %s, currently a level %s %s. Personality: %s.' % (name, entry['level'], entry['job'], _describe_traits(entry['traits']))]
    if entry['who']:
        parts.append("Who the people in today's story are to %s:\n%s" % (name, '\n'.join('- ' + w for w in entry['who'])))
    parts.append('What passed between %s and others today:\n%s' % (name, '\n'.join(lines)))
    if entry['backdrop']:
        parts.append('The rest of the day (backdrop only):\n%s' % '\n'.join('- ' + b for b in entry['backdrop']))
    return '\n\n'.join(parts)


def _split_title(text):
    """'Title: X' then the entry -> (X, entry)."""
    text = text.strip()
    first, _, rest = text.partition('\n')
    if first.lower().startswith('title:') and rest.strip():
        return first[6:].strip().strip('"')[:80], rest.strip()
    return '', text


def _client():
    try:
        import anthropic
    except ImportError:
        return None, 'the anthropic package is not installed'
    try:
        return anthropic.Anthropic(), None
    except Exception as e:  # (no credentials)
        return None, str(e)


def run_daily(get_conn, day=None):
    """Writes today's recaps (or `day`'s). Returns a short status line."""
    day = day or datetime.date.today()
    client, why = _client()
    if client is None:
        return 'Today\'s events skipped: %s' % why

    conn = get_conn()
    try:
        cur = conn.cursor()
        entries = _gather(cur, day)
        cur.execute("SELECT charid FROM world_bot_story_daily WHERE day = ? AND model <> 'preview'", (day,))  # (a preview is written over)
        done = {int(r[0]) for r in cur.fetchall()}
    finally:
        conn.close()
    entries = {c: e for c, e in entries.items() if c not in done}  # (one a day at most)
    if not entries:
        return 'Today\'s events: nothing to write for %s' % day

    requests = [{
        'custom_id': 'bot-%d' % cid,
        'params': {
            'model': STORY_MODEL,
            'max_tokens': RECAP_MAX_TOKENS,
            'system': [{'type': 'text', 'text': SYSTEM, 'cache_control': {'type': 'ephemeral'}}],
            'messages': [{'role': 'user', 'content': _prompt(e)}],
        },
    } for cid, e in entries.items()]
    batch = client.messages.batches.create(requests=requests)

    waited = 0
    while waited < BATCH_MAX_WAIT_SEC:
        batch = client.messages.batches.retrieve(batch.id)
        if batch.processing_status == 'ended':
            break
        time.sleep(BATCH_POLL_SEC)
        waited += BATCH_POLL_SEC
    if batch.processing_status != 'ended':
        return 'Today\'s events: batch %s still running after %ds' % (batch.id, waited)

    written = failed = 0
    conn = get_conn()
    try:
        cur = conn.cursor()
        for result in client.messages.batches.results(batch.id):  # (any order: keyed by custom_id)
            cid = int(result.custom_id.split('-', 1)[1])
            if result.result.type != 'succeeded':
                failed += 1
                continue
            msg = result.result.message
            if msg.stop_reason == 'refusal':
                failed += 1
                continue
            title, text = _split_title(''.join(b.text for b in msg.content if b.type == 'text'))
            if not text:
                failed += 1
                continue
            cur.execute('INSERT INTO world_bot_story_daily (charid, day, title, text, beats, model, ts) VALUES (?, ?, ?, ?, ?, ?, ?) '
                        'ON DUPLICATE KEY UPDATE title = VALUES(title), text = VALUES(text), beats = VALUES(beats), model = VALUES(model), ts = VALUES(ts)',
                        (cid, day, title, text, len(entries[cid]['beats']), STORY_MODEL, int(time.time())))
            written += 1
        conn.commit()
    finally:
        conn.close()
    return 'Today\'s events for %s: %d written, %d failed (%s)' % (day, written, failed, STORY_MODEL)


def start_daily(get_conn):
    """The nightly job, in a thread: once a day after DAILY_HOUR:DAILY_MINUTE."""
    def due_today():
        now = datetime.datetime.now()
        return (now.hour, now.minute) >= (DAILY_HOUR, DAILY_MINUTE)

    def done_for(day):
        conn = get_conn()
        try:
            cur = conn.cursor()
            cur.execute('SELECT value FROM server_variables WHERE name = ?', (DONE_VAR,))
            row = cur.fetchone()
            return bool(row) and int(row[0]) >= int(day.strftime('%Y%m%d'))
        finally:
            conn.close()

    def mark(day):
        conn = get_conn()
        try:
            cur = conn.cursor()
            cur.execute('INSERT INTO server_variables (name, value) VALUES (?, ?) ON DUPLICATE KEY UPDATE value = VALUES(value)',
                        (DONE_VAR, int(day.strftime('%Y%m%d'))))
            conn.commit()
        finally:
            conn.close()

    def loop():
        warned = False
        while True:
            try:
                today = datetime.date.today()
                if due_today() and not done_for(today):
                    status = run_daily(get_conn, today)
                    print('[storylines]', status)
                    if 'skipped' in status:
                        if not warned:
                            warned = True
                    else:
                        mark(today)
            except Exception as e:  # keep going; try next time
                print('[storylines] daily recap failed:', e)
            time.sleep(600)

    t = threading.Thread(target=loop, name='storyline-daily', daemon=True)
    t.start()
    return t
