# output_recall — the full output behind a shortened reply

Status: implemented (5.9.0). Owner: `src/worker/trim.zig`
(`TrimWorker`), store and renderer in `src/worker/trim/recall.zig`, seam bypass
in `src/worker/turn.zig` (`compressSeam`), tool entry in
`src/worker/mission/start.zig`.

Ported in spirit from rtk's tee/retriever (Apache-2.0, `src/core/tee.rs`,
`retriever.rs`): rtk writes the raw output to disk and prints
`[full output: rtk recall <hash>]`. Zygos keeps it in memory in the process
that shortened it and gives the model a tool to read it back.

## Why

Output shortening (S8.1-S8.8) is honest but lossy. Before this, the only way to
see the cut text was to run the command again with `"raw":true`: slow for
a long build, wrong for a command with side effects or one whose output has
since changed. `output_recall` returns the text the seam actually received,
without re-running anything.

## The store

`TrimWorker.recall` (a `recall.Store`), guarded by the worker's mutex, in
memory, for the life of the worker. Never written to disk.

- An entry is the raw text the seam received for one call: the decoded payload
  of an envelope (`output` / `text` / `content`, so no `{"exit_code":...}`
  JSON), else the whole reply.
- Stored only when the reply is actually shortened or replaced and the id is
  delivered (below), including the "output unchanged since ..." dedup reply,
  which stores the current raw output. Unshortened replies are never stored, so
  there is no id to chase for them.
- Caps (`recall.zig`): 256 entries, 32 MiB total, 8 MiB per entry. Past the
  entry or byte cap the oldest entries are evicted first (FIFO). An entry over
  8 MiB is not stored and its reply carries no id. Bash output is already cut
  at 1 MiB (`tools_ops.output_cap`) before the seam.
- Ids are `r<n>` with `n` counting up from 1 per worker, never reused. A
  mission queue shares one worker, so the CLI calls `TrimWorker.resetRecall()`
  at the start of each queued mission: mission 2 cannot read mission 1's
  output (it may come from another worktree), and mission 1's ids stay
  unknown, never another's text. Numbering continues across the reset.
- Off by default: `TrimWorker.enableRecall()`. The mission CLI turns it on
  only when the effective policy would allow the call
  (`policy_config.recallAllowed`: the first matching rule for `output_recall`
  is `allow` in at least one step that gets tools, per
  `mission_boot.toolStepIds`; `ask` does not count), so a marker
  never advertises a tool the policy denies. `zygos task run` does not turn it
  on (see "Who is offered it").
- The fit decision comes first: an entry over the per-entry cap, or one whose
  id would make the reply as big as the raw output, is not stored and evicts
  nothing.
- Stats: `zygos::output::stats` adds `recalled_bytes`, the bytes recall handed
  back. The true sent total is `sent_bytes + recalled_bytes`; `sent_bytes`
  alone overstates the compression ratio by that much.

## The marker

When an id is delivered it rides the reply as part of an existing marker:

```
[... zygos trimmed 360 lines (14210 bytes); full output: output_recall id=r3 ...]
```

- The id is folded just before the closing ` ...]` of the first zygos marker
  in the reply, after the once-per-run raw hint if that is there too
  (`; "raw":true for all; full output: output_recall id=r3 ...]`). The marker
  text is `; full output: output_recall id=rN`.
- When the tool's own bytes could be mistaken for a marker (the same guard as
  the raw hint: they mention "zygos" in any case, or hold an ESC byte, or, on
  the JSON array cut path, a `\u` escape) the tool's lines are not touched:
  the id goes on its own trailing line
  `[... zygos full output: output_recall id=rN ...]`. The JSON array path
  has nowhere to put a line, so such a reply carries no id.
- The id is only delivered when the reply stays strictly shorter than the raw
  output with it (envelopes: as sent, JSON-escaped). Otherwise the reply
  stays as it was before the id, and nothing is stored. The array cut may
  exceed `max_bytes` by the id's own length (about 35 bytes). The id's bytes
  count in `sent_bytes`.
- A shortened plain or envelope reply with no marker of ours to fold into
  gets the trailing line too, so every id that is delivered is visible.

### The raw hint stays

The once-per-run `"raw":true for all` hint is kept. The two answer different
questions: the hint says how to avoid shortening next time (and for a command
that must be re-run anyway), the id says how to read this result in full now.
The hint costs about 20 bytes once per run; replacing it would change the S8.1
contract and its tests for no saving.

## The tool

```json
{ "name": "output_recall", "function_id": "zygos::output::recall",
  "input_schema": { "properties": {
      "id":     { "type": "string" },
      "offset": { "type": "integer" },
      "limit":  { "type": "integer" },
      "grep":   { "type": "string" },
      "byte_offset": { "type": "integer" } }, "required": ["id"] } }
```

- `id`: as printed in the marker (`r3`).
- `offset`: first line, 1-based. Default 1. `limit`: most lines, default 2000.
- `grep`: a plain substring, not a regex. Only matching lines are returned,
  still numbered as in the full output; `offset` and `limit` apply to the
  scan, so a grep that stops at `limit` matches names the line to continue
  from.
- Reply `{"content":"<n>\t<line>\n..."}`. When more lines remain (the `limit`
  or the 256 KiB reply cap was reached) the content ends with
  `[... output_recall rN: more lines remain; continue with offset=K ...]`.
  The text comes back exactly as stored: only one final newline is dropped,
  blank lines included.
- A line longer than one reply (about 256 KiB, minified JSON for instance) is
  cut on a codepoint boundary and the note says which bytes were shown:
  `[... output_recall r3: line 1 is 786432 bytes; bytes 0-261632 shown;
  continue with offset=1, byte_offset=261632 ...]`. `byte_offset` (0-based,
  moved forward to a codepoint boundary) starts the first returned line at
  that byte, so the rest is reachable page by page. A long line that does not
  come first waits for the next reply instead of being cut.
- Failures are ok replies in the error shape `{"error":"..."}`, never a bus
  error: an unknown or evicted id says the id may be wrong or evicted and to
  re-run the command with `"raw":true`; a bad `offset`, `limit` or `grep` type
  says which; an `offset` past the end says how many lines are stored.
- Read-only. It reads the in-memory store; it touches no file, spawns no
  process and opens no socket.

### It bypasses the seam

`turn.zig` `compressSeam` returns the reply of `zygos::output::recall`
untouched, before any other check. Otherwise the recalled text would be cut
again by the very trim it is meant to undo, and a recall of a recall would
loop. Policy still applies: `checkPolicy` runs by tool name before the call
like any other tool.

## Who is offered it

- Mission executor (and every mission step the tool list reaches):
  yes. It is in the tool array built by `mission/start.zig` and in
  `policy_config.base_offered`, so the absent-config seed allows it and a
  `.policy` rule naming `output_recall` is accepted at boot. Verifier steps get no
  tools, so they get no recall.
- **An existing `.policy` replaces the seed**, and an unlisted tool is denied
  ("no rule matched"). An operator with a `.policy` must list `output_recall`
  (or `*`) to allow it; until then the model gets a denial it can read, and
  the id in the markers is of no use.
- `zygos task run` (bench): no. ADR 001 fixes its tool list and rules and
  makes changing them a separate decision; the operator's plan keeps that list
  as it is. Its trim worker never calls `enableRecall`, so its markers carry
  no id to a tool the model does not have.
- Trim off: the mission CLI always starts the trim worker and there is no
  mission flag that turns it off, so the tool is always offered with recall
  on. A worker without trim (the trim-off arm of `zygos task run`) has nothing to
  shorten and no recall.

## Test contract

`recall.zig`: store ids, FIFO by count, by bytes, over-cap entry refused,
`clear`; id format/parse; render windows (`offset`, `limit`, `grep`, past the
end, reply byte cap, over-long line).
`trim.zig` (`recall:` tests): plain reply carries the id after the hint and
recalls in full; off unless enabled; envelope stores the decoded text; dedup
reply stores the current raw; a reply near the break-even never reaches the
raw size and a refused id leaves nothing stored; tool output mentioning zygos
gets a trailing marker line; JSON array cut stays valid with an id; bad
requests answer in words; ids unique, bytes counted as sent.
`turn.zig`: a three-step fake-provider turn (bash, then `output_recall`, then
end): the third request holds the id and the full recalled lines far over the
trim limits. `start.zig`, `policy_config.zig`, `mission_boot.zig`: the tool is
offered and seeded. Mutation guards in `test/mutation/guards.sh` pin the
bypass, the opt-in, and both size checks.

## History compression (5.10.0)

The turn stores the full text of an old tool result through
`zygos::output::stash` before shortening it in the conversation, into this same
store (`docs/specs/turn.md`, "History compression"). The worker answers only
while recall is on; the entry follows the same caps, eviction and per-mission
reset. A result that already carries an id from the trim seam keeps it.
