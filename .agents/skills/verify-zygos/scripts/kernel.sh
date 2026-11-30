#!/usr/bin/env bash
# Usage: kernel.sh
# Starts a bare kernel (`zygos`, WebSocket bus on 127.0.0.1) on a free port for the open run. ZYGOS_TOKEN and
# ZYGOS_ALLOW_ORIGIN pass through from the caller's env; ZYGOS_LOG defaults to info so the log shows the listen line.
# Records <run>/scratch/kernel.pid and kernel.port; log goes to <evidence>/kernel.log.
# Prints "READY port=<p> pid=<n>". Exit 1 if a kernel from this run is still up or the port never opens.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ROOT=$(git rev-parse --show-toplevel)
T=$("$HERE/run-dir.sh")
EV=$(cat "$T/evidence.path")
S="$T/scratch"
if [ -s "$S/kernel.pid" ] && ps -p "$(cat "$S/kernel.pid")" -o comm= 2>/dev/null | grep -q zygos; then
  echo "FAIL this run's kernel is still up (pid $(cat "$S/kernel.pid")); stop.sh first" >&2; exit 1
fi
PORT=$(node -e 'const s=require("net").createServer().listen(0,"127.0.0.1",()=>{console.log(s.address().port);s.close()})')
ZYGOS_LOG="${ZYGOS_LOG:-info}" ZYGOS_PORT="$PORT" "$ROOT/zig-out/bin/zygos" >"$EV/kernel.log" 2>&1 &
echo $! > "$S/kernel.pid"
echo "$PORT" > "$S/kernel.port"
for _ in $(seq 1 50); do
  nc -z 127.0.0.1 "$PORT" 2>/dev/null && { echo "READY port=$PORT pid=$(cat "$S/kernel.pid")"; exit 0; }
  sleep 0.1
done
echo "FAIL kernel did not open $PORT; see $EV/kernel.log" >&2
kill "$(cat "$S/kernel.pid")" 2>/dev/null || true
exit 1
