import json
import os
import sqlite3
import sys
from pathlib import Path

suffix = sys.argv[1] if len(sys.argv) > 1 else '2c07551'
default_db = os.path.expanduser('~/.local/share/opencode/opencode.db')
db_path = sys.argv[2] if len(sys.argv) > 2 else os.environ.get('OPENCODE_DB_PATH', default_db)
expected = 'CtrlV\u691c\u8a3c' + suffix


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
        "select session_id, data from session_message "
        "where type = 'user' and data like '%\"text\"%' "
        "order by time_created desc limit 100"
    ).fetchall()
finally:
    con.close()

hits = []
for session_id, raw in rows:
    text = text_of(raw)
    if text.startswith('CtrlV'):
        hits.append((session_id, text))

if not hits:
    print('DB_NO_CTRLV')
    sys.exit(2)

session_id, actual = hits[0]
print('DB_SESSION=' + session_id)
print('DB_EXPECTED_CP=' + cps(expected))
print('DB_ACTUAL_CP=' + cps(actual))
print('DB_EXACT=' + str(actual == expected))
sys.exit(0 if actual == expected else 1)
