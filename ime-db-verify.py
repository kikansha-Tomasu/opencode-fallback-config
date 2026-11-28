import json
import os
import sqlite3
import sys
import time
from pathlib import Path

suffix = sys.argv[1] if len(sys.argv) > 1 else '2c07551'
default_db = os.path.expanduser('~/.local/share/opencode/opencode.db')
db_path = sys.argv[2] if len(sys.argv) > 2 else os.environ.get('OPENCODE_DB_PATH', default_db)
min_time_ms = int(os.environ.get('IME_VERIFY_MIN_TIME_MS', sys.argv[3] if len(sys.argv) > 3 else 0))
max_age_ms = int(os.environ.get('IME_VERIFY_MAX_AGE_MS', '120000'))
expected = 'CtrlV\u691c\u8a3c' + suffix
now_ms = int(time.time() * 1000)
floor_ms = min_time_ms if min_time_ms > 0 else now_ms - max_age_ms


def cps(value):
    return ','.join(str(ord(ch)) for ch in value)


def text_of(raw):
    try:
        data = json.loads(raw)
    except Exception:
        return ''
    if isinstance(data, dict) and isinstance(data.get('text'), str):
        return data['text']
    return ''


path = Path(db_path)
if not path.is_file():
    print('DB_NOT_FOUND')
    sys.exit(3)

try:
    uri = path.resolve().as_uri() + '?mode=ro'
    con = sqlite3.connect(uri, uri=True)
except Exception:
    print('DB_OPEN_FAILED')
    sys.exit(3)

try:
    rows = con.execute(
        "select session_id, time_created, data from session_message "
        "where type = 'user' and data like '%\"text\"%' "
        "and time_created >= ? and time_created <= ? "
        "order by time_created desc limit 100",
        (floor_ms, now_ms),
    ).fetchall()
finally:
    con.close()

hits = []
for session_id, created, raw in rows:
    text = text_of(raw)
    if text.startswith('CtrlV'):
        hits.append((session_id, created, text))

if not hits:
    print('DB_NO_RECENT_CTRLV')
    sys.exit(2)

exact_hits = [hit for hit in hits if hit[2] == expected]
session_id, created, actual = exact_hits[0] if exact_hits else hits[0]
print('DB_SESSION=' + session_id)
print('DB_TIME_CREATED=' + str(created))
print('DB_EXPECTED_CP=' + cps(expected))
print('DB_ACTUAL_CP=' + cps(actual))
print('DB_EXACT=' + str(actual == expected))
sys.exit(0 if exact_hits else 1)
