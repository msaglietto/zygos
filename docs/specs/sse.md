# Spec: `src/worker/sse.zig` — SSE decoder

Incremental Server-Sent Events (`text/event-stream`) decoder. Pure std-only:
no sockets, no clocks. Bytes arrive in arbitrary chunks via `feed`; complete
events pop via `next`.

- An event is emitted only once its terminating blank line has arrived;
  incomplete lines buffer internally across feeds.
- Multi-`data:` lines join with `\n` per the SSE spec; `event:` names the
  event (anthropic dialect), nameless data lines are the chat dialect.
- Comment lines (`:`) and unknown fields are skipped.
- Input bytes never crash the decoder; garbage between events is discarded
  at line granularity.
- Decoder storage is capped at 4 MiB across raw input and the accumulated
  event fields, including complete data lines in an unterminated event.
  Exceeding the cap returns `TooLarge`; provider pumps map it to `BadStream`.
- Assemblers cap total payload input at 16 MiB per response. Oversized
  responses fail rather than returning a truncated terminal message.

Consumers: `net/anthropic.zig` and `net/openai.zig` feed decoded events to
the `worker/{anthropic,openai}.zig` assemblers (shared core:
`worker/assembler.zig`).

## Broken events

The decoder never fails on an event; the assemblers classify what it emits.
`MalformedEvent` means one thing: an event that belongs to the reply and cannot
be read. The pumps fail the call on it (`BrokenEvent`, docs/specs/retry.md);
everything else returns null and is ignored.

| Class | Meaning | Examples | Result |
|---|---|---|---|
| B | framing | `retry:`, `id:`, a data-less `event: ping`, an empty `data:` on an unnamed (chat) frame, comments, `[DONE]`; Anthropic frames with no `event:` name; `ping`. A named Anthropic reply event with an empty payload (`event: content_block_delta` and `data:`) is not framing: it is K | ignored |
| U | unknown but ignorable | unknown event names; Anthropic block kinds other than text and tool_use (`server_tool_use`, `web_search_tool_result`, `thinking`) and their `input_json_delta`; unknown delta kinds (`citations_delta`, `signature_delta`); an unreadable `content_block_stop`; a `message_start` without `id` or `model` (usage is still kept); chat choices that are missing, null or empty; chat payloads that are valid JSON but not an object | ignored |
| K | belongs to the reply, broken | unparseable JSON on `message_start`, `content_block_start`, `content_block_delta` or `message_delta`; a `message_start` whose `message` is not an object; a block start without `index`, with an index gap, with no `content_block` or no `content_block.type`, or a tool_use without `id` or `name`; a delta with no index, an index past the started blocks, no `delta` or no `delta.type`, a `text_delta` without `text` or on a tool_use block, an `input_json_delta` without `partial_json` or on a text block; a chat chunk that is not valid JSON, whose `choices[0]` is not an object, whose `choices` is present and not an array, whose `delta` is present and not an object, whose `tool_calls` is present and not an array, or whose `tool_calls` item is not an object, has no `index`, has `index` over 63, has an `id` that is present and not a string, has a `function` that is present and not an object, or has `function.name` or `function.arguments` that is present and not a string (skipping it would dispatch changed arguments) | the call fails |

An explicit JSON `null` for `choices`, `delta`, `tool_calls`, `id`, `function`, `name` or `arguments` counts as absent, and so does `"error": null` on a chat chunk. An `error` event is always `ApiError`, readable or not.

Skipping a K event would hand back a reply with a hole: lost text, or a tool
call whose remaining fragments still form valid JSON that says something else.
A call that fails before any output moves the router to the next rung; one that
fails after output ends the turn as `stream_broken` (docs/specs/retry.md).

Both assemblers validate terminal tool input before materialization, because
the net renderers embed it raw in the terminal payload. A `max_tokens` reply
omits its tool blocks, counts them in `dropped_tool_calls`, and keeps that
reason and its usage. Any other non-empty tool input that is not a JSON object
(truncated, whitespace-only, or a different JSON type) keeps its block with
`{}` as input and is listed in `invalid_tool_calls`; the turn driver answers
it with an error result and does not run it (docs/specs/turn.md). In the
anthropic dialect, a start-event input survives empty deltas, and a non-empty
delta sequence replaces it as a whole.
