# Spec: `src/worker/turn.zig` — turn FSM + driver (T2, T4)

One **turn** = one agentic loop: assemble context → stream a model response →
dispatch tool calls → repeat until the model stops or a limit is hit. Split
hard into a **pure FSM** (table-driven, std-only, exhaustively testable) and a
**driver** (bus glue over an inproc worker).

## States & events (ARCHITECTURE.md M1 line, verbatim states)

```
provisioning → streaming → dispatching → awaiting_approval → steering → stopped|failed
```

```zig
pub const State = enum { provisioning, streaming, dispatching, awaiting_approval, steering, stopped, failed };
pub const Event = enum {
    provider_started,   // request sent, stream attached
    provider_end_turn,  // terminal message, stop_reason end_turn/max_tokens/stop_sequence
    provider_tool_use,  // terminal message with tool_use blocks
    provider_error,     // provider invocation failed
    tools_done,         // all tool_results collected (incl. is_error results)
    needs_approval,     // a dispatched tool requires approval (M2 gate)
    approved,           // approval granted (M1 driver auto-fires this)
    denied,             // approval denied → denial becomes an is_error tool_result
    steer,              // user injected mid-turn input
    steer_applied,      // steering merged into context
    abort,              // external cancel
    step_budget_exhausted, // max_steps reached at provisioning
    provider_retry,     // M2: provider failed, router has a next attempt
    budget_exhausted,   // M2: llm budget scope over limit at provisioning
};
```

## Transition table (everything not listed = `error.IllegalTransition`)

| From | Event | To |
|---|---|---|
| provisioning | provider_started | streaming |
| provisioning | provider_error | failed |
| provisioning | step_budget_exhausted | stopped |
| provisioning | budget_exhausted | stopped |
| provisioning | abort | stopped |
| streaming | provider_end_turn | stopped |
| streaming | provider_tool_use | dispatching |
| streaming | provider_error | failed |
| streaming | provider_retry | provisioning |
| streaming | steer | steering |
| streaming | abort | stopped |
| dispatching | needs_approval | awaiting_approval |
| dispatching | tools_done | provisioning |
| dispatching | steer | steering |
| dispatching | abort | stopped |
| awaiting_approval | approved | dispatching |
| awaiting_approval | denied | dispatching |
| awaiting_approval | abort | stopped |
| steering | steer_applied | provisioning |
| steering | abort | stopped |
| stopped / failed | *anything* | IllegalTransition (terminal) |

`Fsm.apply(state, event) error{IllegalTransition}!State` — pure function over
the table. The driver tracks `state`, `steps_used`, the message transcript,
and `stop` as a **string**, not an enum: live values include `"end_turn"`,
`"aborted"`, `"max_steps"`, `"budget_exhausted"`, `"failed"`,
`"route_exhausted"`, plus any provider stop_reason passed through.

## Driver (inproc worker `turn-orchestrator`)

Registers `zygos::turns::run`. Request:

```jsonc
{"model":"...", "system":"...", "messages":[{"role":"user","content":"..."}],
 "tools":[{"name":"bash","description":"...","input_schema":{...},
           "function_id":"zygos::tools::bash"}],   // name→bus mapping, explicit
 "max_steps":8, "provider_function":"zygos::provider::fake::messages"}
```

Loop per step (each arrow = an FSM event; state asserted after each):
1. **provisioning**: build provider request JSON from transcript + tools.
   Create a kernel channel (`actor.channelCreate`), keep the receiver,
   put the writer `StreamChannelRef` in the request → `provider_started`.
2. **streaming**: `worker.call(provider_function, request)` blocks while the
   provider streams deltas into the channel (driver drains the receiver on a
   helper thread into the turn's delta log). Result JSON = terminal message →
   `provider_end_turn` | `provider_tool_use` (or `provider_error`).
3. **dispatching**: for each tool_use block: resolve `function_id` from the
   request's tools table (unknown tool → is_error tool_result, not a turn
   failure). M1 auto-approval: fire `needs_approval` → `approved` for tools
   marked `"requires_approval": true` (exercises the path), else straight
   dispatch. `worker.call(tool_fn, input_json)` → tool_result (errors become
   `{"is_error":true,...}` results). All collected → `tools_done` → append
   assistant msg + tool_results user msg to transcript, next step.
3b. Every ok tool result passes through the **`zygos::output::compress`
   seam** (Z-09) before entering the transcript — fail-open, savings
   reported to budget when a scope rides the request.
4. **stopped**: reply to the original invocation with
   `{"stop":"end_turn|aborted|max_steps","steps":N,"usage":{"input_tokens":I,"output_tokens":O},"deltas":"...","transcript":[...]}`.
   `usage` totals the provider's counts over every step (8.5.0), zero when it
   sends none.
   **failed**: replies `.ok` with `{"stop":"failed","steps":N,"error":<code>}`
   — **not** an ErrorBody. (As built and header-flagged in `turn.zig`: a
   structured stop payload keeps mission-driver handling uniform; the
   originally specified `turn_failed` ErrorBody was never implemented.)

## M2 driver extensions (U1–U3, U5; specs: policy.md, approval.md, router.md, budget.md)

New optional request fields — every one absent ⇒ exact M1 behavior:

```jsonc
{"policy_function":"zygos::policy::check",       // U1 gate, consulted per dispatch
 "approval_function":"zygos::approvals::request",// U2, called on ask/requires_approval
 "router_function":"zygos::models::resolve",     // U3, replaces provider_function
 "step_id":"execute",                            // U3, routing key
 "budget_function":"zygos::budget::check",       // U5 (record goes to ::record)
 "budget_scope":"turn-1",                        // U5 counter scope
 "wall_clock_ms":540000,                         // turn wall clock (headless task)
 "turn_id":"t-1",                                // U2 abort/steer handle
 "transcript_path":"/p/transcripts/t-1.jsonl"}   // full transcript file (see "Transcript")
```

- **Wall clock.** With `wall_clock_ms`, no step starts once that much time
  has elapsed since the turn began: the turn stops cleanly with
  `stop:"timeout"` (the `step_budget_exhausted` FSM event, like
  `max_steps`) and `turn_end` is traced. Every dispatch to
  `zygos::tools::bash` carries the remaining budget as `timeout_ms`, which
  the bash tool uses to shorten (never lengthen) its own deadline, so one
  long command cannot carry the turn past an outer ceiling. Absent ⇒
  unbounded, exactly as before.

- **Policy (fail-closed).** With `policy_function` set, each tool_use block is
  checked before dispatch: `deny` ⇒ is_error tool_result `policy_denied:
  <reason>`, turn continues; `ask` ⇒ approval path; bus error / malformed
  verdict ⇒ treated as deny. Without it, only `requires_approval` gates.
- **Approval.** On `ask` (or `requires_approval:true`): `needs_approval` →
  awaiting_approval; with `approval_function` the driver blocks on the real
  bus call. The request is `{"tool","input","reason"}` plus `"step_id"` when
  the turn has a non-empty one and `"trace_path"` when it has one. `reason`
  names the gate: `policy ask: <policy reason>` (the policy worker's reason is
  `rule: <pattern>`), `policy ask` when the verdict carried no reason, and
  `tool requires approval` for a route's `requires_approval` with no `ask`
  verdict. The tool dispatches only when the reply's `outcome` is
  `"allowed_once"` AND `approved` is `true` ⇒ `approved`; anything else
  (`rejected`, `cancelled`, `unavailable`, a missing / non-string / unknown
  `outcome`, a contradiction, an unparseable reply, a handler error, bus
  error: fail closed) ⇒ `denied` ⇒ is_error tool_result `approval_denied`
  (text unchanged). Without `approval_function`, M1 auto-approve is preserved
  (tested legacy). The audit pair is the approval worker's to emit
  (approval.md, "Audit trail"), not the turn's.
- **Routing.** With `router_function`, provisioning resolves
  `{step_id, attempt}` → `{provider_function, model}` (request-level
  `provider_function`/`model` become fallbacks). A provider bus error then
  fires `provider_retry` (→ provisioning) with `attempt+1` instead of
  `provider_error`; `route_exhausted` (or resolver error) at provisioning ⇒
  turn fails `route_exhausted`. Failed attempts do not count as steps.
- **Budget.** With `budget_function`+`budget_scope`: check at each
  provisioning — `ok:false` ⇒ `budget_exhausted` → stopped,
  `stop:"budget_exhausted"`; a bus error on check also stops (fail closed).
  After each provider result carrying `usage`, the driver records
  input/output tokens via `zygos::budget::record` — synchronously, so the
  next provisioning check observes this step's usage (fire-and-forget cast
  is for callers whose accounting is not also their control flow).
- **Abort/steer.** The orchestrator registers `zygos::turns::abort` and
  `zygos::turns::steer` (`{"turn_id":...}`, steer adds `"text"`). Turns with
  a `turn_id` are tracked; abort flips a flag the driver checks at
  provisioning and before each dispatch (→ `abort`, stop `"aborted"`).
  Steer text is drained after tool dispatch: `steer` → steering, the text
  joins the next user message, `steer_applied` → provisioning.

M2 test contract additions (RED first): 13 `policy deny yields is_error
tool_result and turn continues`, 14 `policy ask + approval worker approve
dispatches`, 15 `policy ask + approval deny yields approval_denied result`,
16 `policy function unreachable ⇒ deny (fail closed)`, 17 `malformed policy
verdict ⇒ deny`, 18 `router resolves provider per step`, 19 `provider failure
fails over to attempt 1 and succeeds`, 20 `routes exhausted ⇒ turn fails
route_exhausted`, 21 `budget exhausted stops the turn before the next step`,
22 `budget check unreachable ⇒ stops (fail closed)`, 23 `usage recorded to
the budget scope`, 24 `abort between steps stops with "aborted"`, 25 `steer
text lands in the next step's messages`.

Approval-request contract additions (RED first; the worker side is approval.md
12-27): 23 `approval request carries input, step_id, trace_path and the policy
reason`, 24 `requires_approval without an ask verdict asks with reason "tool
requires approval"`, 25 `only outcome allowed_once dispatches (approved:true
with outcome rejected does not)`, 26 `missing, unknown, non-string or
contradictory outcome denies`, 27 `unparseable approval reply denies`.

## Test contract (RED first)

FSM (pure, exhaustive):
1. `every legal transition maps to the spec table` — table-driven positive
2. `every (state,event) pair not in the table is IllegalTransition` — full cross product
3. `terminal states reject all events`
4. `step budget: provisioning + step_budget_exhausted stops with max_steps`

Driver (fake provider + fake tool, both inproc):
5. `text-only turn: one step, stops end_turn, transcript has assistant text`
6. `tool-use turn: tool dispatched over the bus, tool_result in next request, ends end_turn on step 2` — the T4 core
7. `unknown tool name yields is_error tool_result and the turn continues`
8. `tool marked requires_approval routes through awaiting_approval (auto-approved) and still dispatches`
9. `provider error fails the turn` (asserts `stop=="failed"` + error code in
   the ok payload — see step 4 note above)
10. `max_steps exhausts cleanly`
11. `deltas streamed over the kernel channel are captured in order`
12. `no leaks under a multi-step turn` (testing.allocator)

## Post-M2 additions (present in code, TUI-era)

- **Delta observer seam**: `DeltaObserver` + `setDeltaObserver` — an in-proc
  callback receiving live assistant deltas alongside the channel drain (the
  TUI's live token feed). Fail-open.
- **Per-step `usage` trace event**: emitted through `worker/trace.zig` even
  when no budget scope rides the request (the TUI token counter's source).
- Default `max_steps` is **8** when the request omits it.

## History compression and the too-long retry (5.10.0)

Owner: `src/worker/turn/compact.zig` (pure: previews, the size rule, the
rewrite), wired in `runTurn`; provider signal in `src/worker/context_limit.zig`.

**Why.** Each step sends the whole transcript. Failing benchmark trials re-sent
a median of 187k input tokens per run and the worst 1.2M; past the model's
window the provider refuses the request.

**What is compressed.** A step's tool results travel in one user message. The
turn records each block of it as a `Part`. When `size(transcript)` (message
bytes plus separators) is above `high_water` at the start of a step, the
oldest *eligible* results are replaced until it is at or under `low_water`
(or none are left). Defaults: `high_water` 400 KiB (about 100k tokens),
`low_water` 200 KiB, `keep_steps` 3. The request may carry `history_high_water`,
`history_low_water` (default half of the high mark, never above it) and
`history_keep_steps`; callers leave them out and tests set small ones.

Eligible: a non-error `tool_result` of 2 KiB or more, outside the results of
the last `keep_steps` steps, whose preview is shorter than the original by
more than a marker's worth. Everything else is not a part at all or is
skipped: the system prompt, the first user message and any seed message,
assistant messages and `tool_use` blocks, `is_error` results (denials,
approval denials, tool failures, "unknown tool"), steering text, a result
under 2 KiB, a result the output trim changed but could not give a recall id
(recall would not return what the tool printed), `output_recall` replies (the recalled text is what the model asked
for), and structured JSON results with no text field (`{"results":[...]}`),
which are left whole rather than cut by byte offset. Only a result's `content` is replaced; no message or block is
added, removed or reordered, so a call and its result stay together.

**Read results.** `read_file` and every other tool are treated alike: the full
text is in the recall store, so a shortened read is recoverable and the model
can page it back. (rtk never compresses its Read results; Zygos has no way to
say "this read is still needed", and a re-read costs the same as a recall.)

**The preview.** First 10 and last 10 lines (each line cut at 240 bytes) with
the marker between them; for text with 20 lines or fewer, the first and last
1 KiB, cut on codepoint boundaries. A tool envelope (`output` / `text` /
`content` field, as the trim seam recognises) keeps its siblings and its
shape: the preview is the new value of that field. The text stored and
recalled is that field's decoded text, so `output_recall` numbers real lines.

**One jump, stable bytes.** Between jumps the transcript is not touched. A
jump sets the size past which the next may happen: the high-water mark, or,
when the jump could not reach the low-water mark (bulk the rule never touches:
error results, the kept steps, a large resumed transcript), the size it
stopped at plus `high - low`. So a history that stays over the mark is
rewritten again only after it has grown by a jump's distance, not on every
step. A
compressed block is rebuilt once and its bytes never change again (its part
leaves the `whole` state), so the provider's cached prefix of earlier messages
stays byte-identical after the jump. A part that cannot be shortened (store
refused it, preview not smaller) is marked skipped and left whole for good.

**Where the full text goes (decision).** The turn is not the trim worker, so it
does not touch the store directly: it calls the bus function
`zygos::output::stash` (`{"content":<str>}`, reply `{"id":"r7"}` or
`{"error":...}`) on the trim worker, which puts the text in the same store
`output_recall` reads, under the same `r<n>` ids and the same limits (256
entries, 32 MiB, 8 MiB per entry, per-mission reset). If the result already
carries an id from the trim seam, that id is reused: recall then returns the
original raw output, and nothing is stored twice, and the marker's byte count
is that original's size. The id travels as data, not as text to be found: the
seam reply is `{"content":..., "recall_id":"rN","recall_bytes":N}`, and the
trim worker names an entry only when it holds exactly this call's input, so a
result that merely quotes `output_recall id=r12` (a file, a trace) is stored
under its own id. If the entry was evicted since, recall says so and the
answer is to re-run the command, as for any evicted id.

**Only where the model can recall.** Compression runs only when the request's
tool table routes a tool to `zygos::output::recall`, and a result is shortened
only if the stash succeeds (recall on in the worker, entry within the cap).
`zygos task run` offers no `output_recall` (ADR 001) and a mission whose policy
does not allow it has none, so their history is never shortened: a marker
pointing at a tool the model does not have would be worse than the bytes.

**Too long.** A provider that sees its endpoint refuse the request as too long
(HTTP 413; or 400 whose body says `prompt is too long`, `request_too_large`,
`context_length_exceeded`, `maximum context length`, `exceed context limit` or
`context window`,
case-insensitive; only the first 4 KiB of the decoded body are read; the clients decode gzip and
deflate error bodies) replies with an
ok message whose `stop_reason` is `context_too_long`
(`context_limit.reply`), because the inproc handler contract carries only
`Failed`. The turn, on that reply: does not count a step; shortens every
eligible result outside the last `min(keep_steps, 3)` steps (target 0, a harder
version of the normal jump); and, if that saved bytes, sends the same step
again with the same router attempt. If it saved nothing (nothing eligible,
recall not offered, or this was already the retry, whose request has nothing
left to shorten) the turn ends `{"stop":"failed","error":"context_too_long"}`.
So a request is retried at most once; a later, larger request gets its own
one retry. With a router, when shortening cannot help (nothing saved, which
also covers the second refusal of the retried request) the turn moves to the
next ladder rung instead of stopping, as for any provider failure: that rung
may have a larger window. Without a router it stops. The resent step's trace
`step` event carries `"retry":"context_too_long"` (docs/specs/trace.md).
`maximum context length` also appears in OpenAI's refusal for prompt plus
`max_tokens` over the window; shortening may not cure that, which the single
retry bounds.
`checkPolicy` and the budget gate are untouched; the budget gate runs again on
the retry like on any provisioning pass.

**Tests.** `compact.zig`: preview shape and UTF-8, recall-id reuse, envelope,
error results, last-N whole, byte stability, store refusal, small results.
`turn.zig`: a long fake-provider turn keeps every call with its result and the
task text, shortens in one jump at the mark, never changes a shortened block,
recall brings the text back, no `output_recall` / recall off / error results
leave the history whole; too long: exactly one smaller retry, a second refusal
stops, nothing to shorten stops without a retry. `context_limit.zig`: the
status and wording rules. The HTTP read of the error body is covered by the
manual provider smoke only.

## Provider retries

**Stream broken after output.** A provider whose stream had a broken reply
event (docs/specs/sse.md, "Broken events") after text, thinking or a tool call's
name or arguments had reached the live view replies with an ok message whose
`stop_reason` is `stream_broken` (`stream_broken.reply`), the same way as `too
long`. The turn, on that reply: does not count a step; keeps the partial reply
out of the transcript; and ends `{"stop":"failed","steps":N,"error":"stream_broken"}`,
with a router or without. It does not move to the next rung, because the live
view already holds the text and the next rung's text would follow it. A broken
event before any output is an ordinary provider failure: the router moves on.
A mission role that ends this way fails with `<role> turn stopped: failed
(stream_broken)`.

The provider clients ask the provider again on 429, 500, 502, 503, 529 and on a
connection that drops before any output (docs/specs/retry.md), so a provider
failure the turn sees is one that outlasted three retries or was never
retryable. The turn adds `"retry_budget_ms"` (the wall clock left) to the
provider request when it has `wall_clock_ms`, so a retry wait never runs past
the turn's deadline, and writes a `provider_retry` trace event for each retry the
reply reports in its `retries` array. It does not count them as steps or as
router attempts, and `context_too_long` replies are not retries.

## Cut-off replies and bad tool arguments

**Cut off.** A reply that ends `max_tokens` (Anthropic `stop_reason`, chat
`finish_reason: "length"`) is not the end of the turn. The assemblers have
already removed its tool calls (half a call is never run) and say how many in
the neutral message's `dropped_tool_calls`; the driver also drops any
`tool_use` block it still finds in such a reply. It then appends to the
transcript: an assistant message holding only the non-empty text blocks that
arrived (none at all when nothing did, because providers reject an empty
assistant message), and one user message:

```
Your last reply was cut off at the output limit, so the tool call in it was not run.
Continue from where you stopped. If you were writing a large file, write it in smaller pieces.
```

With no dropped call the first line is `Your last reply was cut off at the output
limit.`; with several, `... so the tool calls in it were not run.`. The
note joins the last user message instead of following it when the transcript
stands on one (a cut reply that kept no text): the task message becomes
`[{text: task},{text: note}]`, a tool-results message gets the note as a last
text block (and its compression parts, `History.appendText`), so roles always
alternate, which OpenAI-compatible servers need; the chat translator joins the
text blocks of one user message with a blank line. The step counts
(usage, budget, step cap) and the FSM goes `streaming -> provisioning` via
`provider_retry`, without touching the router attempt. The next `step` trace
event carries `"retry":"cut_off"`. The third cut-off in a row stops the turn as
`"max_tokens"` exactly as before, and so does a cut-off on the last step the cap allows: the
note would never be read, so it is not appended. Any reply that is not a cut-off resets
the count. A role turn in a mission therefore fails on `max_tokens` only after
three in a row; the role's output is then the last assistant message, the
continuation. (A role that must answer in one JSON document and was cut inside
it will fail its parse and be rejected, as before.)

**Bad tool arguments.** When the arguments of a call are not a JSON object
the assembler keeps the call with `input` `{}` and lists it in the neutral
message's `invalid_tool_calls`: `[{"id":..,"why":..}]`, `why` being `truncated`
(the text ended inside a string, object or array), `not_object` (valid JSON of
another shape, such as `[]`) or `not_json`. The driver never dispatches it: it
records an `is_error` tool result naming the tool, `invalid tool arguments: the
arguments for "<tool>" were not valid JSON, so the call was not run. Send the
call again with a JSON object as its arguments.` (`truncated` adds `(they ended
in the middle)` and the advice to write a large file in smaller pieces;
`not_object` says `valid JSON but not a JSON object`). The call is traced as a
`tool_call` event followed by its error `tool_result`. A call to an unknown tool
is reported as `unknown tool` whatever its arguments. The other calls of the
same reply run normally. The step counts against the step cap like any other.
The flag is matched by call id, so a provider that reuses an id within one
reply would get both calls refused. A cut-off reply never takes this path (its
calls are dropped, above).

**Tests.** `turn.zig`: cut once then `end_turn`; the note names a dropped call;
a `tool_use` block in a cut reply is dropped and not run; nothing kept sends no
assistant message (nor does whitespace-only text); three in a row stop as
`max_tokens`; a normal step in between resets the count; a cut on the last
allowed step stops as `max_tokens` with no note; the note merges into the last
user message and roles alternate; the trace marks the continued step; an
invalid call gets an error result, never runs, spares its sibling, counts
toward `max_steps`, is traced as a call plus an error result, and an unknown
tool reads as unknown. `anthropic.zig` / `openai.zig`
(assemblers): the flagged call and the dropped count for both dialects.
`mission.zig`: an executor turn cut once continues and the step passes; three
cuts in a row fail the step.

## Transcript

A request may carry `transcript_path`. The driver then writes the turn's full
transcript to it as the turn goes: one line per message as first sent (before
history compression rewrites it), the system prompt and tool list, the reply
of a cut-off step, the cut-off note, compression jumps, and a closing `end`
line. The format, redaction and size cap are in `trace.md`, "Transcripts".
Fail-open, and a request without the field writes nothing. The mission driver
sets it to `<planning>/transcripts/t<role_turn>-<step id>.jsonl` in the
planning root; `zygos task run` does not set it.

## Pacing (7.2.0)

Owner: `src/worker/turn/pace.zig` (pure bookkeeping), wired in `runTurn`.
The mission default is 60 steps per role turn (`ZYGOS_ROLE_MAX_STEPS`, was
24). The pacing rules live in the turn driver, which `zygos task run`
shares, so the steps-left note and the repeat stop apply there too; its step
cap stays as passed (`--step-cap N`, 1..32). The Harbor adapter still defaults
to 24 and caps at 32, so bench runs never see 60 (left as is: benchmarks are
parked). The turn's token budget gate is unchanged
and still runs before every step, so more steps never mean more than the
budget.

The notes below are a **trailing text block in the same user message**, after
every tool result (and after steering text), so roles alternate and no
result is touched. They are not `eligible` parts: history compression never
rewrites them, and it keeps counting only results for "the last steps stay
whole". Earlier messages stay byte-identical.

- **Steps left.** After the step that leaves 5 of `max_steps`, once per turn:
  `5 steps left. Finish and check your work.` A cap of 5 or less never gets
  it. If that step produced no tool results (a cut-off reply), the note comes
  with the next results, worded with the number left then (`4 steps left. ...`).
- **Repeats.** A step's identity is every call in it (tool name and input
  JSON, compared after re-serialization: whitespace is normalized, key order
  kept) plus every result's raw text, all compared by a 64-bit hash of their exact bytes (before the output seam, whose recall ids differ on every
  call), in order. A step identical to the step before it extends a run;
  anything else (a different call, a different result, a reply without calls,
  a step with a malformed call whose input is stored as `{}`, a step the
  operator steered) starts over. Output that carries timings (pytest "in
  0.53s", `go test` durations) differs on every run and is not caught:
  deliberate, the rule only fires on truly identical results. So `raw: true`, or `output_recall` with another offset, is a
  different call; the same call that returns different text is not a repeat;
  a reply with several calls repeated whole is one repeat. From the 3rd step
  of a run to the 5th the results carry
  `You have run this N times with the same result. Try something else.`
  At the 6th the call still runs, then the turn stops as `max_steps`, the
  same stop and FSM event as running out of steps. The turn reply gains
  `"cause":"repeat"` and so does the `turn_end` trace event (`err` is not
  used: a run error in the AG-UI projection); no new stop string, since a
  mission retries only `max_steps`. A mission executor retry then says "the
  previous attempt repeated the same tool call 6 times with the same result;
  try a different approach" instead of the out-of-steps text.
- A provider retry, a too-long resend and a cut-off continue are not tool
  calls: they neither extend nor break a run. (A cut-off still counts as a
  step toward `max_steps`, as before.)

**Tests.** `pace.zig`: the signature, the run count, the one-time note, the
nudge range. `turn.zig`: the note appears once, after step 7 of 12, in the
same user message, with earlier bytes unchanged; none for a cap of 5; three
equal steps nudge and the sixth stops with 6 tool runs; a different result,
a change in the middle, `raw:true` or another offset do not count; a doubled
reply counts as one repeat; a cut-off in between neither counts nor resets; a
malformed call or operator steering ends a run; a cut-off on the five-left
step moves the note to the next results (`4 steps left.`); the repeat stop
carries `cause` in the reply and the trace; `mission.zig` and `role_turn.zig`
retry with the repeat feedback.

## Out of scope

- Summarising compaction (a model rewriting history), session persistence — M5. The byte-level history compression above involves no model.

Unsupported provider stop reasons fail the turn after usage accounting and before any tool dispatch; only end_turn, max_tokens, and stop_sequence are normal terminal reasons. (`max_tokens` is terminal only as the third cut-off in a row, or as a cut-off on the last allowed step; see above.)
