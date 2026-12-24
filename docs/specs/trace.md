# Spec: `src/worker/trace.zig` + `src/worker/trace_event.zig` — mission trace

One JSON object per line appended to `events.jsonl` in the planning root:
role boundaries, provider steps, tool calls/results, usage, task edges.

## Typed schema (`trace_event.zig`)

`TraceEvent` is a tagged union shared by emitters (mission/turn drivers via
`trace.emit`) and consumers (JSONL renderer, TUI model): adding a variant
breaks every exhaustive switch at compile time instead of silently dropping.
Variants: `mission`, `pipeline`, `policy`, `approval_asked`, `approval_decided`,
`role_start`, `role_end`, `task_start`, `task_done`, `step`, `tool_call`, `tool_result`, `usage`, `turn_end`, `steer`,
`loop_iteration`, `loop_end`.

### Mission events

- `pipeline`, emitted once at mission start before the first `mission`
  event: `{"ts":<ms>,"event":"pipeline","steps":[{"id":"architect","definition_sha256":"<hex>"|null,"tools":true},...]}`.
  `definition_sha256` is null for a step with a built-in prompt. Ids are
  arbitrary strings from the config. A pipeline with loops adds
  `"loops":[{"id","over","start","end","parent"?,"until"?:{"ledger","key","rounds"},"max_iterations","on_cap"}]`
  after `steps`, with `[start, end)` spans over it; without loops the key is
  absent.
- `loop_iteration` and `loop_end` (docs/specs/mission.md, "Driver details (L5)"):
  `{"event":"loop_iteration","loop":"answer","iteration":1,"task":3,"outcome":"gate_failed"}`,
  `{"event":"loop_iteration","loop":"rounds","iteration":2,"outcome":"new","new_keys":3,"dry_streak":0}`,
  `{"event":"loop_end","loop":"answer","task":3,"why":"passed","iterations":2}`,
  `{"event":"loop_end","loop":"rounds","why":"dry","iterations":4}`.
  `outcome` and `why` stay strings, so an unknown value still renders.
- `policy`, emitted right after `pipeline` and before the first `mission`
  event, only when the start request carries a `policy` field (that is,
  when `zygos.zon` has `.policy`), and again on every run of the loop:
  `{"ts":<ms>,"event":"policy","source":"config","rules":[{"tool":"bash","verdict":"deny","step":"architect"},{"tool":"bash","verdict":"allow","step":null}]}`.
  `step` is null for a rule that matches every step. Absent event ⇒ the
  built-in seed governed, as in every pre-#12 trace. Parsed tolerantly like
  `pipeline` (`docs/specs/policy-config.md`, "Visibility").
- Approval events. The approval worker emits the pair around a parked
  `zygos::approvals::request` (`docs/specs/approval.md`, "Audit trail"):
  `{"ts":<ms>,"event":"approval_asked","id":"a-1","tool":"bash","step":"executor","input":"{\"command\":\"ls\"}"}`
  and `{"ts":<ms>,"event":"approval_decided","id":"a-1","outcome":"rejected"}`.
  `step` is the pipeline step id string, null when the request had none (not
  the `tool_call` step counter). `input` is the input's JSON text, clipped
  like a `tool_call` input. `outcome` stays a string, so an outcome outside
  the worker's closed set from a foreign line still renders. Both parse
  tolerantly (missing fields read `?`, `""` or null). The mission completion
  gate is traced the same way: `tool` is `mission::complete`, `step` is null
  (the gate is not a pipeline step) and `input` is `{"summary":"<objective>"}`,
  when the gate function is the approval worker and the run has a trace path.
  Policy `deny`
  verdicts stay visible as the `policy_denied: <reason>` `tool_result`;
  there is no separate event for them.
- `mission` carries the state names `running`, `gating`, `done`, `failed`
  in `from` and `to`, plus the cursor after the transition: `step` (the
  step id; null at `gating` and `done`) and `step_index`. The driver emits
  it whenever `(state, step_index)` changes, so a step advance is
  `running → running` with a different `step`. Lines written before the
  pipeline existed carry neither field and the old state names; parse
  reads them as "cursor not recorded".
- `step` carries `provider`, `model` and `attempt` (the router rung). When the turn sends a step again because the provider refused the request as too long, the repeated `step` event also carries `"retry":"context_too_long"`; when it continues after a reply cut off at the output limit the next `step` event carries `"retry":"cut_off"`. The line is absent on a first send.
- `provider_retry` is written after a provider call returns, once per time the call asked the provider again (docs/specs/retry.md): `{"event":"provider_retry","turn_id","step","provider","model","try":3,"status":429,"wait_ms":8000}`. `try` is the try number the wait led to (the first retry is 2, so a call that succeeded on its third try has `try` 2 and 3); `status` is the provider's HTTP status, 0 for a connection that dropped before any output. `attempt` on `step` is the router rung and does not count retries. A call that gave up writes none (it has no reply to carry them); the next rung's `step` shows it.
- `role_start` and `role_end` carry `role` = the step id.

- `body()` serializes byte-identical to the historical fmt-string emitters —
  events.jsonl is a wire format; consumers in the wild parse it. The usage
  arm stays `input_tokens` and `output_tokens`. Cache counts, when a provider
  sends them, are copied onto the task trial and are not fields of this line.
- `parse()` is tolerant: missing fields read as defaults, unknown event
  names/non-objects as null — consumers keep raw-passthrough semantics for
  foreign lines.

## Semantics the trace must honor

- Fail-open by contract: the trace observes the run, it is not part of it.
  An unwritable path never changes an outcome; only OutOfMemory propagates.
- One `fwrite` in append mode per line keeps concurrent emitters from
  interleaving mid-line.
- Embedded payloads clip at `max_field_bytes` (2048) on a UTF-8 boundary,
  with the full byte size alongside — a view, not an archive.
- In-process `Sink`s (the TUI) receive every line (sans newline) even with
  no file path; sink callbacks run on the emitting thread and must be fast
  and infallible. Registry is process-global (the path travels as a string
  in request JSON — there is no object to hang a sink on).
- `render()` (the `zygos mission trace` view, also used by `mission attach`)
  prints unknown or unparseable lines raw but scrubbed — the renderer must
  never hide evidence, and the file on disk stays untouched. Every decoded
  string it prints goes through `tui/scrub.zig` (escape sequences, other C0
  controls including `\r`, DEL and C1 are dropped), nested pipeline and
  policy fields included, because those bytes are model-controlled. A
  newline inside a field is kept, and each continuation line starts with
  `      │ ` instead of a clock, so a field cannot forge an event line. A `mission`
  line renders as `mission running → running [step executor #2] (...)`
  (`[step - #4]` at gating), the `pipeline` line lists
  `id[+tools][@hash8]` per step, and the `policy` line reads
  `policy (config, 3 rules): bash=deny@architect bash=allow web_*=ask@research*`
  (`tool=verdict[@step][?risk]` per rule, in order; `?destructive` marks a
  rule that matches by command risk). The approval pair renders as
  `? approval a-1: bash [step executor] {"command":"ls"}` (the ` [step ...]`
  part is omitted when `step` is null) and `✓ approval a-1: allowed_once`,
  or `✗ approval a-1: <outcome>` for any other outcome. The `pipeline` line
  adds `; loop rounds (pass, steps 2-7, max 6)` per loop, steps counted from 1.
  Loop events render as `⟳ rounds pass 2: new (3 new keys, dry streak 0)`,
  `⟳ answer task 3 iteration 1: gate_failed` and `⟳ rounds ended: dry after 4`.

## AG-UI projection (`agui.zig`)

`zygos mission trace <target> --format agui|html` maps a finished or partial
`events.jsonl` onto AG-UI 1.0 events, offline. The mapping table is the one
exhaustive `switch` over `TraceEvent` in `Projector.apply`.

- Pure. `project(arena, jsonl, thread_id)` and `html(arena, agui_jsonl)` do
  no IO and open no socket. The CLI reads the files and writes stdout.
- Deterministic. The same log gives byte-identical output. Ids are derived
  from the log, never from a clock or a random source: `runId` is
  `<thread_id>:1`, tool calls are `call-<n>` by `tool_call` ordinal, unmatched
  results are `result-<m>`, steers are `steer-<n>`, and a role turn is the
  subagent run `<role>:<role_turn>`. Key order in each line is fixed.
- Steps follow the cursor. A `mission` event opens an AG-UI step named by
  the step id while the state is `running`, and by the state name at
  `gating`, `done` and `failed`. The step changes when that name or
  `step_index` changes; a repeated event for the same cursor only
  refreshes the `zygos.mission` activity snapshot (`state`, `from`, `step`,
  `step_index`, counters). A `planner` step starting clears the shown plan.
  The `pipeline` event becomes `CUSTOM` `zygos.pipeline` with
  `value.steps` (`id`, `definition_sha256`, `tools`) and, when there are
  some, `value.loops`. The loop events become `CUSTOM` `zygos.loop_iteration`
  and `zygos.loop_end` with the event's own fields as `value`. The `policy` event
  becomes `CUSTOM` `zygos.policy` with `value` `{"source","rules"}`. The
  approval pair becomes `CUSTOM` `zygos.approval_asked` (`value`
  `{"id","tool","step","input"}`, `input` redacted like a tool input) and
  `zygos.approval_decided` (`value` `{"id","outcome"}`). Logs
  that predate the cursor fall back to one step per state name.
- Lines `parse()` rejects are skipped. A mission log ends in `RUN_FINISHED`
  only at `done` and `RUN_ERROR` only at `failed`. A task log ends on its
  `turn_end`. A live or truncated log ends without either, because AG-UI
  forbids inventing a finish.
- A tool result attaches to the first open call in the same role with the
  same tool name, else the first open call in that role. `policy_denied: `
  and `approval_denied` error results carry `metadata.zygos.denied`.
- Redaction. `redact()` scrubs every free-text field copied out of the log
  (role content, tool input and output, task text, steer text, failure
  reasons, approval input). A name rule replaces the value of a `*KEY*`, `*SECRET*`,
  `*TOKEN*`, `*PASSWORD*`, `*PASSWD*` or `*CREDENTIAL*` assignment when the
  value is at least 8 bytes and not all digits, so `max_tokens=4096`
  survives. A shape rule replaces `Bearer` tokens, `sk-`, `ghp_`, `gho_`,
  `github_pat_`, `xoxb-`, `xoxp-` keys and `AKIA` key ids. It is a
  best-effort scrub of a log that already holds the text, not a guarantee.
  A quoted JSON key counts by the name it spells even when it writes bytes
  as `\uXXXX`, so a key that spells `token` that way has its quoted value
  replaced. A quote is read at an escape depth d from 0 to 3: a maximal run
  of 2^d - 1 backslashes and a `"` (`"`, `\"`, `\\\"`, `\\\\\\\"`), so a
  payload serialized up to three times is seen. Key, `:` and value share one
  depth. Spaces and tabs may sit around the colon, and so may a line break:
  a raw CR or LF at depth 0, or `\n`, `\r` or `\t` written with 2^(d-1)
  backslashes at depth 1 and up. The value closes at the first quote that
  closes depth d: a quote whose backslash run closes a deeper level is
  content; one that closes a shallower level ends the string, and nothing
  is redacted. A raw line
  break inside the value, or an `\n` or `\r` written at a shallower level,
  also stops it. A value that runs to the end of the input is redacted up
  to the end, or up to a trailing `…[<n> bytes total]` suffix. The span is
  used only where the older rules find no match or a shorter one
  (`\u`-escaped keys, values the older rule cut short, pairs split by a line
  break, escaped keys); where the older rule's span runs further, it is kept.
  A pair on one line at depth 0 with a closed value is taken as it stands.
  Any other pair (one that crosses a line break, sits at depth 1 or deeper,
  or is cut off) must also look like JSON on both sides. Before the key
  stands a `{`, or a `,` that follows `}`, `]` or a member value. A member
  value comes after a `:`, so the string before the `,` (its closing quote
  at the same depth, whole backslash run read, scanned back to its opening
  quote), or the number (the whole JSON grammar, `2026-12-04` is not one),
  `true`, `false` or `null`, must follow a `:` over the depth-d gap. After a
  closed value comes `}`, the end of the input, or a `,` followed by a quote
  at the same depth or the end of the input. A trailing `…[<n> bytes total]`
  suffix (at most 20 digits) counts as the end of the input, and so does a
  stub of backslashes before it (the clip cut inside `\n` or the next key's
  `\"`). On these checked paths only (the pair crosses a line break, sits
  at depth 1 or deeper, or is cut off), a key is read whole up to its
  closing quote at the same depth, so it may hold spaces (`"API Key"`, or
  `\u0020`), `/`, `@`, `:` (`"db/password"`) and any other byte except a raw
  line break, a line break written at a shallower level, or a quote that
  closes a shallower level. The secret-name check sees the decoded name:
  a `u` escape of any character is one byte of it, so `u000c` followed by
  `redential` is not `credential`; a short escape (`\t`, `\n`, `\/`...) at
  the key's own width is one byte that is no part of a name, so `db/\token`
  is not `db/token`; and a `u` escape after literal backslash pairs is
  decoded (`a\\\u0074oken` is `a\token`). The closing quote is found by its
  whole backslash run, so a key may end in literal backslashes
  (`"db\\password\\"`), and any other run is key bytes as a whole. A closed
  pair on one line at depth 0 keeps the narrower key. On the same checked
  paths, at any depth, the 8-byte minimum counts a value by what its
  escapes decode to (`C:\\tmp\\` is 7, `\u00e9` is 2 bytes, a surrogate
  pair 4, literal backslash pairs followed by an outer serializer's `u`
  escape each by what they decode to), so the value that the older rule
  keeps stays kept; a closed pair on one line at depth 0 counts raw bytes.
  A base-rule match that starts inside the value and runs past it extends
  the mask to its end. On the checked paths a match in the key before the
  value (`"secret:production_db"`) starts the mask early, so the text from
  it through the value is one mask; not on one line at depth 0, where the
  older output stands. The string before the `,` that opens a pair also
  stops at a line break written at a shallower level.
  Known limits, accepted: a quoted YAML key under another key, with its
  value on the next line (the key follows a `:`, so it has no opener); a pair at the very start of
  the input with no `{` or `,` before it; depth 4 or more; a depth-1 line
  break written as a raw LF; a `\u000a` line break; a cut-off value that
  runs into a line break; a payload that ends inside or right after the
  value, before its enclosing quote (`{"exit_code":0,"output":"{\n  \"token\":\n    \"abcdefgh12"}`); prose that
  reaches the opener through a `]` or a `:` (`Got [1, 2, 3], "token":` and
  the value on the next line, `Settings: timeout: 30, "password":` and the
  value on the next line); a closed one-line depth-0 pair whose key holds
  other bytes and a base match (`{"secret:production_db":"hunter2hunter2"}`
  leaves the value, as before); single-quoted keys; and the older rule's quirk
  where a value ending in an escaped backslash runs into the next field,
  which only ever redacts more.
  Risks, accepted: a secret-looking name such as `keyboard` inside real
  JSON is masked, as the older rule does on one line; a pair cut off in the
  middle of an object is masked to the end of the input; and a JS, Python
  or YAML-flow object literal (`{user: "bob", "password":` and the value on
  the next line) is masked, because it has a secret-named quoted key and the
  older rule masks the same pair on one line. YAML, prose and a pair at the
  start of the input are left alone.
- Clip flag. `metadata.zygos.clipped` is true when the field ends with the
  `…[<n> bytes total]` suffix `clip()` appends, or a result's `bytes`
  exceeds `max_field_bytes`. The viewer shows that the payload is partial.
- HTML. The viewer template `agui_viewer.html` is embedded at compile time
  and must hold the `@@ZYGOS_EVENTS@@` placeholder exactly once (a compile
  error otherwise). Every `<` in the inlined JSONL becomes `\u003c`, so the
  data block cannot close its `<script>` tag.
- Bench trials. Harbor keeps `agent/events.jsonl` next to `agent/trial.json`,
  so `zygos mission trace <jobs>/<trial>/agent --format html > run.html`
  views one trial. The thread id is `mission_id` from `mission.json`, else
  `task_id` from `trial.json`, else the directory name.

## Transcripts (`src/worker/transcript.zig`)

`events.jsonl` clips every payload at 2048 bytes. The transcript is the
other record: what the model was sent and what it answered, whole, so a run
can be read afterwards ("why did seven trials write 8192 tokens in their
first reply?").

- **Where.** `<planning>/transcripts/<turn_id>.jsonl`, one file per turn. The
  mission gives each role turn the id `t<role_turn, 3 digits>-<step id>`
  (`t003-executor`): the number is the `role_turn` of that role's
  `role_start` event, persisted across resumes, so ids are unique per
  mission. The number is saved with the mission state at the next
  transition, so a turn killed before that is replayed on resume under the
  same id and its file then holds a second `start` block. The `start` line's
  `turn_id` is the file's stem (a mission role turn is not bus-tracked and
  carries no `turn_id` of its own). The turn driver writes the file only
  when its request carries `transcript_path`. `zygos task run` shares the
  driver and would need only that one field in its request
  (`src/worker/task.zig`); it is left off on purpose, so bench trials write
  none. The folder is created on the first line (mode 0700), and the file is created 0600: it
  holds whole tool output. Symlinks and non-regular files at the path are
  refused, and an existing file with a wider mode is narrowed to the owner's read/write bits (at most 0600).
- **When.** One append per line, closed before the turn goes on, so a killed
  run keeps every line written so far. Fail-open like the trace: an
  unwritable file never changes a turn's outcome.
- **Lines.** Each is one JSON object with a `kind`:
  - `start`: `turn_id`, `model`, `max_steps`, `system` (the full system
    prompt), `tools` (the request's tool list, raw). Followed by one
    `message` line per message the turn was seeded with (`step` 0).
  - `step`: `step`, `provider`, `model`, `attempt` (router rung), `retry`
    (why this call is a resend: `cut_off`, `context_too_long`, or null).
  - `message`: `step`, `stop_reason` (assistant messages only), `message`
    (the transcript message, as appended). An assistant message is the
    model's reply; a user message after a step holds that step's tool
    results, with the extra field `recalls`: `[{tool_use_id, recall_id,
    full_bytes}]` for each result the output trim shortened.
  - `reply`: a reply cut off at the output limit, as the provider returned
    it (`content`, `dropped_tool_calls`). The assistant message the turn
    then keeps (the non-empty text only) is not written again.
  - `note`: the cut-off note the model was sent next.
  - `error`: `step`, `error`, `action:"next_rung"`. A provider error, or a
    too-long refusal nothing could shorten, that moved the turn to the next
    router rung. No message was added; the next `step` line shows the rung.
  - `compressed`: `step`, `saved_bytes`, `reason` (`high_water` or
    `context_too_long`): history compression rewrote old results from here on.
  - `truncated`: `cap_bytes`; see below.
  - `end`: `stop`, `steps`, `error`. Written for a turn that stops and for
    one that fails with a provider, routing or context error. A killed run
    and a turn that dies structurally (bus shutdown, malformed reply) have
    none.
- **What the model saw.** A tool result is the text after the trim seam
  (`output::compress`), the same text the request carried. The raw output of a
  trimmed result is not in the file: it lives in `output_recall`'s memory for
  the run, and the `recalls` entry names its id and size. `recall_id` is
  absent for a result that was not trimmed.
- **First sent, once.** Each message is written when it is appended and never
  again. History compression later rewrites old results in the requests the
  provider receives; the file keeps the original text, and a `compressed`
  line marks each jump. For a turn that never compressed or got cut off, the
  `message` lines are, in order, exactly the `messages` of the last request
  the provider received plus the reply it returned (tested). The cut-off note
  may ride in the last user message of a request; the file keeps it as its
  own `note` line.
- **Redaction.** Before a line is written its JSON is parsed and every
  string is scrubbed on its decoded text with `agui.redact` (the same name
  rule and shape rule as the AG-UI projection, see "Redaction" above). A
  string that is itself JSON (a tool result holds the tool's JSON reply) is
  parsed and scrubbed level by level, so quotes escaped any number of times
  are seen as quotes. Nesting is followed 64 levels (a string holding JSON
  counts as one); a subtree nested deeper is replaced by the string
  `[nested too deep to record]` and its siblings are scrubbed as usual. Tool output that is
  not UTF-8 reaches the line as an array of byte numbers; such an array is
  decoded and scrubbed, and when the scrub changed something written back
  as a string with the bad bytes replaced by U+FFFD (otherwise it stays as
  byte numbers). An object key is scrubbed too. A string field whose key names a secret (`api_key`,
  `password`, ...) is replaced whole. A line with nothing to hide is written
  byte for byte. The scrub is best effort: it does not know a secret that
  has no key-like name or prefix. The system prompt and tool-call inputs are
  scrubbed like the rest. A string that does not parse as JSON (cut off by
  the output clip, or JSON written over several lines and then cut) is
  scrubbed as text by the same rules, including the line-break and
  escape-depth rules above, so a pretty-printed `"password":` with its value
  on the next line is hidden there too.
- **Size.** At most 8 MiB per file (`transcript.max_bytes`); a writer that
  opens a file a resumed turn already wrote counts those bytes, and one that
  opens a file already at the cap writes nothing but the `end` line. The line
  that would cross the cap is dropped, one `truncated` line is written in its
  place, and from then on only the `end` line is
  written. No other limit.
- **Reading.** `zygos mission trace <planning-dir> --transcript <turn_id>`
  prints the file with terminal controls removed (see `mission-cli.md`).
