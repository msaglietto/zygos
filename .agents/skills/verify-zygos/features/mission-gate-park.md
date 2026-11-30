# mission-gate-park

## What it is

A mission is only `done` when the operator says yes at the completion gate. If nobody answers before `ZYGOS_APPROVAL_TIMEOUT_MS`, the mission parks at `gating` (exit `1`, no ledger). A `n` sends the work back for another pass and asks again. Rerunning `start` on a parked folder is refused.

## Entry points

- CLI, nobody answers: `zygos mission start <brief.md> --planning <dir> --no-tui < /dev/null`.
- CLI, operator says no: `n` on stdin at `approve mission::complete ...? [y/N]`.
- CLI rerun over the parked folder: `zygos mission start` with the same `--planning`.
- TUI approval timeout: not drivable here, see SKILL.md Limits.

## Steps

### Nobody answers

1. `V=.agents/skills/verify-zygos/scripts; $V/run-dir.sh || $V/run-init.sh` → the open run, or a new one.
2. `V=.agents/skills/verify-zygos/scripts; $V/stub.sh default` → `STUB port=...`.
3. `V=.agents/skills/verify-zygos/scripts; $V/mission.sh park none start` → after about 3.5 s, `exit=1` and `{"state":"gating","step":null,"step_index":4,"stop":"none","paused":true,"role_turns":5,"tasks_done":2}`.
4. `V=.agents/skills/verify-zygos/scripts; E=$($V/run-dir.sh --evidence); tail -c 200 "$E/mission-park.err"` → ends with `approve mission::complete {"summary":"Ship the gizmo"} (Ship the gizmo)? [y/N] info(mission): mission brief: gate unanswered — parked at gating`.

### Rerun over the parked folder

1. `V=.agents/skills/verify-zygos/scripts; MISSION_EV=mission-park-rerun $V/mission.sh park none start` → `exit=2`; `mission-park-rerun.err` reads `mission: <run>/scratch/planning-park already holds a mission; resume it, pick a fresh --planning, or pass --run-stamp`. Refused before any provider call, so the spent stub doesn't matter.

### Operator says no

1. `V=.agents/skills/verify-zygos/scripts; $V/stub.sh default` → a fresh stub.
2. `V=.agents/skills/verify-zygos/scripts; $V/mission.sh deny 'n\n' start` → `exit=1`, `"state":"gating"`, `"paused":true`, `"role_turns":7,"tasks_done":3`: the `n` sent it back to the executor and verifier, then the second ask found stdin closed and parked.
3. `V=.agents/skills/verify-zygos/scripts; E=$($V/run-dir.sh --evidence); grep -o '"event":"approval_decided","id":"a-[0-9]*","outcome":"[a-z_]*"' "$E/mission-deny.events.jsonl"` → `a-1` `rejected`, then `a-2` `unavailable`.

## Proof

- `V=.agents/skills/verify-zygos/scripts; T=$($V/run-dir.sh); E=$($V/run-dir.sh --evidence); cat "$E/mission-park.exit"; grep -o '"state":"[a-z]*"' "$E/mission-park.mission.json"; ls "$T/scratch/planning-park/LEDGER.md"` → `1`, `"state":"gating"`, and `ls` fails with `No such file or directory` (exit `1`): no ledger for a parked mission.
- Second view: `V=.agents/skills/verify-zygos/scripts; E=$($V/run-dir.sh --evidence); grep -c '"outcome":"unavailable"' "$E/mission-park.events.jsonl"; grep -c '"to":"done"' "$E/mission-park.events.jsonl"` → `1`, then `0` (grep exits `1` on a zero count).
- Can fail (a record of the failing-case check, not a step to run): on the approved run of [mission-start](mission-start.md) the same checks give `0`, `"state":"done"`, a `LEDGER.md` and an `allowed_once` outcome (checked 2026-11-27). A park is never a pass.

## Watch out

- The wait is `ZYGOS_APPROVAL_TIMEOUT_MS` (3000 in `mission.sh`) plus role time. Don't lower it below about 1000 or role turns can race it.
- `gate unanswered — parked at gating` shows only at `ZYGOS_LOG=info` (`mission.sh` sets it).
- The rerun step reuses the name `park`; without `MISSION_EV` it overwrites the park evidence.
- The `n` path consumes stub responses meant for the m45 resume leg; that's fine for one mission per stub.
