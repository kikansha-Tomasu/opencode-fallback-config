#!/usr/bin/env bash
# ローカルに配置された fallback 設定の健全性を確認する。
set -euo pipefail

CONFIG_DIR="${HOME}/.config/opencode"
FALLBACK="${CONFIG_DIR}/opencode-fallback.jsonc"
OPENCODE_JSON="${CONFIG_DIR}/opencode.jsonc"

[ -f "$FALLBACK" ] || { echo "MISSING: $FALLBACK" >&2; exit 1; }

# Both files are JSONC: comments and trailing commas are valid for the plugin.
JSONC_HELPER=$(mktemp "${TMPDIR:-/tmp}/opencode-jsonc.XXXXXX")
trap 'rm -f "$JSONC_HELPER"' EXIT
cat > "$JSONC_HELPER" <<'PY'
import json, re, sys

def load_jsonc(path):
    text = open(path, encoding='utf-8-sig').read()
    out = []
    i = 0
    in_string = False
    escaped = False
    while i < len(text):
        ch = text[i]
        if in_string:
            out.append(ch)
            if escaped:
                escaped = False
            elif ch == '\\':
                escaped = True
            elif ch == '"':
                in_string = False
            i += 1
            continue
        if ch == '"':
            in_string = True
            out.append(ch)
            i += 1
            continue
        if ch == '/' and i + 1 < len(text) and text[i + 1] == '/':
            while i < len(text) and text[i] not in '\r\n':
                i += 1
            continue
        if ch == '/' and i + 1 < len(text) and text[i + 1] == '*':
            i += 2
            while i + 1 < len(text) and not (text[i] == '*' and text[i + 1] == '/'):
                i += 1
            i += 2
            continue
        out.append(ch)
        i += 1
    return json.loads(re.sub(r',(\s*[}\]])', r'\1', ''.join(out)))
PY

python - "$JSONC_HELPER" "$FALLBACK" <<'PY'
import sys, importlib.util
from importlib.machinery import SourceFileLoader
spec = importlib.util.spec_from_loader('jsonc_helper', SourceFileLoader('jsonc_helper', sys.argv[1]))
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
d = mod.load_jsonc(sys.argv[2])
models = d.get('fallback_models') or []
assert models, 'fallback_models is empty'
assert len(models) == len(set(models)), 'fallback_models has duplicates'
assert d.get('max_fallback_attempts', 0) >= len(models), 'max_fallback_attempts is shorter than the chain'
codes = d.get('retry_on_errors')
assert isinstance(codes, list) and codes and all(isinstance(x, int) and 100 <= x <= 599 for x in codes), 'retry_on_errors must be a non-empty list of HTTP status codes'
for key in ('timeout_seconds', 'cooldown_seconds'):
    assert isinstance(d.get(key), int) and d[key] > 0, key + ' must be positive'
print('CONFIG_OK models=%d max_attempts=%d retry=%s' % (len(models), d['max_fallback_attempts'], ','.join(str(x) for x in codes)))
for m in models:
    print('  ' + m)
PY

if [ -f "$OPENCODE_JSON" ]; then
  python - "$JSONC_HELPER" "$OPENCODE_JSON" <<'PY'
import json, sys, importlib.util
from importlib.machinery import SourceFileLoader
spec = importlib.util.spec_from_loader('jsonc_helper', SourceFileLoader('jsonc_helper', sys.argv[1]))
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
d = mod.load_jsonc(sys.argv[2])
plugins = d.get('plugins') or []
assert plugins, 'no plugins configured'
for p in plugins:
    if 'fallback' in json.dumps(p):
        assert p.get('options') == {}, 'plugin.options must be {}'
print('OPTIONS_OK plugin.options is empty')
PY
fi

if command -v opencode >/dev/null 2>&1; then
  opencode debug config | grep -q 'assistant' || { echo 'AGENT_MISSING default_agent is not assistant' >&2; exit 1; }
  echo 'AGENT_OK default_agent=assistant'
fi

CLI_JSON="${CONFIG_DIR}/cli.json"
if [ -f "$CLI_JSON" ]; then
  python - "$CLI_JSON" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding='utf-8-sig'))
kb = d.get('keybinds') or {}
assert isinstance(kb, dict), 'keybinds must be an object'
def key_tokens(value):
    if isinstance(value, str):
        return [x.strip().lower() for x in value.split(',')]
    if isinstance(value, (list, tuple)):
        return [t for item in value for t in key_tokens(item)]
    if isinstance(value, dict):
        return [t for k, v in value.items() for t in key_tokens(k) + key_tokens(v)]
    return []
def has(action, key):
    return key.lower() in key_tokens(kb.get(action, ''))
assert has('prompt.editor', 'f4'), 'prompt.editor must include f4'
assert has('prompt.paste', 'ctrl+v'), 'prompt.paste must include ctrl+v (verified Japanese paste path)'
assert 'alt+p' not in key_tokens(kb), 'alt+p must not be bound anywhere: it inserts a literal p in mintty TUI'
assert has('agent.list', 'alt+o'), 'agent.list must include alt+o'
print('KEYBINDS_OK ctrl+v paste + f4 editor + alt+o agent list (alt+p removed globally)')
PY
fi

# The stale-session fix lives in the third-party plugin bundle. It is applied
# by apply-plugin-patch.sh and re-applied by update-fallback.sh.
PLUGIN_DISTS=(
  "${PLUGIN_DIR:-${HOME}/AppData/Roaming/npm/node_modules/opencode-runtime-fallback}/dist"
)
for cached in "${HOME}"/.cache/opencode/npm/opencode-runtime-fallback@*/*/node_modules/opencode-runtime-fallback; do
  if [ -d "$cached/dist" ]; then
    PLUGIN_DISTS+=("$cached/dist")
  fi
done
PATCH_FOUND=0
for dist in "${PLUGIN_DISTS[@]}"; do
  if grep -R -q 'function isSessionNotFound(' "$dist"/*.js 2>/dev/null \
    && grep -R -q 'isSessionNotFound(outcome.error)' "$dist"/*.js 2>/dev/null \
    && grep -R -q 'cancelRun(deletedRun, "soft")' "$dist"/*.js 2>/dev/null \
    && grep -R -q '__V2_COMPACTION_EXHAUST_SOFT__' "$dist"/*.js 2>/dev/null \
    && grep -R -q '__V2_COMPACTION_NOTIFY_DEDUPE__' "$dist"/*.js 2>/dev/null; then
    PATCH_FOUND=1
  fi
done
if [ "$PATCH_FOUND" = "1" ]; then
  echo 'PATCH_OK stale-session guard + soft exhaust + toast dedupe present'
else
  echo 'PATCH_MISSING run apply-plugin-patch.sh' >&2
  exit 1
fi

CLI_PATCH_HELPER="${CONFIG_DIR}/apply-cli-toast-patch.sh"
if [ ! -f "$CLI_PATCH_HELPER" ]; then
  echo 'CLI_TOAST_HELPER_MISSING run apply-cli-toast-patch.sh setup' >&2
  exit 1
fi
if ! bash "$CLI_PATCH_HELPER" check >/dev/null 2>&1; then
  echo 'CLI_TOAST_PATCH_MISSING run apply-cli-toast-patch.sh' >&2
  exit 1
fi
echo 'CLI_TOAST_OK native quota toast suppressed'

IME_PS1="${CONFIG_DIR}/ime-paste-verify.ps1"
IME_DB_VERIFIER="${CONFIG_DIR}/ime-db-verify.py"
if [ ! -f "$IME_PS1" ] || [ ! -f "$IME_DB_VERIFIER" ]; then
  echo 'IME_HARNESS_MISSING run the IME harness setup' >&2
  exit 1
fi
grep -q 'ime-db-verify.py' "$IME_PS1" || { echo 'IME_DB_CALL_MISSING' >&2; exit 1; }
grep -q 'DB_MISMATCH' "$IME_PS1" || { echo 'IME_DB_FAIL_CLOSED_MISSING' >&2; exit 1; }
grep -q 'DB_VERIFIER_NOT_FOUND' "$IME_PS1" || { echo 'IME_VERIFIER_MISSING_GUARD' >&2; exit 1; }
grep -q 'exit 8' "$IME_PS1" || { echo 'IME_VERIFIER_MISSING_EXIT' >&2; exit 1; }
grep -q "type = 'user'" "$IME_DB_VERIFIER" || { echo 'IME_DB_USER_FILTER_MISSING' >&2; exit 1; }
python - "$IME_DB_VERIFIER" >/dev/null 2>&1 <<'PY' || { echo 'IME_DB_PY_COMPILE_FAILED' >&2; exit 1; }
import sys
compile(open(sys.argv[1], encoding='utf-8').read(), sys.argv[1], 'exec')
PY
echo 'IME_HARNESS_OK db verifier wired + fail-closed + user filter'

echo 'VERIFY_OK'
