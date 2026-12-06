"""Current News: GM/Staff-editable news articles displayed on the home page.

Articles live in `web_news_articles` (auto-created on first use). Anyone can
read them; accounts with admin privileges (accounts.priv >= 5) or an in-game
GM character (chars.gmlevel > 0) can create, edit, pin, and delete articles.

    GET    /api/news           -> {'articles': [...], 'can_edit': bool}
    POST   /api/news           -> create article (JSON: title, body, tag, pinned)
    PUT    /api/news/<id>      -> update article (JSON: title, body, tag, pinned)
    DELETE /api/news/<id>      -> delete article
"""

import time

from flask import Blueprint, jsonify, request, session

from db import get_connection

news = Blueprint('news', __name__)

MAX_TITLE_LEN  = 160
MAX_TAG_LEN    = 32
MAX_AUTHOR_LEN = 64
MAX_ROLE_LEN   = 32
MAX_BODY_LEN   = 12000

_CREATE_TABLE = (
    'CREATE TABLE IF NOT EXISTS web_news_articles ('
    '  id          INT UNSIGNED NOT NULL AUTO_INCREMENT,'
    '  title       VARCHAR(160) NOT NULL,'
    "  tag         VARCHAR(32)  NOT NULL DEFAULT 'News',"
    '  body        TEXT         NOT NULL,'
    '  pinned      TINYINT(1)   NOT NULL DEFAULT 0,'
    "  author      VARCHAR(64)  NOT NULL DEFAULT 'Staff',"
    "  author_role VARCHAR(32)  NOT NULL DEFAULT '',"
    '  author_id   INT UNSIGNED NOT NULL DEFAULT 0,'
    '  created_at  INT UNSIGNED NOT NULL,'
    '  updated_at  INT UNSIGNED NOT NULL,'
    '  PRIMARY KEY (id),'
    '  KEY idx_pinned_created (pinned, created_at)'
    ') ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci'
)
_table_ready = False
_COLUMNS = 'id, title, tag, body, pinned, author, author_role, author_id, created_at, updated_at'


def _ensure_table(cur):
    global _table_ready
    if not _table_ready:
        cur.execute(_CREATE_TABLE)
        cur.execute("SHOW COLUMNS FROM web_news_articles LIKE 'author_role'")
        if cur.fetchone() is None:
            cur.execute("ALTER TABLE web_news_articles ADD COLUMN author_role VARCHAR(32) NOT NULL DEFAULT '' AFTER author")
        _table_ready = True


def _staff_role(cur):
    """Returns default staff role ('Admin', 'GM', or '') for the signed-in account."""
    if 'accid' not in session:
        return ''
    accid = session['accid']
    if session.get('is_admin', False):
        return 'Admin'
    cur.execute('SELECT priv FROM accounts WHERE id = ?', (accid,))
    row = cur.fetchone()
    if row and int(row[0] or 0) >= 5:
        session['is_admin'] = True
        return 'Admin'
    cur.execute('SELECT 1 FROM chars WHERE accid = ? AND gmlevel > 0 LIMIT 1', (accid,))
    if cur.fetchone() is not None:
        return 'GM'
    return ''


def _is_staff(cur):
    return bool(_staff_role(cur))


def _row(r):
    return {
        'id':          int(r[0]),
        'title':       r[1] or '',
        'tag':         r[2] or 'News',
        'body':        r[3] or '',
        'pinned':      bool(r[4]),
        'author':      r[5] or 'Staff',
        'author_role': r[6] or '',
        'author_id':   int(r[7] or 0),
        'created_at':  int(r[8] or 0),
        'updated_at':  int(r[9] or 0),
    }


def _validate_payload(data, default_role=''):
    title       = ' '.join(str(data.get('title') or '').split()).strip()
    tag         = ' '.join(str(data.get('tag') or 'News').split()).strip() or 'News'
    body        = str(data.get('body') or '').replace('\r\n', '\n').strip()
    pinned      = 1 if data.get('pinned') else 0
    author      = ' '.join(str(data.get('author') or '').split()).strip() or 'Staff'
    if 'author_role' in data:
        author_role = ' '.join(str(data.get('author_role') or '').split()).strip()
    else:
        author_role = default_role

    if not title:
        return None, 'Title is required.'
    if len(title) > MAX_TITLE_LEN:
        return None, f'Title must be at most {MAX_TITLE_LEN} characters.'
    if len(tag) > MAX_TAG_LEN:
        return None, f'Tag must be at most {MAX_TAG_LEN} characters.'
    if len(author) > MAX_AUTHOR_LEN:
        return None, f'Author name must be at most {MAX_AUTHOR_LEN} characters.'
    if len(author_role) > MAX_ROLE_LEN:
        return None, f'Role flag must be at most {MAX_ROLE_LEN} characters.'
    if not body:
        return None, 'Article body is required.'
    if len(body) > MAX_BODY_LEN:
        return None, f'Article body must be at most {MAX_BODY_LEN} characters.'
    return (title, tag, body, pinned, author, author_role), None


@news.route('/api/news', methods=['GET'])
def api_news_list():
    try:
        limit = max(1, min(50, int(request.args.get('limit', 20))))
    except ValueError:
        limit = 20

    conn = get_connection()
    cur = conn.cursor()
    try:
        _ensure_table(cur)
        default_role = _staff_role(cur)
        can_edit = bool(default_role)
        cur.execute(
            f'SELECT {_COLUMNS} FROM web_news_articles ORDER BY pinned DESC, created_at DESC LIMIT ?',
            (limit,),
        )
        articles = [_row(r) for r in cur.fetchall()]
        return jsonify(articles=articles, can_edit=can_edit, default_role=default_role)
    finally:
        cur.close()
        conn.close()


@news.route('/api/news', methods=['POST'])
def api_news_create():
    if 'accid' not in session:
        return jsonify(error='Not signed in'), 401
    if not request.is_json:
        return jsonify(error='Send JSON'), 415

    conn = get_connection()
    cur = conn.cursor()
    try:
        _ensure_table(cur)
        role = _staff_role(cur)
        if not role:
            return jsonify(error='GM / Staff only'), 403
        parsed, err = _validate_payload(request.get_json(silent=True) or {}, default_role=role)
        if err:
            return jsonify(error=err), 400
        title, tag, body, pinned, author, author_role = parsed
        now = int(time.time())
        cur.execute(
            'INSERT INTO web_news_articles (title, tag, body, pinned, author, author_role, author_id, created_at, updated_at) '
            'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)',
            (title, tag, body, pinned, author, author_role, int(session['accid']), now, now),
        )
        new_id = cur.lastrowid
        cur.execute(f'SELECT {_COLUMNS} FROM web_news_articles WHERE id = ?', (new_id,))
        article = _row(cur.fetchone())
        return jsonify(article=article), 201
    finally:
        cur.close()
        conn.close()


@news.route('/api/news/<int:article_id>', methods=['PUT'])
def api_news_update(article_id):
    if 'accid' not in session:
        return jsonify(error='Not signed in'), 401
    if not request.is_json:
        return jsonify(error='Send JSON'), 415

    conn = get_connection()
    cur = conn.cursor()
    try:
        _ensure_table(cur)
        role = _staff_role(cur)
        if not role:
            return jsonify(error='GM / Staff only'), 403
        cur.execute('SELECT id FROM web_news_articles WHERE id = ?', (article_id,))
        if cur.fetchone() is None:
            return jsonify(error='Article not found'), 404
        parsed, err = _validate_payload(request.get_json(silent=True) or {}, default_role=role)
        if err:
            return jsonify(error=err), 400
        title, tag, body, pinned, author, author_role = parsed
        now = int(time.time())
        cur.execute(
            'UPDATE web_news_articles SET title = ?, tag = ?, body = ?, pinned = ?, author = ?, author_role = ?, updated_at = ? WHERE id = ?',
            (title, tag, body, pinned, author, author_role, now, article_id),
        )
        cur.execute(f'SELECT {_COLUMNS} FROM web_news_articles WHERE id = ?', (article_id,))
        article = _row(cur.fetchone())
        return jsonify(article=article)
    finally:
        cur.close()
        conn.close()


@news.route('/api/news/<int:article_id>', methods=['DELETE'])
def api_news_delete(article_id):
    if 'accid' not in session:
        return jsonify(error='Not signed in'), 401

    conn = get_connection()
    cur = conn.cursor()
    try:
        _ensure_table(cur)
        if not _is_staff(cur):
            return jsonify(error='GM / Staff only'), 403
        cur.execute('DELETE FROM web_news_articles WHERE id = ?', (article_id,))
        if cur.rowcount == 0:
            return jsonify(error='Article not found'), 404
        return jsonify(deleted=article_id)
    finally:
        cur.close()
        conn.close()
