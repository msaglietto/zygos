# mission-start

## What it is

`zygos mission start <brief.md>` runs a whole mission (product owner, planner, executor with the bash tool, verifier), asks the operator to approve completion, and ends `done` with a `.planning/` folder: `mission.json`, `PLAN.md`, `LEDGER.md`, `events.jsonl`. `zygos mission trace` renders what it did.

## Entry points

- CLI, piped console approval: `zygos mission start <brief.md> --planning <dir> --no-tui`, answer `y` on stdin.
- CLI with `--run-stamp`: the planning root gets a `-YYYYMMDD-HHMMSS-P<pid>` suffix (UTC), so reruns never collide.
- Reading the result: `zygos mission trace <planning-dir|events.jsonl> [--format text|agui|html]`.
- TUI on a tty (no `--no-tui`): not drivable here, see SKILL.md Limits.

## Steps

### Piped console approval

1. `V=.agents/skills/verify-zygos/scripts; $V/run-init.sh` → `RUN=...` and `EVIDENCE=...`. Skip if a run is already open (`$V/run-dir.sh` prints it).
2. `V=.agents/skills/verify-zygos/scripts; $V/stub.sh default` → `STUB port=<n> pid=<n> variant=default`.
3. `V=.agents/skills/verify-zygos/scripts; $V/mission.sh done 'y\n' start` → `exit=0` and `{"state":"done",...,"stop":"completed",...,"role_turns":5,"tasks_done":2}`. One `y` is enough: bash is `allow` in the default policy, so the completion gate is the only question.
4. `V=.agents/skills/verify-zygos/scripts; T=$($V/run-dir.sh); E=$($V/run-dir.sh --evidence); cp "$T/scratch/ws-done/greeting.txt" "$E/mission-done.greeting.txt"; cat "$E/mission-done.greeting.txt"` → `hello` (the bash tool really ran in the workspace).
5. `V=.agents/skills/verify-zygos/scripts; T=$($V/run-dir.sh); $V/ev.sh trace-done ./zig-out/bin/zygos mission trace "$T/scratch/planning-done"` → `exit=0`; `trace-done.out` has `pipeline (4 steps)`, `── role product-owner`, `tool bash {"command":"echo hello > greeting.txt"}`.

### --run-stamp

1. `V=.agents/skills/verify-zygos/scripts; $V/stub.sh default` → a fresh stub (the last one is spent).
2. `V=.agents/skills/verify-zygos/scripts; $V/mission.sh stamp 'y\n' start --run-stamp` → `exit=0`, `"state":"done"`.
3. `V=.agents/skills/verify-zygos/scripts; T=$($V/run-dir.sh); ls -d "$T"/scratch/planning-stamp-*` → one folder named `planning-stamp-<YYYYMMDD>-<HHMMSS>-P<pid>`. `mission.sh` copies nothing from it (it looks in the unstamped path); read files from that folder directly.

## Proof

- `V=.agents/skills/verify-zygos/scripts; E=$($V/run-dir.sh --evidence); cat "$E/mission-done.exit"; grep -c '"state":"done"' "$E/mission-done.out" "$E/mission-done.mission.json"; grep -E '^state: done \(completed\)$' "$E/mission-done.LEDGER.md"` → `0`, a count of `1` for each file, and the ledger line.
- Second view of the data: `V=.agents/skills/verify-zygos/scripts; E=$($V/run-dir.sh --evidence); grep -c 'role product-owner' "$E/trace-done.out"; cat "$E/mission-done.greeting.txt"` → `2` (start and ok lines), then `hello`.
- Can fail (a record of the failing-case check, not a step to run): the unanswered run in [mission-gate-park](mission-gate-park.md) gives exit `1`, `"state":"gating"` and no `LEDGER.md`, so each check above fails on it (checked 2026-11-27).

## Watch out

- One stub per mission. A second mission on a spent stub fails in the product-owner role; run `stub.sh` again.
- Without `--no-tui` on a tty a TUI opens; `mission.sh` always passes `--no-tui`.
- The approval prompt and logs are on stderr (`mission-done.err`), the final JSON on stdout.
- Starting again on the same planning folder is refused (`already holds a mission`, exit `2`). Use a new name or `--run-stamp`.
- A refused boot (unknown provider slug) has already created `<planning>/claim`; don't assert the folder is absent.
