#!/usr/bin/env bash
# Suppress OpenCode's native "Session failed" toast for quota / unavailable errors.
# The toast handler lives in the CLI executable, not in the fallback plugin.
# Because the executable is normally locked by running TUI/service processes,
# this helper writes a patched copy and switches the npm shims to it.
set -euo pipefail

MODE="${1:-apply}"
NPM_DIR="${HOME}/AppData/Roaming/npm"
BIN_DIR="${NPM_DIR}/node_modules/@opencode/cli/bin"
ORIGINAL="${BIN_DIR}/opencode.exe"
PATCHED="${BIN_DIR}/opencode-noquota.exe"
SHIMS=(opencode opencode.cmd opencode.ps1 opencode2 opencode2.cmd opencode2.ps1)
EXTRA_TARGETS=(
  "${HOME}/AppData/Roaming/npm/node_modules/@opencode/cli/node_modules/@opencode/cli-windows-x64/bin/opencode.exe"
  "${HOME}/AppData/Roaming/npm/node_modules/@opencode/cli/node_modules/@opencode/cli-windows-x64-baseline/bin/opencode.exe"
  "${HOME}/AppData/Local/Programs/ai.opencode.desktop/resources/opencode-cli.exe"
)

python - "$ORIGINAL" "$PATCHED" "$MODE" <<'PY'
from pathlib import Path
import sys

original, patched, mode = map(Path, sys.argv[1:])
if not original.is_file():
    raise SystemExit("MISSING_CLI_EXE " + str(original))

old = b'd.data.error.type!=="provider.free-limit"&&d.data.error.type!=="provider.go-limit"'
new = b'!/limit|unavailable|quota/i.test(d.data.error.message)'

data = original.read_bytes()
if old in data:
    if data.count(old) != 1:
        raise SystemExit("UNEXPECTED_OLD_PATTERN_COUNT %d" % data.count(old))
    if len(new) > len(old):
        raise SystemExit("REPLACEMENT_TOO_LONG")
    out = data.replace(old, new + b" " * (len(old) - len(new)), 1)
elif new in data:
    out = data
else:
    raise SystemExit("UNKNOWN_CLI_LAYOUT: toast guard not found")

if mode == "check":
    if not patched.is_file() or patched.read_bytes() != out:
        raise SystemExit("CLI_TOAST_PATCH_MISSING run apply-cli-toast-patch.sh")
    print("CLI_TOAST_ALREADY_OK patched copy matches current CLI")
else:
    if patched.is_file() and patched.read_bytes() == out:
        print("CLI_TOAST_ALREADY_OK patched copy matches current CLI")
    else:
        patched.write_bytes(out)
        print("CLI_TOAST_PATCHED %s -> %s" % (original.name, patched.name))
PY

python - "$MODE" "$PATCHED" "${EXTRA_TARGETS[@]}" <<'PY'
from pathlib import Path
import os, sys

mode, patched = sys.argv[1], Path(sys.argv[2])
targets = [Path(x) for x in sys.argv[3:]]
old = b'd.data.error.type!=="provider.free-limit"&&d.data.error.type!=="provider.go-limit"'
new = b'!/limit|unavailable|quota/i.test(d.data.error.message)'
pd = patched.read_bytes()
i = pd.find(new)
if i < 0:
    raise SystemExit("PATCHED_GUARD_MISSING")
replacement = pd[i:i+len(old)]

for p in targets:
    if not p.exists():
        print("CLI_EXTRA_MISSING " + str(p))
        continue
    b = p.read_bytes()
    if b.count(replacement) == 1:
        print("CLI_EXTRA_OK " + p.name)
        continue
    if b.count(old) != 1:
        raise SystemExit("CLI_EXTRA_UNKNOWN " + str(p))
    if mode == "check":
        try:
            with p.open("r+b"):
                pass
        except PermissionError:
            print("CLI_EXTRA_LOCKED " + str(p))
            continue
        raise SystemExit("CLI_EXTRA_UNPATCHED " + str(p))
    off = b.find(old)
    try:
        with p.open("r+b") as f:
            f.seek(off)
            f.write(replacement)
            f.flush()
            os.fsync(f.fileno())
    except PermissionError:
        print("CLI_EXTRA_LOCKED " + str(p))
        continue
    if p.read_bytes().count(replacement) != 1:
        raise SystemExit("CLI_EXTRA_VERIFY_FAILED " + str(p))
    print("CLI_EXTRA_PATCHED " + p.name)
PY

if [ "$MODE" != "check" ]; then
  python - "$NPM_DIR" "${SHIMS[@]}" <<'PY'
from pathlib import Path
import sys

npm_dir = Path(sys.argv[1])
for name in sys.argv[2:]:
    shim = npm_dir / name
    if not shim.is_file():
        continue
    data = shim.read_bytes()
    if b"opencode-noquota.exe" in data:
        continue
    if b"opencode.exe" not in data:
        continue
    backup = shim.with_name(name + ".bak-noquota-20261128")
    if not backup.exists():
        backup.write_bytes(data)
    shim.write_bytes(data.replace(b"opencode.exe", b"opencode-noquota.exe"))
    print("CLI_SHIM_SWITCHED " + name)
PY
fi

python - "$NPM_DIR" "${SHIMS[@]}" <<'PY'
from pathlib import Path
import sys

npm_dir = Path(sys.argv[1])
checked = 0
for name in sys.argv[2:]:
    shim = npm_dir / name
    if not shim.is_file():
        continue
    data = shim.read_bytes()
    if b"opencode.exe" in data and b"opencode-noquota.exe" not in data:
        raise SystemExit("CLI_SHIM_STILL_ORIGINAL " + name)
    checked += 1
if checked == 0:
    raise SystemExit("NO_OPENCODE_SHIM_FOUND")
print("CLI_SHIMS_OK checked=%d" % checked)
PY

if command -v opencode >/dev/null 2>&1; then
  if ! opencode --version >/dev/null 2>&1; then
    echo "CLI_VERSION_FAILED" >&2
    exit 1
  fi
  echo "CLI_VERSION_OK"
fi
