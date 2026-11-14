import os
import re
import mariadb


def _read_network_settings():
    script_dir = os.path.dirname(os.path.abspath(__file__))
    candidates = [
        os.environ.get('MIMIC_NETWORK_LUA', ''),
        os.path.join(script_dir, '../../settings/network.lua'),
        os.path.join(script_dir, '../../settings/default/network.lua'),
    ]
    for path in candidates:
        if path and os.path.exists(path):
            creds = {}
            with open(path) as f:
                for line in f:
                    for m in re.findall(r"(SQL_\w+)\s*=\s*(?:'([^']*)'|\"([^\"]*)\"|([^\s,}]+))", line):
                        key = m[0]
                        val = next((v for v in m[1:] if v), '')
                        creds[key] = val
            return creds
    raise FileNotFoundError(
        "Cannot find network.lua. Set MIMIC_NETWORK_LUA env var to the full path."
    )


def get_connection():
    c = _read_network_settings()
    return mariadb.connect(
        host=c.get('SQL_HOST', '127.0.0.1'),
        port=int(c.get('SQL_PORT', 3306)),
        user=c.get('SQL_LOGIN', 'root'),
        password=c.get('SQL_PASSWORD', ''),
        database=c.get('SQL_DATABASE', 'xidb'),
        autocommit=True,
    )


# A character's true main-job level, for display: char_jobs keeps each job's
# real level, while char_stats.mlvl is the *effective* one - lower while level
# synced (bot parties sync down to their leader). Needs char_jobs joined as
# TRUE_LEVEL_JOIN (on the alias "cs" for char_stats). Falls back to mlvl.
_JOB_ORDER = ('war', 'mnk', 'whm', 'blm', 'rdm', 'thf', 'pld', 'drk', 'bst', 'brd', 'rng', 'sam',
              'nin', 'drg', 'smn', 'blu', 'cor', 'pup', 'dnc', 'sch', 'geo', 'run')
TRUE_LEVEL      = 'CAST(COALESCE(NULLIF(CAST(ELT(cs.mjob, {}) AS UNSIGNED), 0), cs.mlvl) AS UNSIGNED)'.format(', '.join('tj.' + j for j in _JOB_ORDER))
TRUE_LEVEL_JOIN = ' LEFT JOIN char_jobs tj ON tj.charid = cs.charid'
