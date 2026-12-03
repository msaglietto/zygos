# Spec: `src/worker/policy.zig` — fail-closed policy gate (U1)

An inproc worker registering `zygos::policy::check`. The turn driver consults
it before **every** tool dispatch when the turn request names a
`policy_function`. The gate itself is a rule table; the fail-closed property
lives in *both* halves: the worker's default verdict is `deny`, and the driver
treats every failure mode (missing function, bus error, malformed reply) as
`deny`.

> **Status: implemented and ratified (`risk`: GOAL.md Amendments, 2026-11-30).**

## Request / reply

```jsonc
// request
{"tool":"bash", "function_id":"zygos::tools::bash", "step_id":"architect", "input":{...}}
// reply
{"verdict":"allow"|"deny"|"ask", "reason":"matched rule 2"}
```

`step_id` is the calling turn's step id; the driver always sends it (empty
string when the turn request has none).

## Rules

`PolicyWorker.start(gpa, actor, registry, rules)` takes an ordered slice of

```zig
pub const Verdict = enum { allow, deny, ask };
pub const Rule = struct {
    /// Matched against the request's `tool` name; supports a trailing '*'
    /// glob ("zygos::tools::*" matches by function_id prefix too).
    tool: []const u8,
    verdict: Verdict,
    /// Matched against the request's `step_id` with the same matcher as
    /// `tool` (exact, or trailing '*' prefix). Null matches every step.
    step: ?[]const u8 = null,
    /// Null matches every call. `.destructive` matches only a bash call
    /// whose command `command_risk.classify` calls destructive.
    risk: ?Risk = null,
};
```

First matching rule wins. As built, each pattern is tried against **both**
the `tool` name and the `function_id` unconditionally (exact match, or
trailing-`*` prefix match) — the worker never inspects the pattern for `::`.
A rule without `step` matches every step. A rule with `step` matches only
when the request's `step_id` matches it; a request lacking `step_id` (absent
or empty) never matches a step-scoped rule, so it falls through to later
rules and finally to the default deny.
**No rule matches ⇒ `deny`** (the fail-closed default), reason "no rule
matched".

### `risk`

A rule with `risk` matches only a bash call (`tool` `bash`, or `function_id`
`zygos::tools::bash`) whose `input.command` classifies as that risk
(`docs/specs/command-risk.md`). Any other tool never matches it; it falls
through to later rules. Rules without `risk` match as before. Fail closed: a
bash request whose `input` is missing, not an object, or has no string
`command` classifies as destructive, so a `risk = .destructive` rule matches
it (it does not skip the rule). The
`reason` of such a verdict reads `rule: bash (destructive)`. The classifier
runs only when the list holds a rule with `risk`. `firstMatch` (used by
`recallAllowed`) never matches a rule with `risk`; `firstMatchRisk` takes the
call's classified risk.

## Test contract (RED first)

1. `allow rule matches by tool name` → verdict allow
2. `first matching rule wins` (allow before deny for same tool)
3. `trailing-star glob matches function_id prefix`
4. `no rule matched ⇒ deny` — the fail-closed default
5. `ask verdict round-trips`
6. `malformed request (no tool) ⇒ deny reply, handler does not fail`
7. `no leaks under repeated checks`
8. `rule with step matches only that step`
9. `rule without step matches every step`
10. `step-scoped rule does not match a request without step_id`
11. `a risk rule matches only a bash call whose command classifies destructive`
12. `a bash call without a readable command is destructive for a risk rule`
13. `a risk rule keeps its step scope and a plain rule still matches every command`
14. `firstMatch never matches a rule that has a risk`
15. `a risk rule on every tool still never matches a call that is not bash`

Driver-side fail-closed tests live in `turn.zig` (see turn spec § policy),
including `the policy request carries step_id`.

The mission CLI builds the rule list from the operator's `zygos.zon`
`.policy` when present, else from its hard-coded seed, which asks on
destructive bash before its allow rules (`mission_boot.policySeed`); see `docs/specs/policy-config.md`. The worker is
the same either way.
