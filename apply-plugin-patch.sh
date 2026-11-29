#!/usr/bin/env bash
# Reapply the opencode-runtime-fallback 0.3.1 fix that prevents a stale
# deleted-session race from producing the built-in "Session failed" toast.
#
# Also keeps compaction fallbacks quiet for retryable/quota exhaustion and for
# LM Studio's exceed_context_size_error at the user's 8192 context setting.
#
# The plugin package is third-party and lives in node_modules, so an npm
# reinstall/upgrade can overwrite the fix. This script is idempotent: it only
# patches files that still contain the original (or v1 patched) code, keeps a
# one-time backup, and never fails the fallback update when upstream changes.
set -euo pipefail

PLUGIN_ROOTS=(
  "${PLUGIN_DIR:-${HOME}/AppData/Roaming/npm/node_modules/opencode-runtime-fallback}"
  "${HOME}/.config/opencode/node_modules/opencode-runtime-fallback"
)

# OpenCode resolves configured plugins from its own npm cache, not from the
# global node_modules directory. Include every cached install so the running
# app/CLI actually loads the patched code.
if [ -d "${HOME}/.cache/opencode/npm" ]; then
  for cached in "${HOME}"/.cache/opencode/npm/opencode-runtime-fallback@*/*/node_modules/opencode-runtime-fallback; do
    if [ -d "$cached" ]; then
      PLUGIN_ROOTS+=("$cached")
    fi
  done
fi

python - "${PLUGIN_ROOTS[@]}" <<'PY'
import sys
from pathlib import Path

OLD_EXHAUSTED = """function exhausted(cause) {
  return new Error(`Compaction fallback failed: ${getErrorMessage(cause)}`, { cause });
}
"""
V1_HELPER = r"""function isSessionNotFound(error, depth = 0) {
  if (!error || typeof error !== "object" || depth > 4)
    return false;
  const name = error.name;
  if (name === "Session.NotFoundError" || name === "SessionNotFoundError")
    return true;
  const message = error.message;
  if (typeof message === "string" && /Session\.NotFoundError|Session not found|session not found/i.test(message))
    return true;
  const cause = error.cause;
  return cause !== void 0 && cause !== error && isSessionNotFound(cause, depth + 1);
}
"""
V2_HELPER = r"""function isSessionNotFound(error, depth = 0) {
  if (!error || typeof error !== "object" || depth > 4)
    return false;
  const record = error;
  const name = record.name;
  if (name === "Session.NotFoundError" || name === "SessionNotFoundError")
    return true;
  const message = record.message;
  if (typeof message === "string" && /Session\.NotFoundError/.test(message))
    return true;
  for (const nested of [record.cause, record.error, record.data?.error]) {
    if (nested !== void 0 && nested !== error && isSessionNotFound(nested, depth + 1))
      return true;
  }
  return false;
}
"""
NEW_CONTEXT_MARKER = "/*__V2_COMPACTION_CONTEXT_SOFT__*/"
CONTEXT_HELPER = r"""function isContextSizeError(error, depth = 0) {
  if (error === void 0 || error === null || depth > 4)
    return false;
  if (typeof error === "string")
    return /exceed_context_size|context_length_exceeded|context_window_exceeded|exceeds the available context size|context (?:size|length|window).*(?:exceed|too long|too large)/i.test(error);
  if (typeof error !== "object")
    return false;
  const record = error;
  for (const field of [record.type, record.name, record.code]) {
    if (typeof field === "string" && /exceed_context_size|context_length_exceeded|context_window_exceeded|context_size_exceeded/i.test(field))
      return true;
  }
  const message = getErrorMessage(error);
  if (/exceed_context_size|exceeds the available context size|context (?:size|length|window).*(?:exceed|too long|too large)|context (?:size|length|window) limit/i.test(message))
    return true;
  for (const nested of [record.cause, record.error, record.data?.error]) {
    if (nested !== void 0 && nested !== error && isContextSizeError(nested, depth + 1))
      return true;
  }
  return false;
}
""" + NEW_CONTEXT_MARKER + "\n"
OLD_GUARD = """        first ??= outcome.error;
        if (!outcome.forceFallback && !isRetryableError(outcome.error, config.retry_on_errors, config.retryable_error_patterns))
          throw exhausted(first);
"""
V1_GUARD = """        first ??= outcome.error;
        if (isSessionNotFound(first))
          return;
        if (!outcome.forceFallback && !isRetryableError(outcome.error, config.retry_on_errors, config.retryable_error_patterns))
          throw exhausted(first);
"""
V2_GUARD = """        if (isSessionNotFound(outcome.error))
          return;
        first ??= outcome.error;
        if (!outcome.forceFallback && !isRetryableError(outcome.error, config.retry_on_errors, config.retryable_error_patterns))
          throw exhausted(first);
"""
V3_GUARD = """        if (isSessionNotFound(outcome.error))
          return;
        first ??= outcome.error;
        contextOverflowSeen = contextOverflowSeen || isContextSizeError(outcome.error);
        if (!outcome.forceFallback && !contextOverflowSeen && !isRetryableError(outcome.error, config.retry_on_errors, config.retryable_error_patterns))
          throw exhausted(first);
"""
OLD_FIRST = """    let first;
    let previous;
"""
V3_FIRST = """    let first;
    let contextOverflowSeen = false;
    let previous;
"""
NEW_NOTIFY_MARKER = "/*__V2_COMPACTION_NOTIFY_DEDUPE__*/"
OLD_NOTIFY = """  let disposed = false;
  const notify = async (input) => {
    if (disposed)
      return;
    try {
"""
NEW_NOTIFY = """  let disposed = false;
  const lastCompactionNotification = %snew Map();
  const notify = async (input) => {
    if (disposed)
      return;
    if (input.kind === "compaction") {
      const last = lastCompactionNotification.get(input.sessionID) ?? 0;
      const now = Date.now();
      if (now - last < 30000)
        return;
      lastCompactionNotification.set(input.sessionID, now);
    }
    try {
""" % NEW_NOTIFY_MARKER
OLD_EXHAUST = """        if (!next.success)
          throw exhausted(first);
"""
EXHAUST_MARKER = "/*__V2_COMPACTION_EXHAUST_SOFT__*/"
V2_EXHAUST = """        if (!next.success) {
          if (outcome.forceFallback)
            throw exhausted(first);
          // Retryable/quota exhaustion: let the host resume native compaction
          // instead of emitting OpenCode's "Session failed" toast.
          %s
          return;
        }
""" % EXHAUST_MARKER
V3_EXHAUST = """        if (!next.success) {
          if (outcome.forceFallback && !contextOverflowSeen)
            throw exhausted(first);
          // Retryable/quota/context-size exhaustion: let the host resume native
          // compaction instead of emitting OpenCode's "Session failed" toast.
          %s
          return;
        }
""" % EXHAUST_MARKER
OLD_DELETE = """    if (event.type === "session.deleted") {
      failures.delete(sessionID);
      cancel(sessionID);
      return;
    }
"""
V2_DELETE = """    if (event.type === "session.deleted") {
      failures.delete(sessionID);
      const deletedRun = runs.get(sessionID);
      if (deletedRun)
        cancelRun(deletedRun, "soft");
      return;
    }
"""

files = []
for raw in sys.argv[1:]:
    dist = Path(raw).expanduser() / "dist"
    if dist.is_dir():
        files.extend(sorted(dist.glob("*.js")))

patched = already = skipped = 0
for file in files:
    try:
        source = file.read_text(encoding="utf-8")
    except OSError:
        skipped += 1
        continue

    updated = source
    if V2_HELPER not in updated:
        if V1_HELPER in updated:
            updated = updated.replace(V1_HELPER, V2_HELPER, 1)
        elif OLD_EXHAUSTED in updated:
            updated = updated.replace(OLD_EXHAUSTED, OLD_EXHAUSTED + V2_HELPER, 1)
        else:
            skipped += 1
            continue

    if NEW_CONTEXT_MARKER not in updated:
        updated = updated.replace(V2_HELPER, V2_HELPER + CONTEXT_HELPER, 1)

    if V3_GUARD not in updated:
        if V2_GUARD in updated:
            updated = updated.replace(V2_GUARD, V3_GUARD, 1)
        elif V1_GUARD in updated:
            updated = updated.replace(V1_GUARD, V3_GUARD, 1)
        elif OLD_GUARD in updated:
            updated = updated.replace(OLD_GUARD, V3_GUARD, 1)
        else:
            skipped += 1
            continue

    if V3_FIRST not in updated and OLD_FIRST in updated:
        updated = updated.replace(OLD_FIRST, V3_FIRST, 1)

    if V2_DELETE not in updated:
        if OLD_DELETE in updated:
            updated = updated.replace(OLD_DELETE, V2_DELETE, 1)
        else:
            skipped += 1
            continue

    # An exhausted compaction chain must resume native compaction instead of
    # rejecting the parent (which becomes OpenCode's "Session failed" toast).
    if OLD_EXHAUST in updated:
        updated = updated.replace(OLD_EXHAUST, V3_EXHAUST, 1)
    elif V2_EXHAUST in updated:
        updated = updated.replace(V2_EXHAUST, V3_EXHAUST, 1)

    # Collapse repeated compaction fallback toasts to one per session per 30s.
    if NEW_NOTIFY_MARKER not in updated and OLD_NOTIFY in updated:
        updated = updated.replace(OLD_NOTIFY, NEW_NOTIFY, 1)

    # The fallback continuation prompt must be sent in Japanese.
    OLD_CONTINUATION = "Continue the existing task from where it stopped. Follow the original instructions and constraints, use completed tool results, and do not repeat completed work."
    NEW_CONTINUATION = "中断したところから既存のタスクを続けてください。元の指示と制約に従い、完了済みのツール結果を活用し、完了済みの作業を繰り返さないでください。"
    if OLD_CONTINUATION in updated:
        updated = updated.replace(OLD_CONTINUATION, NEW_CONTINUATION)

    if updated == source:
        already += 1
        continue

    backup = file.with_name(file.name + ".bak-session-not-found")
    if not backup.exists():
        backup.write_text(source, encoding="utf-8")
    file.write_text(updated, encoding="utf-8")
    patched += 1
    print("PATCHED " + str(file))

print("PLUGIN_PATCH patched=%d already=%d skipped=%d" % (patched, already, skipped))
PY
