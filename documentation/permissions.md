# Permissions

Zygos has no accounts, roles in a token, or database row policies. Scope is the process, the bus worker id, and the policy rules loaded at boot.

## Principals

| Principal | Where it comes from | What it is allowed to do |
|---|---|---|
| Operator | OS user who execs the binary | Everything the process can do: files, shell, network, vault, provider spend. |
| Loopback peer | TCP to `127.0.0.1:port` | Register and invoke functions on a bare kernel after Origin admission and optional `ZYGOS_TOKEN` authentication. |
| Mission model | Provider HTTP, routed by `step_id` | Emit text and tool calls. Tools run only after policy (and approval, if `ask`). |
| Policy worker | In-process, rules from `zygos.zon` `.policy` when present, else `policySeed`, or a caller-supplied list | Return allow / deny / ask. Default when nothing matches is deny. |
| Approver | TUI key, stdin line, or timeout | Approve or deny a parked ask or the completion gate. The prompt shows the tool, the step and the input (capped with a marker, terminal escapes stripped). Only `allowed_once` dispatches, and it approves that one call. Timeout replies `unavailable`, SIGINT `cancelled`; both deny. |
| MCP stdio client | Parent process of `mcp-gateway` | Call registered tessera tools. |
| External MCP server | `zygos.zon` `.mcp_servers` argv | Its own tools, registered as `zygos::mcp::<server>::<tool>`, under the same policy rules: the seed allows them, and a configured `.policy` must name them or they are denied. |
| Cron | The crontab user | Same as the operator, non-interactively. |

## Resource × operation

| Resource | Operation | Who | Deny case |
|---|---|---|---|
| Bus function | register | Any connected worker | Malformed frame rejected. Last registration wins. |
| Bus function | invoke | Any connected worker | Unknown function → error body. Owner CAS stops a stale worker from deleting a newer registration. |
| Bus function | teardown | Disconnecting owner | Stale generation no-ops (`catalog` CAS). |
| Trigger binding | register / GC | Registrant | Connection-owned bindings die with the connection. Durable bindings survive. |
| Channel | take | Holder of the access key | Single consumer. Wrong key does not take. |
| Workspace search | grep / glob | `zygos::files::{grep,glob}` when policy allows (a mission only) | Same containment as the mission file tools (`PathEscapesWorkspace`, `path resolves outside the workspace`). `glob` is a pure walk that skips `.git` and lists no symbolic link; `grep` spawns `/usr/bin/grep` (else `/bin/grep`) with a fixed argv, no shell, the scrubbed bash environment and a time limit, and `-r` follows no link met in the tree. An existing `.policy` must list `grep` and `glob` (or `*`, or `zygos::files::*`) to allow them. |
| Workspace file | read / write / edit | `zygos::files::{read_file,write_file,edit_file}` when policy allows (a mission); `zygos::tools::{read_file,write_file}` (`zygos task run`) | Absolute path, empty path, or lexical `..` escape → `PathEscapesWorkspace`. Symlink to an outside target is not rejected by the bench tools; the mission file tools resolve symlinks and refuse a target (or, for a new file, an ancestor) outside the real workspace root (`path resolves outside the workspace`), and refuse a FIFO, device or directory (`not a regular file`). `edit_file` also refuses an empty or unchanged `old`, no match, several matches without `replace_all`, a missing file, and a binary or non-UTF-8 file; `read_file` refuses a binary or non-UTF-8 file. An existing `.policy` must list `read_file`, `write_file` and `edit_file` (or `*`, or `zygos::files::*`) to allow them; `zygos::tools::*` does not match them. |
| Check command | execute | `zygos::checks::run`, called by the mission driver for a `.steps` entry with `.command` | The command is the operator's, from `zygos.zon`; no model can name or change it, so it makes **no policy call and no approval ask**. A nonzero exit, a command that is not found, a time limit (default 10 minutes, `.timeout_ms`) and a missing shell worker are a failed check, never a pass. Same shell as the row below (workspace cwd, scrubbed env, no jail); output redacted before it is stored or sent to a model. |
| Shell | execute | `zygos::tools::bash` when policy allows | Policy deny, or an ask whose outcome is not `allowed_once` (rejected, timeout `unavailable`, SIGINT `cancelled`, or a reply without a known outcome); local two-minute process-group deadline. Child env contains PATH/HOME/TZ/LANG/TERM/LC_* only; stdin is `/dev/null`, and its output pipe is close-on-exec and forked under the process-wide fork lock, so no concurrent command or MCP server holds it open. No path jail inside the command. |
| URL | fetch | `zygos::tools::web_fetch` when policy allows | Non-http(s), missing host, non-2xx, oversize, non-text. The host, every resolved address, and every redirect hop are screened; private, loopback, link-local, reserved, and localhost destinations refuse `PrivateHost` (also `InvalidRedirect`, `TooManyRedirects`, `ResolveFailed`) unless `ZYGOS_FETCH_ALLOW_PRIVATE=1`. |
| Recall | read | `zygos::output::recall` when policy allows | Unknown or evicted id answers with an error reply. Read-only, in-memory (256 entries, 32 MiB); no filesystem, process or network access. An existing `.policy` must list `output_recall` (or `*`) to allow it. |
| Search | query | `zygos::tools::web_search` when policy allows and an engine is configured | Unknown engine, missing searxng endpoint, missing brave key, malformed upstream JSON. |
| Mission | start | CLI caller | Bad brief, unknown provider slug, existing substrate without resume or run-stamp, malformed `.policy`, vault checkpoint failure, or unavailable planning-root lock. |
| Mission | complete (`done`) | Gate approval | No gate, bad gate reply, deny, or unanswered timeout (parks). |
| Mission | abort | `missions::abort` | Stops at the next role boundary. |
| Budget scope | record / check | Turn driver | Over limit or unreachable checker stops the turn. |
| Vault path | write via tessera | Continuity, capture, undo | Outside the configured root is the worker's path check. Mission CLI refuses to proceed if the pre-run checkpoint fails. |
| Provider key | attach to outbound HTTP | `provider_boot` | Unknown slug refuses boot. Key material is not a bus argument. |

## Code-enforced vs storage-enforced

Every check above is in process code. There is no database and no row-level security.

Policy match is exact or prefix (`trailing *`) on `tool` or `function_id` (`policy.zig` `matches`). First match wins. Without a `.policy` key in `zygos.zon`, the mission CLI seeds allow rules (`policySeed`) behind one ask for destructive bash commands, and ships no deny rule for bash.

A rule may also match on what the bash command does: `.risk = .destructive` matches only a call whose command writes or deletes outside the workspace, is on the short irreversible list (`dd`, `sudo`, `git reset --hard`, `git push --force`, `rm` of the workspace root or `.git`, and so on), or cannot be read (`eval`, `$(...)`, piping into `sh`). The check is lexical and is a prompt aid, not a boundary (`docs/specs/command-risk.md`). Since 8.0.0 the built-in seed starts with that rule as an `ask`, so without a `.policy` a destructive bash command asks first and every other call is allowed. An ask unanswered for `ZYGOS_APPROVAL_TIMEOUT_MS` (default 300 s) is a denial, so an unattended run should ship a `.policy`; `.policy = .{ .{ .tool = "*", .verdict = .allow } }` restores the old allow-everything behavior. `zygos task run` keeps its fixed allowlist.

With a `.policy` key, the operator's ordered list is the whole policy: it replaces the seed, nothing is prepended or appended, and a tool no rule matches is denied. A rule may be scoped to a pipeline step. The CLI validates the list at boot and refuses a malformed one, a step pattern that matches no configured step, or a tool pattern that matches no offered tool. Every run of the loop writes the effective list to the trace as a `policy` event. The contract is `docs/specs/policy-config.md`.

Every decision is in the trace. A `deny` verdict is the `policy_denied: <reason>` error tool result. An `ask` writes `approval_asked` (id, tool, step, input) when it parks and `approval_decided` (id, outcome) when it is answered, times out, or is cancelled. The approval worker writes both, so a foreign approver registered on `zygos::approvals::request` writes neither. The contract is `docs/specs/approval.md`.

`deny` holds against the executor. `ask` does not: a same-user shell can append an approval to the control file (see below).

A turn that omits `policy_function` does not consult the gate. That is the M1 auto path. Mission role turns set the policy function; a hand-rolled `turns::run` caller can forget it. The driver does not invent a default policy function.

## Remaining boundaries

Without `.policy`, the mission seed still allows shell (except destructive commands, which ask) and web tools. A same-user shell can read
credentials from disk, use the network directly, and approve through
`control.jsonl`; the completion gate is an orchestration check, not an
independent human authorization boundary. A token stored under the same UID
would not fix this. Changing isolation or the default policy is a separate
maintainer contract decision.

The `web_fetch` host screen is defense in depth for that one tool. It resolves
the host name, refuses the request if any answer is private, loopback,
link-local, or reserved (IPv4-embedding IPv6 forms are judged by the embedded
address), dials the address it checked, and applies the same screen to each of
up to three redirect hops. It does not cover the shell or MCP servers, which
can reach the network directly. The system resolver and hosts file are trusted
to answer; the screen judges the answer, not the resolver. Teredo and other
IPv6 transition forms are not decoded. The explicit private-host escape hatch
is only for intentional local endpoints. Search destinations remain operator
config.
