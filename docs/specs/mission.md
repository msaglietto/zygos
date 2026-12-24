# Spec: `src/worker/mission.zig` + `src/worker/mission/pipeline.zig` + `src/worker/mission_store.zig` — mission loop (M3, V1–V5; issue #7)

> **Status: target contract for issue #7; the 2026-10-11 GOAL.md amendment
> was ratified by Mauricio on 2026-10-11.** The code on `master` still implements the
> fixed M3 chain (`defining → planning → executing → verifying → gating`).
> The implementation PR follows this spec test-first. Everything below
> describes the configurable pipeline.

One **mission** = one objective driven to completion by an ordered
**pipeline of steps** over a durable artifact substrate. Each step is an
agent with its own prompt, routed to its own model, and it reads what the
earlier steps wrote. The work splits hard, like the turn worker:

- a **pure FSM** (table-driven, std-only, exhaustively testable);
- a **pure pipeline module** (config validation, cursor movement,
  missing-phase fill, rework targets, artifact naming);
- a **store** (durable `.planning/` persistence, libc-backed);
- a **driver** (bus glue over an inproc worker that runs each step as a
  `zygos::turns::run` turn).

The GSD substrate is the context: step prompts are assembled from the
persisted artifacts, never from conversation memory. Every FSM transition is
persisted before the loop proceeds, so a killed orchestrator resumes from
disk.

## Pipeline config (`zygos.zon` `.steps`)

```zig
.steps = .{
    .{ .id = "architect", .definition = "agents/architect.md", .tools = true },
    .{ .id = "executor" },
    .{ .id = "verifier" },
},
```

- **Absent `.steps`** ⇒ the default pipeline: `product-owner`, `planner`,
  `executor`, `verifier`, with built-in definitions and tools on the
  executor only. A file with no `.steps` behaves exactly as today.
- **Entry keys:** `.id` (required), `.definition` (optional path), `.tools`
  (optional bool), and, for a command step, `.command` and `.timeout_ms`
  (see "Command steps"). `.steps` has its own strict parser, so an unknown
  key refuses boot, a misspelled `.comand` included. The router's lenient parse of the same file keeps ignoring
  `.steps`.
- **`.routes` stays model ladders only.** A step routes by its id
  (`zygos::models::resolve(id, attempt)`), falling back to `.default`. Every
  occurrence of an id shares that id's ladder; to give a repeat a different
  model, use a different id.
- **Order is free and ids may repeat.** Each entry is its own occurrence,
  with its own `.definition` and `.tools`.
- **Loops.** An entry may be a loop over a body of entries; see "Loop steps".
- **Kinds.** The id decides the step kind: `product-owner`, `planner`,
  `executor` and `verifier` are the known kinds; any other id is `custom`.
  An entry with `.command` is the `check` kind whatever its id (the id must
  not be a known kind).
- **`zygos task --config`** refuses a file carrying `.steps`
  (`UnsupportedSetting`, as for every non-routing setting).

### Boot refusals (fail closed, before any turn runs)

The mission CLI validates the list and refuses to start, with a reason
naming the entry, when:

| Condition | Reason |
|---|---|
| `.steps` present but empty | `steps: empty` |
| entry without `.id`, or with an unknown key | `steps[i]: unknown key "<k>"` / `missing id` |
| id not matching `[a-z0-9-]{1,32}` | `steps[i]: bad id` |
| id is reserved (`task`, `tessera-capture`) | `steps[i]: reserved id` |
| no `executor` occurrence | `steps: no executor` |
| `.tools = true` on a `verifier` | `steps[i]: verifier cannot have tools` |
| custom id without `.definition` | `steps[i]: no definition` |
| `.definition` absolute, containing a `..` component, or resolving (after `realpath`) outside the `.zon` file's directory | `steps[i]: definition path` |
| `.definition` file missing, empty after trim, or over 64 KiB | `steps[i]: definition unreadable` |
| `.command` next to `.definition` | `steps[i]: command with definition` |
| `.command` next to `.tools` (either value) | `steps[i]: command with tools` |
| `.command` on a known role id (`executor`, `verifier`, ...) | `steps[i]: command on a role id` |
| `.command` not a string, or blank | `steps[i]: bad command` |
| `.timeout_ms` not an integer in 1..3600000 | `steps[i]: bad timeout` |
| `.timeout_ms` without `.command` | `steps[i]: timeout without command` |
| `.command` with no `executor` before it in the list | `steps[i]: command before any executor` |
| `.command` after a `verifier` with no `executor` between them | `steps[i]: command after a verifier with no executor between` |

### Definitions (agent prompts)

- **Built-ins** live as `src/worker/mission/agents/<id>.md` for the four
  known ids, embedded with `@embedFile` (which cannot reach outside the
  module root). An arm that wants to rewrite a built-in copies the file
  next to its `zygos.zon` and names it in `.definition`.
- **A `.definition` path** resolves relative to the `.zon` file's directory.
  The CLI reads it **once at boot** and pins its bytes and sha256. The
  worker never reads definition files; the resolved text rides the start
  request.
- **Precedence** for a step's system prompt:
  1. the pinned `.definition`;
  2. else a non-empty `role-<id>.md` artifact in the planning root (the M7
     playbook override);
  3. else the built-in.
- **Reply contract.** For `product-owner`, `planner` and `verifier`, the
  driver appends that kind's reply format (for example the
  `{"tasks":[...]}` instruction) after whichever prompt won. A definition
  holds behaviour only. The built-in file plus the appended contract
  reproduces today's `playbook.defaultSystem` text byte-for-byte, so the
  default pipeline's prompts do not change, except the executor's (see
  below). `executor` and custom kinds get no appended contract.
- **Executor prompt.** `agents/executor.md` is a working prompt (about 20
  lines): look before changing (`read_file`; `grep` for file contents and `glob` for
  file names, `rg`/`find` in `bash` for what they cannot do), change
  with `edit_file`, create with `write_file`, run the tests or build after a
  change, read an error and change something before retrying a failed
  command, never sleep or wait, use `output_recall` (when the marker names
  an id) instead of re-running a shortened command, use
  `web_search`/`web_fetch` only for outside information, and stop with a
  summary. A test fails when it does not name (in backticks) every tool in
  `policy_config.base_offered`, so a built-in tool cannot ship without
  instructions. MCP tools are dynamic and not covered. An executor step with
  its own `.definition` (or a `role-executor.md` override) replaces this
  prompt entirely, so that text must carry its own tool instructions.

## States & events (V1)

```
running → gating → done|failed
```

`running` carries a cursor: `step_index` into the pinned pipeline, and
`step`, that entry's id.

```zig
pub const State = enum { running, gating, done, failed };
pub const Event = enum {
    task_done,            // an executor task finished; more remain on this step
    step_done,            // the step at the cursor finished; cursor advances, steps remain
    steps_done,           // the cursor passed the last step
    verify_failed,        // a verifier said passed:false, threshold not reached → rework
    escalate,             // verify failures or executor exhaustions hit the threshold
    gate_approved,        // hard gate: human approval granted
    gate_denied,          // gate denied with feedback, threshold not reached → rework
    gate_failed,          // gate missing/unreachable/malformed, or denials exhausted
    role_failed,          // a step turn failed (turn error, bad stop, malformed or empty output)
    role_turns_exhausted, // max_role_turns reached at a step boundary
    abort,                // zygos::missions::abort
};
```

### Transition table (everything not listed = `error.IllegalTransition`)

| From | Event | To |
|---|---|---|
| running | task_done | running |
| running | step_done | running |
| running | steps_done | gating |
| running | verify_failed | running |
| running | escalate | failed |
| running | role_failed | failed |
| running | role_turns_exhausted | failed |
| running | abort | failed |
| gating | gate_approved | done |
| gating | gate_denied | running |
| gating | gate_failed | failed |
| gating | abort | failed |
| done / failed | *anything* | IllegalTransition (terminal) |

`Fsm.apply(state, event) error{IllegalTransition}!State` stays a pure
function over the table. Where the cursor moves is not the FSM's job: the
pipeline module computes the new cursor for `step_done`, `verify_failed`
and `gate_denied`, and the driver persists both together.

A pause (M6) or an unanswered gate still parks the mission with no
transition, as today.

## Pipeline module (`src/worker/mission/pipeline.zig`)

Pure, std-only, no bus and no I/O. It owns every rule that depends on the
step list, so `mission.zig` does not grow `if step == ...` branches.

- **`Pipeline`**: `[]Step`, where `Step` is `{ id, kind, system, definition_sha256: ?[]const u8, tools: bool, command, command_sha256, timeout_ms }` (the last three are null except on a command step).
  `tools` defaults to `true` for `executor` and `false` for every other kind.
  `definition_sha256` is null for a built-in.
- **`validate(entries) → Pipeline | Refusal`**: the boot-refusal table above,
  except the file checks, which the CLI performs before calling it.
- **MISSION seed.** At mission start, if `steps[0]` is not `product-owner`,
  the driver writes `MISSION.md` with the request's objective and the
  acceptance line "per the operator brief". This costs no turn. A later
  `product-owner` occurrence rewrites it.
- **Executor rule.** When the cursor reaches an `executor` occurrence:
  1. **No tasks yet**: seed `PLAN.md` with one task equal to the objective
     (no turn), then go on to step 2. This covers both a pipeline with no
     planner and a planner placed after the first executor.
  2. **Unfinished tasks**: run them in order, one turn each (`task_done`),
     then `step_done`.
  3. **All tasks done**: append one **fix task** and run it. Its input is
     every artifact written since the previous executor run; if nothing
     was written since, its input is every artifact written so far. So
     `executor → reviewer → executor` is a review-and-fix loop.
- **Planner repeat.** A `planner` occurrence's tasks replace the unfinished
  tasks. Done tasks stay done, and `task_index` moves to the first new task.
- **Rework target.**
  - **`verify_failed`**: the cursor returns to the last `executor`
    occurrence before the failing verifier. If there is none, it returns to
    the first `executor` in the list.
  - **`gate_denied`**: the cursor returns to the last `executor` in the
    list.

  In both cases a fix task whose description carries the feedback is
  appended. Earlier tasks stay done, and every step after the target runs
  again.
- **Advance.** After `step_done` the cursor moves to `step_index + 1`; past
  the end, the driver fires `steps_done`. Steps after a verifier run on a
  pass, before the gate.
- **Run counters.** `step_runs[id]` counts the runs of each id (rework
  re-runs included) and names the artifacts below.

## Steps (V3)

Each step run is **one** `zygos::turns::run` invocation with
`step_id = <id>`. The executor is the exception: one turn per task. The turn
request passes through the mission request's `provider_function`,
`router_function`, `policy_function`, `approval_function` and
`budget_scope` untouched; `max_steps` = `role_max_steps` (default 8). A step
gets the mission's `tools` only when its pinned `tools` is true.

| Kind | Input (user message, assembled from the substrate) | Output contract | Artifact |
|---|---|---|---|
| product-owner | the seed `objective` | JSON `{"objective":"...","acceptance":"..."}` | `MISSION.md` (the previous version is kept as `MISSION-<n>.md`) |
| planner | `MISSION.md` | `{"tasks":["...", ...]}`, 1–32 non-empty strings | `PLAN.md` (the previous version is kept as `PLAN-<n>.md`) |
| executor | objective + current task + a progress block of completed-task outcomes; a fix task also carries its feedback or source artifacts | free text ending `end_turn`; a `max_steps` stop is **retried** with feedback | one section appended to `EXEC.md` per completed task |
| verifier | `MISSION.md` + `PLAN.md` + `EXEC.md` | `{"passed":true|false,"reason":"..."}` | `VERIFY.md` |
| custom | the brief, then every artifact written so far in step order | non-empty free text ending `end_turn` | `step-<id>-<n>.md`, where `n` = `step_runs[id]` |

**Every known kind also receives each `step-*.md` written so far**,
appended after its listed input, so a custom step's output reaches every
later step. Inputs are clipped to the context strategy's `max_tokens`
budget: older artifacts are clipped first, while `MISSION.md` and the
current task are never dropped. This one assembly rule is shared by the
`substrate`, `recall` and `thread` strategies; it is not re-implemented per
strategy.

Output parsing is **fail-closed**:

- **Structured kinds** (product-owner, planner, verifier): the final
  assistant text must parse to the exact shape above. Anything else fires
  `role_failed` and saves the raw output to `REJECTED-<id>.md`. A fence
  wrapping the whole output (```json … ```) is unwrapped first.
- **Custom kinds:** an empty reply fires `role_failed`.
- **Every kind:** a stop other than `end_turn`, or a bus error, fires
  `role_failed`. The one exception is the executor's `max_steps` stop.

**Executor retry (post-M3):** an executor turn that stops at `max_steps`
increments `exec_fail_count` and is retried with feedback. It escalates
(`escalate`) only when `exec_fail_count` reaches `fail_threshold`. The
driver never retries the other kinds; provider failover is the router's job
(U3).

Each step turn increments `role_turns_used`, a single total per mission. At
every step boundary the driver checks the abort flag first (→ `abort`), then
`role_turns_used >= max_role_turns` (→ `role_turns_exhausted`). A longer
pipeline reaches the cap sooner, and the campaign spec records that as a
caveat.

### Tools and policy

- A step receives tools only when its pinned `tools` is true. The
  defaults are executor-only. `.tools = true` is allowed on
  `product-owner`, `planner` and custom steps, and refused on `verifier`.
- Every policy request carries the calling turn's `step_id`:
  `{"tool":"bash","function_id":"zygos::tools::bash","step_id":"architect","input":{...}}`.
  `policy.Rule` gains an optional `step` pattern; a rule without one
  matches every step.
- **Operator config.** The mission CLI reads the rule list from
  `zygos.zon` `.policy` and hands it to the policy worker; a present, valid
  list replaces the hard-coded allow seed (`mission_boot.policySeed`),
  which governs only when `.policy` is absent. The start request carries
  the effective list as `policy`, so the trace records it. See
  `docs/specs/policy-config.md`.

## Command steps

Status: ratified by Mauricio 2026-11-30 (GOAL.md Amendments, 2026-11-30). Amends
V3, V4 and V5 and the M3 tools note.

```zig
.steps = .{
    .{ .id = "executor" },
    .{ .id = "check", .command = "zig build test" },
    .{ .id = "verifier" },
},
```

A verifier is a model reading summaries, so no test run and no build can
make it say "this is broken". A command step runs the operator's command and
lets its exit code decide.

- **Shape.** An entry with `.command` (a non-blank string) is a command step
  (kind `check`). It runs that command once per pass, in the workspace, and
  calls no model. It has no `.definition` and no `.tools`; its id must not be
  a known role id. `.timeout_ms` (optional, 1 to 3 600 000, default 600 000
  = 10 minutes) is its time limit. `zygos::checks::*` has its own bus invoke timeout of
  the longest limit plus 60 s (`mission_boot.check_invoke_timeout_ms`), so
  `ZYGOS_INVOKE_TIMEOUT_MS` never answers while the command is still running.
  A check is not interruptible: abort and Ctrl-C take effect when it ends,
  at the latest at its limit.
- **Run.** The driver calls the bus function `zygos::checks::run`
  (`{"command","timeout_ms"}`), registered by the tools worker next to
  `bash`. It is the same shell as `bash`: `/bin/sh -c` with the workspace as
  cwd (the executor's worktree when `ZYGOS_WORKTREE=1`), the same scrubbed
  environment, stdin from `/dev/null`, stderr folded into stdout, output
  truncated at the same 1 MiB. The only difference is the limit, which comes
  from the step, not from the model. The function is in no tool list, so no
  model can call it.
- **No ask, no jail.** The command is operator config from `zygos.zon`, and
  the model cannot change it. It makes **no policy call and no approval ask**,
  and it is not jailed (it is as powerful as the operator's own shell). This
  is the one place the mission runs a shell command that skips the policy
  call; the turn driver's policy call for model-requested `bash` is untouched.
  A mission with no tools worker on the bus cannot run a check: that is a
  failed check, never a pass.
- **Exit 0** passes: the cursor advances. **Anything else fails**: a nonzero
  exit (a command that is not found exits 127), a signal, a command that
  cannot start, a command past its time limit (the process group is killed),
  a shell function missing from the bus, or a reply the driver cannot read.
  Only a clean exit 0 passes.
- **Steer.** A check runs no role turn, so an operator steer taken at its
  boundary is kept and rides the next role turn.
- **Shell wrapper.** The command is wrapped as `( <command>` newline `) 2>&1`
  (also for `bash`), so a trailing `# comment` cannot swallow the closing
  parenthesis. Output with invalid UTF-8 reaches the driver with U+FFFD in
  place of the bad bytes, and the exit code is read on its own.
- **Output.** Every run writes `step-<id>-<n>.md` (`n` = `step_runs[id]`) as
  `# Check <id>`, `command:`, `result: passed (exit 0)` / `failed (exit N)` /
  `failed (timed out or could not start: ...)`, a blank line, then the output.
  The command and the output are scrubbed with the AG-UI redaction rules (the
  rules the trace uses) before they are written or sent anywhere. Like every
  `step-*.md`, it reaches every later step, so the verifier reads it. A run
  that timed out has no output (the shell reports the limit, not the partial
  text).
- **Failure = rework.** A failed check reworks like a failed verify: the
  cursor returns to the last `executor` before it, one fix task is appended,
  and every step after the target runs again. Unlike a verifier there is no
  fallback to the first executor in the list: a check with no executor before
  it is refused at boot, because sending its failure to a later executor would
  move the cursor forward past the check and on to the gate (a check that
  failed would then reach `done`). A pinned list that somehow has none (a
  hand-edited `mission.json`) ends `failed`, stop `escalated`, never reworks
  forward. A check is also refused after a verifier with no executor between
  them: the rework would run that verifier, whose pass resets the failure
  count, so a check that always fails would burn every role turn instead of
  escalating. A check runs no role turn, so the role-turn budget never stops
  the mission at a check. The fix task's text names the check and its verdict, points at the
  artifact, and carries the **last 200 lines** of the redacted output, and at
  most 32 KiB of them (cut at a line start, else at a UTF-8 boundary), so a
  few very long lines cannot make a task the context assembler cannot fit. The
  artifact keeps the whole output (up to the shell's 1 MiB), and the context
  strategy's budget clips it like any `step-*.md`.
- **Counter.** A failed check adds to `fail_count`, the counter verify
  failures use; at `fail_threshold` the mission ends
  `failed`, stop `escalated`, detail `check <id> failed; N failures counted
  with verify failures; last: <verdict>` (only a passing verifier resets the
  count, so these are not necessarily consecutive). A check that never passes can therefore never
  reach the gate. A passing check does not reset `fail_count`; a passing
  verifier does.
- **Not a role turn.** A check does not count against `max_role_turns`, adds
  no `role_start`/`role_end` trace events, and no `tool_*` events. Its mark in
  the trace is the `mission` event moving the cursor; on failure a `[check]`
  line goes to `DECISIONS.md`. (A new trace event for it is not part of this
  step.)
- **Pin (V4).** `command_sha256` (sha256 of the command text) is persisted in
  `mission.json` for a command step, next to `definition_sha256`; the command
  text and the limit are not. A resume whose steps differ in any command (or
  lose one, or turn a plain step into a command step) is refused with
  `pipeline_changed`, nothing run or persisted. `.timeout_ms` is not pinned.
  A file with no command step is byte-identical to what earlier versions
  wrote, and a `mission.json` without the field loads as before.
- **Wire.** The start request carries a command step as
  `{"id","command"[,"timeout_ms"]}` and nothing else (no `tools`, `system`
  or `definition_sha256`). The worker applies the same refusals as the CLI.

## Loop steps

Status: ratified by Mauricio 2026-12-14 (GOAL.md Amendments, 2026-12-14; issue #59).
Built so far: L1 (parse and boot refusals), L2 (task loops run, 8.2.0), L3
(pass loops run, 8.3.0), L4 (loop progress persists and resumes, 8.4.0) and L5
(trace events, `loops/<id>.jsonl` and the views, 8.5.0) and L6
(`test/e2e/loop/run.sh`).
Extends V1, V3, V4 and V5. A pipeline without a loop entry behaves, persists
and travels byte for byte as before; the one addition it sees is `usage` in
the turn reply (docs/specs/turn.md), which its trace and files do not show.

```zig
.steps = .{
    .{ .id = "scoper", .definition = "agents/scoper.md", .tools = true },
    .{ .loop = .{
        .id = "rounds", .over = .pass,
        .until = .{ .dry = .{ .ledger = "memory/claims.jsonl", .key = "id", .rounds = 2 } },
        .max_iterations = 6, .on_cap = .proceed,
        .steps = .{
            .{ .id = "planner", .definition = "agents/questions.md" },
            .{ .loop = .{
                .id = "answer", .over = .task, .max_iterations = 3, .on_cap = .proceed,
                .steps = .{
                    .{ .id = "executor", .definition = "agents/researcher.md" },
                    .{ .id = "answer-check", .command = "./checks/answer.sh" },
                    .{ .id = "answer-file", .artifact = .{ .path = "notes/q{task}.md", .pred = .{ .min_lines = 5 } } },
                    .{ .id = "reviewer", .definition = "agents/skeptic.md" },
                },
            } },
            .{ .id = "critic", .definition = "agents/gaps.md", .tools = true },
        },
    } },
    .{ .id = "executor", .definition = "agents/integrate.md" },   // the writer
    .{ .id = "brief-check", .command = "./checks/brief.sh" },
    .{ .id = "verifier" },
},
```

The writer is an `executor` occurrence after the loop so that a failed
`brief-check`, a failed verify or a gate denial has a rework target that
does not re-run the research (see "Rework and loops").

### Shape

- **Loop entry.** `.{ .loop = .{ ... } }` and no other key. Inside it:
  `.id` (`[a-z0-9-]{1,32}`, not reserved, unique among loops), `.over`
  (`.task` or `.pass`), `.steps` (a non-empty body of ordinary entries),
  `.max_iterations` (integer ≥ 1), `.on_cap` (`.escalate`, `.replan` or
  `.proceed`; `.replan` needs a `planner` earlier in the loop's own scope:
  the enclosing pass loop's body, or the top level for a top-level loop) and, on a pass loop only, `.until`.
- **`.until`** is `.{ .dry = .{ .ledger, .key, .rounds } }`: `.ledger` a
  relative workspace path with no `..` component, `.key` a non-blank field
  name, `.rounds` an integer ≥ 1. A pass loop requires it; a task loop
  refuses it.
- **Artifact gate.** `.{ .id, .artifact = .{ .path, .pred } }`, with `.pred`
  `.exists`, `.{ .min_lines = n }` or `.{ .min_rows = n }` (n ≥ 1; rows are
  non-blank JSONL lines that parse as JSON objects). Kind `artifact`; no
  definition, no tools, no command; the id must not be a role id. The path
  has the ledger's shape rule; the driver replaces each `{task}` in it with
  the current task's 1-based index and resolves it with `Workspace.resolve`,
  so a per-task file (`notes/q{task}.md`) is checked per task instead of
  passing on the file an earlier task wrote. `{task}` is the only
  placeholder; any other brace refuses. Allowed only directly inside a
  task loop body.
- **Nesting.** A pass loop may hold task loops; a task loop holds no loop;
  a pass loop holds no pass loop. Depth is at most 2.
- **Representation.** `validate` flattens the bodies in order into the usual
  `[]Step` and returns a loop table beside it:
  `Loop{ id, over, start, end, parent, until, max_iterations, on_cap }`, with
  `[start, end)` the body span in the flat list and `parent` the index of the
  enclosing loop. The cursor, `step_runs`, the policy step ids and the TUI
  index the flat list as before. Re-entering a body is a cursor move.
- **Wire and store.** The start request carries the nested form
  (`{"loop":{"id","over","max_iterations","on_cap","until"?,"steps":[...]}}`,
  `{"id","artifact":{"path","pred"}}`); the worker validates it with the same
  rules. `mission.json` keeps the flat `pipeline` plus a `loops` array. Both
  keys appear only when a loop exists.
- **Refusal paths.** A reason names the entry by its path in the nested
  config: `steps[1].steps[1].steps[2]: ...`. A loop entry is
  `steps[i]`; its body entries are `steps[i].steps[j]`.

### Kinds inside loops

- **`reviewer`** is a known kind only directly inside a task loop body.
  Anywhere else the id `reviewer` stays `custom`, as before this change. A
  reviewer has a built-in prompt (`agents/reviewer.md`), may carry a
  `.definition`, and refuses `.tools` (its tool set is fixed: `read_file`,
  `grep`, `glob`). Reply contract:
  `{"verdict":"accept"|"revise","reason":"...","must_fix":["..."]}`, parsed
  fail closed (a reply that does not parse is `revise` with the parse error
  as `must_fix`, and is kept as `REJECTED-reviewer.md`). Its input is the
  current task, the outputs of this iteration's gates and the artifacts
  written in this iteration, never the executor transcript.
- **`planner` inside a pass loop** may return `{"tasks":[]}`. Everywhere
  else the contract stays 1–32 tasks. A planner inside a pass loop replaces
  the unfinished tasks as today, and capped tasks stay.
- **Gates** are `check` and `artifact` steps directly inside a task loop
  body, plus a pass loop's `.until`. Inside a task loop a failing gate fails
  the iteration (below); it does not rework.

### Task loop (`.over = .task`)

- The cursor reaches the body with unfinished tasks; the loop runs on the
  first unfinished task at iteration 1.
- An iteration runs the body in order. The executor runs this task only.
- **Pass:** every gate in the iteration passed and the reviewer (if any)
  said `accept`. The task is marked done (only here: the executor's
  `end_turn` alone never marks a task in a task loop done) and the loop moves
  to the next unfinished task at iteration 1.
- **Fail:** a gate failed (the rest of the body is skipped) or the reviewer
  said `revise`. The next iteration's executor gets the last 200 lines of the
  failing gate's output, or `reason` and `must_fix`.
- **Cap** (`max_iterations` failed iterations on one task): `.escalate`
  ends the mission `failed` (`escalated`, detail names the loop and task);
  `.replan` sends the cursor to the nearest `planner` before the loop with
  the last feedback (refused at boot when there is none), after marking the
  given-up task `capped` so the new plan follows it and task indexes (and
  `{task}` paths) only grow; `.proceed` marks the task `capped` and moves on.
- No unfinished task left: the cursor leaves the loop at `end`. A task loop
  *reached* with every task finished (after another task loop, or as the
  writer's own loop after a pass loop) gets one task, so its gates always
  judge something: the integration task after a loop, else (and for the first
  loop of a repeated pass that has no planner) the objective again, with every
  output written outside task loops and `LOOP.md`. Only
  after an empty plan is it left at once, until the pass loop ends or its
  planner plans again.
- Inside a command gate the env carries `ZYGOS_LOOP_ID`,
  `ZYGOS_LOOP_ITERATION` and `ZYGOS_TASK_INDEX` (1-based).

### Pass loop (`.over = .pass`)

- At `end` the driver runs the dry gate: it reads the ledger (JSONL), takes
  every row's `.key` value, and appends each value not yet seen to
  `<planning>/loops/<id>/seen.txt`. The set is append-only and filled at
  find time, so a key whose row was later rejected or deleted stays seen.
- A pass that adds no new key is dry; `dry_streak` counts consecutive dry
  passes and resets on a pass with a new key. A missing ledger is zero rows.
  A non-blank line that is not a JSON object, or a row without the key as a
  string, fails the gate closed: the pass is not dry, and the failure text
  rides the next pass as planner feedback.
- `dry_streak == rounds` leaves the loop (`why: dry`). Otherwise the cursor
  returns to `start` for the next pass, until `max_iterations` passes, then
  `.on_cap` applies (`.proceed` leaves the loop and records
  `loop <id> capped after N passes, not dry` in `LOOP.md`).
- A planner returning `[]` gives a pass with no executor turn.
- The mission budget and `max_role_turns` stay stacked on top. A loop config
  never raises `max_role_turns`; a long run sets `ZYGOS_MAX_ROLE_TURNS`.

### Tasks

- A task is `pending`, `done` or `capped`. `capped` counts as finished for
  `firstUnfinished` and `replaceUnfinished` (no later executor re-runs it, a
  repeated planner does not erase it) and not as done for `tasks_done`.
  `PLAN.md` renders it `- [~]`.

### Rework and loops

The rework targets (`checkReworkTarget`, `verifyReworkTarget`,
`gateReworkTarget`) are unchanged; boot makes sure none of them leads back
into a pass loop:

- A check outside every task loop, and a verifier, refuse at boot when
  their rework target sits in a pass loop that does not also hold them
  (`rework target inside a pass loop`). Reworking there would run the whole
  loop again.
- The reverse: a check in a pass loop body whose rework target sits before
  that loop refuses (`rework target outside its pass loop`); the rework would
  leave the loop and re-enter it at its start with a stale iteration count.
- A check or a verifier with a whole pass loop between it and its rework
  target refuses (`rework target across a pass loop`): going back would run
  every pass again, and going forward would skip them (L3).
- The last executor of the list (the gate-denial target) must not sit in a
  pass loop (`steps: last executor inside a pass loop`), nor before one
  (`steps: last executor before a pass loop`).
- So a research pipeline puts its writer as an `executor` occurrence after
  the pass loop.
- A target inside a task loop that is outside every pass loop is allowed.
  The driver sends the cursor to that loop's `start` with the appended fix
  task as the first unfinished task, so the fix runs through the loop's
  gates and reviewer like any task. A target inside a task loop within the
  same pass loop as the failing check is allowed the same way.
- **The writer's arrival (L2).** An `executor` occurrence after a loop
  arrives with every task finished. Today's rule would append a fix task
  built from the artifacts since the previous executor (the critic's
  output), which is the wrong input for integration. After a loop the
  arrival appends one task carrying the objective and `LOOP.md` plus the
  loop's artifact paths instead; a rework fix task arriving there runs as
  today.
- **One id, one ladder.** The writer and the researcher share the id
  `executor`, so they share one route ladder and both append to `EXEC.md`.
  Giving the writer another model needs per-occurrence routes, which stay out
  of scope here (Z-18 `route::select` is the next milestone).

### Persistence, resume, consumers

- `mission.json` gains `loops` (the pinned table) and `loop_state` (where the
  mission is in it); see "Driver details (L4)". Each iteration appends a JSON
  line to
  `<planning>/loops/<id>.jsonl` (iteration, task, step, gate exit, verdict,
  new keys, tokens); `LOOP.md` is the readable roll-up later steps read.
- The loop table (ids, over, spans, until, caps, on_cap) and each artifact
  gate's path and predicate are pinned with the pipeline. Resume refuses on
  any change (`pipeline changed since start`) and otherwise continues at the
  persisted cursor, iteration and dry streak.
- Trace: `loop_iteration {loop, iteration, task?, outcome, new_keys,
  dry_streak}` with outcome `pass|revise|gate_failed|dry|new`, and
  `loop_end {loop, why: dry|passed|cap, iterations}`. Shown by
  `zygos mission trace`, the TUI band, AG-UI (`zygos.loop_*`) and
  `zygos mission dashboard`. The campaign arm identity covers the loop config.
  See "Driver details (L5)".

### Boot refusals (loops)

| Condition | Reason |
|---|---|
| a loop entry with a key besides `.loop`, or an unknown key inside it | `<path>: unknown key "<k>"` |
| a loop missing `.id`, `.over`, `.steps`, `.max_iterations` or `.on_cap` | `<path>: loop missing <key>` |
| a loop id that is bad, reserved or repeats another loop's id | `<path>: bad id` / `reserved id` / `duplicate loop id` |
| `.over` / `.on_cap` not one of its values | `<path>: bad over` / `bad on_cap` |
| `.steps` empty | `<path>: loop body empty` |
| `.max_iterations` < 1 or not an integer | `<path>: loop cap` |
| `.until` on a task loop, or a pass loop without one | `<path>: dry only on a pass loop` |
| `.until` malformed (path shape, blank key, rounds < 1) | `<path>: bad until` |
| a task loop with no `check` or `artifact` step directly in its body | `<path>: loop has no stop hook` |
| a task loop with no `executor` directly in its body | `<path>: task loop has no executor` |
| a reviewer in a task loop with no gate since the last executor or step with tools | `<path>: reviewer before gate` |
| an executor or a step with tools after the last gate of a task loop, or after its last reviewer | `<path>: loop can change the work after its last gate` / `... last reviewer` |
| a `.command` or `.artifact` with the id `reviewer` in a task loop | `<path>: gate on a role id` |
| an id, other than a built-in role's, used both in a task loop and outside every task loop | `<path>: id "<id>" is also used in a task loop` |
| `.tools` on a reviewer | `<path>: reviewer tools are fixed` |
| a loop in a task loop, or a pass loop in a pass loop | `<path>: loop nesting` |
| a `verifier` in any loop, or a `planner` / `product-owner` in a task loop | `<path>: <kind> inside a loop` |
| an `.artifact` outside a task loop body | `<path>: artifact outside a task loop` |
| `.artifact` malformed (path shape, unknown pred, n < 1) or next to `.definition`/`.tools`/`.command`, or on a role id | `<path>: bad artifact` |
| `.on_cap = .replan` with no `planner` earlier in the loop's own scope | `<path>: replan with no planner` |
| a check (outside task loops) or verifier whose rework target is in a pass loop that does not hold it | `<path>: rework target inside a pass loop` |
| a check in a pass loop body whose rework target sits before that loop | `<path>: rework target outside its pass loop` |
| an artifact path with a brace other than `{task}` | `<path>: bad artifact` |
| a check (outside task loops) or verifier with a whole pass loop between it and its rework target | `<path>: rework target across a pass loop` |
| the last executor of the list inside a pass loop | `steps: last executor inside a pass loop` |
| a pass loop after the last executor of the list | `steps: last executor before a pass loop` |
| a reviewer whose route's first rung is the same provider and model as the executor's in that loop (CLI, against `.routes`) | `<path>: reviewer shares the executor's model` |

### Kinds after load (L2, L4)

`reviewer` and `artifact` depend on position, not only on the id. Code that
re-derives a kind with `kindOf(id)` sees a reviewer as a definition-less
custom step. So the store persists the `artifact` field and the `loops`
table and rebuilds kinds from them on load. Context assembly and the
reviewer's tool set key off `step.kind`, never `kindOf(step.role)`. A
reviewer's `step.tools` is false; its read-only tool set is granted by kind.

### Driver details (L2)

- **Gate env.** A command gate inside a task loop sends an `env` object on its
  check request (`ZYGOS_LOOP_ID`, `ZYGOS_LOOP_ITERATION`, `ZYGOS_TASK_INDEX`);
  the tools worker exports each value, shell-quoted, ahead of the command. A
  name that is not a shell identifier or a value that is not a string is a
  malformed request. The configured command and its pin are unchanged, and a
  check outside a loop sends the request it always sent.
- **Artifact gate.** The driver reads the expanded path through the tools
  worker's raw `read_file` (`zygos::tools::read_file`), which resolves it in
  the workspace. A missing file, an error reply, a malformed reply or an
  unreachable worker fails the gate. An artifact gate is not a role turn.
  The read counts in the tools worker's `lines_read` (the bench's source-line
  record); loop configs are not bench configs.
- **Reviewer.** Its tools are the mission's own `read_file`, `grep` and `glob`
  entries, filtered from the start request's tool list (none when the mission
  offers none); a tool that is not offered is never routed. Its content is the
  objective, the current task, the task's artifact paths (listed, not
  inlined) and the latest output of each command gate before it in the body.
  Each reply is kept as `step-<id>-<n>.md`.
- **Executor input in a loop.** An executor inside a task loop reads the
  step outputs written before the loop plus its feedback; it does not read
  gate outputs of earlier iterations or tasks. Each attempt is appended to
  `EXEC.md` as `## Task <n>: <task> (loop <id>, iteration <k>)` and counts as
  an executor run. A step after a loop reads `LOOP.md`, and no gate or
  reviewer output from inside a task loop (each judged one attempt). A custom
  step also reads `EXEC.md`; an executor after a loop, in a later task loop
  too, gets the files its task lists instead.
- **Runs out of steps.** An executor that stops on its step budget inside a
  body keeps the feedback it had (the gate output or the revision) and gets
  the note after it. A reviewer that stops before a verdict is a `revise`.
- **Artifact read.** `.exists` holds for a file the process can read, binary
  or over the read cap; `.min_lines` and `.min_rows` need its text.
- **Strategies.** Context assembly keys off the step's pinned kind. Under
  `recall` a reviewer gets the substrate content only, with no recalled
  excerpts (they carry executor replies); under `thread` it gets the
  decision journal and no task thread. A capped task shows as `[capped]` in a
  later executor's plan.
- **`LOOP.md`.** One line per finished task: `- <loop> task <n>: passed on
  iteration <k>: <task>`, or `capped after <k> iterations` with what followed
  (`mission escalated`, `not done` plus the last feedback, `replanned`). A
  fresh start clears it with the other pipeline artifacts.
- **Cap details.** `.escalate` ends the mission `failed`/`escalated` with
  `loop <id> gave up on task <n> after <k> iterations; last: <feedback>`.
  `.replan` gives the planner that text plus the full last feedback. Failed
  iterations never count toward `fail_threshold`; executor step-budget
  retries inside a body keep their own `exec_fail_count` rule.

### Driver details (L3)

- **When a pass ends.** The dry gate runs on every forward move out of the
  body (the last step, or a nested task loop that ends there). It is keyed on
  leaving the body, not on arriving at `end`: the writer sits at `end`, so its
  reworks run no gate. Rework and replan inside the body end no pass.
- **Ledger read.** Through the tools worker's raw `read_file`, like an
  artifact gate. Only its `NotFound` reply is a missing ledger; an unreachable
  worker, any other error (a ledger over the 4 MiB read cap included) or a
  malformed reply fails the gate. `read_file` says `NotFound` only when the
  path does not exist, so a ledger the process may not open fails too. A blank
  key string fails like a missing one.
- **Seen set.** One key per line as a JSON string, so a key with a newline
  stays one key (L4 adds a stamp). A failed gate records nothing. The set outlives a `.replan` re-entry.
- **Baseline.** A fresh start replaces the file with the keys already in the
  ledger, so rows from an earlier mission never count as new (decided
  2026-12-22). A ledger that fails the check at that point gives no baseline:
  `LOOP.md` records `- <loop> start: ledger check failed: <why>; its rows will
  count as new`, which only delays the dry exit.
- **Order.** The dry exit is checked before the cap, so a dry exit on the last
  allowed pass leaves as dry. A failed gate resets the streak.
- **Cap.** `.escalate` ends the mission `failed`/`escalated` with `loop <id>
  not dry after <n> passes; last pass: <outcome>`. `.replan` gives the planner
  before the loop that text and enters the loop again from pass 1 with an
  empty streak; it repeats until dry, the budget or `max_role_turns`.
  A `.replan` goes to the nearest planner in scope even when an earlier pass
  loop lies between; that loop then runs again.
- **Empty plan.** After `{"tasks":[]}` no executor runs in that pass: a task
  loop is left at its start and an executor directly in the body is skipped.
  A later step may still add a fix task, which runs.
- **What the planner knows.** Its prompt ends with a note that it runs once per
  pass, must not plan an earlier task again and may return no tasks. Its input
  gains `PLAN.md` first and `LOOP.md` last. Every other step of the body
  outside a task loop reads `LOOP.md` too.
- **Writer.** After a pass loop the integration task lists the files of every
  task loop in the pass, and is used even when no question was ever asked.
- **Checks in the body.** A check directly in a pass loop body keeps the
  command step rules: a failure reworks and counts toward `fail_threshold`,
  and that count is not reset between passes (only a verifier resets it).
- **`LOOP.md`.** One line per pass, `- <loop> pass <n>: <k> new`, `dry (<i> of
  <rounds>)` or `ledger check failed: <why>`, and one at the end: `- loop <id>
  dry after <n> passes` or `- loop <id> capped after <n> passes, not dry`,
  followed by `, replanned` or `, mission escalated` when that is what came next.

### Driver details (L4)

- **State file.** With loops, `mission.json` ends with
  `"loops":[{"id","over","start","end","parent"?,"until"?:{"ledger","key","rounds"},"max_iterations","on_cap"}]`
  and `"loop_state":{"loop_fails","passes","dry_streak","pass_total","plan_empty"}`,
  and an artifact step's pin carries `"artifact":{"path","pred"}`. One progress
  record serves every loop: a task loop holds no loop, pass loops do not nest,
  and a loop's counts reset when it is left. `task_index` and each task's
  `capped` stay where they were. Without loops the file keeps its bytes.
- **Load.** A badly typed or out-of-range loop entry, a table without its
  `loop_state`, or an unknown predicate is `Corrupt`; none of them reads as
  zero progress. `artifact` and `reviewer` kinds are rebuilt from the pins and
  the table.
- **Resume.** A table or pin that differs from the request's refuses
  (`pipeline_changed`), and so does a loop mission saved by 8.2.0 or 8.3.0,
  which wrote no table. Otherwise the step at the cursor runs again in the same
  iteration, pass and streak, at `gating` too.
  A cursor past a task loop's start whose `task_index` names no unfinished
  task fails the resume; nothing runs.
  `PLAN.md` is written again from the saved tasks, so a planner killed after
  writing its plan does not read it as work already asked.
- **Seen stamps.** Each `seen.txt` line is `<pass> <key as a JSON string>`, the
  pass counted over the whole mission (`pass_total`, 0 for the baseline). The
  file is written before `mission.json`; a kill between the two runs the
  pass's last step again, and keys stamped with that same pass still count as
  new, also when the step that ran again dropped their rows. `LOOP.md` and `EXEC.md` may then hold a line or section twice.

### Driver details (L5)

- **When.** `loop_iteration` is emitted when an iteration or pass has its
  result, `loop_end` right after the last one. Nothing is emitted at the start
  of an iteration, so a reader knows the last finished iteration, never the
  current one. The events say nothing a mission without loops would emit.
- **Task loop.** Its iterations count per task, so its events carry `task`
  (1-based) and there is one `loop_end` per task: `passed`, or `cap` for every
  `.on_cap`. A loop left without running a task (an empty plan) emits nothing.
- **Pass loop.** `loop_iteration` carries `dry_streak`, and `new_keys` unless
  the ledger check failed; that pass's outcome is `gate_failed`. One `loop_end`
  when the loop is left: `dry`, or `cap` for every `.on_cap`. A `.replan`
  re-entry starts again at iteration 1 and ends again.
- **Table.** The first trace event, `pipeline`, carries `loops` in the shape
  `mission.json` uses, only when there are some. `steps` is unchanged.
- **`loops/<id>.jsonl`.** One line per event above, in the same order:
  `{"iteration","task","step","outcome","gate_exit"?,"verdict"?,"tokens":{"input","output"}}`
  for a task loop and `{"iteration","outcome","new_keys"?,"dry_streak","tokens"}`
  for a pass loop. `step` is the body step that decided; `gate_exit` is there
  when that is a command gate that got an exit code, `verdict` when it is the
  reviewer (a reply that does not parse is `revise`). A fresh start removes the
  files. No step reads them, so failing to append a line is a log warning and
  never changes the mission. A kill before `mission.json` is written may leave
  a line twice, as in `LOOP.md`.
- **Tokens.** Summed from the turn reply's `usage` over every role turn of the
  iteration (executor retries included) or of the pass (its task loops
  included). `loop_state` keeps the running sums as `iter_tokens` and
  `pass_tokens`; a file from 8.4.0 has neither and starts at zero.
- **Dashboard.** While `running`, the line adds each loop at the cursor from
  `mission.json`: ` · rounds pass 3/6, dry 1/2 · answer task 3, iteration 2/3`.
  This is the current iteration, because the file holds the counts.

### Test contract (RED first)

- **L1** pure and CLI: loop entries parse from zon and the start request;
  every refusal above with its path; the flat list and loop table for the
  research shape; a definition inside a nested body is pinned; a pipeline
  without loops parses, travels and persists byte-identical.
- **L2** driver, fake provider: gate fails twice then passes, task done;
  `revise` carries `must_fix`; a never-passing gate never marks the task
  done; cap `escalate` / `replan` / `proceed`; rework after a loop never
  re-enters it.
- **L3** driver, scripted ledger: new-key counts 5, 2, 0, 0 stop after 2
  dry passes; a rejected key seen again does not reset the streak; `[]` is
  dry; a malformed row fails closed; `max_iterations` caps.
- **L4** resume mid-loop at the same iteration and streak; a changed loop
  shape refuses.
- **L5** trace events and logs for the 5, 2, 0, 0 run, for each `.on_cap`,
  and the same logs after a pause at any turn; TUI, AG-UI, dashboard, campaign
  identity; nothing new without loops.
- **L6** `test/e2e/loop/run.sh`: the shape above reaches `gating` offline
  against a localhost stub with at least 2 passes and a dry exit. The stub
  works out every reply from the request, so the run only gets through when
  gate output, `must_fix` and `LOOP.md` reach the role that needs them. Four
  passes: a gate failure, a revision, a claim found twice (dry) and an empty
  plan (dry); a failed `brief-check` sends the writer back and not the
  research. Then: resume with a changed loop refuses; resume with the gate
  approved ends `done` without another role turn; a mission killed with
  SIGKILL inside pass 2 resumes to the same loop logs, `LOOP.md` and work.

## Store (V2) — `src/worker/mission_store.zig`

libc-backed (std.Io stays out of worker modules per Z-02), no bus code.

- `Store.init(planning_root)` takes an absolute path; `save` creates it
  (mkdir -p).
- `save(gpa, store, mission)` serializes the full `Mission` to JSON, writes
  `<root>/mission.json.tmp`, then calls `rename(2)` onto
  `<root>/mission.json`. The rename is the atomicity boundary.
- `load(gpa, store)`: a missing file is `error.NotFound`, a malformed one
  `error.Corrupt`. Save→load round-trips every field.
- `writeArtifact` / `readArtifact` use the same atomic pattern. Artifact
  names are bare filenames with no path separators: `MISSION.md`,
  `MISSION-<n>.md`, `PLAN.md`, `PLAN-<n>.md`, `EXEC.md`, `VERIFY.md`,
  `step-<id>-<n>.md`, `REJECTED-<id>.md`. Lowercase ids cannot collide with
  the uppercase names.

`Mission` gains these persisted fields:

- `pipeline`: the pinned list `[{"id","definition_sha256","tools"}]`, plus
  `"command_sha256"` on a command step and `"artifact"` on an artifact gate;
- `loops` and `loop_state`, only with loops ("Driver details (L4)");
- `step_index`;
- `step_runs`, an id → count map;
- `mission_versions` and `plan_versions`, the counters behind
  `MISSION-<n>`/`PLAN-<n>`.

It keeps `objective`, `acceptance`, `tasks` (`desc`, `done`, and the
in-memory `result`), `task_index`, `fail_count`, `exec_fail_count`,
`gate_denials`, `role_turns_used`, `stop`, `detail` and `feedback`.

**Legacy state files** (no `pipeline`) load as the default pipeline, with
the old state mapped onto the cursor:

| Old state | New state and cursor |
|---|---|
| `defining` | `running`, step 0 |
| `planning` | `running`, step 1 |
| `executing` | `running`, step 2 |
| `verifying` | `running`, step 3 |
| `gating`, `done`, `failed` | unchanged |

The new counters default to 0, as `exec_fail_count` does.

## Hard gate (V5)

**Every pipeline ends at the gate**, with or without a verifier. At
`gating` the driver calls the request's `gate_function` (normally
`zygos::approvals::request`) with
`{"turn_id":"<mission_id>","tool":"mission::complete","reason":"<objective>","summary":"<objective>","input":{"summary":"<objective>"}}`
and blocks on the reply. When the run has a `trace_path` the request also
carries it, so the approval worker records the ask as `approval_asked`
(`tool` `mission::complete`, no `step`) and the answer as `approval_decided`
(`allowed_once`, `rejected`, `unavailable` or `cancelled`), each ask with its
own id, on every resume too. A gate function that is not the approval worker
ignores the extra fields. Tracing never changes the decision below:

- `{"approved":true}` ⇒ `gate_approved` → done, stop `completed`. A reply
  with no `outcome` field is accepted as-is. If `outcome` is present it must
  be the string `allowed_once`: `{"approved":true,"outcome":"rejected"}`
  (any other string) and `{"approved":true,"outcome":42}` (a non-string)
  contradict themselves and count as a malformed reply (below). Completion
  needs an affirmative gate, never a contradictory one.
- `{"approved":false,"resolved":false, ...}` ⇒ **unanswered** (approval
  timeout or EOF, not a human refusal). The mission parks at `gating` with
  no transition and a non-terminal `"paused":true` reply. `resume` asks the
  gate again. Campaign runs always end here.
- `{"approved":false, ...}` (no `resolved` field, or `resolved:true`) ⇒
  denial: `gate_denials += 1`. If `gate_denials >= gate_threshold` it fires
  `gate_failed`; otherwise `gate_denied` → running, at the rework target
  with the denial reason as a fix task.
- **No `gate_function` in the request, a bus error, or a malformed reply
  (unparseable, not an object, `approved` missing or not a boolean, or
  `approved:true` with an `outcome` other than `allowed_once`) ⇒
  `gate_failed`** with detail `malformed gate reply`. A mission can never reach `done` without a real,
  reachable gate saying yes.

Since 5.2.0 the approval worker's reply also carries `outcome`
(`docs/specs/approval.md`). The gate reads `approved` and `resolved`, and
`outcome` only to reject a contradiction on an approval: `allowed_once`
arrives as `approved:true`, `rejected` as a denial,
and `unavailable` and `cancelled` as `resolved:false` (park). The gate
request carries no `trace_path`, so gate asks are not in the trace's
approval pair; the `mission` events record the gate.

The gate call is not a step turn and does not count against
`max_role_turns`.

## Driver (inproc worker `mission-orchestrator`, V4)

Registers `zygos::missions::{start,status,abort}`.

`zygos::missions::start` request (new: `steps`):

```jsonc
{"mission_id":"m-1", "planning_root":"/abs/dir",   // both required
 "objective":"build X",                            // required unless resume
 "resume":false,
 "steps":[                                         // absent ⇒ default pipeline
   {"id":"architect","system":"<pinned definition text>",
    "definition_sha256":"<hex>","tools":true},
   {"id":"executor"}, {"id":"verifier"}],
 "policy":{"source":"config",                      // optional; absent ⇒ no policy event
   "rules":[{"tool":"bash","verdict":"deny","step":"architect"},
            {"tool":"bash","verdict":"allow","step":null}]},
 "router_function":"zygos::models::resolve",
 "provider_function":"zygos::provider::fake::messages",
 "gate_function":"zygos::approvals::request",      // absent ⇒ done is unreachable
 "policy_function":"...", "approval_function":"...", "budget_scope":"...",
 "tools":[{"name":"bash","function_id":"zygos::tools::bash"}],  // offered to steps with tools:true
 "max_role_turns":16, "fail_threshold":3, "gate_threshold":3, "role_max_steps":8}
```

The worker re-validates `steps` with `pipeline.validate` (except the file
checks, which belong to the CLI) and refuses the start on any violation.
`policy` is optional and informational: the driver does not interpret it,
and a structurally malformed one refuses the start with reason
`invalid_policy` (like `invalid_steps`).

**Loop.** Run the step at the cursor, or the gate. Fire the event, apply
the pipeline's cursor update, and persist the mission (`store.save`) after
**every** transition. Repeat until terminal.

- A verifier pass resets `fail_count`.
- `verify_failed` increments it. Once it reaches `fail_threshold`, the
  driver fires `escalate`; the count spans all verifier occurrences.

The terminal reply is
`{"state":"done|failed","step":"<id>"|null,"step_index":N,"stop":"...","detail":"...","role_turns":N,"tasks_done":K}`.

**Mission-start trace.** The driver first emits a `pipeline` trace event
with `[{"id","definition_sha256","tools"}]`; then, only when the request
carries `policy`, a `policy` event with `{"source","rules"}`; then the usual
mission state events with the new state names plus `step` and `step_index`.
Both events are written on every run of the loop (fresh start and
non-terminal resume).

- **Resume.** `resume:true` loads `<planning_root>/mission.json` and
  compares its pinned `pipeline` (ids, definition hashes, tools) with the
  request's `steps`. On a mismatch it refuses: `pipeline changed since
  start`, fail closed. A legacy file counts as the default pipeline. A
  terminal state replies immediately with the persisted result.
  Otherwise the loop continues from the persisted cursor and counters, so
  already-completed steps are not re-run.
- **Abort.** `zygos::missions::abort {"mission_id"}` works as today: the
  driver observes the flag at the next step boundary, fires `abort` and
  persists stop `aborted`.
- **Status.** `zygos::missions::status {"mission_id"}` returns:
  ```jsonc
  {"state":"running|gating|done|failed","step":"executor","step_index":2,
   "stop":"...","role_turns":N,"task_index":K,"fail_count":F,"gate_denials":G}
  ```
  `step` is null and `step_index` is the list length at `gating` and
  `done`. A failed mission keeps the step that failed.

## Consumers (updated in the implementation PR)

The state names change, so these are updated in the same change, with a
**major** version bump:

- **Readers of mission state:**
  - the TUI (`src/tui/model.zig`, `band.zig`, `loop.zig`);
  - `src/cli/mission/view.zig`;
  - the AG-UI projector and viewer (`src/worker/agui.zig`,
    `agui_viewer.html`);
  - the trace (`src/worker/trace.zig`, `trace_event.zig`);
  - the eval tests that assert `"gating"`.
- **Other specs:** `docs/specs/trace.md` gets the `pipeline` event and the
  new state names. `docs/specs/policy.md` gets `step_id` and `Rule.step`.
- **Campaign:**
  - `docs/specs/campaign.md` and `eval/campaign.py`: definition hashes
    count toward an arm's identity, inspection checks the `pipeline` event
    against the arm, the mission-states metric uses the new states, and
    the issue-#7 known-limit paragraph is replaced by the step-count
    budget caveat.
  - The Harbor adapter uploads definition files next to `zygos.zon` and
    records the pipeline in `mission-run.json`.

## Test contract (RED first)

FSM (pure, exhaustive):

1. `every legal transition maps to the spec table`
2. `every (state,event) pair not in the table is IllegalTransition`, over the full cross product
3. `terminal states reject all events`

Pipeline (pure):

4. `absent steps is the default four with executor-only tools`
5. One named test per boot-refusal row: empty list, unknown key, missing id, bad id, reserved id, no executor, verifier with tools, custom without definition, definition path (absolute, `..`)
6. `duplicate ids are accepted and each occurrence keeps its own definition and tools`
7. `MISSION seed iff step 0 is not product-owner`
8. `executor rule: no tasks seeds one objective task; unfinished tasks run; all done appends one fix task from artifacts since the previous executor, else everything`
9. `planner repeat replaces only unfinished tasks`
10. `rework target: last executor before the failing verifier, else the first executor; gate denial targets the last executor`
11. `run counters name step-<id>-<n> and MISSION-<n>/PLAN-<n> without overwriting`
12. `prompt precedence: pinned definition > role-<id>.md > built-in; the contract is appended for structured kinds`
13. `built-in file + appended contract equals the legacy defaultSystem text byte-for-byte`

Store:

14. `save→load round-trips every Mission field including pipeline, step_index, step_runs and version counters`
15. `save is atomic: no .tmp residue, overwrite replaces cleanly`
16. `artifacts land under the planning root; new artifact names accepted; separators rejected`
17. `load without a state file is NotFound; garbage is Corrupt`
18. `a legacy mission.json loads as the default pipeline with its state mapped onto the cursor`

Driver (scripted fake provider, or a request-recording provider where prompts must be asserted):

19. `default pipeline: same turn order and step_ids as M3; states read running → gating → done`
20. `executor → verifier: MISSION and PLAN seeded, no product-owner or planner turn`
21. `architect → executor → verifier: the architect's text lands in step-architect-1.md and in the executor and verifier prompts`
22. `a pipeline with no verifier goes from its last step to the gate`
23. `verify fail ⇒ fix task on the last executor before the verifier; later steps re-run; fail_count resets on pass`
24. `gate denial ⇒ fix task on the last executor in the list`
25. `executor → reviewer → executor: the second executor runs one fix task built from the reviewer output`
26. `fail_threshold verify failures across two verifier occurrences ⇒ failed, stop escalated`
27. `a custom step's empty reply ⇒ role_failed; a custom step's max_steps stop ⇒ role_failed`
28. `only steps with tools:true receive tools; the verifier never does`
29. `the policy request carries step_id`, a turn-level test in `turn.zig`
30. `resume with a changed pipeline refuses; a legacy state file resumes under the default pipeline`
31. `status reports state, step and step_index`
33. Command steps: `a check that fails once puts its output in a fix task, the executor re-runs, the check passes and the mission reaches the gate`; `a check that always fails ends the mission failed (escalated), never done, and the verifier never runs`; `check failures and verify failures share one failure counter`; `a command that is not found is a failed check`; `a command past its time limit is a failed check, and the suite does not wait for it`; `with no shell worker a check fails closed instead of passing`; `a check's output is redacted before the artifact and the fix task, and the fix task carries only the last 200 lines`; `a check step runs without a policy or approval ask`; `a step entry with a misspelled key refuses the start before anything runs`; `resume refuses when a check's command changed, and resumes when it did not`; `a check with no executor before it cannot send work back, so it never lets a failing check reach the gate`; `a persisted pipeline whose check has no executor before it fails closed instead of reworking forward`. Pure and store tests: `.command` refusals, `samePipeline`, `parseZon`, `tailLines`, `parseCheckReply`, `checkFeedback`, the store round-trip and corrupt pin, the start-request round trip, and the `zygos::checks::run` handler.
32. The M3 driver tests carried over: no gate function ⇒ failed, never done; unreachable gate ⇒ gate_failed; gate_threshold denials ⇒ gate_failed; malformed planner output ⇒ role_failed; provider error mid-step ⇒ role_failed; abort ⇒ aborted; max_role_turns ⇒ role_turns_exhausted; unknown mission_id errors; terminal resume runs no turn; no leaks across a full mission (testing.allocator)

## Post-M3 additions (present in code, carried forward)

- **Trace events:** the driver emits `task_start`/`task_done` for each
  executor task, plus step and mission boundary events, through
  `worker/trace.zig`.
- **W1 brief lint:** `missions::start` lints the brief before the FSM runs
  (see brief.md), and fails closed.
- **W3 continuity seam:** at terminal states, the start request's
  `continuity_function`/`continuity_project` run session-close over the
  bus. A continuity failure never changes the mission outcome.
- **Unchanged behaviour:** fence unwrapping, rejected-output artifacts,
  executor retry and context carry are kept as described above.

## Out of scope

- Argument-aware policy rules and forwarding the step to the approval
  prompt (`docs/specs/policy-config.md`, "Out of scope").
- Per-occurrence model routes (routing stays one ladder per id).
- Per-step turn budgets (`max_role_turns` stays one total per mission).
- Multi-mission concurrency beyond independent mission_ids; mission queues.
- Context compaction, session-store, transcript persistence between steps.
