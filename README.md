# OpenCode Fallback Models Configuration

[日本語はこちら: README.ja.md](README.ja.md)

This repository provides configuration, update scripts, verification tools, and patch helpers for automatically falling back to bundled free models when OpenCode encounters rate limits or temporary errors. The same fallback chain is intended for both the desktop app and CLI.

> This is an example setup; adapt the scripts and configuration to your own environment and applications if needed.

## Files

| File | Purpose |
|---|---|
| `opencode-fallback.jsonc` | Fallback model chain and parameters. This is the single source of configuration for the scripts and plugin. |
| `update-fallback.sh` | Refreshes the live model inventory and recalculates the highest available variant for each model. |
| `verify.sh` | Checks configuration integrity and whether the plugin and CLI patches are applied. |
| `apply-plugin-patch.sh` | Reapplies the third-party plugin bundle patch for stale-session conflicts. The operation is idempotent. |
| `apply-cli-toast-patch.sh` | Applies the rate-limit and temporary-error toast suppression patch to a copied CLI executable and rewires the npm shim. The original executable is not modified. |
| `v2-compaction-session-not-found.patch` | Source and regression-test reference diff for the plugin patch. Applies to upstream `youngbinkim0/opencode-fallback` 0.3.1. Use `apply-plugin-patch.sh` to apply it. |
| `automation.json` | Daily 00:00 Asia/Tokyo update automation definition. |
| `cli.json` | CLI light theme, Ctrl+V Japanese paste support, F4 external editor, and Alt-key bindings. |

## How It Works

The plugin must receive empty `options` in `~/.config/opencode/opencode.jsonc`:

```jsonc
{
  "plugins": [
    {
      "package": "opencode-runtime-fallback",
      "options": {}
    }
  ]
}
```

With `options: {}`, the plugin loads its configuration from `~/.config/opencode/opencode-fallback.jsonc`.

The JSONC configuration supports comments and trailing commas. The update and verification scripts preserve `timeout_seconds`, `cooldown_seconds`, `notify_on_fallback`, `retry_on_errors`, and variant pins. If the model inventory API returns invalid data, existing pins remain unchanged and the script emits a warning.

### Fallback Conditions

Fallback is triggered for:

- HTTP statuses in `retry_on_errors`: `401`, `402`, `429`, `500`, `502`, `503`, and `504`
- Messages indicating rate limits, overload, service interruption, quotas, or retryable failures
- A missing first token (text, reasoning, or tool call) within `timeout_seconds`
- Workspace-level per-minute token-limit errors

Failed models are excluded from the same chain for `cooldown_seconds` (default: 60 seconds).

### Model Chain

The exact model chain is defined in `opencode-fallback.jsonc`. Models with reasoning variants are pinned to the highest available variant in the live inventory:

```
none < minimal < low < medium < high < xhigh < max
```

Set `VARIANT_PINS=0` to disable variant pins.

### LM Studio Models

LM Studio models are not included by default. To add a local model to the chain:

```bash
INCLUDE_LMSTUDIO=1 bash ~/.config/opencode/update-fallback.sh
```

The model must support tool calls and have at least `LM_MIN_CONTEXT` tokens of context (32768 by default; 65536 is recommended for long prompts). Models matching `gemma` are excluded by default because they reject OpenCode's tool-call role sequence.

## Installation

```bash
mkdir -p ~/.config/opencode

# Edit the existing opencode.jsonc and set the plugin options to {}.
cp opencode-fallback.jsonc update-fallback.sh verify.sh \
  apply-plugin-patch.sh apply-cli-toast-patch.sh cli.json ~/.config/opencode/

chmod +x ~/.config/opencode/update-fallback.sh \
  ~/.config/opencode/verify.sh \
  ~/.config/opencode/apply-plugin-patch.sh \
  ~/.config/opencode/apply-cli-toast-patch.sh

bash ~/.config/opencode/update-fallback.sh
bash ~/.config/opencode/verify.sh
opencode reload
```

This plugin patcher searches both the default Windows installation location and `~/.cache/opencode/npm/...`. For a custom plugin location:

```bash
PLUGIN_DIR=/path/to/opencode-runtime-fallback \
  bash ~/.config/opencode/apply-plugin-patch.sh
```

The same `PLUGIN_DIR` is understood by `verify.sh`.

## Daily Updates

The repository's `automation.json` runs the update script at 00:00 Asia/Tokyo:

```bash
INCLUDE_LMSTUDIO=1 bash ~/.config/opencode/update-fallback.sh
```

OpenCode automations are managed through agent tools rather than CLI commands. Instruct OpenCode to create the automation exactly as described in `automation.json`.

Omit `INCLUDE_LMSTUDIO=1` to exclude local models. If LM Studio is running but its API is unavailable, start the server with:

```powershell
& "$env:USERPROFILE\.lmstudio\bin\lms.exe" server start
```

## Verification

```bash
bash -n update-fallback.sh verify.sh apply-plugin-patch.sh apply-cli-toast-patch.sh
bash ~/.config/opencode/verify.sh
opencode debug config
opencode run --agent general --model opencode/big-pickle "SMOKE_OK"
```

A mock provider can verify fallback behavior:

```bash
opencode run --model mock/fail "FALLBACK_OK"
```

The plugin and CLI patch helpers are idempotent. `verify.sh` exits unsuccessfully when required patch or agent configuration is missing.

## Japanese

The complete original Japanese documentation is available in [README.ja.md](README.ja.md).
