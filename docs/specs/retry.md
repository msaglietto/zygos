# Spec: `src/net/retry.zig` — ask the provider again (Build Plan step 2)

One 429 used to end a run. A provider that says "try again" is now asked again,
same model, before the router moves to the next one. The loop lives in the net
layer because only it knows whether output has started streaming.

## Policy

- **Retried:** HTTP 429, 500, 502, 503, 529, and a connection that drops
  before any output. A drop is a write failure, a read failure, or a close
  before or in the middle of the response head (`ReadFailed`, `WriteFailed`,
  `HttpConnectionClosing`, `HttpRequestTruncated`), or a stream that ended or
  failed before anything was shown live. Any other head failure (a redirect
  the client cannot follow, an invalid head, an unsupported encoding) is
  deterministic and fails at once. A 200 whose content type is not
  `text/event-stream` is the provider's answer, not a drop: it fails at once.
- **Never retried:** 400, 401, 403, 404, 413 and every other status. The
  `context_too_long` signal (413, or 400 with the provider's wording) is the
  turn's own one-shot shrink-and-resend and is classified before anything
  else; it is not a retry here. A failure the idle watchdog caused
  (docs/specs/stream-guard.md: the provider went silent, the guard cut the
  socket) is not a drop and is not retried: a silent provider would cost the
  idle timeout four times over. A stream that failed after anything
  reached the live view (text, thinking, a tool call's name or arguments) is
  never retried; the replay would show it twice and bill it twice.
  A broken reply event (`MalformedEvent` from the assembler: an event that
  belongs to the reply and cannot be read, docs/specs/sse.md) is final and is
  never a drop: the pump returns `BrokenEvent`, `progress.dropped` stays false,
  and `Attempt.once` maps it to `BadStream` before any output or `StreamBroken`
  after output. Neither is asked again on the same model. The check for a drop
  comes first, so a drop after output is still never retried.
  An `error` event inside a stream (`ApiError` from the assembler), including
  Anthropic's mid-stream `overloaded_error`, is final on purpose: it cannot be
  told from a failure after output.
  A connect failure (`HttpRequestFailed`: DNS, refused, bad scheme) is final
  here; DNS keeps its own two retries in `openai.zig`.
- **At most 3 retries** (4 tries in all). Waits: 2 s, 8 s, 30 s.
- **`Retry-After`**, seconds or an HTTP-date (IMF-fixdate, `GMT` only), replaces
  the wait and is capped at 60 s. A date already past is a 0 ms wait. An
  unreadable value is ignored and the fixed wait applies. It is read from the
  429/5xx response only.
- **Wall clock.** The turn tells the provider call how much of its wall clock
  is left (`retry_budget_ms` in the provider request, present only when the
  turn has `wall_clock_ms`). Time already spent in this call counts. A retry
  is made only when its wait plus 5 s (`min_attempt_ms`, room for the attempt
  itself) still fits in the budget; otherwise the call fails now, without
  sleeping. A turn with
  no wall clock has no limit.
- **Abort is not observed during the retries.** `pollAborted` runs between
  steps, so an abort waits out the whole retry sequence: up to three waits of
  at most 60 s each (the `Retry-After` cap), plus the attempts.
- After the last retry, or when a wait is refused or cancelled, the call fails
  as before (`error.Failed` from the provider worker) and the router moves to
  the next rung (`docs/specs/router.md`); without a router the turn fails.
  Three 503s and a fourth: ladder.
- Each try is a fresh client and connection. The stream's sender is closed once,
  after the last try.

## Seams

`retry.run(T, E, env, budget_ms, trail, ctx, attemptFn)` is generic over the
attempt, which returns `error.Retryable` and fills a `Hint{status, retry_after_ms}`.
`Env` carries `sleepFn`, a monotonic clock and a realtime clock; production is
`IoEnv` (`io.sleep`, `clock.monotonicMs`, `ticker.nowMs`), tests pass a virtual
clock whose sleep records the wait and advances time. `StreamOptions` of both
clients gains `retry_budget_ms` and `retry_env` (null = the real ones).

## What the turn sees

A `StreamBroken` call (a broken reply event after output reached the live
view) is answered by the provider worker with an ok reply
`{"stop_reason":"stream_broken","content":[]}` (`worker/stream_broken.zig`,
the `context_too_long` precedent: the handler contract carries only `Failed`).
The turn fails with `{"stop":"failed","steps":N,"error":"stream_broken"}`,
router or not: another rung would show the text again. The step is not counted
and the partial text never joins the transcript. A broken event before output
is an ordinary `Failed`: the router moves on, nothing was shown. Cut streams,
idle cuts, mid-stream `error` events and oversized streams are unchanged.

The successful reply gains `"retries":[{"status":429,"wait_ms":2000},...]`, one
entry per retry in order (`status` 0 = a dropped connection). The turn writes
one `provider_retry` trace event per entry after the call returns
(docs/specs/trace.md); the `step` event's `attempt` stays the router rung. A
call that ran out of retries has no reply to carry them: it is visible in the
log (`[retry] (warn): provider answered 503: retry 2/3 in 8000 ms`) and as the
next rung's `step` event with a higher `attempt`.

## Tests (`zig build test`, no sockets, no sleeping)

`retry.zig`: 429, 429, 200 is one success with waits 2 s and 8 s; 400, 401, 403,
404, 413 fail at once; three 503s and a fourth return `Retryable` after 2, 8 and
30 s; `Retry-After: 5` is slept as 5000 ms and 600 as 60000 ms; a wait past the
budget is refused without sleeping; a cancelled wait gives up; status set;
`Retry-After` seconds, date, past date, garbage, and hostile values (a year of
300000000, years outside 1970 to 9999, negative fields, a clock at either end of
`i64`, `u64` seconds) that must return null or saturate, never panic; `isEventStream`; reply trail splice; `Progress`
(drop before output retryable, after output not). `openai.zig`/`anthropic.zig`:
the pump reports a stream that ended before any text as retryable and one that
ended after text as not. `trace_event.zig`: the `provider_retry` round trip.
`turn.zig`: a reply that carries two retries writes two `provider_retry` events
(`try` 2 and 3) and leaves `attempt` alone; the request carries
`retry_budget_ms` only under a wall clock.

`openai.zig` and `anthropic.zig` run the real client over `net/fake_net_io.zig`,
a test-only `std.Io` whose network is a script (no socket): 429, 429, 200 is one
reply carrying both retries and slept 2 s and 8 s; 400, 401, 403 and 413 are not
retried; `Retry-After: 5` and `600` sleep 5000 ms and 60000 ms; 500, 502 and 529
are retried; three 503s and a fourth give `RetriesExhausted` after 2, 8 and 30 s;
a retry that would leave under 5 s fails with no sleep; a connection that closes before
any reply is retried (`status` 0); a stream cut after output, after a thinking
delta, or after a tool call start is not; a redirect and a 200 that is not an
event stream fail at once; an HTTP-date `Retry-After` is measured on the
injected wall clock; a hostile date falls back to the 2 s backoff; a broken
event (a `text_delta` without text, a dropped tool-input or tool-args chunk, an
unreadable chat chunk) after output is `StreamBroken`, before output
`BadStream`, one connection and no sleep either way. `turn.zig`: a
`stream_broken` reply fails the turn with a router (one provider call, no next
rung) and without; `provider_anthropic.zig` runs a two-rung ladder over the
scripted network and sees the second rung called 0 times and the text once.

**Not covered by `zig build test`:** TLS and a real socket. The env-gated
provider smoke (test/e2e/) is the only run against a live endpoint.
