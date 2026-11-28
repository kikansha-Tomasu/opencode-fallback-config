#!/usr/bin/env bash
# Auto-update OpenCode fallback_models with the current inventory of
# opencode/* free models. The global opencode.jsonc has an empty plugin
# "options" object, so opencode-fallback.jsonc is the single source of truth
# for models, timeout, cooldown and notifications in both TUI and Desktop.
#
# LMStudio models are intentionally NOT added by default. The local provider
# stays available for manual model selection. To opt in, set INCLUDE_LMSTUDIO=1
# and load a tool-use-capable model whose context is >= LM_MIN_CONTEXT
# (default 32768, 65536 recommended for the ~37k-token assistant prompt).
#
# Verified 2026-11-28: qwen/qwen3.5-9b at 65536 context completes a real
# mock/fail -> lmstudio/qwen/qwen3.5-9b fallback with the full assistant.md
# prompt and returns FALLBACK_OK.
# Excluded by default: gemma templates reject OpenCode's consecutive tool-call
# roles ("Conversation roles must alternate user/assistant/user/assistant/...")
# and gemma-3n-e4b caps at 32768 context. Override with LM_EXCLUDE_MODELS="".
#
# Highest reasoning variant: models that expose low/medium/high/xhigh/max are
# pinned to the highest one available in the live model inventory. The plugin
# accepts provider/model#variant and validates the variant against its
# inventory, so a stale pin would silently drop that model from the chain.
# VARIANT_PINS=0 disables pinning (uses bare model IDs).
#
# The plugin defaults to max_fallback_attempts=10, which would leave the last
# entries of a longer chain unreachable in a single prompt. Keep the operator's
# value if higher, otherwise raise it to the number of chain entries.
# retry_on_errors is materialized here so plugin upgrades cannot silently
# change which HTTP statuses trigger a fallback.

set -euo pipefail

CONFIG_DIR="${HOME}/.config/opencode"
FALLBACK_FILE="${CONFIG_DIR}/opencode-fallback.jsonc"
INCLUDE_LMSTUDIO="${INCLUDE_LMSTUDIO:-0}"
LM_MIN_CONTEXT="${LM_MIN_CONTEXT:-32768}"
LM_EXCLUDE_MODELS="${LM_EXCLUDE_MODELS:-google/gemma-3n-e4b google/gemma-4-e4b}"
VARIANT_PINS="${VARIANT_PINS:-1}"

# opencode-fallback.jsonc is JSONC: the plugin accepts comments and trailing
# commas. Parse the same dialect here so an operator edit cannot silently
# reset preserved settings (timeout/cooldown/notify/retry/pins).
JSONC_HELPER=$(mktemp "${FALLBACK_FILE}.jsonchelper.XXXXXX")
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

# Preserve operator-tuned settings. opencode-fallback.jsonc stays the single
# source of truth; this script only refreshes the model list.
read_setting() {
  local key="$1" default="$2" value=""
  if [ -f "$FALLBACK_FILE" ] && command -v python >/dev/null 2>&1; then
    value=$(python - "$JSONC_HELPER" "$FALLBACK_FILE" "$key" "$default" <<'PY' 2>/dev/null
import sys, importlib.util
from importlib.machinery import SourceFileLoader
spec = importlib.util.spec_from_loader('jsonc_helper', SourceFileLoader('jsonc_helper', sys.argv[1]))
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
try:
    v = mod.load_jsonc(sys.argv[2]).get(sys.argv[3], sys.argv[4])
    print(str(v).lower() if isinstance(v, bool) else v)
except Exception:
    print(sys.argv[4])
PY
)
  fi
  if [ -z "$value" ]; then printf '%s' "$default"; else printf '%s' "$value"; fi
}
TIMEOUT_SECONDS=$(read_setting timeout_seconds 30)
COOLDOWN_SECONDS=$(read_setting cooldown_seconds 60)
NOTIFY_ON_FALLBACK=$(read_setting notify_on_fallback true)
case "$TIMEOUT_SECONDS" in (*[!0-9]*|'') TIMEOUT_SECONDS=30;; esac
case "$COOLDOWN_SECONDS" in (*[!0-9]*|'') COOLDOWN_SECONDS=60;; esac
case "$NOTIFY_ON_FALLBACK" in (true|false) ;; (*) NOTIFY_ON_FALLBACK=true;; esac

RETRY_CODES_DEFAULT="401, 402, 429, 500, 502, 503, 504"
read_retry_codes() {
  local value=""
  if [ -f "$FALLBACK_FILE" ] && command -v python >/dev/null 2>&1; then
    value=$(python - "$JSONC_HELPER" "$FALLBACK_FILE" "$RETRY_CODES_DEFAULT" <<'PY' 2>/dev/null
import sys, importlib.util
from importlib.machinery import SourceFileLoader
spec = importlib.util.spec_from_loader('jsonc_helper', SourceFileLoader('jsonc_helper', sys.argv[1]))
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
try:
    v = mod.load_jsonc(sys.argv[2]).get("retry_on_errors")
    if isinstance(v, list) and v and all(isinstance(x, int) and 100 <= x <= 599 for x in v):
        print(", ".join(str(x) for x in v))
    else:
        print(sys.argv[3])
except Exception:
    print(sys.argv[3])
PY
)
  fi
  if [ -n "$value" ]; then printf '%s' "$value"; else printf '%s' "$RETRY_CODES_DEFAULT"; fi
}
RETRY_CODES=$(read_retry_codes)
MAX_FALLBACK_ATTEMPTS=$(read_setting max_fallback_attempts 12)
case "$MAX_FALLBACK_ATTEMPTS" in (*[!0-9]*|'') MAX_FALLBACK_ATTEMPTS=12;; esac

# Resolve the highest reasoning variant per model from the running service's
# model inventory. Reasoning effort ordering used by OpenCode:
#   none < minimal < low < medium < high < xhigh < max
# The service is the same one the CLI/Desktop share. If it is unavailable,
# keep the pins already present in opencode-fallback.jsonc.
VARIANT_MAP=$(mktemp "${FALLBACK_FILE}.variants.XXXXXX")
trap 'rm -f "$VARIANT_MAP" "$JSONC_HELPER"' EXIT

read_variant_pins() {
  local dest="$1"
  python - "$JSONC_HELPER" "$FALLBACK_FILE" <<'PY' 2>/dev/null > "$dest" || printf '{}\n' > "$dest"
import json, sys, importlib.util
from importlib.machinery import SourceFileLoader
spec = importlib.util.spec_from_loader('jsonc_helper', SourceFileLoader('jsonc_helper', sys.argv[1]))
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
pins = {}
try:
    for ref in mod.load_jsonc(sys.argv[2]).get("fallback_models", []):
        if isinstance(ref, str) and "#" in ref:
            base, variant = ref.split("#", 1)
            pins[base] = variant
except Exception:
    pass
print(json.dumps(pins))
PY
}

refresh_variant_pins() {
  local dest="$1"
  local service_json="${CONFIG_DIR}/service.json"
  local port pw tmp
  [ -f "$service_json" ] || return 0
  pw=$(python - "$service_json" <<'PY' 2>/dev/null
import json, sys
try:
    print(json.load(open(sys.argv[1], encoding="utf-8")).get("password", ""))
except Exception:
    pass
PY
)
  [ -n "$pw" ] || return 0
  port=$(powershell.exe -NoProfile -Command '
$p = Get-CimInstance Win32_Process | Where-Object { $_.CommandLine -match "opencode.exe serve --service" } | Select-Object -First 1
if ($p) { Get-NetTCPConnection -State Listen -OwningProcess $p.ProcessId | Select-Object -First 1 -ExpandProperty LocalPort }
' 2>/dev/null | tr -d '\r\n')
  [ -n "$port" ] || return 0
  tmp=$(mktemp)
  refreshed=0
  for attempt in 1 2 3; do
    if curl -fsS --max-time 10 -u "opencode:$pw" "http://127.0.0.1:${port}/api/model" -o "$tmp" 2>/dev/null; then
      if python - "$tmp" "$dest" "$attempt" <<'PY'
import json, sys
ORDER = {"none": 0, "minimal": 1, "low": 2, "medium": 3, "high": 4, "xhigh": 5, "max": 6}
attempt = sys.argv[3]
try:
    payload = json.load(open(sys.argv[1], encoding="utf-8"))
    models = payload.get("data", [])
    if not isinstance(models, list) or len(models) < 10:
        raise ValueError("incomplete model inventory")
except Exception as exc:
    # Never overwrite good pins with an empty map on a malformed response.
    print("Variant inventory attempt {}: malformed ({})".format(attempt, type(exc).__name__), file=sys.stderr)
    sys.exit(3)
pins = {}
for m in models:
    if not isinstance(m, dict):
        continue
    ref = "{}/{}".format(m.get("providerID", ""), m.get("modelID", ""))
    best, rank = None, -1
    variants = m.get("variants")
    if not isinstance(variants, list):
        continue
    for v in variants:
        if not isinstance(v, dict):
            continue
        settings = v.get("settings") if isinstance(v.get("settings"), dict) else {}
        effort = settings.get("reasoningEffort") or v.get("id")
        r = ORDER.get(effort)
        if r is not None and r > rank:
            best, rank = v.get("id"), r
    if best:
        pins[ref] = best
if not pins:
    print("Variant inventory attempt {}: no reasoning variants (models={})".format(attempt, len(models)), file=sys.stderr)
    sys.exit(3)
with open(sys.argv[2], "w", encoding="utf-8") as f:
    json.dump(pins, f)
print("Variant inventory attempt {}: refreshed {} pin(s) from {} model(s)".format(attempt, len(pins), len(models)), file=sys.stderr)
PY
      then
        refreshed=1
        break
      fi
    fi
    sleep 1
  done
  if [ "$refreshed" -ne 1 ]; then
    echo "Warning: variant pin refresh unavailable; keeping existing pins." >&2
  fi
  rm -f "$tmp"
}

if [ "$VARIANT_PINS" = "1" ]; then
  read_variant_pins "$VARIANT_MAP"
  refresh_variant_pins "$VARIANT_MAP"
else
  printf '{}\n' > "$VARIANT_MAP"
fi

INVENTORY=$(opencode models 2>/dev/null || true)
FREE_MODELS=$(printf '%s\n' "$INVENTORY" | grep '^opencode/' | sort -u || true)
LM_MODELS=""

if [ "$INCLUDE_LMSTUDIO" = "1" ]; then
  LMS_BIN=""
  if command -v lms >/dev/null 2>&1; then
    LMS_BIN=$(command -v lms)
  elif [ -x "${HOME}/.lmstudio/bin/lms.exe" ]; then
    LMS_BIN="${HOME}/.lmstudio/bin/lms.exe"
  fi

  if [ -z "$LMS_BIN" ]; then
    echo "Warning: lms not found; skipping LMStudio fallback models." >&2
  else
    # lms ps columns: IDENTIFIER MODEL STATUS SIZE CONTEXT PARALLEL ...
    # SIZE is like "6.55 GB" (two columns), so CONTEXT is not a fixed index.
    # Find the first integer after a size token.
    LOADED=$( "$LMS_BIN" ps 2>/dev/null | awk '
      {
        id = $1
        if (id == "" || id == "IDENTIFIER") next
        ctx = ""
        seen_size = 0
        for (i = 1; i <= NF; i++) {
          if ($i ~ /^[0-9]+([.][0-9]+)?$/ && i < NF && $(i + 1) ~ /^(GB|MB|GiB|MiB)$/) { seen_size = 1; continue }
          if (seen_size && $i ~ /^[0-9]+$/) { ctx = $i; break }
        }
        if (ctx != "") print id, ctx
      }' || true )
    if [ -n "$LOADED" ]; then
      while IFS= read -r m; do
        [ -z "$m" ] && continue
        id=${m#lmstudio/}
        excluded=0
        for bad in $LM_EXCLUDE_MODELS; do
          if [ "$id" = "$bad" ]; then
            excluded=1
            break
          fi
        done
        if [ "$excluded" -eq 1 ]; then
          continue
        fi
        context=$(printf '%s\n' "$LOADED" | awk -v target="$id" '$1 == target { print $2; exit }')
        if [ -n "$context" ] && [ "$context" -ge "$LM_MIN_CONTEXT" ]; then
          if [ -n "$LM_MODELS" ]; then
            LM_MODELS="${LM_MODELS}
${m}"
          else
            LM_MODELS="$m"
          fi
        fi
      done <<< "$(printf '%s\n' "$INVENTORY" | grep '^lmstudio/' | sort -u || true)"
    fi
    if [ -z "$LM_MODELS" ]; then
      echo "Warning: no loaded LMStudio model with context >= ${LM_MIN_CONTEXT}; skipping LMStudio fallback." >&2
    fi
  fi
fi

if [ -z "$FREE_MODELS" ]; then
  echo "No free opencode models found; aborting." >&2
  exit 1
fi

ENTRIES=""
append_model() {
  local m="$1" variant=""
  [ -z "$m" ] && return
  if [ "$VARIANT_PINS" = "1" ]; then
    variant=$(python - "$VARIANT_MAP" "$m" <<'PY' 2>/dev/null
import json, sys
try:
    print(json.load(open(sys.argv[1], encoding="utf-8")).get(sys.argv[2], ""))
except Exception:
    pass
PY
)
  fi
  if [ -n "$variant" ] && [ "$variant" != "default" ]; then
    m="${m}#${variant}"
  fi
  if [ -n "$ENTRIES" ]; then
    ENTRIES="${ENTRIES},
    \"${m}\""
  else
    ENTRIES="    \"${m}\""
  fi
}

while IFS= read -r m; do append_model "$m"; done <<< "$FREE_MODELS"
while IFS= read -r m; do append_model "$m"; done <<< "$LM_MODELS"

ENTRY_COUNT=$(printf '%s\n' "$ENTRIES" | grep -c '^    "' || true)
if [ "$ENTRY_COUNT" -gt "$MAX_FALLBACK_ATTEMPTS" ]; then
  MAX_FALLBACK_ATTEMPTS=$ENTRY_COUNT
fi

TMP=$(mktemp "${FALLBACK_FILE}.tmp.XXXXXX")
trap 'rm -f "$TMP" "$VARIANT_MAP" "$JSONC_HELPER"' EXIT

cat > "$TMP" <<EOF
{
  "fallback_models": [
${ENTRIES}
  ],
  "retry_on_errors": [${RETRY_CODES}],
  "max_fallback_attempts": ${MAX_FALLBACK_ATTEMPTS},
  "timeout_seconds": ${TIMEOUT_SECONDS},
  "cooldown_seconds": ${COOLDOWN_SECONDS},
  "notify_on_fallback": ${NOTIFY_ON_FALLBACK}
}
EOF

if [ -f "$FALLBACK_FILE" ]; then
  chmod --reference="$FALLBACK_FILE" "$TMP" 2>/dev/null || chmod 644 "$TMP"
else
  chmod 644 "$TMP"
fi
mv "$TMP" "$FALLBACK_FILE"
rm -f "$VARIANT_MAP" "$JSONC_HELPER"
trap - EXIT

echo "Updated $FALLBACK_FILE with $(printf '%s\n' "$FREE_MODELS" | wc -l) free models and $(printf '%s\n' "$LM_MODELS" | grep -c . || true) LMStudio models (variant pins: $VARIANT_PINS)."

# Keep the small stale-session fix in place if the third-party plugin was
# reinstalled or upgraded. The helper is idempotent and never aborts the
# fallback update just because upstream code changed.
PATCH_SCRIPT="${HOME}/.config/opencode/apply-plugin-patch.sh"
if [ -f "$PATCH_SCRIPT" ]; then
  if ! bash "$PATCH_SCRIPT"; then
    echo "Warning: plugin patch helper failed; fallback config is still updated." >&2
  fi
fi

# Native "Session failed" toast is emitted by the CLI executable. Re-point the
# npm shims at a patched copy after npm upgrades. Failure must not abort the
# fallback config update.
CLI_TOAST_SCRIPT="${HOME}/.config/opencode/apply-cli-toast-patch.sh"
if [ -f "$CLI_TOAST_SCRIPT" ]; then
  if ! bash "$CLI_TOAST_SCRIPT"; then
    echo "Warning: CLI toast patch helper failed; fallback config is still updated." >&2
  fi
fi

if command -v opencode >/dev/null 2>&1; then
  if opencode reload >/dev/null 2>&1; then
    echo "Reloaded OpenCode configuration."
  else
    echo "Warning: opencode reload failed; new chain applies on next start." >&2
  fi
fi
