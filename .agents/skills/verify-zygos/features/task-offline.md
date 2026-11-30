# task-offline

## What it is

`zygos task run --offline` runs one scripted four-step turn (bash `seq 1 500`, read `fixture.txt`, write `note.txt` with `ok`, end of turn) through the real turn loop and tool workers, and writes a `trial.json`. `zygos task score` prices a trial. Exit `0` means the process finished; `2` is a refusal. All human output goes to stderr; stdout is empty.

## Entry points

- `zygos task run --offline --workspace DIR --out trial.json [--events events.jsonl] [--trim on|off]`
- `zygos task score --trial trial.json --prices prices.txt` (rows `<model_id> <cents_per_mtok>`, `#` comments allowed)
- Refusals: `task run` without `--offline` (live run), a missing workspace, missing `--out`.
- Live `task run --model ...` (also `--config`, `--timeout-ms`): paid, out of scope.

## Steps

### task run --offline

1. `V=.agents/skills/verify-zygos/scripts; $V/run-dir.sh || $V/run-init.sh` → the open run, or a new one.
2. `V=.agents/skills/verify-zygos/scripts; T=$($V/run-dir.sh); mkdir -p "$T/scratch/ws-on" "$T/scratch/ws-on2" "$T/scratch/ws-off"` → no output.
3. `V=.agents/skills/verify-zygos/scripts; T=$($V/run-dir.sh); E=$($V/run-dir.sh --evidence); $V/ev.sh task-on ./zig-out/bin/zygos task run --offline --workspace "$T/scratch/ws-on" --out "$E/trial-on.json" --events "$E/task-on.events.jsonl"` → `exit=0`; `task-on.out` is 0 bytes; `task-on.err` is `task: healthy exit=0 out=<evidence>/trial-on.json`.
4. `V=.agents/skills/verify-zygos/scripts; T=$($V/run-dir.sh); E=$($V/run-dir.sh --evidence); cp "$T/scratch/ws-on/note.txt" "$E/task-on.note.txt"; cat "$E/task-on.note.txt"; ls "$T/scratch/ws-on"` → `ok`, then `fixture.txt` and `note.txt`.
5. `V=.agents/skills/verify-zygos/scripts; T=$($V/run-dir.sh); E=$($V/run-dir.sh --evidence); $V/ev.sh task-on2 ./zig-out/bin/zygos task run --offline --workspace "$T/scratch/ws-on2" --out "$E/trial-on2.json" && cmp "$E/trial-on.json" "$E/trial-on2.json" && echo identical` → `exit=0`, `identical`.
6. `V=.agents/skills/verify-zygos/scripts; T=$($V/run-dir.sh); E=$($V/run-dir.sh --evidence); $V/ev.sh task-off ./zig-out/bin/zygos task run --offline --trim off --workspace "$T/scratch/ws-off" --out "$E/trial-off.json"` → `exit=0`; `trial-off.json` has `"variable":"trim-off"` and `"trim":{"calls":0,"matched":0,"filtered":0,"deduped":0,"raw_bytes":0,"sent_bytes":0,"reduction":0}`.

### task score

1. `V=.agents/skills/verify-zygos/scripts; T=$($V/run-dir.sh); printf 'fixture 300\n' > "$T/scratch/prices.txt"; printf '# no fixture row\nother 5\n' > "$T/scratch/prices-missing.txt"; printf 'fixture 1.5\n' > "$T/scratch/prices-bad.txt"` → no output.
2. `V=.agents/skills/verify-zygos/scripts; T=$($V/run-dir.sh); E=$($V/run-dir.sh --evidence); $V/ev.sh score-on ./zig-out/bin/zygos task score --trial "$E/trial-on.json" --prices "$T/scratch/prices.txt"; cat "$E/score-on.out"` → `exit=0`, `cents=0 source_lines_read=3 reduction=59`.
3. `V=.agents/skills/verify-zygos/scripts; T=$($V/run-dir.sh); E=$($V/run-dir.sh --evidence); $V/ev.sh score-off ./zig-out/bin/zygos task score --trial "$E/trial-off.json" --prices "$T/scratch/prices.txt"; cat "$E/score-off.out"` → `exit=0`, `cents=0 source_lines_read=3 reduction=0`.
4. `V=.agents/skills/verify-zygos/scripts; T=$($V/run-dir.sh); E=$($V/run-dir.sh --evidence); $V/ev.sh score-missing ./zig-out/bin/zygos task score --trial "$E/trial-on.json" --prices "$T/scratch/prices-missing.txt"; cat "$E/score-missing.err"` → `exit=2`, `score: MissingPrice`.
5. `V=.agents/skills/verify-zygos/scripts; T=$($V/run-dir.sh); E=$($V/run-dir.sh --evidence); $V/ev.sh score-bad ./zig-out/bin/zygos task score --trial "$E/trial-on.json" --prices "$T/scratch/prices-bad.txt"; cat "$E/score-bad.err"` → `exit=2`, `score: MalformedTrial`.

### Refusals

1. `V=.agents/skills/verify-zygos/scripts; T=$($V/run-dir.sh); E=$($V/run-dir.sh --evidence); $V/ev.sh refuse-live ./zig-out/bin/zygos task run --workspace "$T/scratch/ws-on" --out "$T/scratch/x.json"; cat "$E/refuse-live.err"; ls "$T/scratch/x.json"` → `exit=2`, `task: refusing a live provider run; pass --offline until a dated model and a spend approval exist`, and `ls` fails: no file written.
2. `V=.agents/skills/verify-zygos/scripts; T=$($V/run-dir.sh); E=$($V/run-dir.sh --evidence); $V/ev.sh refuse-ws ./zig-out/bin/zygos task run --offline --workspace "$T/scratch/nope" --out "$T/scratch/y.json"; cat "$E/refuse-ws.err"; ls -d "$T/scratch/nope"` → `exit=2`, `task: workspace not found: <run>/scratch/nope`, and `ls` fails: the workspace was not created.

## Proof

- `V=.agents/skills/verify-zygos/scripts; E=$($V/run-dir.sh --evidence); cat "$E/task-on.exit"; wc -c < "$E/task-on.out"; grep -o '"variable":"trim-on","step_cap":4' "$E/trial-on.json"; grep -o '"source_lines_read":3,"input_tokens":25,"output_tokens":6,"cache_read_tokens":5,"cache_creation_tokens":3' "$E/trial-on.json"; grep -o '"trim":{"calls":3[^}]*}' "$E/trial-on.json"` → `0`, `0`, both key runs, and `"trim":{"calls":3,"matched":0,"filtered":0,"deduped":0,"raw_bytes":1920,"sent_bytes":787,"reduction":59}` at 80f9dc8 (`reduction` moves with trim changes; it must stay above 0).
- Second view: `V=.agents/skills/verify-zygos/scripts; E=$($V/run-dir.sh --evidence); for e in step tool_call tool_result usage turn_end; do printf '%s=%s ' $e $(grep -c "\"event\":\"$e\"" "$E/task-on.events.jsonl"); done; cat "$E/task-on.note.txt"` → `step=4 tool_call=3 tool_result=3 usage=4 turn_end=1`, then `ok`.
- Binary identity: `V=.agents/skills/verify-zygos/scripts; E=$($V/run-dir.sh --evidence); grep -o '"git_sha":"[0-9a-f]*"' "$E/trial-on.json"; git rev-parse HEAD` → the same sha twice (or doctor's "identical" line).
- Can fail (a record of the failing-case check, not a step to run): `trial-off.json` fails the `trim-on` and `"calls":3` checks (checked 2026-11-27).

## Watch out

- Everything is on stderr. A capture of stdout alone sees nothing.
- `git_sha` is embedded at build time. A binary built from a dirty `src/` embeds `unknown` and `task run` refuses (exit `2`). Rebuild from a clean tree.
- `--events` appends; reusing a path piles up lines. `trial.json` is rewritten.
- `--offline` with `--model`, `--step-cap`, `--task-id`, `--dataset`, or `--instruction-file` prints usage and exits `2`.
- Determinism covers `trial.json` only; `events.jsonl` has timestamps.
