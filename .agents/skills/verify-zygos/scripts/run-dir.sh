#!/usr/bin/env bash
# Usage: run-dir.sh [--evidence]
# Prints the open run's temp folder (or, with --evidence, its evidence folder), read from .zig-cache/verify-zygos.run.
# Exit 1 if no run is open. Typical use at the start of a command: T=$(.agents/skills/verify-zygos/scripts/run-dir.sh) && ...
set -euo pipefail
ROOT=$(git rev-parse --show-toplevel)
T=$(cat "$ROOT/.zig-cache/verify-zygos.run" 2>/dev/null || true)
if [ -z "$T" ] || [ ! -d "$T" ]; then echo "no open verify run; start one with run-init.sh" >&2; exit 1; fi
if [ "${1:-}" = "--evidence" ]; then cat "$T/evidence.path"; else echo "$T"; fi
