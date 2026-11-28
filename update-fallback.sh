#!/usr/bin/env bash
# Auto-update OpenCode fallback_models from the live model inventory.
#
# The heavy lifting lives in fallback-chain.py so the ordering logic is unit
# testable and provider-agnostic:
#   * every loaded provider is included (openrouter, openai, google, opencode,
#     and any future provider such as anthropic) -- nothing is hard-coded;
#   * models are ordered free-first, then by provider, then by name;
#   * reasoning variants are emitted tier by tier (max -> xhigh -> thinking ->
#     high -> medium -> low -> minimal -> none) so the chain degrades
#     gradually instead of only trying the top variant;
#   * LMStudio is always appended last and only when INCLUDE_LMSTUDIO=1 and a
#     loaded model has context >= LM_MIN_CONTEXT.
#
# opencode-fallback.jsonc stays the single source of truth. This script only
# refreshes the model list; operator-tuned timeout/cooldown/retry/notify values
# are preserved by the Python helper.
#
# Tunables (environment):
#   MAX_CHAIN_ENTRIES  max entries in the chain (default 150)
#   INCLUDE_LMSTUDIO   1 to append LMStudio models last (default 0)
#   LM_MIN_CONTEXT     minimum context for LMStudio models (default 8192)
#   LM_EXCLUDE_MODELS  space-separated LMStudio model IDs to skip
#
# Verified 2026-11-28: qwen/qwen3.5-9b at 8192 context answers normal requests.
# Oversized compaction requests are handled by opencode.jsonc limit.context=8192
# plus the compaction-only exceed_context_size_error fallback; do not raise the
# LM Studio context to work around a compaction failure.

set -euo pipefail

CONFIG_DIR="${HOME}/.config/opencode"
FALLBACK_FILE="${CONFIG_DIR}/opencode-fallback.jsonc"
HELPER="${CONFIG_DIR}/fallback-chain.py"

if [ ! -f "$HELPER" ]; then
  echo "Missing helper: $HELPER" >&2
  exit 1
fi

python "$HELPER"

# Keep the small stale-session fix in place if the third-party plugin was
# reinstalled or upgraded. The helper is idempotent and never aborts the
# fallback update just because upstream code changed.
PATCH_SCRIPT="${CONFIG_DIR}/apply-plugin-patch.sh"
if [ -f "$PATCH_SCRIPT" ]; then
  if ! bash "$PATCH_SCRIPT"; then
    echo "Warning: plugin patch helper failed; fallback config is still updated." >&2
  fi
fi

# Native "Session failed" toast is emitted by the CLI executable. Re-point the
# npm shims at a patched copy after npm upgrades. Failure must not abort the
# fallback config update.
CLI_TOAST_SCRIPT="${CONFIG_DIR}/apply-cli-toast-patch.sh"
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