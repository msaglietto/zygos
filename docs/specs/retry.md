# Spec: `src/net/retry.zig` — ask the provider again (Build Plan step 2)

One 429 used to end a run. A provider that says "try again" is now asked again,
same model, before the router moves to the next one. The loop lives in the net
layer because only it knows whether output has started streaming.

## Policy

- **Retried:** HTTP 429, 500, 502, 503, 529, and a connection that drops
  before any output (the request could not be sent, the response head never
  came, or the stream ended or failed before the first text delta).
- **Never retried:** 400, 401, 403, 404, 413 and every other status. The
  `context_too_long` signal (413, or 400 with the provider's wording) is the
  turn's own one-shot shrink-and-resend and is classified before anything
  else; it is not a retry here. A failure the idle watchdog caused
  (docs/specs/stream-guard.md: the provider went silent, the guard cut the
  socket) is not a drop and is not retried: a silent provider would cost the
  idle timeout four times over. A stream that failed after a text delta was
  pushed is never retried; the replay would show the same words twice.
  An `error` event inside a stream (`ApiError` from the assembler) is final.
  A connect failure (`HttpRequestFailed`: DNS, refused, bad scheme) is final
  here; DNS keeps its own two retries in `openai.zig`.
- **At most 3 retries** (4 tries in all). Waits: 2 s, 8 s, 30 s.
- **`Retry-After`**, seconds or an HTTP-date (IMF-fixdate, `GMT` only), replaces
  the wait and is capped at 60 s. A date already past is a 0 ms wait. An
  unreadable value is ignored and the fixed wait applies. It is read from the
  429/5xx response only.
- **Wall clock.** The turn tells the provider call how much of its wall clock
  is left (`retry_budget_ms` in the provider request, present only when the
  turn has `wall_clock_ms`). Time already spent in this call counts. A wait
  that would run past the budget is not slept: the call fails now. A turn with
  no wall clock has no limit.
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
`Retry-After` seconds, date, past date, garbage; reply trail splice; `Progress`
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
a wait past the wall clock fails with no sleep; a connection that closes before
any reply is retried (`status` 0); a stream cut after output is not.

**Not covered by `zig build test`:** TLS and a real socket. The env-gated
provider smoke (test/e2e/) is the only run against a live endpoint.
