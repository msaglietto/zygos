# output-filters

## What it is

Before a tool's output goes back to the model, zygos shrinks it. A bare recognized bash command (`git status|log|diff|show`, test runners, `ls|find|tree|du`, build and lint tools; no pipe, `&&`, `;`, redirect or `$(`) gets a command-aware filter; everything else gets a head/tail trim. A repeated identical command within its TTL comes back as a one-line "unchanged" marker. A tool call with `"raw":true` (JSON boolean) skips all of it. Savings show in `LEDGER.md` (`## Tool-output compression`) and in `trial.json` (`trim`).

## Entry points

- Any `bash` tool call in a mission (read in `LEDGER.md`, `events.jsonl`, `zygos mission trace`).
- `"raw":true` in a tool call's input.
- `zygos task run --offline [--trim on|off]` (read in `trial.json`): generic trim only, since `seq` is unclassified. `--trim off` is the only switch; there is no env var or mission flag.

## Steps

### Command-aware filter in a mission

1. `V=.agents/skills/verify-zygos/scripts; $V/run-dir.sh || $V/run-init.sh` → the open run, or a new one.
2. `V=.agents/skills/verify-zygos/scripts; $V/stub.sh default && $V/mission.sh filt 'y\n' start` → `exit=0`, `"state":"done"`. The second executor command is `ls -la /usr/bin` (the `listing` filter).
3. `V=.agents/skills/verify-zygos/scripts; E=$($V/run-dir.sh --evidence); sed -n '/Tool-output compression/,$p' "$E/mission-filt.LEDGER.md"` → `calls: 2`, `matched: 1`, `filtered: 1`, `deduped: 0`, `raw_bytes: 57214`, `sent_bytes: 2120`, `reduction: 96%` (byte counts depend on this machine's `/usr/bin`).

### Dedup

1. `V=.agents/skills/verify-zygos/scripts; $V/ws-git.sh dedup` → `OK <run>/scratch/ws-dedup git status=495 bytes` (a scratch git repo with six untracked files, so the output is over 80 bytes).
2. `V=.agents/skills/verify-zygos/scripts; $V/stub.sh dedup && $V/mission.sh dedup 'y\n' start` → `STUB ... variant=dedup`, `exit=0`, `"state":"done"`. Both executor commands are `git status`.
3. `V=.agents/skills/verify-zygos/scripts; E=$($V/run-dir.sh --evidence); sed -n '/Tool-output compression/,$p' "$E/mission-dedup.LEDGER.md"` → `calls: 2`, `matched: 2`, `filtered: 1`, `deduped: 1`.
4. `V=.agents/skills/verify-zygos/scripts; T=$($V/run-dir.sh); $V/ev.sh trace-dedup ./zig-out/bin/zygos mission trace "$T/scratch/planning-dedup"; grep -A1 'tool bash' "$($V/run-dir.sh --evidence)/trace-dedup.out" | cut -c1-140` → the second result is `99B: {"exit_code":0,"output":"[... zygos: output unchanged since 0s ago; see the earlier result ...]\n"}`.

### Raw bypass

1. `V=.agents/skills/verify-zygos/scripts; $V/ws-git.sh raw` → `OK <run>/scratch/ws-raw git status=495 bytes`.
2. `V=.agents/skills/verify-zygos/scripts; $V/stub.sh raw && $V/mission.sh raw 'y\n' start` → `variant=raw`, `exit=0`, `"state":"done"`. The second `git status` carries `"raw":true`.
3. `V=.agents/skills/verify-zygos/scripts; E=$($V/run-dir.sh --evidence); sed -n '/Tool-output compression/,$p' "$E/mission-raw.LEDGER.md"` → `calls: 1`, `filtered: 1`, `deduped: 0`: the raw call never reached the filter, so it isn't counted.
4. `V=.agents/skills/verify-zygos/scripts; T=$($V/run-dir.sh); $V/ev.sh trace-raw ./zig-out/bin/zygos mission trace "$T/scratch/planning-raw"; grep -A1 'tool bash' "$($V/run-dir.sh --evidence)/trace-raw.out" | cut -c1-140` → the second call is `tool bash {"command":"git status","raw":true}` and its result starts `{"exit_code":0,"output":"On branch master\nUntracked files:\n  (use \"git add <file>...\"`: git's full text, which the filter strips.

### Task (generic trim, and trim off)

1. `V=.agents/skills/verify-zygos/scripts; T=$($V/run-dir.sh); E=$($V/run-dir.sh --evidence); mkdir -p "$T/scratch/ws-ftrim-on" "$T/scratch/ws-ftrim-off"; $V/ev.sh ftrim-on ./zig-out/bin/zygos task run --offline --workspace "$T/scratch/ws-ftrim-on" --out "$E/ftrim-on.json"; $V/ev.sh ftrim-off ./zig-out/bin/zygos task run --offline --trim off --workspace "$T/scratch/ws-ftrim-off" --out "$E/ftrim-off.json"` → `exit=0` twice.
2. `V=.agents/skills/verify-zygos/scripts; E=$($V/run-dir.sh --evidence); grep -o '"trim":{[^}]*}' "$E/ftrim-on.json" "$E/ftrim-off.json"` → on: `"calls":3,"matched":0,"filtered":0,...,"reduction":59`; off: all zeros.

## Proof

- `V=.agents/skills/verify-zygos/scripts; E=$($V/run-dir.sh --evidence); grep -E '^(filtered: [1-9]|reduction: [1-9][0-9]*%)' "$E/mission-filt.LEDGER.md"; grep -E '^deduped: 1$' "$E/mission-dedup.LEDGER.md"; grep -E '^(calls: 1|deduped: 0)$' "$E/mission-raw.LEDGER.md"` → two lines from filt, `deduped: 1`, and `calls: 1` and `deduped: 0` from raw.
- Second view, what the model actually received: `V=.agents/skills/verify-zygos/scripts; E=$($V/run-dir.sh --evidence); grep -c 'output unchanged since' "$E/trace-dedup.out"; grep -c 'Untracked files:' "$E/trace-raw.out"` → `1`, then `1`.
- Can fail (a record of the failing-case check, not a step to run): dedup and raw use the same commands and differ only in `"raw":true`, so a broken bypass turns raw into `calls: 2, deduped: 1`. `ftrim-off.json` fails the `"calls":3` check (checked 2026-11-27).

## Watch out

- Not part of the Proof: after any filter or trim change, CLAUDE.md also requires `./test/probe/filter/run.sh`, `./test/mutation/guards.sh` (clean tree only; it rewrites `src/` in place) and `./test/e2e/m8/run.sh`, with Zig 0.16 first on PATH (see SKILL.md Drive).
- `stub.sh` checks that its `sed` patch landed on the first mission's tool calls and exits `1` if `test/e2e/m45/stub.js` changed shape.
- Dedup needs output over 80 bytes and the repeat within the TTL (30 s for status and listings); `ws-git.sh` and the scripted back-to-back calls cover both.
- `raw` must be the boolean `true`; the string `"true"` does not bypass. The tool schema doesn't advertise it. Filtered results now carry a short hint about `raw`, so the word appears in `events.jsonl` even without a raw call.
- `find` output can legitimately save `0%`.
- The ledger's compression section is left out when `raw_bytes` is 0 (no tool output at all).
