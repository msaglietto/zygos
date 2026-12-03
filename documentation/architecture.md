# Architecture

Zygos is a single-binary agent harness in Zig 0.16. A local operator runs it. Workers register functions and triggers on one message bus. The mission CLI drives role agents (product-owner, planner, executor, verifier) over a durable `.planning/` directory until a brief reaches `done` or `failed`. The directory holds the mission state and artifacts, `events.jsonl` (the clipped event log) and `transcripts/<turn_id>.jsonl` (one full, redacted transcript per role turn).

Design intent that this map does not replace: `GOAL.md` (milestone contracts and human gates), `docs/ARCHITECTURE.md` (layer sketch, Z-01/Z-02), `docs/PROTOCOL.md` (wire format; human-gated), `docs/specs/` (per-module contracts). This file is the implemented system those audits compare against.

## Stack

- Zig 0.16.0, `std` for kernel and worker logic. One fetched dependency: `karlseguin/websocket.zig` (`build.zig.zon`). Adding another dependency is a human gate.
- Kernel concurrency (Z-02): one kernel thread owns catalog, triggers, and pending invocations. Each WebSocket connection is a reader thread plus a bounded writer queue. No `std.Io` in kernel modules.
- Process entry: `src/main.zig`. Subcommands: bare `zygos` (kernel), `zygos mission`, `zygos mcp-gateway`.
- No database, no email sender, no public HTTP site, no in-process scheduler.

## How a run is trusted

There are no user accounts, sessions, or row-level policies. Identity is the OS user who started the process, plus a random worker id on the bus.

1. **Operator process.** `zygos mission` reads env, `zygos.zon`, and `~/.agents/providers.toml` (or `AI_PROVIDERS_CONFIG`). It boots the kernel in-process and the default workers. A `providers.toml` row without `max_tokens` refuses to start. The operator's uid is the privilege level of bash, file tools, and vault writes.
2. **Loopback bus.** Bare `zygos` listens on `127.0.0.1` (`src/net/ws.zig` `Config.address`, port `ZYGOS_PORT` or 49134). The handshake rejects unallowlisted browser Origins and can require `ZYGOS_TOKEN` as a query token. Without the token, local script clients can register functions and invoke them. `main.zig` does not expose an address override.
3. **Model tool calls.** The turn driver calls `zygos::policy::check` before a tool runs (`src/worker/turn.zig` `checkPolicy`). Missing worker, malformed verdict, or unknown verdict denies. Without a `.policy` key in `zygos.zon`, the mission CLI seeds bash, `read_file`, `write_file`, `edit_file`, `grep`, `glob`, `web_fetch`, `web_search`, `output_recall`, and configured MCP tools as `allow`, except that a destructive bash command asks first (`mission_boot.policySeed`); a present `.policy` replaces the seed. Per-call prompts require an `ask` rule. The completion gate is not independent of the same-user executor shell, which can write the control channel (the mission file tools refuse to change files under the planning root; bash still can).
4. **Completion gate.** Reaching `done` requires an affirmative approval. Unreachable gate, malformed reply, or no gate function cannot complete the mission. An unanswered deny (`resolved: false`) parks in `gating` instead of returning to rework.
5. **Provider secrets.** Catalog entries resolve `key_env` to the process environment, with an inline `key` fallback (`src/config/providers.zig`). Tests use fixtures. The real catalog is not committed.

## Trust boundaries

| Boundary | What crosses | Enforcement |
|---|---|---|
| Local peer → kernel WebSocket | iii frames, function invokes | Loopback bind, Origin guard, optional shared token. |
| Model → tool | tool name, JSON input | Policy worker, then approval if the verdict is `ask`. Default mission seed is allow, except a destructive bash command asks; `.policy` replaces it. |
| File tools → filesystem | relative path | Lexical join under the workspace root (`tools_ops.Workspace.resolve`). Symlink targets of the bench file tools (`zygos::tools::*`) are not re-checked; the mission file tools (`zygos::files::*`) use realpath containment, refuse files that are not regular, and refuse writes and edits under the planning folders. |
| Bash → process | shell string | `cwd` is the workspace. The command itself is not jailed. |
| web_fetch / web_search → network | URL or query | `http`/`https` only (`validateUrl`); fetch screens the literal host, every resolved address, and every redirect hop, then dials the screened address. Explicit override. Search endpoint and key are operator config. |
| Model → output_recall | id, offset, limit, grep | Reads the in-memory store of text the output trim shortened; no filesystem, process or network. Policy gates it by tool name; the reply skips the trim seam. |
| Turn → recall store (`zygos::output::stash`) | full text of an old tool result | In-memory only, same limits as the trim's entries; answers only while recall is on, so a turn without `output_recall` never shortens its history. |
| MCP child → bus | JSON-RPC tools | Operator argv from `zygos.zon`. Spawn failure refuses boot. |
| Mission → vault | notes under `ZYGOS_VAULT_ROOT` | Checkpoint before write; checkpoint failure refuses the run. |
| Cron → CLI | a local command | Same binary, stdin from `/dev/null`. Approvals time out and deny. |

## Known risks (each tied to code)

- Loopback bus is unauthenticated unless `ZYGOS_TOKEN` is set. A local process can invoke any registered function, including tools if those workers are running. Bare `zygos` does not boot the tool workers; `zygos mission` does, in-process, and does not open the WebSocket for them.
- The bench file tools (`zygos::tools::*`) confine paths lexically: `open` follows links, so a symlink inside the workspace can lead out. The mission file tools (`zygos::files::*`) resolve symlinks (realpath containment), refuse files that are not regular, and refuse writes and edits under the planning folder(s); a queue creates and protects every item's folder before the first item runs, and a protected folder must exist or the mission refuses to start.
- Bash is a shell with workspace `cwd`, not a sandbox. The default policy allows it except a destructive command, which asks first (an unanswered ask denies); a `.policy` of `*` allow restores allow-all. The running mission treats `<planning>/control.jsonl` as attach commands, including approve (`src/cli/mission.zig` `controlLoop`). The executor can append that file with bash; the mission file tools refuse to change files under the planning root. `mission attach` uses the same file.
- `web_fetch` resolves the host, refuses private, loopback, link-local, and reserved addresses on the original URL and on each of up to three redirect hops, and dials the address it checked, unless explicitly allowed. The shell and MCP children bypass this screen, the system resolver is trusted, and Teredo is not decoded. Size caps apply (`max_fetch_bytes`, `max_text_bytes`); gzip and deflate bodies are decoded first and `max_fetch_bytes` caps the decoded bytes, so a small compressed body cannot expand past it.
- `events.jsonl` stores tool inputs and clipped outputs (README, "How a mission runs"). A fetched page or a command that prints a secret lands in that file. Emission is fail-open.
- Malformed integer env knobs (`envInt`) fall back to the compiled default. A typo does not refuse boot.
- `docs/ARCHITECTURE.md` still sketches post-M0 work in the future tense. Milestone contracts are `GOAL.md`. Do not treat the sketch as the list of what is unbuilt.

## What this system does not have

- No transactional email. No `emails.md`.
- No public or bot-facing routes. No `seo.md`.
- No database, so no SQL indexes and no migration files.
- Scheduled work is an external cron or launchd line. See `cron.md`.
- Embedded agents and tool loops are the product. See `automation.md`.

## Related documents

- `documentation/flows.md` — journeys where a check or a side effect matters
- `documentation/permissions.md` — who can do what
- `documentation/variables.md` — env, files, secrets
- `documentation/cron.md` — unattended reruns
- `documentation/automation.md` — role agents, tools, gates
- `tests.md` — which of those rules a test pins
- `GOAL.md`, `docs/PROTOCOL.md`, `docs/specs/` — intent the code is supposed to meet
