#!/usr/bin/env bash
# Usage: run-init.sh [evidence-dir]
# Opens one verify run: creates a per-run temp folder (zygos-verify-XXXXXX under $TMPDIR) and writes its path
# to the pointer file .zig-cache/verify-zygos.run (refuses unless git check-ignore confirms it is ignored).
# Evidence goes to evidence-dir (created; must be outside the run folder), default
# ${TMPDIR:-/tmp}/zygos-verify-evidence/<stamp>. Prints RUN=<dir> and EVIDENCE=<dir>.
# Exit 1 if a run is already open in this checkout (close it with stop.sh).
set -euo pipefail
ROOT=$(git rev-parse --show-toplevel)
cd "$ROOT"
PTR=".zig-cache/verify-zygos.run"
git check-ignore -q "$PTR" || { echo "FAIL $PTR is not gitignored; refusing to write it" >&2; exit 1; }
if [ -s "$PTR" ]; then
  old=$(cat "$PTR")
  if [ -n "$old" ] && [ -d "$old" ]; then echo "FAIL a run is already open: $old (run stop.sh first)" >&2; exit 1; fi
fi
mkdir -p .zig-cache
T=$(mktemp -d "${TMPDIR:-/tmp}/zygos-verify-XXXXXX")
T=$(cd "$T" && pwd -P)
EV="${1:-${TMPDIR:-/tmp}/zygos-verify-evidence/$(date +%Y%m%d-%H%M%S)}"
mkdir -p "$EV" "$T/scratch"
EV=$(cd "$EV" && pwd -P)
case "$EV" in "$T"|"$T"/*) echo "FAIL evidence folder must be outside the run folder" >&2; rm -rf "$T"; exit 1 ;; esac
printf '%s\n' "$EV" > "$T/evidence.path"
printf '%s\n' "$T" > "$PTR"
echo "RUN=$T"
echo "EVIDENCE=$EV"
