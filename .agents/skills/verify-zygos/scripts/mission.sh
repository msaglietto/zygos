#!/usr/bin/env bash
# Usage: mission.sh <name> <answers> <start|resume> [extra flags...]
#   <name>     labels the run: workspace <run>/scratch/ws-<name>, planning <run>/scratch/planning-<name>
#   <answers>  what to pipe on stdin, printf-style (e.g. 'y\ny\ny\n'), or 'none' for </dev/null (nobody answers)
# Runs, inside the workspace:
#   zygos mission <start|resume> <run>/scratch/brief.md --planning <run>/scratch/planning-<name> --no-tui [flags]
# with AI_PROVIDERS_CONFIG and ZYGOS_CONFIG pinned to the run's fixtures (refuses if stub.sh has not written them,
# so the real ~/.agents/providers.toml is never read), ZYGOS_VAULT_ROOT removed, ZYGOS_APPROVAL_TIMEOUT_MS=3000,
# ZYGOS_INVOKE_TIMEOUT_MS=60000, ZYGOS_LOG=info (each overridable from the caller's env, except the vault).
# Saves to <evidence>/<label>.{out,err,exit} plus copies of mission.json, LEDGER.md, events.jsonl if written.
# On exit 2 (refusal) no planning files are copied. <label> is mission-<name>, or $MISSION_EV when set (use it to rerun a name without overwriting its evidence).
# Prints "exit=<n>" and stdout. Exits with zygos's code (0 done, 1 other terminal or parked, 2 refusal).
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
NAME="${1:?usage: mission.sh <name> <answers> <start|resume> [flags...]}"
ANS="${2:?answers}"
SUB="${3:?start|resume}"
shift 3
ROOT=$(git rev-parse --show-toplevel)
T=$("$HERE/run-dir.sh") || exit 1
EV=$(cat "$T/evidence.path")
S="$T/scratch"
for f in providers.toml zygos.zon brief.md stub.pid; do
  [ -s "$S/$f" ] || { echo "FAIL $S/$f missing; run stub.sh first" >&2; exit 1; }
done
WS="$S/ws-$NAME"
mkdir -p "$WS"
P="$S/planning-$NAME"
L="${MISSION_EV:-mission-$NAME}"
BIN="$ROOT/zig-out/bin/zygos"
run() {
  cd "$WS" && env -u ZYGOS_VAULT_ROOT \
    AI_PROVIDERS_CONFIG="$S/providers.toml" ZYGOS_CONFIG="$S/zygos.zon" \
    ZYGOS_APPROVAL_TIMEOUT_MS="${ZYGOS_APPROVAL_TIMEOUT_MS:-3000}" \
    ZYGOS_INVOKE_TIMEOUT_MS="${ZYGOS_INVOKE_TIMEOUT_MS:-60000}" \
    ZYGOS_LOG="${ZYGOS_LOG:-info}" \
    "$BIN" mission "$SUB" "$S/brief.md" --planning "$P" --no-tui "$@"
}
if [ "$ANS" = "none" ]; then
  ( run "$@" ) </dev/null >"$EV/$L.out" 2>"$EV/$L.err"
else
  # shellcheck disable=SC2059
  printf "$ANS" | ( run "$@" ) >"$EV/$L.out" 2>"$EV/$L.err"
fi
code=$?
echo "$code" >"$EV/$L.exit"
# Exit 2 is a refusal before any work: files in the planning folder (if any) belong to an earlier run, so copy none.
if [ "$code" != 2 ]; then
  for f in mission.json LEDGER.md events.jsonl; do
    [ -f "$P/$f" ] && cp "$P/$f" "$EV/$L.$f"
  done
fi
echo "exit=$code"
cat "$EV/$L.out"
exit "$code"
