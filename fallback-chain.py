#!/usr/bin/env python3
"""Build opencode-fallback.jsonc from the live model inventory.

Design goals (2026-11-28):
  * Cover every provider that is currently loaded (openrouter, openai, google,
    opencode, and any future provider such as anthropic) -- no hard-coded
    provider list.
  * For each model, emit its reasoning variants from the highest tier down
    (max -> xhigh -> high -> thinking -> medium -> low -> minimal -> none),
    so the chain degrades gradually instead of only trying the top variant.
  * Order models free-first, then by provider rank, then by name.
  * Always put LMStudio last, and only models that are actually loaded with a
    usable context window.
  * Keep operator-tuned settings (timeout, cooldown, retry codes/patterns,
    notify) untouched; only the model list and max_fallback_attempts change.

The script is provider-agnostic: adding a provider in OpenCode automatically
adds its models on the next run.
"""

import json
import os
import re
import subprocess
import sys
import urllib.request
import base64

CONFIG_DIR = os.path.expanduser("~/.config/opencode")
FALLBACK_FILE = os.path.join(CONFIG_DIR, "opencode-fallback.jsonc")
SERVICE_FILE = os.path.join(CONFIG_DIR, "service.json")

# Reasoning effort ordering used by OpenCode. "thinking" is a boolean reasoning
# toggle exposed by some OpenRouter models; treat it as a high-ish tier.
TIER_ORDER = {
    "none": 0,
    "minimal": 1,
    "low": 2,
    "medium": 3,
    "high": 4,
    "thinking": 5,
    "xhigh": 6,
    "max": 7,
}
TIERS_DESC = sorted(TIER_ORDER, key=lambda t: -TIER_ORDER[t])

# Provider ordering only breaks ties between equally-priced models. Unknown
# providers sort after the known ones, so new integrations still appear.
PROVIDER_RANK = {
    "opencode": 0,
    "openrouter": 1,
    "google": 2,
    "openai": 3,
}
PROVIDER_RANK_DEFAULT = 4

DEFAULT_MAX_ATTEMPTS = 12
DEFAULT_TIMEOUT = 30
DEFAULT_COOLDOWN = 60
DEFAULT_NOTIFY = True
DEFAULT_RETRY_CODES = [401, 402, 429, 500, 502, 503, 504]
DEFAULT_RETRY_PATTERNS = [
    "free usage limit reached",
    "usage limit reached",
    "model is unavailable",
]

MAX_CHAIN_ENTRIES = int(os.environ.get("MAX_CHAIN_ENTRIES", "150"))
LM_MIN_CONTEXT = int(os.environ.get("LM_MIN_CONTEXT", "8192"))
INCLUDE_LMSTUDIO = os.environ.get("INCLUDE_LMSTUDIO", "0") == "1"
LM_EXCLUDE_MODELS = set(
    os.environ.get(
        "LM_EXCLUDE_MODELS", "google/gemma-3n-e4b google/gemma-4-e4b"
    ).split()
)


def log(msg):
    print(msg, file=sys.stderr)


# --------------------------------------------------------------------------
# JSONC parsing (comments + trailing commas), matching the plugin's dialect.
# --------------------------------------------------------------------------
def load_jsonc(path):
    text = open(path, encoding="utf-8-sig").read()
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
            elif ch == "\\":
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
        if ch == "/" and i + 1 < len(text) and text[i + 1] == "/":
            while i < len(text) and text[i] not in "\r\n":
                i += 1
            continue
        if ch == "/" and i + 1 < len(text) and text[i + 1] == "*":
            i += 2
            while i + 1 < len(text) and not (text[i] == "*" and text[i + 1] == "/"):
                i += 1
            i += 2
            continue
        out.append(ch)
        i += 1
    return json.loads(re.sub(r",(\s*[}\]])", r"\1", "".join(out)))


def read_existing():
    if not os.path.isfile(FALLBACK_FILE):
        return {}
    try:
        return load_jsonc(FALLBACK_FILE)
    except Exception as exc:
        log("Warning: could not parse existing config (%s); using defaults." % type(exc).__name__)
        return {}


# --------------------------------------------------------------------------
# Live inventory
# --------------------------------------------------------------------------
def service_port():
    """Find the port the running `opencode serve --service` listens on."""
    ps = (
        "$p = Get-CimInstance Win32_Process | "
        "Where-Object { $_.CommandLine -match 'opencode.*serve --service' } | "
        "Select-Object -First 1; "
        "if ($p) { Get-NetTCPConnection -State Listen -OwningProcess $p.ProcessId | "
        "Select-Object -First 1 -ExpandProperty LocalPort }"
    )
    try:
        out = subprocess.run(
            ["powershell.exe", "-NoProfile", "-Command", ps],
            capture_output=True, text=True, timeout=30,
        ).stdout.strip()
        return out.splitlines()[0].strip() if out else ""
    except Exception:
        return ""


def fetch_inventory():
    """Return {ref: set(variant_ids)} from the running service, or {}."""
    if not os.path.isfile(SERVICE_FILE):
        return {}
    try:
        pw = json.load(open(SERVICE_FILE, encoding="utf-8")).get("password", "")
    except Exception:
        return {}
    if not pw:
        return {}
    port = service_port()
    if not port:
        return {}
    auth = base64.b64encode(("opencode:" + pw).encode()).decode()
    url = "http://127.0.0.1:%s/api/model" % port
    for attempt in (1, 2, 3):
        try:
            req = urllib.request.Request(url, headers={"Authorization": "Basic " + auth})
            with urllib.request.urlopen(req, timeout=15) as resp:
                payload = json.loads(resp.read().decode("utf-8"))
            models = payload.get("data", [])
            if not isinstance(models, list) or len(models) < 10:
                raise ValueError("incomplete inventory (%d models)" % len(models))
            inv = {}
            for m in models:
                if not isinstance(m, dict):
                    continue
                ref = "%s/%s" % (m.get("providerID", ""), m.get("modelID", ""))
                if not ref.strip("/"):
                    continue
                ids = inv.setdefault(ref, set())
                for v in (m.get("variants") or []):
                    if isinstance(v, dict) and v.get("id"):
                        ids.add(v["id"])
            log("Inventory attempt %d: %d models from service" % (attempt, len(inv)))
            return inv
        except Exception as exc:
            log("Inventory attempt %d failed: %s" % (attempt, type(exc).__name__))
    return {}


def fetch_inventory_cli():
    """Fallback: `opencode models` gives bare refs without variants."""
    try:
        out = subprocess.run(
            ["opencode", "models"], capture_output=True, text=True, timeout=120
        ).stdout
    except Exception:
        return {}
    inv = {}
    for line in out.splitlines():
        ref = line.strip()
        if ref:
            inv.setdefault(ref, set())
    if inv:
        log("Inventory from CLI: %d models (no variant metadata)" % len(inv))
    return inv


# --------------------------------------------------------------------------
# LMStudio (always last)
# --------------------------------------------------------------------------
def lms_lmstudio_models():
    if not INCLUDE_LMSTUDIO:
        return []
    lms = None
    for cand in ("lms", os.path.expanduser("~/.lmstudio/bin/lms.exe")):
        if os.path.isfile(cand) or subprocess.run(
            ["where", cand], capture_output=True
        ).returncode == 0:
            lms = cand
            break
    if not lms:
        log("Warning: lms not found; skipping LMStudio fallback models.")
        return []
    try:
        out = subprocess.run([lms, "ps"], capture_output=True, text=True, timeout=60).stdout
    except Exception:
        log("Warning: `lms ps` failed; skipping LMStudio fallback models.")
        return []
    loaded = []
    for line in out.splitlines():
        parts = line.split()
        if not parts or parts[0] == "IDENTIFIER":
            continue
        ident = parts[0]
        ctx = ""
        seen_size = False
        for i, tok in enumerate(parts):
            if re.fullmatch(r"[0-9]+([.][0-9]+)?", tok) and i + 1 < len(parts) \
                    and parts[i + 1] in ("GB", "MB", "GiB", "MiB"):
                seen_size = True
                continue
            if seen_size and tok.isdigit():
                ctx = tok
                break
        if ctx and int(ctx) >= LM_MIN_CONTEXT:
            loaded.append((ident, int(ctx)))
    result = []
    for ident, ctx in loaded:
        bare = ident[len("lmstudio/"):] if ident.startswith("lmstudio/") else ident
        if bare in LM_EXCLUDE_MODELS:
            continue
        result.append("lmstudio/" + bare)
    if not result:
        log("Warning: no loaded LMStudio model with context >= %d." % LM_MIN_CONTEXT)
    return sorted(result)


# --------------------------------------------------------------------------
# Chain construction
# --------------------------------------------------------------------------
def is_free(ref):
    return ref.endswith(":free")


def provider_of(ref):
    return ref.split("/", 1)[0]


def model_sort_key(ref):
    """Free models first, then provider rank, then name."""
    return (
        0 if is_free(ref) else 1,
        PROVIDER_RANK.get(provider_of(ref), PROVIDER_RANK_DEFAULT),
        ref,
    )


def build_chain(inventory):
    """Every loaded model, ordered from the highest reasoning tier down.

    Ordering guarantees:
      * all `max` variants first, then `xhigh`, `thinking`, `high`, ...,
        `minimal`, then models without variants;
      * within one tier, free models precede paid ones and providers are
        interleaved only as a tie-breaker;
      * each (model, tier) pair appears at most once;
      * any provider added to OpenCode (anthropic, mistral, ...) appears on
        the next run with no code change;
      * LMStudio is appended last.
    """
    main = {r: v for r, v in inventory.items() if provider_of(r) != "lmstudio"}
    models_sorted = sorted(main, key=model_sort_key)

    chain = []
    for tier in TIERS_DESC:
        if tier == "none":
            continue
        for ref in models_sorted:
            if tier in main[ref]:
                chain.append("%s#%s" % (ref, tier))

    # Models without variants come after all tiered entries.
    for ref in models_sorted:
        if not main[ref]:
            chain.append(ref)

    # LMStudio last.
    for ref in lms_lmstudio_models():
        chain.append(ref)

    return chain


# --------------------------------------------------------------------------
# Main
# --------------------------------------------------------------------------
def main():
    existing = read_existing()

    def setting(key, default):
        v = existing.get(key, default)
        return v

    timeout = setting("timeout_seconds", DEFAULT_TIMEOUT)
    if not isinstance(timeout, int) or timeout <= 0:
        timeout = DEFAULT_TIMEOUT
    cooldown = setting("cooldown_seconds", DEFAULT_COOLDOWN)
    if not isinstance(cooldown, int) or cooldown <= 0:
        cooldown = DEFAULT_COOLDOWN
    notify = setting("notify_on_fallback", DEFAULT_NOTIFY)
    if not isinstance(notify, bool):
        notify = DEFAULT_NOTIFY
    retry_codes = setting("retry_on_errors", DEFAULT_RETRY_CODES)
    if not (isinstance(retry_codes, list) and retry_codes
            and all(isinstance(x, int) and 100 <= x <= 599 for x in retry_codes)):
        retry_codes = DEFAULT_RETRY_CODES
    retry_patterns = setting("retryable_error_patterns", DEFAULT_RETRY_PATTERNS)
    if not (isinstance(retry_patterns, list) and retry_patterns
            and all(isinstance(x, str) and x for x in retry_patterns)):
        retry_patterns = DEFAULT_RETRY_PATTERNS

    inventory = fetch_inventory()
    if not inventory:
        inventory = fetch_inventory_cli()
    if not inventory:
        log("No model inventory available; aborting.")
        return 1

    chain = build_chain(inventory)
    if not chain:
        log("Chain is empty; aborting.")
        return 1

    max_attempts = existing.get("max_fallback_attempts", DEFAULT_MAX_ATTEMPTS)
    if not isinstance(max_attempts, int) or max_attempts < len(chain):
        max_attempts = len(chain)

    doc = {
        "fallback_models": chain,
        "retry_on_errors": retry_codes,
        "retryable_error_patterns": retry_patterns,
        "max_fallback_attempts": max_attempts,
        "timeout_seconds": timeout,
        "cooldown_seconds": cooldown,
        "notify_on_fallback": notify,
    }

    tmp = FALLBACK_FILE + ".tmp"
    with open(tmp, "w", encoding="utf-8", newline="\n") as f:
        json.dump(doc, f, ensure_ascii=False, indent=2)
        f.write("\n")
    try:
        os.chmod(tmp, os.stat(FALLBACK_FILE).st_mode)
    except Exception:
        pass
    os.replace(tmp, FALLBACK_FILE)

    providers = {}
    for ref in chain:
        p = provider_of(ref)
        providers[p] = providers.get(p, 0) + 1
    tiered = sum(1 for c in chain if "#" in c)
    log("Updated %s with %d models (%d tiered, %d bare); providers: %s"
        % (FALLBACK_FILE, len(chain), tiered, len(chain) - tiered,
           ", ".join("%s=%d" % (k, v) for k, v in sorted(providers.items()))))
    return 0


if __name__ == "__main__":
    sys.exit(main())