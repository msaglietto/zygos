#!/usr/bin/env bash
# Usage: doctor.sh
# Read-only ready check. One line per check: OK, WARN or BLOCK. Exit 0 if nothing blocks, 1 otherwise.
# Proves the binary exists, runs, and was built from HEAD (or from a commit whose src/ and build files match HEAD).
# Writes only to a mktemp folder it deletes.
set -u
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT="$(git rev-parse --show-toplevel 2>/dev/null)" || { echo "BLOCK not inside the zygos checkout"; exit 1; }
BIN="$ROOT/zig-out/bin/zygos"
bad=0

if [ -x "$BIN" ]; then
  # The binary embeds the git sha it was built from; the offline task writes it into trial.json.
  D=$(mktemp -d "${TMPDIR:-/tmp}/zygos-doctor-XXXXXX")
  if "$BIN" task run --offline --workspace "$D" --out "$D/trial.json" >/dev/null 2>"$D/err"; then
    built=$(sed -n 's/.*"git_sha":"\([0-9a-f]*\)".*/\1/p' "$D/trial.json")
    head=$(git -C "$ROOT" rev-parse HEAD)
    if [ "$built" = "$head" ]; then echo "OK    binary built from HEAD ${head:0:7}"
    elif [ -n "$built" ] && git -C "$ROOT" cat-file -e "$built^{commit}" 2>/dev/null \
      && git -C "$ROOT" diff --quiet "$built" HEAD -- src build.zig build.zig.zon; then
      echo "OK    binary built from ${built:0:7}; HEAD ${head:0:7} differs but src/ and build files are identical"
    else echo "BLOCK binary built from '${built:0:7}', HEAD is ${head:0:7} and src/ differs; run scripts/build.sh"; bad=1; fi
  else
    echo "BLOCK $BIN failed 'task run --offline': $(head -c 300 "$D/err"); run scripts/build.sh"; bad=1
  fi
  rm -rf "$D"
  dirty=$(git -C "$ROOT" status --porcelain -- src build.zig build.zig.zon | head -1)
  [ -n "$dirty" ] && echo "WARN  uncommitted changes under src/ or build files; a rebuild embeds git_sha 'unknown' and task run refuses"
else
  echo "BLOCK no $BIN; run scripts/build.sh"; bad=1
fi

if Z=$("$HERE/zig-path.sh" 2>/dev/null); then echo "OK    zig 0.16 at $Z"
else echo "WARN  no Zig 0.16.x; scripts/build.sh and test/e2e/*/run.sh cannot build"; fi

if command -v node >/dev/null; then echo "OK    node $(node --version)"; else echo "BLOCK node missing (the mission stub needs it)"; bad=1; fi
[ -d "$ROOT/test/e2e/node-sdk/node_modules/iii-sdk" ] && echo "OK    iii-sdk installed" \
  || echo "WARN  test/e2e/node-sdk/node_modules/iii-sdk missing; only the bus-kernel SDK drive needs it (npm install --prefix test/e2e/node-sdk, network)"

owner=$(lsof -nP -iTCP:49134 -sTCP:LISTEN -Fc 2>/dev/null | sed -n 's/^c//p' | head -1)
if [ -n "$owner" ]; then echo "WARN  port 49134 already has a listener ($owner); someone else's kernel: never drive or stop it"
else echo "OK    port 49134 free"; fi

ptr="$ROOT/.zig-cache/verify-zygos.run"
if [ -s "$ptr" ]; then echo "WARN  a verify run is open in this checkout: $(cat "$ptr") (stop.sh closes it)"; fi
exit $bad
