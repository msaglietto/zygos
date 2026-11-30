#!/usr/bin/env bash
# Usage: stop.sh
# Closes the open verify run. Safe after a partial run, and safe to run twice.
# Kills only the pids this run recorded in <run>/scratch/*.pid, and only while they are still a zygos or node
# process. Never touches a process it did not record. Deletes the run folder (only if the pointer names a
# zygos-verify-XXXXXX folder), then the pointer file. Keeps the evidence folder.
set -u
ROOT=$(git rev-parse --show-toplevel) || exit 1
PTR="$ROOT/.zig-cache/verify-zygos.run"
T=$(cat "$PTR" 2>/dev/null || true)
if [ -z "$T" ]; then rm -f "$PTR"; echo "no open run"; exit 0; fi
case "$T" in
  /*/zygos-verify-??????) ;;
  *) echo "pointer holds unexpected path '$T'; deleting nothing (check it, then rm $PTR)" >&2; exit 1 ;;
esac
if [ -d "$T/scratch" ]; then
  for f in "$T"/scratch/*.pid; do
    [ -f "$f" ] || continue
    pid=$(cat "$f")
    [ -n "$pid" ] || continue
    if ps -p "$pid" -o comm= 2>/dev/null | grep -Eq 'zygos|node'; then
      kill "$pid" 2>/dev/null && echo "stopped $pid ($(basename "$f" .pid))"
    fi
  done
fi
EV=$(cat "$T/evidence.path" 2>/dev/null || true)
[ -d "$T" ] && rm -rf "$T" && echo "removed $T"
rm -f "$PTR"
[ -n "$EV" ] && echo "evidence kept: $EV"
exit 0
