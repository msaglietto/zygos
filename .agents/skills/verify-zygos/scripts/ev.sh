#!/usr/bin/env bash
# Usage: ev.sh <name> <command> [args...]
# Runs the command from the repo root (stdin passed through) and saves its stdout, stderr and exit code to
# <evidence>/<name>.out, <name>.err, <name>.exit. Prints "exit=<n>" and the paths. Exits with the command's code.
# Example: .agents/skills/verify-zygos/scripts/ev.sh task-help ./zig-out/bin/zygos task
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
NAME="${1:?usage: ev.sh <name> <command> [args...]}"; shift
[ $# -gt 0 ] || { echo "usage: ev.sh <name> <command> [args...]" >&2; exit 2; }
EV=$("$HERE/run-dir.sh" --evidence) || exit 1
cd "$(git rev-parse --show-toplevel)"
"$@" >"$EV/$NAME.out" 2>"$EV/$NAME.err"
code=$?
echo "$code" >"$EV/$NAME.exit"
echo "exit=$code stdout=$EV/$NAME.out stderr=$EV/$NAME.err"
exit "$code"
