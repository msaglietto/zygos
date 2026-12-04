# Spec: `src/worker/openai.zig` — openai-compat stream assembler (U4)

Mirror of `worker/anthropic.zig` for the chat-completions SSE dialect.
Consumes decoded SSE events (sse.zig's job), produces text deltas + a
terminal message **in the provider-neutral shape the turn driver consumes**
— the same JSON the anthropic path and the fakes emit:

```jsonc
{"stop_reason":"end_turn"|"tool_use"|"max_tokens",
 "content":[{"type":"text","text":"..."},
            {"type":"tool_use","id":"call_1","name":"bash","input":{...}}],
 "usage":{"input_tokens":N,"output_tokens":N}}
```

## Dialect facts the assembler must honor

- Chunks arrive as `data: {json}` SSE events with **no event name**; the
  stream ends with `data: [DONE]`.
- Text rides `choices[0].delta.content` (string fragments).
- Tool calls ride `choices[0].delta.tool_calls[]`, each with an `index`;
  the first fragment for an index carries `id` and `function.name`, later
  fragments append `function.arguments` string fragments (JSON text built
  incrementally — same accumulate-don't-parse rule as anthropic's
  `partial_json`).
- `choices[0].finish_reason`: `"stop"→end_turn`, `"tool_calls"→tool_use`,
  `"length"→max_tokens`, anything else → `unknown`.
- `usage` rides a final chunk (when `stream_options.include_usage`):
  `prompt_tokens`→input, `completion_tokens`→output — **with an
  anthropic-spelling fallback** (`input_tokens`/`output_tokens`), because
  some openai-compatible endpoints (observed: GLM) drift; the mirror
  fallback lives in anthropic.zig's `captureUsage`.
- Robustness contract identical to anthropic.zig: unknown fields ignored;
  empty or whitespace payloads (`retry:`, `id:`, a data-less `event:`, an empty
  `data:` frame) and JSON that is not an object are ignored; unparseable JSON,
  a `choices[0]` that is not an object, or a `tool_calls` item that is not an
  object, has no `index`, or has `index` over 63 ⇒ `MalformedEvent`, assembler
  stays usable and the pump fails the call (docs/specs/sse.md, "Broken
  events"); a `choices`, `delta`, `tool_calls`, `id`, `function`, `function.name`
  or `function.arguments` that is present and of the wrong type is
  `MalformedEvent` too (explicit `null` is absent);
  an `{"error":{...}}` body ⇒ `ApiError`, but `"error": null` (sent on normal
  chunks by some routers) is not an error; never crash on input bytes.
- **Duplicate keys in accumulated tool arguments are canonicalized
  last-wins** (`canonicalizeDuplicateKeys`, mirrored in anthropic.zig) —
  models occasionally emit the same key twice in streamed JSON.
- **Stream tap**: tool_name / tool_args / `reasoning_content` fragments are
  mirrored to `worker/stream_tap.zig` (fail-open, TUI live view); thinking
  rides `reasoning_content` on this dialect.

## Retries

`streamChat` (and `anthropic.streamMessages`) wrap one request/response cycle in
`retry.run`: 429, 500, 502, 503, 529 and a connection that drops before any
output are asked again, up to three times, never after output streamed
(docs/specs/retry.md). Errors: `RetriesExhausted` once the retries are used up
(the provider worker maps every client error to `Failed`, except `ContextTooLong`
and `StreamBroken`, which ride ok replies). A broken chunk is not a retry: before
output it is `BadStream`, final; after output it is `StreamBroken`.

## API (mirrors anthropic.Assembler)

`Assembler.init/deinit`, `onEvent(data_json) !?[]const u8` (no event name —
the dialect has none; `[DONE]` marks done), `isDone()`, `message()` →
`error.Incomplete` before `[DONE]`.

The module also owns the pure **neutral→chat translation** used by the net
glue: `translateMessages` / `translateTools` map the provider-neutral
request shape onto chat-completions messages/functions (tested here, not in
`net/`).

## Test contract (RED first)

1. `text-only stream: ordered deltas, joined final text, stop end_turn`
2. `tool_calls stream: arguments fragments accumulate into input JSON`
3. `two parallel tool_calls by index stay separate and ordered`
4. `finish_reason mapping incl. length→max_tokens and unknown`
5. `usage captured from the final chunk`
6. `[DONE] flips isDone; message() before it is Incomplete`
7. `error body ⇒ ApiError; malformed chunk ⇒ MalformedEvent, still usable`;
   `empty and whitespace payloads are framing`; `JSON that is not an object
   is ignored`
8. `no leaks assembling 100 streams`

## Net glue (env-gated, never in `zig build test`)

`src/net/openai.zig` + `src/net/provider_openai.zig` mirror the anthropic
pair: HTTP/SSE client with a network-free pump, bus function
`zygos::provider::openai::messages`, base_url + `OPENAI_API_KEY` bearer auth,
smoke at `test/e2e/openai/` (exit 2 when the key is absent).

Terminal tool arguments must form JSON objects before materialization. A length-limited completion omits partial tool blocks and preserves its max_tokens reason and usage. Its dropped calls are counted in `dropped_tool_calls`. Any other tool call whose non-empty arguments are not a JSON object keeps its block with `{}` as input and is listed in `invalid_tool_calls`; the turn driver answers it with an error result instead of running it (docs/specs/turn.md).
