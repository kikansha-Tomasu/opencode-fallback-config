#!/usr/bin/env bash
# ローカルに配置された fallback 設定の健全性を確認する。
set -euo pipefail

CONFIG_DIR="${HOME}/.config/opencode"
FALLBACK="${CONFIG_DIR}/opencode-fallback.jsonc"
OPENCODE_JSON="${CONFIG_DIR}/opencode.jsonc"

[ -f "$FALLBACK" ] || { echo "MISSING: $FALLBACK" >&2; exit 1; }

python - "$FALLBACK" <<'PY'
import json, re, sys
text = open(sys.argv[1], encoding='utf-8-sig').read()
text = re.sub(r'^\s*//.*$', '', text, flags=re.M)
d = json.loads(text)
models = d.get('fallback_models') or []
assert models, 'fallback_models is empty'
assert len(models) == len(set(models)), 'fallback_models has duplicates'
assert d.get('max_fallback_attempts', 0) >= len(models), 'max_fallback_attempts is shorter than the chain'
expected = [401, 402, 429, 500, 502, 503, 504]
assert d.get('retry_on_errors') == expected, 'retry_on_errors changed'
for key in ('timeout_seconds', 'cooldown_seconds'):
    assert isinstance(d.get(key), int) and d[key] > 0, key + ' must be positive'
print('CONFIG_OK models=%d max_attempts=%d' % (len(models), d['max_fallback_attempts']))
for m in models:
    print('  ' + m)
PY

if [ -f "$OPENCODE_JSON" ]; then
  python - "$OPENCODE_JSON" <<'PY'
import json, re, sys
text = open(sys.argv[1], encoding='utf-8-sig').read()
text = re.sub(r'^\s*//.*$', '', text, flags=re.M)
d = json.loads(text)
plugins = d.get('plugins') or []
assert plugins, 'no plugins configured'
for p in plugins:
    if 'fallback' in json.dumps(p):
        assert p.get('options') == {}, 'plugin.options must be {}'
print('OPTIONS_OK plugin.options is empty')
PY
fi

if command -v opencode >/dev/null 2>&1; then
  opencode debug config | grep -q 'assistant' && echo 'AGENT_OK default_agent=assistant' || true
fi

echo 'VERIFY_OK'
