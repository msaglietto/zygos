#!/usr/bin/env bash
# Loop e2e (GOAL.md, amendment 2026-12-14; docs/specs/mission.md "Loop steps",
# L6): the research-shaped pipeline through the real `zygos mission` CLI, with
# real tools and check scripts, against a localhost stub. Legs:
# (1) start with nobody to answer the gate: four passes, the last two dry, and
#     the mission parks in `gating`;
# (2) a resume with a changed loop refuses;
# (3) a resume with the gate approved ends `done` and runs no role again;
# (4) a mission killed with SIGKILL inside pass 2 resumes and ends with the
#     same loop logs, LOOP.md and work as the mission that was never killed.
# No real network: the stub binds 127.0.0.1. Exits 0 only if all legs pass.
set -euo pipefail
cd "$(dirname "$0")/../../.."
ROOT="$PWD"
HERE="$ROOT/test/e2e/loop"

zig build
BIN="$ROOT/zig-out/bin/zygos"

TMP=$(mktemp -d /tmp/zygos-loop-XXXXXX)
STUB_PID=""
MISSION_PID=""
cleanup() {
  [ -n "$MISSION_PID" ] && kill -9 "$MISSION_PID" 2>/dev/null || true
  [ -n "$STUB_PID" ] && kill "$STUB_PID" 2>/dev/null || true
  rm -rf "$TMP"
}
trap cleanup EXIT
fail() { # leg message [file...]
  echo "LOOP E2E FAIL $1: $2"; shift 2
  for f in "$@"; do echo "--- $f"; cat "$f" 2>/dev/null || true; done
  exit 1
}

node "$HERE/stub.js" "$TMP/requests.jsonl" "$TMP/hold" > "$TMP/port" &
STUB_PID=$!
disown
for _ in $(seq 1 50); do [ -s "$TMP/port" ] && break; sleep 0.1; done
PORT=$(cat "$TMP/port")
[ -n "$PORT" ] || fail setup "stub did not start"

for n in one:a two:b; do
  cat >> "$TMP/providers.toml" <<TOML
[[providers]]
name     = "Stub ${n%:*}"
type     = "openai_compatible"
key      = "stub-key"
endpoint = "http://127.0.0.1:$PORT/v1"
model    = "stub-model-${n#*:}"
max_tokens = 1024

TOML
done
export AI_PROVIDERS_CONFIG="$TMP/providers.toml"
export ZYGOS_CONFIG="$HERE/fixtures/zygos.zon"
export ZYGOS_APPROVAL_TIMEOUT_MS=15000
export ZYGOS_INVOKE_TIMEOUT_MS=60000

workspace() { mkdir -p "$1"; cp -R "$HERE/fixtures/checks" "$1/checks"; }

# ---- Leg 1: start, nobody answers the gate → gating --------------------------
workspace "$TMP/ws"
set +e
( cd "$TMP/ws" && ZYGOS_APPROVAL_TIMEOUT_MS=1000 "$BIN" mission start "$HERE/fixtures/brief.md" --planning "$TMP/planning" > "$TMP/out1.json" 2> "$TMP/err1.log" < /dev/null )
CODE=$?
set -e
[ "$CODE" = "1" ] || fail leg1 "expected exit 1 for a parked mission, got $CODE" "$TMP/out1.json" "$TMP/err1.log" "$TMP/planning/LOOP.md"
grep -q '"state":"gating"' "$TMP/planning/mission.json" || fail leg1 "not gating" "$TMP/out1.json" "$TMP/err1.log" "$TMP/planning/LOOP.md"
node "$HERE/check.js" "$TMP/planning" "$TMP/ws" "$TMP/requests.jsonl" || fail leg1 "the run is not the expected one" "$TMP/planning/LOOP.md" "$TMP/err1.log"
"$BIN" mission trace "$TMP/planning" > "$TMP/trace.txt"
for want in '⟳ answer task 1 iteration 1: gate_failed' '⟳ answer task 2 iteration 1: revise' \
  '⟳ rounds pass 1: new (2 new keys, dry streak 0)' '⟳ rounds ended: dry after 4'; do
  grep -qF "$want" "$TMP/trace.txt" || fail leg1 "trace text lacks: $want" "$TMP/trace.txt"
done

# ---- Leg 2: a changed loop refuses to resume ---------------------------------
cp -R "$HERE/fixtures" "$TMP/changed"
sed 's/\.max_iterations = 6/.max_iterations = 7/' "$HERE/fixtures/zygos.zon" > "$TMP/changed/zygos.zon"
cp "$TMP/planning/mission.json" "$TMP/parked.json"
set +e
( cd "$TMP/ws" && printf 'y\n' | ZYGOS_CONFIG="$TMP/changed/zygos.zon" "$BIN" mission resume "$HERE/fixtures/brief.md" --planning "$TMP/planning" > "$TMP/out2.json" 2> "$TMP/err2.log" )
CODE=$?
set -e
[ "$CODE" != "0" ] || fail leg2 "a changed loop was accepted" "$TMP/out2.json" "$TMP/err2.log"
cat "$TMP/out2.json" "$TMP/err2.log" | grep -q "pipeline changed since start" || fail leg2 "wrong refusal" "$TMP/out2.json" "$TMP/err2.log"
cmp -s "$TMP/planning/mission.json" "$TMP/parked.json" || fail leg2 "the refusal changed mission.json" "$TMP/planning/mission.json"

# ---- Leg 3: approve → done, no role runs again -------------------------------
BEFORE=$(wc -l < "$TMP/requests.jsonl")
( cd "$TMP/ws" && printf 'y\n' | "$BIN" mission resume "$HERE/fixtures/brief.md" --planning "$TMP/planning" > "$TMP/out3.json" 2> "$TMP/err3.log" ) \
  || fail leg3 "resume failed" "$TMP/out3.json" "$TMP/err3.log"
grep -q '"state":"done"' "$TMP/out3.json" || fail leg3 "not done" "$TMP/out3.json" "$TMP/err3.log"
[ "$(wc -l < "$TMP/requests.jsonl")" = "$BEFORE" ] || fail leg3 "a role ran again after the approval" "$TMP/planning/LOOP.md"

# ---- Leg 4: SIGKILL inside pass 2, then resume -------------------------------
workspace "$TMP/ws4"
touch "$TMP/hold"
( cd "$TMP/ws4" && exec "$BIN" mission start "$HERE/fixtures/brief.md" --planning "$TMP/planning4" > "$TMP/out4.json" 2> "$TMP/err4.log" < /dev/null ) &
MISSION_PID=$!
disown
for _ in $(seq 1 300); do [ -e "$TMP/hold.held" ] && break; sleep 0.1; done
[ -e "$TMP/hold.held" ] || fail leg4 "task 3 was never reached" "$TMP/err4.log" "$TMP/planning4/LOOP.md"
"$BIN" mission dashboard "$TMP" > "$TMP/dash.txt"
grep -qF 'rounds pass 2/6, dry 0/2 · answer task 3, iteration 1/3' "$TMP/dash.txt" || fail leg4 "dashboard does not show the loops" "$TMP/dash.txt"
kill -9 "$MISSION_PID"
for _ in $(seq 1 50); do kill -0 "$MISSION_PID" 2>/dev/null || break; sleep 0.1; done
MISSION_PID=""
grep -q '"state":"running"' "$TMP/planning4/mission.json" || fail leg4 "the killed mission is not running on disk" "$TMP/planning4/mission.json"
( cd "$TMP/ws4" && printf 'y\n' | "$BIN" mission resume "$HERE/fixtures/brief.md" --planning "$TMP/planning4" > "$TMP/out5.json" 2> "$TMP/err5.log" ) \
  || fail leg4 "resume failed" "$TMP/out5.json" "$TMP/err5.log" "$TMP/planning4/LOOP.md"
grep -q '"state":"done"' "$TMP/out5.json" || fail leg4 "not done" "$TMP/out5.json" "$TMP/err5.log"
for f in LOOP.md PLAN.md loops/rounds.jsonl loops/answer.jsonl loops/rounds/seen.txt; do
  diff "$TMP/planning/$f" "$TMP/planning4/$f" || fail leg4 "$f differs from the mission that was never killed"
done
diff -r "$TMP/ws" "$TMP/ws4" || fail leg4 "the work differs from the mission that was never killed"

echo "LOOP E2E PASS: 4 passes, dry exit, gating; changed loop refused; approved; killed and resumed"
