# Changelog

Operator-visible changes to Zygos. The number is `.version` in `build.zig.zon`.

Reconstructed from git history on 2026-09-30. A commit that only added a library nothing called yet is recorded on the later commit that exposed it. Test-only commits, and commits that moved code without a behavior change, have no entry. The short hash is that commit.

The agent that next changes operator-visible behavior adds the new heading in that same commit.

## [8.5.1] - 2026-12-24

### Fixed

- A task loop reached with every task finished (after another task loop, or a writer in its own loop after a pass loop) was skipped, gates included, and the mission could end `done`. It now runs one task through its own gates: integrating the loop before it, or the objective again (issue #59). An `executor` after a task loop in the same pass, or after a pass loop without an executor, gets the integration task too.
- A task loop whose work can change after it was judged is refused at boot: an executor or a step with tools after the last gate (`<path>: loop can change the work after its last gate`) or after the last reviewer. So is a gate named `reviewer` in a task loop (`gate on a role id`), and an id used both in a task loop and outside every task loop (`id "<id>" is also used in a task loop`), whose outer output was kept from later steps.
- A ledger that exists but cannot be opened is no longer dry. `zygos::tools::read_file` says `NotFound` only for a path that does not exist, and `AccessDenied` or `OpenFailed` otherwise.
- A pass run again after a kill counts the keys it had recorded even when the repeated step dropped their rows, so it is not dry.
- An executor that runs out of steps inside a task loop keeps the failed gate's output or the revision for its retry. A reviewer that runs out of steps is a `revise` and no longer ends the mission; a reviewer reply whose `reason` is not a string is a `revise` too.
- An `.exists` artifact gate passes on a file that is not UTF-8 text or is over the 4 MiB read cap.
- Two command gates with the same id in one task loop: the reviewer reads the output of each, not the second one twice. An executor in a later task loop no longer reads the gate output of every attempt in an earlier one.
- An operator steer taken where a loop or an executor has nothing to run waits for the next role turn instead of being dropped. So does one taken before a completion that is denied, with or without loops: the rework gets it.
- `PLAN.md` shows a task given up under `.on_cap = .replan` as `- [~]` when the planner reads it, ticks off an `executor` outside task loops in a mission with loops, and is written again from the saved tasks on resume. A fresh start of a mission without loops leaves a `LOOP.md` alone. `zygos mission dashboard` no longer fails on a count of 4294967295.
- `eval/campaign.py` reads every string escape a zon file may hold, such as `\n` in a `.command`.

## [8.5.0] - 2026-12-24

### Added

- Loop progress is visible (issue #59). Every finished iteration of a task loop and pass of a pass loop is a `loop_iteration` trace event (`loop`, `iteration`, `task` or `new_keys` and `dry_streak`, `outcome`: `pass`, `revise`, `gate_failed`, `new` or `dry`), and `loop_end` says why it stopped (`passed`, `dry` or `cap`) and after how many. The first trace event, `pipeline`, adds the loop table as `loops`. `zygos mission trace` prints them, the terminal view shows the last finished iteration of each running loop against its cap, and `--format agui` and `html` carry them as `zygos.loop_iteration` and `zygos.loop_end`. `zygos mission dashboard` adds the current pass, dry count and iteration of a running mission. `<planning>/loops/<id>.jsonl` gets one line per iteration or pass with the deciding step, its exit code or verdict, and the tokens it cost; a fresh start removes the file, and failing to write it never changes the mission. A mission without loops writes the trace and `mission.json` it always wrote.
- The reply of `zygos::turns::run` carries `usage` (`input_tokens`, `output_tokens`), totalled over the turn's steps.
- `eval/campaign.py` and the Harbor adapter read configs with `.loop`, `.command` and `.artifact`. The loop table is part of a campaign arm's identity and is checked against the trace.

## [8.4.0] - 2026-12-23

### Added

- A mission with loops resumes (issue #59). `mission.json` now saves the loop table and the progress in it (iteration, pass count, dry count), so `zygos mission resume` and a start request with `"resume":true` continue in the same iteration and pass, also at the approval gate. The `loop_resume` refusal is gone. A resume whose loops differ from the saved ones is refused with `pipeline_changed`, and so is a loop mission saved by 8.2.0 or 8.3.0, which did not save its loops. Loop state that cannot be read makes the file corrupt instead of restarting the count. Each line of `<planning>/loops/<id>/seen.txt` starts with the number of the pass that found the key, so a process killed at the end of a pass does not count that pass as dry when it resumes. A mission without loops writes the same `mission.json` as before.

## [8.3.0] - 2026-12-22

### Added

- Pass loops in `.steps` (issue #59). A `.{ .loop = .{ .id, .over = .pass, .until = .{ .dry = .{ .ledger, .key, .rounds } }, .max_iterations, .on_cap, .steps = .{ ... } } }` entry repeats its body until it stops finding anything new. After each pass the driver reads the ledger (JSONL in the workspace) and counts the `.key` values it has not seen before, which it keeps in `<planning>/loops/<id>/seen.txt`; a key stays seen after its row is deleted, and rows already in the ledger when the mission starts never count as new. `.rounds` passes in a row with no new key end the loop. A missing ledger is empty. A row that is not a JSON object with a non-blank string under `.key`, or a ledger that cannot be read, is never dry: it resets the count and its text goes to the next pass's planner. After `.max_iterations` passes `.on_cap` applies: `.proceed` goes on to the next step, `.escalate` ends the mission `failed` (`escalated`), and `.replan` returns to the planner before the loop and starts again from pass 1. A pass loop may hold task loops. Its planner sees `PLAN.md` and `LOOP.md` from earlier passes and may return `{"tasks":[]}`, which gives a pass with no executor turn; every other planner still needs 1 to 32 tasks. `LOOP.md` gets one line per pass and one when the loop ends. The `executor` after the loop gets one integration task listing the files of every task loop inside it.

### Changed

- A pipeline with loops is refused at boot when a pass loop lies between a check or verifier and its rework target (`<path>: rework target across a pass loop`), or after the last executor (`steps: last executor before a pass loop`). Pass loops did not run before this version, so no running pipeline is affected.
- A failed artifact gate on a file that does not exist says `is missing` instead of `is missing or unreadable (NotFound)`.

## [8.2.0] - 2026-12-15

### Added

- Task loops in `.steps` (issue #59). A `.{ .loop = .{ .id, .over = .task, .max_iterations, .on_cap, .steps = .{ ... } } }` entry runs its body once per task: the executor works on that task only, then the body's gates judge it. A gate is a `.command` step or an `.artifact` step (`.{ .id, .artifact = .{ .path = "notes/q{task}.md", .pred = .exists | .{ .min_lines = n } | .{ .min_rows = n } } }`, where `{task}` is the 1-based task index, so each task needs its own file). A `reviewer` step after the first gate reads the task, the gate output and the task's file paths with read-only tools (`read_file`, `grep`, `glob` from the mission's own list) and answers `{"verdict":"accept"|"revise","reason","must_fix"}`; only `accept` passes, and a reply that does not parse counts as `revise`. A task is done only when every gate passes and the reviewer accepts. A failed gate or a revise sends its output (the last 200 lines, or the reason and `must_fix`) to the next iteration; it does not rework and does not count toward `fail_threshold`. After `.max_iterations` failed iterations on one task, `.on_cap` applies: `.escalate` ends the mission `failed` (`escalated`), `.replan` marks the task capped and sends the cursor to the planner before the loop with the last feedback (the new plan follows the capped task, so `{task}` never reuses a file), and `.proceed` marks the task capped (`- [~]` in `PLAN.md`, `"capped":true` in `mission.json`, not counted as done) and moves on. Each finished task is recorded in `LOOP.md`, and every attempt in `EXEC.md` as `## Task <n>: <task> (loop <id>, iteration <k>)`; a step after the loop reads both, not the gate output of each attempt, and a later executor's plan shows a capped task as `[capped]`. Under the `recall` strategy a reviewer gets no recalled excerpts, which carry executor replies. An `executor` after the loop gets one integration task naming the objective, `LOOP.md` and the loop's files. A verify failure or gate denial whose target is inside a top-level task loop re-enters at the loop's start, so the fix runs through the loop's gates. A command gate in a loop sees `ZYGOS_LOOP_ID`, `ZYGOS_LOOP_ITERATION` and `ZYGOS_TASK_INDEX`. An artifact gate is not a role turn. A pipeline without loops runs, travels and persists as before.
- Pass loops (`.over = .pass`) parse and are checked at boot but still refuse the start (`<path>: pass loops are not run by this build`). A start request with `"resume":true` whose steps carry a loop is refused with `loop_resume`, because loop progress is not saved yet.

## [8.1.8] - 2026-12-04

### Fixed

- A broken reply event now fails the provider call instead of being skipped. Before, an unreadable event that belonged to the reply (a `text_delta` without text, a block start without an index, a chat chunk that is not valid JSON, a tool-call fragment that is missing) was dropped, so the reply came back with a hole: lost text, or a tool call whose remaining fragments still formed valid JSON that said something else. Now the call fails. Before any output it fails at once, is not asked again on the same model, and the router moves to the next rung. After output reached the live view the turn ends `{"stop":"failed","error":"stream_broken"}`, with a router or without, because another rung would show the text again; the partial reply is not kept in the transcript. A mission role that ends this way reports `<role> turn stopped: failed (stream_broken)`, and any failed role turn now names the turn's error. A chat tool call with no `index` counts as broken, and so does a chunk whose `choices` is not an array or whose `delta` is not an object, and a tool call whose `tool_calls` is not an array, whose `id` or `function.name` is not a string, whose `function` is not an object, or whose `function.arguments` is present and not a string (before, such a field was dropped and the call dispatched with changed arguments); an explicit `null` for those fields counts as absent. A named Anthropic reply event with an empty payload is broken, not framing. A chat chunk with `"error": null` is now read as a normal chunk, not as an API error. The provider smoke programs now fail on a `stream_broken` reply. Cut streams, idle cuts, mid-stream `error` events and oversized streams behave as before.
- These are still ignored, never broken: `retry:` and `id:` frames, a data-less `event: ping`, an empty `data:` frame, chat payloads that are JSON but not an object, Anthropic server tool blocks (`server_tool_use`, `web_search_tool_result`) with their input deltas, `citations_delta` and other unknown deltas, and an unreadable `content_block_stop`. An unreadable `error` event is an API error, and a `message_start` without `id` or `model` keeps its usage.

## [8.1.7] - 2026-12-04

### Fixed

- Transcript and AG-UI redaction now hides the value of a secret-named quoted JSON key when a line break sits between the key and the value (`"password":` and then `"hunter2hunter2"` on its own line, also with CRLF or `\n` escapes inside a serialized tool reply, and keys with spaces such as `"API Key"`), and when the key is quoted one to three escape levels deep (`\\\"password\\\":\\\"...\\\"`, a payload serialized up to three times). A pair at the top level or one the parser rejects (a tool output cut by the clip) is covered too: where the older rule finds no match, a value cut off at the end of the input is hidden up to the end or up to the `…[N bytes total]` suffix, and so is a value the clip cut right after its closing quote, after its comma, or inside the escape that follows. Before, those pairs reached the transcript and the AG-UI projection in clear. The pair must stand like JSON: after a `{`, after a `}` or `]` and a `,`, or after a `,` that follows a member value, meaning a string, a whole JSON number, `true`, `false` or `null` that itself comes after a `:` (so `Pick 1, 2,` and `updated: 2026-12-04,` in prose do not count), and before a `}`, a `,` and the next quote, or the end of the input. Where the pair crosses a line break, sits in a serialized payload or is cut off, the whole key is read (`"db/password"`, `"API Key"`), and a value is measured by what its escapes decode to (`\u00e9` is two bytes, a surrogate pair four), so a 7-byte `C:\tmp\` that the older rule keeps stays kept, and a value before the pair that ends in many literal backslashes no longer hides the next secret. A value that holds a name the older rule matches (`"keep this token:"`), and a key that does (`"secret:production_db"`; not on one line at depth 0), are masked together with the value and the text that match swallows, not left in clear. A key is decoded before its name is checked (`\t`, a `\u` escape after literal backslashes), and a value of literal backslashes and an outer `\u` escape is measured by what it decodes to. A key may end in literal backslashes, and a line break written at a shallower level ends the key, so prose in a serialized payload that merely contains `password` is not taken for a key. YAML (`api_key:` and a value on the next line, a block scalar), prose that mentions `"password":` and a pair at the very start of the input with no `{` or `,` before it are left as they were. Depth 4 and deeper, a `\u000a` line break and single-quoted keys are not covered. A secret-looking name such as `keyboard` inside real JSON is masked, as the older rule already did on one line, and a pair cut in the middle of an object is masked to the end of the input.

## [8.1.6] - 2026-12-04

### Fixed

- `grep` that hits its time limit after printing some matches now returns those matches, followed by `[... grep timed out after N s; the matches above are the ones found so far and the list may be incomplete; narrow "path" or "include" ...]`. Before, the matches were thrown away and the reply was only the timeout error, which is still the reply when grep had found nothing yet. A record the deadline cut in half is dropped, never shown (except a line longer than a shown line, which comes back cut, so a one-line file past the 1 MiB output cap still returns its match with the size note; a capped run with nothing to show reports the cap, not "No matches"), and grep now runs with `--line-buffered` so it flushes each line; matches it had not yet flushed can still be missing. Errors grep reported come before the timeout note.
- On Linux the `grep` child's address space is capped at 1 GiB, best effort and never above a limit already in force, so a runaway allocation fails inside the child. A grep that dies with `memory exhausted`, `out of memory` or `cannot allocate memory` (judged on the message part of the diagnostic, so a file named like one is not mistaken) and no match now answers `grep failed: grep: memory exhausted (grep ran out of memory; use a simpler pattern or narrow "path" or "include")`, and with matches it keeps them and adds the usual error note. macOS does not enforce the limit reliably, so nothing is capped there beyond the time limit and the 1 MiB output read. On Linux one huge line can reach the cap and end a recursive search early.
- A file name that contains a newline is now shown as one path, with the newline written `\n`, by `grep` and `glob`, also when the workspace root itself holds a newline. Before, it printed as two lines, so the second half looked like a separate path. `grep` now runs with `--null`, and its stdout is read as strict `PATH\0LINE:TEXT\n` records; a stdout line that is not one (old GNU grep's `Binary file X matches`) is kept as a note. Its stderr has its own pipe, so a `grep:` diagnostic can no longer be taken for, or swallow part of, a match, and a diagnostic that names a file with a newline is one error, not a match.

## [8.1.5] - 2026-12-03

### Fixed

The bash risk classifier let these commands through without a prompt. Each now classifies as destructive, so it asks under the built-in seed. A `.policy` rule with `.risk = .destructive` matches them too and gives its own verdict: it prompts when that verdict is `.ask`, and allows or denies when it is `.allow` or `.deny`.

- `git -c KEY=VALUE` and `git --config-env KEY=ENVVAR` with a key that runs a command: `core.fsmonitor`, `core.sshCommand`, `core.pager`, `core.editor`, `sequence.editor`, `diff.external`, `diff.*.command`, `merge.*.driver`, `filter.*.clean`, `filter.*.smudge`, `filter.*.process`, `credential.helper`, `credential.*.helper`, and any `alias.*`. Keys compare ignoring case. Values that run nothing still go through without a prompt: `core.pager` set to `cat`, `/bin/cat`, `/usr/bin/cat`, nothing, `less` (also `/bin/less`, `/usr/bin/less`) or `less` with plain `-` flags (`less -FRX`), an empty `filter.*.clean`, `filter.*.smudge` or `filter.*.process`, `core.editor` or `sequence.editor` set to `true` or `:`, `core.fsmonitor` set to a boolean (`true`, `false`, `yes`, `no`, `on`, `off`, `1`, `0`) or nothing, an empty `credential.helper` or `credential.*.helper`, and keys such as `user.name`. `git clone -c KEY=VALUE`, `--config KEY=VALUE` and `--config=KEY=VALUE` are judged the same way.
- `cp`, `rsync` and `scp` of a `.git` directory into the workspace (`cp -r ../x/.git .`, `rsync -a src/.git ./`, `scp -r host:repo/.git .`), including with trailing `/.` components (`cp -a repo/.git/. backup/`) or a glob that could expand to `.git` (`cp -r ../tmpl/.git* .`; a bracket expression is read as one character with ranges, `!`/`^` negation and POSIX classes, so `.[!g]*` and `.[a-f]*` do not ask while `.[[:alpha:]]*` and `.[!.]*` do; an unknown class, an unclosed bracket or a range that ends in a class asks). The `host:` prefix is read on `rsync` and `scp` sources only (also `host::`, `[::1]:` and `user@[2001:db8::1]:`); `cp -a 'snapshot:.git' backup/` is a local name and does not ask. Copying the workspace's own `.git` (`cp -r .git .git.bak`) does not ask. Braces in the source are literal text, so `cp src/{foo,bar}.{c,h} lib/` and `cp "${NAME}.${EXT}" out/` do not ask. `rsync -n`, `--dry-run` and `--list-only` skip only this `.git` source check; the destination and the files rsync writes (`--log-file`, `--write-batch`) are still judged. The argument of `cp -S` or `--suffix` is not taken for a source.
- `cd DIR; CMD` and `cd DIR` followed by a newline: the line also asks when CMD would delete or write outside the workspace (or delete a bare glob) if the `cd` failed (`cd sub; rm -rf ../x`), and when a later `cd` piece redirects outside from the original directory (`cd build; cd artifacts > ../cd.log`). `command cd` and `builtin cd` count as `cd` (`command -v cd` is a lookup and does not). `cd DIR && CMD` is unchanged.
- `tar -C DIR`, `--directory DIR` and `--cd DIR` that point outside the workspace or into `.git` when `tar` extracts, including `tar xzf a.tgz -C /opt`. `tar -x` with no `-C` is unchanged, and so is `tar` that creates, lists, appends, updates or compares (`tar -czf out.tgz -C /tmp/build .`, `tar -df out.tar -C /tmp/build`), where `-C` names a source directory. Extracting to stdout (`tar -xOf a.tar -C /tmp f`) and unambiguous long-mode abbreviations (`tar --cre -f out.tar -C /tmp .`) are read the same way.
- `scp` to a remote destination (`host:path`, `user@host:path`), and `scp` to a local destination outside the workspace or in `.git`.
- `sort -o FILE`, `sort --output FILE`, `time -o FILE` and the output operand of `uniq IN OUT`, when the file is outside the workspace or in `.git`.
- `git rm -r .` and other `git rm` with a whole-tree pathspec (`git rm --cached`, `git rm --dry-run` and `git rm -n` are unchanged), and `rm -rf */*` (a run of bare globs from the workspace root).
- `ash`, `mksh`, `tcsh`, `csh`, `yash` and `posh` run with `-c`, with `-s`, or reading a script from stdin, like `bash` and `sh` already did. `csh -f script.csh`, `tcsh -f script.csh` and `bash -f script.sh` run a named script file and are left alone, like `bash script.sh`.

## [8.1.4] - 2026-12-03

### Fixed

- A bus call whose request the protocol refuses (for example JSON nested past 128 levels) now answers `invalid_frame`. Before, it was reported as `out_of_memory`.
- An MCP tool whose input schema is nested more than 120 levels deep is now refused when the server's tool list is read, with a log line naming the tool, and the server is refused like any other bad tool list. Before, wrapping could push an accepted schema of 121 to 128 levels past the frame limit, so it could fail later, once zygos had wrapped it in a request.
- The mission escalation detail for failed verification now reads `verify or check failed N times; last: <reason>`. Before, it said `consecutive`, but check failures count too and only a passing verifier resets the count.
- A built-in function supplied by an embedder whose result is nested more than 120 levels deep now answers `builtin_failed`. Before, the deep value skipped the depth check on its way back out, and a result past 256 levels aborted the process.
- Escalation details now say `1 time` instead of `1 times`, and the check-failure detail says `1 failure` instead of `1 failures`, when `fail_threshold` is 1.

## [8.1.3] - 2026-12-03

### Fixed

- Secret redaction in transcripts and the AG-UI output: a quoted JSON key spelled with `\uXXXX` escapes (for example `"to\u006ben"`) is now treated as the secret name it spells, so its quoted value on the same line is redacted. A value that was cut short at an escaped backslash is now redacted to its real closing quote. Nothing else changes.
- A transcript file is no longer written through a symlink, and a FIFO or other non-regular file at the path gets no writes (before, a FIFO there hung the turn). In those cases the transcript is silently not written, like any other unwritable path. Reading a transcript refuses a symlink or non-regular file too. A transcript file that already existed with a wider mode than 0600 is narrowed to the owner's read/write bits (at most 0600) before it is appended to.

## [8.1.2] - 2026-12-03

### Fixed

- JSON nested deeper than 128 levels is now refused cleanly instead of crashing the process. Before, such a value parsed fine and then crashed the writer when it was sent back out (std.json writes at most 256 levels). A worker frame, a provider reply or stream event, an MCP server reply or client line, and JSON carried inside a tool result now fail like any other invalid input: the provider call fails and the turn ends `failed`, a streamed tool call is flagged invalid and not run, the MCP gateway answers a parse error, and output trimming leaves the text as it was.

## [8.1.1] - 2026-12-03

### Fixed

- A mission that escalates because the executor kept being stopped now gives the total in its `detail`, `executor stopped N times on task M; last stop: <cause>`, and names the last stop's cause (`step budget exhausted` or `repeated the same tool call`). Before, it always said `executor step budget exhausted`, even after repeat stops.

## [8.1.0] - 2026-12-03

### Added

- A mission's executor can search the workspace with two read-only tools, bus functions `zygos::files::grep` and `zygos::files::glob` under the model-facing names `grep` and `glob`. `glob {pattern, path?}` lists regular files, sorted, one workspace-relative path per line, for a pattern such as `src/**/*.zig` (`*` and `?` never cross `/`, `**` matches any number of directories, `[abc]` and `[!abc]` sets); it is a pure walk that skips `.git`, follows no symbolic link and lists none, and stops at 300 paths with `[... N more not shown ...]`. `grep {pattern, path?, include?, ignore_case?}` runs the system grep directly, with no shell, as `grep -rnIEH [-i] -D skip [--include=GLOB] --exclude-dir=.[gG][iI][tT] --exclude=.[gG][iI][tT] -e PATTERN -- PATH`, in the workspace, with the bash tool's scrubbed environment, a 30 s limit (or the shorter shell limit) and its output cap. `path` is held to the same containment as `read_file` (lexical escapes and symbolic links that lead out are refused, and `-r` does not follow links met while walking). A result line is `path:line:text` relative to the workspace root; the reply is cut at 200 lines, 48 KiB, or 500 bytes a line, with a note saying what was left out. `-D skip` keeps grep from opening a FIFO, socket or device in the tree, and a `path` that is not a regular file or directory, or that lies inside `.git`, is refused (for `glob` too), as is a newline in `pattern` or `include`. `include` is refused when it contains `/` or `{` (it matches base names only). `.git` is skipped as a file or a directory in any letter case. A no-match reply still carries grep's own diagnostics (a permission error, say). A present `path`, `include`, `pattern` or `ignore_case` of the wrong JSON type is refused, not treated as omitted (null counts as omitted), and `glob` descends only into directories its pattern can still reach, so `*.md` never walks `node_modules`. No match is a normal result, a bad regular expression is an error with grep's message. Both go through the policy check like every tool, and the built-in executor prompt names them. `zygos task run` and its `zygos::tools::*` functions are unchanged. Spec: `docs/specs/file-tools.md`, "grep and glob".
- Upgrade note: a `.policy` written before 8.1.0 does not list `grep` and `glob`, so it denies them, even when it allows `zygos::tools::*` (they live in `zygos::files::`). Nothing that worked stops working; add a rule for each (or `*`, or `zygos::files::*`) to use them. `grep` and `glob` match existing rules like any tool: `zygos::files::*`, `*` or a matching name wildcard (`gr*`, `gl*`) applies to them, and the first rule that matches decides the verdict (allow, ask or deny); a `.policy` with no matching rule denies them. Without a `.policy` the seed allows both, after the destructive-bash ask rule, which stays first.

### Changed

- A name glob in an existing `.policy` is matched against the model-facing names, so a rule written for something else now also allows the new tools: `gr*` (meant for an MCP tool such as `grafana_query`) allows `grep`, and `gl*` allows `glob`. Review your rules. The new tools only read the workspace, and `bash`, if you allow it, already can. This widens what an existing rule allows but breaks no contract, so it is a note here and not a major bump (7.0.0 was one for another reason: the old `zygos::tools::*` rules stopped allowing tools that had worked). An MCP tool cannot collide with the new names, since its model-facing name is always `<server>_<tool>`.

## [8.0.0] - 2026-12-03

### Added

- A `.policy` rule can match on what a bash command does. `.{ .tool = "bash", .risk = .destructive, .verdict = .ask }` matches only a bash call whose command writes or deletes outside the workspace, is on the short irreversible list (`dd`, `shred`, `mkfs*`, `sudo`, `doas`, `git push --force`, `git reset --hard`, `git clean`, `rm` of the workspace root or `.git`), or cannot be read (`eval`, `$(...)`, backticks, `sh -c`, piping into `sh`, an unbalanced quote). Quoted text is not a command: `echo "rm -rf /"` is safe, `ls; rm -rf /` is not. A rule without `.risk` matches as before, `.risk` on a rule that cannot match bash refuses the config, and the trace's `policy` line shows `?destructive`. The check is lexical, so a path is outside when it is absolute or climbs out with `..`; it is a prompt aid, not a sandbox. The built-in default that uses it is in Breaking. See `docs/specs/command-risk.md` and `docs/specs/policy-config.md`.

### Breaking

- With no `.policy`, a destructive bash command now asks first. The built-in seed starts with `.{ .tool = "bash", .risk = .destructive, .verdict = .ask }` and allows everything else as before. An ask waits `ZYGOS_APPROVAL_TIMEOUT_MS` (default 300 s) and then counts as a denial, so an unattended run (cron, a campaign) that reaches a destructive command waits and is refused; ship a `.policy` for it. A run with piped stdin is not unattended: the console loop (`consoleLoop` in `src/cli/mission.zig`) answers each ask with the next stdin line, so a `y` meant for the completion gate can approve a destructive command instead. `.policy = .{ .{ .tool = "*", .verdict = .allow } }` restores the old behavior. `zygos task run` keeps its fixed `benchRules()` allowlist.

## [7.3.0] - 2026-12-03

### Added

- A `.steps` entry with `.command` is a check that can fail the mission: `.{ .id = "check", .command = "zig build test" }`. It runs the command once in the workspace (the same shell as `bash`: `/bin/sh -c`, the workspace as cwd, scrubbed environment, output cut at 1 MiB), calls no model, and counts no role turn. Exit 0 goes to the next step. Any other exit, a command that is not found, a command that cannot start, or one past its time limit is a failure: the cursor returns to the last executor before the check, with one fix task carrying the last 200 lines of the output. A failed check counts with verify failures toward `fail_threshold`, so a check that never passes ends the mission `failed` (stop `escalated`) and never reaches the gate. The time limit is 10 minutes, or `.timeout_ms` (1 to 3 600 000). The fix task carries at most 32 KiB of those 200 lines. A check must come after an executor (`steps[i]: command before any executor` refuses boot otherwise): there is no earlier executor to send a failure to, and sending it to a later one would let a failing check reach the gate. A check also cannot follow a verifier with no executor between them (`steps[i]: command after a verifier with no executor between`): the verifier's pass would reset the failure count and a check that always fails would never escalate.
- Every run saves its output to `step-<id>-<n>.md` (for the example, `step-check-1.md`), which every later step reads, the verifier included. The command and the output are redacted like the trace before they are saved or sent to a model.
- The command is the operator's, from `zygos.zon`: it runs with no policy call and no approval ask, it is not jailed, and no model can change it. `.command` next to `.definition` or `.tools`, before any executor, on a known role id (`executor`, `verifier`, ...), blank, or with a bad `.timeout_ms` refuses boot (exit 2), as does any unknown key in a step, so a misspelled `.comand` cannot silently skip the check.
- The pin: `mission.json` records the sha256 of each command (`command_sha256`, never the text), and a resume whose command changed is refused with `pipeline_changed`. A file without command steps is written exactly as before. `.timeout_ms` is not pinned.
- Output with invalid UTF-8 no longer hides the exit code (the bad bytes become U+FFFD). A check has its own bus timeout (its limit plus a margin), so `ZYGOS_INVOKE_TIMEOUT_MS` cannot answer while it runs; abort waits for it to end. An operator steer taken at a check rides the next role turn. The shell wrapper now closes its parenthesis on a new line, so a trailing `# comment` in a command (also for `bash`) no longer breaks it.
- A new bus function `zygos::checks::run` (`{"command","timeout_ms"}`), registered by the tools worker, runs it. It is in no tool list. Spec: `docs/specs/mission.md`, "Command steps".

## [7.2.0] - 2026-12-03

### Changed

- A mission role turn now has 60 model steps by default (`ZYGOS_ROLE_MAX_STEPS`, was 24). `zygos task run --step-cap` (1..32) keeps the cap it is given, and the Harbor adapter still defaults to 24 and caps at 32, so benchmark runs never see 60 (unchanged on purpose: benchmarks are parked). The token budget still caps the total and is checked before every step as before.
- The pacing rules below (the steps-left note, the repeat nudge and stop) live in the turn driver, so they also apply to `zygos task run`, which shares it; only its step cap stays as passed.
- The model is told when the end is near. After the step that leaves 5 steps, the next results carry a trailing text block, once per turn: `5 steps left. Finish and check your work.` (none when the cap is 5 or less).
- A model that keeps making the same call is told so, and then stopped. The same tool calls with the same results, step after step (identical input, identical raw result text, compared by a 64-bit hash of the exact bytes; a reply with several calls counts as one step), get `You have run this N times with the same result. Try something else.` on the 3rd to 5th run. On the 6th the turn ends as `max_steps`, like running out of steps, but its reply and its `turn_end` trace event carry `"cause":"repeat"`, and a mission retries the task with "the previous attempt repeated the same tool call 6 times with the same result; try a different approach" instead of the out-of-steps feedback. A different result, `raw:true`, or another `output_recall` offset is not a repeat; retries and cut-off continues do not count; a step with a malformed call, or one the operator steered, is never part of a repeat. Inputs are compared after re-serialization, and results by a 64-bit hash of their exact bytes, so output with timings ("in 0.53s") is not caught. See `docs/specs/turn.md`, "Pacing".

## [7.1.0] - 2026-12-02

### Changed

- The mission executor's built-in prompt (`src/worker/mission/agents/executor.md`) is now a working prompt instead of two sentences: read before changing (`read_file` with `offset`/`limit`, `rg`/`grep` in `bash`), change with `edit_file`, create with `write_file`, run the tests or build after a change, read the error and change something before retrying a failed command, never sleep or wait, use `output_recall` (when the marker names an id) instead of re-running a shortened command, use `web_search`/`web_fetch` only for outside information, and stop with a summary of what changed and how it was checked. It still says `bash` runs in the workspace and does not claim a sandbox. A step with its own `.definition` (or a `role-executor.md` artifact) replaces this prompt, and MCP tools are not described in it. A test fails if the prompt does not name every built-in tool in `policy_config.base_offered`.

## [7.0.0] - 2026-12-02

### Breaking

- **An existing `.policy` must list `read_file`, `write_file` and `edit_file` (or `*`, or `zygos::files::*`)** to allow them. A `.policy` replaces the seed and a tool it does not list is denied, and the three tools live outside the `zygos::tools::` namespace, so a rule such as `zygos::tools::*` that allowed everything before does not allow them. A name glob in an existing `.policy` matches the model-facing names, so one written for something else (`write_*`, for an MCP tool `write_log`) now also allows `write_file`: review your rules. Without a `.policy` the seed allows all three. A rule naming the old bus ids `zygos::tools::read_file` or `zygos::tools::write_file` refuses the boot (exit 2) as matching no offered tool: name the tool (`read_file`) instead. An MCP tool whose model-facing name is `read_file`, `write_file` or `edit_file` (for example server `read` with tool `file`) now collides with the built-in and refuses the boot; rename the server.

### Added

- A mission's executor now has file tools, bus functions `zygos::files::read_file`, `zygos::files::write_file` and `zygos::files::edit_file` under the model-facing names `read_file`, `write_file` and `edit_file`. `read_file` returns numbered lines (`cat -n` style: number, tab, text) and takes `offset` (1-based line) and `limit` (lines); the default is the first 300 lines, so a default read fits the output trim's line budget (very long lines can still exceed its byte cap), and a reply that stops early ends with `[... N more lines; continue with offset=K ...]`. A line over 2000 bytes is cut and marked with the real cut size, and a binary or non-UTF-8 file is refused. `edit_file {path, old, new, replace_all?}` replaces an exact piece of text: an `old` that is missing or that appears more than once without `replace_all` is refused with the number of matches (`"timeout = 5" appears 3 times in src/app.py. Add surrounding lines to "old", or set replace_all.`), as are an empty or unchanged `old`, a missing file (use `write_file`) and a binary file. `old` and `new` are matched and written in the file's line-ending style (a CRLF file stays CRLF; a change that only differs in line endings reports "No change"). It writes a temp file next to the original with the original mode and renames it over, so a failed write leaves the file as it was. `write_file` is for new files. Each tool's description says when to prefer it to `bash`. The verifier is not offered them.
- The mission file tools are stricter than the bench's lexical path rule: a path whose symbolic links lead outside the workspace is refused (`path resolves outside the workspace`, also for a new file under a linked directory and for a dangling link), and a FIFO, device or directory is refused (`not a regular file`) instead of blocking the run. A symlink that stays inside the workspace works, and `edit_file` edits its target. `Workspace.resolve` is unchanged.
- The output trim treats a numbered read as a read: the head and tail are exact, and when a read is longer than the trim budget the marker names the first elided line and a window that fits (`elided lines 121-1920 (1800 lines, ...); read them with offset=121 limit=200`). A numbered read is never collapsed as a lockfile (the collapse parses the file's own text). `edit_file` clears the trim's dedup cache like `write_file`; a `"raw":true` call is not cleared, as for `write_file`.
- Mission `write_file` and `edit_file` refuse to change files under the planning root when it is inside the workspace (the default `./.planning`), so the executor cannot approve its own gate through `control.jsonl` with them; `read_file` still reads it, and bash still can write it. In queue mode every item's folder (`<base>-<mission id>`, plus `-<stamp>` with `--run-stamp`; one stamp for the whole queue, not one per item) is created and protected exactly before the first item runs, so an earlier item cannot seed a later item's `mission.json` or `control.jsonl`. A protected folder must exist: if one cannot be created or made real, the mission refuses to start (exit 2). A symlinked `--planning`, a trailing slash, `.` or `//` in it, and another letter case on a case-insensitive volume all name the same protected folder. A path with a NUL byte is refused, and `read_file` on a file without read permission says `permission denied`.
- `zygos task run` is unchanged: its tools, prompt, function ids (`zygos::tools::read_file`, `zygos::tools::write_file`), and `read_file` output are byte-identical (the bench `read_file` ignores `offset` and `limit`). Spec: `docs/specs/file-tools.md`; note in `docs/adr/001-bench-allowlist.md`.

## [6.2.0] - 2026-12-02

### Added

- Every role turn of a mission now keeps its full transcript in `<planning>/transcripts/<turn_id>.jsonl`, with turn ids like `t003-executor` (the third role turn; the number is the `role_turn` of the `role_start` event). One JSON line per record: the system prompt and tool list, every message the model was sent, each reply, tool results as the model saw them (with the recall id of the full text when the output trim shortened one), a note when a cut-off was continued, and a line each time history compression rewrote old results (the file keeps each message as first sent). Lines are written as the turn goes, so a killed run leaves them. Every string in a line, including JSON nested inside a tool result, is scrubbed with the AG-UI redaction rules on its decoded text (quoted values, `password` fields and the like); the folder is 0700 and the files 0600. At most 8 MiB per file (a resumed turn counts what is already there, and a file already full gets no second `truncated` line), after which a `truncated` line replaces the rest. Tool output that is not UTF-8 is redacted too. `events.jsonl` still clips long payloads. `zygos task run` writes none. See `docs/specs/trace.md`, "Transcripts".
- `zygos mission trace <planning-dir> --transcript <turn_id>` prints one, with terminal controls removed. An unknown or malformed id prints the error and exits 2; the flag cannot be combined with `--format`.
- The turn request on the bus gains an optional `transcript_path`; a request without it writes nothing.

## [6.1.0] - 2026-12-02

### Added

- A provider that says "try again" is asked again before the run moves on. HTTP 429, 500, 502, 503 and 529, and a connection that drops before any output, are retried on the same model up to 3 times, after 2 s, 8 s and 30 s. A `Retry-After` header (seconds or an HTTP date) replaces the wait and is capped at 60 s. Only when the retries are used up does the router move to the next model, and without a router the turn fails as before. Never retried: 400, 401, 403 and every other status; the too-long refusal, which keeps its own single shrink-and-resend; a stream that already showed anything live; a provider that went silent and was cut off by the idle timeout. A retry is started only when its wait plus 5 s still fits the turn's wall clock (`--timeout-ms` of `zygos task run`); otherwise the call fails at once. A drop is only a real connection failure (not a redirect or a bad head), and a 200 that is not an event stream is not retried. Anything already shown live (text, thinking, a tool call) ends the retries. An abort is not seen until the retries end: up to three waits of at most 60 s each, plus the attempts. See `docs/specs/retry.md`.
- New trace event `provider_retry` (`turn_id`, `step`, `provider`, `model`, `try`, `status`, `wait_ms`), one per retry, written when the call returns; `zygos mission trace`, the TUI log and the AG-UI projection (`zygos.provider_retry`) show it. `attempt` on the `step` event is still the router rung. A call that ran out of retries writes none; the log has `[retry] (warn)` lines.
- The provider reply on the bus gains an optional `retries` array (`{status, wait_ms}`), and the turn's provider request an optional `retry_budget_ms` (the wall clock left). Workers that do not send or read them behave as before.

## [6.0.0] - 2026-12-02

### Breaking

- A `[[providers]]` row without `max_tokens` is refused at start, and the error names the row, in `zygos mission` and `zygos task run` alike (`line N: provider "<name>": provider missing 'max_tokens' ...`). Until now a row without it quietly got 1024, which cut long replies off mid-file. Fix: add `max_tokens = N` to each `[[providers]]` row of your providers file (`~/.agents/providers.toml` or `AI_PROVIDERS_CONFIG`). Pick the model's output limit; 8192 is the value the recorded benchmark runs used. The in-repo examples, e2e fixtures and the Harbor agent's catalogs carry it. A direct provider call (`zygos::provider::openai::messages` and the like) that names no `max_tokens` while the instance has none now fails instead of sending 1024.

### Changed

- A reply cut off at the output limit no longer ends the run. The text that arrived is kept, the half-written tool call is dropped (it is never run), and the model gets one message: `Your last reply was cut off at the output limit, so the tool call in it was not run.` / `Continue from where you stopped. If you were writing a large file, write it in smaller pieces.` (without the first clause's tail when no call was lost). A third cut-off in a row stops the turn as `max_tokens` as before, and so does a cut-off on the last step the turn may take; the note joins the last user message so roles keep alternating; a reply that is not cut off resets the count. A role turn in a mission fails on `max_tokens` only after those three. The next `step` trace event carries `"retry":"cut_off"`.
- A tool call whose arguments are not valid JSON (or not an object) no longer ends the turn as `unknown_provider_stop`. The model gets an error result naming the tool (`... the arguments for "bash" were not valid JSON, so the call was not run ...`) and the turn continues. When the call was cut short the error also says to write large files in smaller pieces. The call is never run; other calls in the same reply are. It is traced as a call and its error result, and counts as a step.
- The provider reply shape on the bus gains two optional fields next to `content`: `dropped_tool_calls` (count) and `invalid_tool_calls` (array of `{id, why}`). Workers that do not send them behave as before.

## [5.10.0] - 2026-11-30

### Added

- History compression in a long turn. Every model step re-sends the whole conversation, so old tool results dominate the input bill, and a conversation that outgrows the model is refused by the provider. When the conversation crosses 400 KiB (about 100k tokens), the oldest tool results are replaced by their first 10 and last 10 lines (or first and last 1 KiB for text with few lines) and a marker, `[... zygos: older output removed (48112 bytes in all). Use output_recall id=r7 to read it again ...]`, until it is under 200 KiB. This happens in one jump, not a little on every step, and a shortened result is never changed again, so the provider's cached prefix stays valid between jumps. Never shortened: the system prompt, the task, assistant messages, tool calls, `is_error` results (a denied or failed tool call; a command that ran and exited non-zero is ordinary output), results under 2 KiB, `output_recall` replies, a result the output trim changed but could not give a recall id (recall would not return what the tool printed), structured JSON results with no text field (a search's `{"results":[...]}`), and the results of the last 3 steps. A tool's `{"exit_code":..,"output":".."}` reply keeps its shape; only the text inside is cut, and `output_recall` returns that text with its real line numbers. A result the output trim already shortened keeps its id (passed as data by the trim worker, never read out of text a tool wrote); others are stored under a new one. When a jump cannot get under 200 KiB (the bulk is `is_error` results, structured results or the kept steps), the next jump waits until the conversation has grown by another 200 KiB, so it is not rewritten on every step. It happens only where the model has `output_recall`: in a mission whose policy allows it. `zygos task run` and a mission without `output_recall` keep the whole history. No model is involved. `read_file` results are shortened like any other (recall brings them back).
- A provider that refuses a request as too long (HTTP 413, or 400 with Anthropic's `prompt is too long` / `request_too_large` / `exceed context limit`, OpenAI's `context_length_exceeded` / `maximum context length`) no longer ends the run as a generic API error. The turn shortens every eligible old result at once (all but the last 3 steps), then sends the same step again, once. A second refusal, or nothing left to shorten, stops the turn with `context_too_long`. The refused call is not a step. With a router, a refusal that shortening cannot cure moves to the next model rung as before; without one the turn stops. The resent step is marked `"retry":"context_too_long"` in the trace. Gzipped and deflated error bodies are decoded before the wording is checked.
- New bus function `zygos::output::stash` on the trim worker, used by the turn to store a result's full text before shortening it. It answers only while recall is on.
- Optional turn request fields `history_high_water`, `history_low_water` and `history_keep_steps` (bytes, bytes, steps) set the thresholds; callers leave them out.

## [5.9.0] - 2026-11-30

### Added

- New mission tool `output_recall`: when the output trim shortens or replaces a tool result, the marker now carries an id (`; full output: output_recall id=r3`), and `output_recall {"id":"r3"}` returns the full text the tool printed, as numbered lines, without re-running the command. Optional `offset` (1-based line), `limit` (default 2000 lines) and `grep` (plain substring, original line numbers kept); a reply that stops early says which `offset` continues. The text is kept in memory for the life of the run (256 entries, 32 MiB, oldest evicted first, nothing over 8 MiB); an unknown or evicted id is reported in the reply, and the answer is to re-run the command with `"raw":true`. An id is added only when the reply stays smaller than the raw output with it. The recall reply is never trimmed. The `"raw":true` hint stays. A line longer than one reply is paged with `byte_offset`. In a mission queue each mission starts with an empty store, so it cannot recall the previous mission's output. Ids appear only when the effective policy allows `output_recall`. `zygos::output::stats` gains `recalled_bytes`; the true bytes sent are `sent_bytes + recalled_bytes`, and the ledger's compression section prints `recalled_bytes` and counts it in `reduction`.
- A configured MCP tool whose model-facing name equals a built-in tool's (`bash`, `web_fetch`, `web_search`, `output_recall`) now refuses the boot (exit 2) instead of silently replacing the built-in.
- **An existing `.policy` must list `output_recall` (or `*`)** to allow it: a `.policy` replaces the seed and an unlisted tool is denied. The absent-config seed allows it. `zygos task run` does not offer it (ADR 001).

## [5.8.0] - 2026-11-30

### Added

- Output compression now covers `gh`, `docker`, `docker compose` and `kubectl`, ported from rtk (Apache-2.0, commit `1c6fe07`) as filters of the default, non-TTY output. Unlike rtk, Zygos never rewrites the command: no `--json`, `--format`, `-o json` or `--tail` is added. `gh pr checks` becomes pass/fail/cancelled counts with the failed and cancelled rows (every row is one check; `--watch` is left alone); `gh run view` drops the successful jobs and steps and keeps the failures and annotations; `gh pr view` and `gh issue view` drop empty header fields and strip HTML comments, badge and image-only lines and rules from the body (code blocks untouched; a fence opens and closes after any indent and `>` quote markers, so one inside a list item or a blockquote is code too, with a matching run length, so a fence marker inside code or a three-backtick example in a four-backtick block does not end it); `gh pr diff` uses the git diff filter (`--patch` is left alone); `gh pr list`, `issue list` and `run list` cut over-long fields and drop no row. `docker ps`, `docker images` (the classic table of Docker 28 and earlier, or an `imagesFormat` table config; an untagged image keeps its id; Docker 29's default tree view gets the generic trim) and `docker compose ps` become compact one-line entries (a container that is not simply `Up`, including `health: starting`, is always shown, even past the 20-row cap); `docker compose build` becomes its finished line, services, step count and any warnings (an error signal leaves it alone, and so does a failure word in a BuildKit step body behind its `#N 0.518 ` prefix: `npm error code ERESOLVE`, `npm ERR!`, `/bin/sh: curl: not found`). `kubectl get pods` over 20 rows becomes status counts plus every pod that is not Running and ready or has restarted 3 or more times; `kubectl get svc` over 20 rows loses its padding and age column. Output that does not match the table, and any command with `--json`, `--jq`, `--template`, `--web`, `--watch`, `--log`, `--comments`, `--format`, `-q`, `--no-trunc`, `-s`/`--size`, `--digests`, `--progress`, `-f`, `-o`, `-w`, `--show-labels`, `-L` or `--show-kind`, wherever the flag stands (the kubectl ones also before the verb, as in `kubectl -owide get pods`), is left alone, as are `docker compose ps --no-trunc`, `gh run view --verbose`/`-v`, `docker build`, `pull`, `run`, `exec`, `gh pr merge`, `gh api` and every other `kubectl` verb and resource. Only the tool itself routes (`./gh`, `bin/docker` and `~/bin/kubectl` do not). These filters run only when `bash` reports exit status 0 and the output was not cut at the output cap; a failing `gh pr checks` (exit 1 or 8) or `docker logs` is never summarised.
- `docker logs`, `docker compose logs` and `kubectl logs` of 100 lines or more become a log summary: timestamps, UUIDs, hex values and numbers of four or more digits are folded so repeats count, **every unique error line is kept** with its count (klog `E`/`F` lines, 5xx access-log lines and words like `denied`, `refused`, `unable to`, `segmentation fault`, `SIGSEGV` count as errors, also behind a compose, `kubectl --prefix` or timestamp prefix, the same error at two source lines stays two, and the stack frames, Go goroutine frames included, that follow an error are kept under its first occurrence, up to 12 lines), the ten most frequent warnings are kept and the rest counted, other lines are counted, and the last five lines are kept verbatim. The marker says the log was summarised and that `raw:true` returns it whole. A log with a JSON object on any line (also behind a compose, kubectl or timestamp prefix) and short logs, counted without blank or prefix-only lines, are left alone. A line that is blank after its prefix is a blank line and does not end a Go trace (unless it reads as an error, like `migration_0042 | FAILED |`), and a Go frame holding an error word (`panic({...})`, `panic.go:770 +0x132`, an inlined `\t/app/errors.go:18`) stays in its trace; a call-shaped line counts as a Go frame only with a qualified symbol, so `ERROR(database connection refused)` stays an error.
- `PRODUCER | head -N` and `PRODUCER | tail -N` (`-n N`, `-nN` or `-N`, optionally after `2>&1`) are now filtered when the producer is a line-oriented one: `grep`, `rg`, `git grep`, `ls`, `find`, `tree` and the long-tail entries that only strip lines. The result says the input may have been cut by `head`/`tail`. Every other pipeline, a pipe after a `#` comment, `tail -f`, `|&`, more than one pipe, a redirect after the consumer and every summarising producer (test runners, build tools, `git diff`/`status`/`log`, `gh`, `docker`, `kubectl`, `make`) stay unfiltered, so a cut test log never reads as a pass. A reply cut at the output cap behind `head`/`tail`, and a `find`, `ls` or `tree` diagnostic line in the output (also `/usr/bin/find: ...` or tree's `[error opening dir]`), also run no filter.
- State-changing `gh`, `docker`, `docker compose` and `kubectl` commands (`gh pr create`/`merge`/`comment`, `docker compose up`/`down`/`build`, `kubectl apply`/`delete`) are never answered with "output unchanged" and clear the dedup cache; read-only ones are deduplicated for 30 seconds. `find` with `-delete`, `-fprint*` or `-fls` (like `-exec`) selects no filter and clears the cache.
- `curl` stays unfiltered, as in rtk, which leaves it alone whenever stdout is not a terminal. `make` is already covered by the long-tail table.

## [5.7.0] - 2026-11-30

### Added

- Output compression now covers a long tail of 62 more commands, built into the binary from rtk's filter set (Apache-2.0, rtk commit `1c6fe07`): `brew install`/`upgrade`, `df`, `ps`, `stat`, `systemctl status`, `shellcheck`, `yamllint`, `hadolint`, `terraform`/`tofu` `plan`/`init`/`validate`/`fmt`, `pulumi`, `helm`, `make`, `just`, `task`, `turbo`, `nx`, `gcc` (`g++` is not routed: rtk's own pattern never matches it), `dotnet build`, `swift build`, `xcodebuild`, `uv sync`, `poetry install`, `bundle install`, `composer`, `rsync`, `ssh`, `gcloud` and others. The table is fixed in the binary; there is no filter file or setting. The existing filters keep precedence (`du` stays a listing). Only the tool itself routes: `./scripts/make.sh`, `bin/helm.sh`, `stat.py` and `jq-wrapper` do not, and neither do executables outside system and package-manager paths. `yadm diff`, `show` and `log` use the git filters. The output keeps rtk's wording and ends in a `[... zygos long-tail NAME: N lines in, M out ...]` marker.
- The table runs only when `bash` reports exit status 0. A non-zero exit, a missing status, a bare-text reply or a reply cut at the output cap goes through the generic trim as the command wrote it, so a failing command never reads as `ok (already installed)` or as a clean empty run. Small output, JSON (a whole value, or one value per line) and output with an error line are left alone. A one-line "ok (...)" short-circuit fires only when at most four lines of real content survive the filter's own stripping (three for `brew install`), so a multi-package `brew install` is never reduced to "already installed", and neither is an already-installed package that needs `brew link` or `brew upgrade`.
- A pathological output line cannot hang a turn: the table's regex matcher has a step budget, and when it runs out the whole filter steps aside and the output is sent unfiltered.
- State-changing table commands (`brew install`, `terraform apply`, `pulumi up`, `uv sync`, `make` and the like) are never answered with "output unchanged" and clear the dedup cache. Read-only ones (`df`, `ps`, `terraform plan`, `helm list`) are deduplicated for 30 seconds.

## [5.6.0] - 2026-11-29

### Added

- Output compression now groups search results. `grep`, `egrep`, `fgrep`, `rg` and `git grep` output is regrouped per file with the match lines kept, capped per file and overall, with over-long lines cut; the counts of what was dropped are in the marker. File-list modes (`-l`, `--files-with-matches`) fold the shared directory prefix. Flags that change the line format (`-c`, `-o`, `-b`, `--json`, `rg -r`, `--null-data` and the like) leave the output alone, as does output holding a NUL byte or a flag hidden in a quoted span the filter cannot decode. Grouped and flat output is held to 12 KiB and 240 lines at whole-record boundaries, so a kept match always sits under its file header.
- Reading a lockfile collapses to a sorted `name@version` package list with a marker saying what was dropped. This applies to `read_file` and to `cat FILE` for `Cargo.lock`, `poetry.lock`, `uv.lock`, `yarn.lock`, `pnpm-lock.yaml`, `go.sum`, `package-lock.json`, `bun.lock` and `composer.lock`. The collapse marker warns that it is not the file and to re-read with `"raw":true` before `write_file`, and a lockfile with a half-parsed record or an empty name or version is left alone. A `bash` result cut at the 1 MiB output cap is a prefix, so it gets the plain trim: no lockfile collapse, no search grouping, no read-mode line range. The match is on the exact file name. An MCP tool that happens to be named `read_file` gets no file treatment.
- `wc` and `du -c` totals survive the listing cap: the closing `total` line is kept after the "more entries not shown" marker. Only `wc` and `du` get this; a `find` path named like a total (`123 total`) is an ordinary entry.
- Every other `read_file` result and every plain `cat FILE` is now elided without being rewritten: no ANSI strip and no blank-line collapse, so what remains is exactly the file's bytes. The marker names the dropped line range (`elided lines 97-1204 of 1300`) and says to re-read with `"raw": true` before `write_file`. The dedup cache now keys a file read by its path, so two files with identical bytes are never reported as unchanged, and `write_file` clears it.
- Pipeline detection is quote-aware. A `|`, `&` or `;` inside quotes (`grep -rn 'a|b' src`) no longer makes the filter fail open; an unbalanced quote, `$'...'`, `$(`, a backtick and any newline still do. A `cat` operand with a `$` outside single quotes is not a plain read. A search command whose token carries an unquoted backslash or a `$` expansion outside single quotes is left alone, and `git -C DIR grep ...` style global option values are no longer mistaken for the subcommand. A `find` with `-exec`, `-execdir`, `-ok` or `-okdir`, an `argv[0]` containing `$`, a backslash or a quote, and an unquoted `$` expansion in the value of `-e`/`-A` and similar flags all leave the output alone. `rg -N` after `-n` turns line numbers off. A trimmed reply, envelope or bare text, that would not end up smaller than the original is sent untouched. In a file read the byte-level cut no longer inserts line breaks that the file lacks. `git log` with an explicit `--format` or `--pretty` (other than `medium`) is left alone, and only a `commit <hex>` line counts as a commit header, so output with no such line (custom `--format`, subjects starting "commit ") is no longer wiped; a `cat` whose executable contains `$`, a backslash or a quote is not a plain read, a prefix-less `rg -l` list over the budget is cut at whole entries, and a lockfile with a truncated header or an unclosed quote is left alone.
- The `zygos::output::compress` request carries an additive `function_id` field, the bus function that produced the output. Workers that ignore it keep working.

## [5.5.1] - 2026-11-27

### Fixed

- External MCP servers no longer receive the `"raw": true` escape as a tool argument. A server whose tool schema forbids extra properties used to reject the call; the escape still skips trimming on the zygos side. If the tool's own schema declares a top-level `raw` property, the argument is forwarded untouched. Requests without `raw` are forwarded byte-for-byte as before.
- The `; "raw":true for all` hint is no longer withheld because plain-text tool output contains a literal `\u` sequence (a source file, say). The `\u` guard now applies only to the entry-cut (JSON array) path, where the raw JSON is the only thing checked. Envelopes (bash, read_file and MCP replies) are guarded on their decoded text, so a source file with a literal `\u` still gets the hint while an escaped `zygos` or ESC is still caught. The "zygos" and terminal-escape guards are unchanged.
- An allocation failure while the hint is being built no longer fails the whole reply: the compressed output goes out without the hint, which stays unspent, and its bytes are not counted in `sent_bytes`. If memory stays exhausted through the final reply serialization, the turn still falls back to the untrimmed output, as before.

## [5.5.0] - 2026-11-26

### Added

- The first time a run's tool output is trimmed, filtered, cut by entries or collapsed to an "unchanged" line, the model now sees a short hint at the end of that first note: `; "raw":true for all`. It tells the model that adding `"raw": true` to a tool call returns the full output untrimmed. The hint appears once per run, in the first note only, and its bytes count in the `sent_bytes` compression stat. Output that was not trimmed does not use it up. The hint is not added when the tool's output mentions "zygos", contains terminal escape codes, or contains JSON `\u` escapes, or when adding it would not keep the reply shorter than the input (on the envelope path: both as decoded and as sent); it waits for a later marker.

## [5.4.0] - 2026-11-26

### Added

- The mission `LEDGER.md` "Tool-output compression" section now prints `matched:` right after `calls:`. It is the number of bash calls a filter selected, so you can see how often filters fire on real commands. `filtered:` is still the subset that rewrote the output. The section is still left out when no trim worker answers `zygos::output::stats` or no output passed through trim.

## [5.3.0] - 2026-11-26

### Changed

- Output compression now recognises the commands agents actually write. A trailing ` 2>&1`, `python -m pytest` / `python3 -m pytest`, and a single leading `cd DIR &&` no longer make `select` return null, so `pytest -q 2>&1`, `python3 -m pytest tests/ -v` and `cd /app && git status` reach their filters and the dedup cache. Every other redirect, a pipe, `;`, a second `&&` or a second `cd` still fails open. The dedup cache keys on the full original command, so the same output from two directories is never reported as unchanged, and `cd x && rm f` invalidates the cache like `rm f`.
- The pytest filter drops `-v` pass lines that end `PASSED [ 50%]` and the `=== test session starts ===` banner. FAILED and ERROR lines, `E` assertion lines and the tally stay byte-for-byte.

### Added

- `zygos::output::stats` and the trial's `trim` record carry `matched`, the number of calls where a command-aware filter was selected. `filtered` is the subset that rewrote the output. Records without `matched` still parse and read it as 0; `reduction` and the `TrimOnZeroReduction` refusal are unchanged.

## [5.2.5] - 2026-11-26

### Fixed

- An MCP server started by bare command name (`npx`, `uvx`) no longer risks a deadlocked child. Zygos used to call `execvp` in the forked child, which searches `PATH` with libc calls that are not safe between fork and exec and can hang when another thread held a libc lock at fork time. It now resolves the command against `PATH` before fork (same rules as `execvp`; an unset `PATH` means `/usr/bin:/bin`) and the child only calls `execve` on the prepared paths. A script with no shebang line is no longer retried through `/bin/sh`.

## [5.2.4] - 2026-11-26

### Fixed

- The mission completion gate is traced. `approval_asked` (tool `mission::complete`, input `{"summary":"<objective>"}`, no step) is written before the gate parks and `approval_decided` (`allowed_once`, `rejected`, `unavailable` on timeout, or `cancelled`) after it, with the same id, so `zygos mission trace` and `attach` show what was asked at completion and how it was answered, and `approve <id> y|n` can see the gate's id. A mission resumed at `gating` asks again with a fresh id. Before, the gate request had no `trace_path`, so the approval worker wrote nothing for it. The gate's decision logic is unchanged, and a gate function other than the approval worker ignores the extra fields.

## [5.2.3] - 2026-11-26

### Fixed

- `web_fetch` and `web_search` decode every member of a gzip response. A gzip body may be several members back to back (RFC 1952); before, only the first was decoded and the rest dropped without an error, so the model got a truncated page. Each member's CRC32 and length are checked, and a bad trailer on any member fails with `HttpFailed`. `max_fetch_bytes` caps the combined output of all members. Bytes after a gzip member that do not start another member, and bytes after a zlib (`deflate`) stream, now fail with `HttpFailed` instead of being ignored.

## [5.2.2] - 2026-11-26

### Fixed

- `zygos mission trace` (text format) and `zygos mission attach` strip terminal control sequences from every event field before printing. A fetched page or bash output that held an escape (OSC-52 clipboard write, title or alt-screen change, CSI, BEL, a bare `\r`) used to reach the operator's terminal verbatim, because the JSON decoder turned `\u001b` back into a real ESC byte. The TUI scrubber now runs over tool inputs and outputs, approval inputs, steer text, task descriptions, role and turn error reasons, and the ids, names and nested pipeline and policy fields. An unparseable line is scrubbed too before it prints raw. A newline inside a field no longer starts a new output line that looks like an event: each continuation line is prefixed with `      │ ` instead of a clock. `events.jsonl` is unchanged, and `--format agui` and `--format html` are unaffected.

## [5.2.1] - 2026-10-31

### Fixed

- `web_fetch` returns the text of a gzip or deflate response instead of the compressed bytes. Before, a server that honoured the default `Accept-Encoding` (example.com does) gave the model `"text":[31,139,…]`. The transport now advertises `gzip, deflate` only and decodes them (`zstd` and `br` are neither advertised nor decoded). `max_fetch_bytes` caps the decoded output, so a small compressed body cannot expand past it. A corrupt or truncated body, a gzip CRC32 or length that does not match, a zlib Adler-32 that does not match, or a response in a coding the tool cannot decode fails with `HttpFailed` instead of returning raw bytes. The checksum is checked when the whole body fits under the cap, not when the body is cut at it. `web_search` shares the transport and decodes the same way.

## [5.2.0] - 2026-10-30

### Added

- The approval reply carries `outcome`, one of `allowed_once`, `rejected`, `cancelled` or `unavailable`, next to the existing `approved` and `resolved`. A resolve that approves gives `allowed_once` and one that denies gives `rejected`; `auto_approve` and `auto_deny` give the same. A manual timeout gives `unavailable`, and a request parked when the worker stops or `zygos::approvals::cancel` runs gives `cancelled`. A tool dispatches only on `allowed_once` with `approved:true`. A reply with a missing or unknown `outcome` is denied, so an approver registered on `zygos::approvals::request` that replies only `{"approved":true}` no longer approves. The denied tool result is still `approval_denied`. The mission gate still reads `approved` and `resolved`, and treats `approved:true` with an `outcome` other than `allowed_once` (another string, or a non-string) as a malformed gate reply, so the mission fails with `gate_failed` instead of completing; a reply with no `outcome` works as before.
- `zygos::approvals::pending` returns each request's `input` and, when the turn has one, its `step_id`. The console and TUI prompts show the tool, the step, the input and the reason, for example `approve bash [step executor] {"command":"ls"} (policy ask: rule: bash)? [y/N]`. Input longer than 400 bytes is cut with a `…[<n> bytes total]` marker, and terminal escape sequences are stripped. In the TUI the ask keeps the `[y/N] approve?` keys first and wraps the summary over as many band rows as it needs, so the end of the command, the marker and the reason are never clipped at the terminal edge. The reason names the matched policy pattern (`policy ask: rule: <pattern>`) or `tool requires approval` instead of the fixed `turn tool dispatch`.
- `zygos::approvals::cancel` wakes parked requests (`{}` for all, `{"id":"a-1"}` for one) and replies `{"cancelled":<n>}`. On SIGINT the mission CLI calls it after `missions::abort` and keeps calling it until the run ends, so a run cancelled while a tool ask is parked, or that raises another ask before the abort lands, no longer waits out `ZYGOS_APPROVAL_TIMEOUT_MS`.
- `approval_asked` (id, tool, step, input) and `approval_decided` (id, outcome) trace events record every tool ask the approval worker parks and how it was decided. The mission gate's ask is not traced; the `mission` events record the gate. `zygos mission trace` renders them, and `--format agui` emits `zygos.approval_asked` (input redacted like a tool call's input) and `zygos.approval_decided` custom events. Auto modes now reply sequential ids (`a-1`, `a-2`, …) instead of `auto`.

## [5.1.3] - 2026-10-28

### Fixed

- `web_fetch` screens every hop and every resolved address. It no longer lets std.http follow redirects: it follows up to three by hand, screens each `Location` like the original URL, and refuses a private hop with `PrivateHost`. A missing, non-http(s), or unparseable `Location` refuses with `InvalidRedirect`, and a fourth redirect refuses with `TooManyRedirects`. Host names are resolved before the fetch; if any answer is loopback, private, link-local, shared, multicast or unspecified (IPv6, v4-mapped, NAT64 `64:ff9b::/96` and 6to4 `2002::/16` forms included), or falls in the IPv6 `0000::/8` block, local-use NAT64 `64:ff9b:1::/48`, discard `100::/64`, or IPv4 `192.0.0.0/24` and `198.18.0.0/15`, the fetch refuses with `PrivateHost`. A name that does not resolve refuses with `ResolveFailed`. The connection dials the screened address and keeps the name for TLS and `Host`, so a second DNS answer cannot redirect it. A host written with percent-encoding (`%31%32%37.0.0.1`) is screened after decoding. A URL whose host is longer than 255 bytes (for example a long percent-encoded one) is refused with `InvalidUrl` instead of crashing the process.
- `ZYGOS_FETCH_ALLOW_PRIVATE=1` now takes effect. Before, `zygos mission` read the variable but never passed it to the web tools worker, so private hosts stayed refused. Set, it bypasses the whole screen (literal hosts, resolved addresses, redirect hops); redirects are still followed by hand under the three-hop cap.

## [5.1.2] - 2026-10-21

### Fixed

- Two bash commands running at the same time no longer delay each other's result. Before, a command's output pipe could leak into the shell of another command that started in the same instant, and the first command did not finish until that other command exited or hit the two-minute deadline. MCP server pipes no longer leak into bash commands either, and bash pipes no longer leak into a concurrently started MCP server. A zygos started with file descriptor 0, 1 or 2 closed still gives bash commands working stdin, stdout and stderr, and MCP servers working stdin and stdout.

## [5.1.1] - 2026-10-20

### Fixed

- Commands the `bash` tool runs get `/dev/null` as stdin instead of the zygos process's stdin. Before, a command that read stdin (`cat`, `read`, a git `core.fsmonitor` hook) blocked until the shell deadline, and under `zygos mission` it read from the same stdin as the operator's approval answers and control lines. Tessera checkpoint and undo git calls also run with `GIT_TERMINAL_PROMPT=0` and `--no-pager`, and a git call past its deadline now logs a warning naming the command.

## [5.1.0] - 2026-10-19

### Added

- `zygos.zon` `.policy` configures the mission policy rules: an ordered list of `{ .tool, .verdict, .step }` entries, where `.verdict` is `.allow`, `.deny` or `.ask` and `.step` is optional. The first matching rule wins and a call that matches none is denied. A configured list replaces the built-in seed, so a tool you do not list is denied. Without `.policy` nothing changes. The mission CLI exits 2 with `mission: invalid .policy in <path>: <reason>` naming the entry for an empty or malformed list, an unknown key, a bad tool, verdict or step pattern, a step that matches no configured step, or a tool that matches no offered tool. `zygos task --config` refuses a file carrying `.policy`.
- A `policy` trace event records the effective rules at the start of each run, including a non-terminal resume. `zygos mission trace` renders it, `--format agui` emits it as a `zygos.policy` custom event, and the campaign inspection reports `policy event missing` when an arm configured a policy and the trace has none.

## [5.0.0] - 2026-10-12

### Breaking

- Mission states are now `running`, `gating`, then `done` or `failed`, with a step cursor (`step`, the step id, and `step_index`) replacing `defining`, `planning`, `executing` and `verifying`. `status`, the terminal and parked replies, `mission.json`, the `mission` trace event and the AG-UI mission snapshot carry the cursor. A `mission.json` written before this version loads under the default pipeline with its old state mapped onto the cursor.
- A verify failure or a gate denial no longer replans. The cursor returns to an executor, which runs one fix task carrying the verifier's reason or the denial. A verify failure returns to the last executor before the failing verifier, a denial to the last executor in the list.
- A `role-<id>.md` override replaces only the step's behaviour text. The reply-format contract of the product-owner, planner and verifier is still appended after it. The verifier also reads `EXEC.md`.
- Resuming a mission whose configured steps (ids, definition hashes, tools) differ from the ones pinned at start refuses with "pipeline changed since start".

### Added

- `zygos.zon` `.steps` configures the mission pipeline: each entry has an `.id`, an optional `.definition` file and an optional `.tools`. Definition paths resolve next to the zon file and are pinned by SHA-256 at boot. Steps may come in any order, and an id may repeat. Without `.steps` the pipeline is product-owner, planner, executor, verifier, as before. The mission CLI exits 2 naming the entry for an empty list, an unknown key, a missing or malformed or reserved id, no executor, `.tools` on a verifier, a custom step without a definition, or a definition that is unreadable, empty, over 64 KiB or outside the zon file's directory. `zygos task --config` refuses a file carrying `.steps`.
- A step whose id is not a built-in kind is a custom step: it reads the brief and the earlier artifacts and writes `step-<id>-<n>.md`, which every later step then reads. A pipeline without a planner starts the executor on one task equal to the objective, and one without a product-owner starts with `MISSION.md` seeded from the objective.
- The built-in step prompts live in `src/worker/mission/agents/<id>.md`. To rewrite one, copy it next to `zygos.zon` and name it in `.definition`. The executor writes `EXEC.md`, and a repeated product-owner or planner keeps the earlier `MISSION.md` or `PLAN.md` as `MISSION-<n>.md` or `PLAN-<n>.md`.
- A `pipeline` trace event opens each mission's trace with the pinned steps. `zygos mission trace` renders it, and `--format agui` emits it as a `zygos.pipeline` custom event.
- Tools go to the executor only by default. `.tools = true` gives them to a product-owner, planner or custom step, and the verifier never gets them.
- Policy requests carry the calling turn's `step_id`, and a policy rule may be scoped to a step with `step`. An operator cannot configure such rules yet (issue #12).
- Campaign arms include the definition hashes in their identity, so arms with different definition bytes differ. Inspection checks the traced pipeline against the arm, and the Harbor adapter uploads the definition files and records the pipeline in `mission-run.json`.

## [4.2.0] - 2026-10-08

### Added

- Turn wall clock: a `wall_clock_ms` request field stops a turn as `timeout` before the next step and passes the remaining budget to every bash call as `timeout_ms`, which the bash tool may only shorten its deadline with. `zygos task run --timeout-ms` (default 540000) sets it; the Harbor adapter passes the exec ceiling minus 30 s. A late `sleep` inside a task no longer loses the trial to Harbor's agent timeout.

## [4.1.1] - 2026-10-08

### Fixed

- `zygos mission trace --format agui|html` redacts a vendor key that follows an escaped newline or control byte in a tool's JSON payload, a quoted secret value through its closing quote (spaces included), and a bearer token whose scheme is lowercase or followed by several spaces. Before, each of these reached the shareable output. The HTML viewer keys file-supplied ids without a prototype, so a message or tool call with an id such as `__proto__` or `constructor` renders, and a step with such a name no longer stops the page from rendering. Re-entering planning clears the shown plan.

## [4.1.0] - 2026-10-08

### Added

- `zygos task run --config zygos.zon` routes the task step over the file's `.default`/`.routes` ladder through the model router, with per-attempt failover and per-attempt usage bridging, and records the file's SHA-256 as `config_sha256` on the trial. A config carrying `.context_strategy`, `.mcp_servers`, or any unknown setting refuses with `UnsupportedSetting`; unapproved models, unknown catalog slugs, missing keys, or a `--model` that is not the first attempt refuse before a provider boots. The Harbor adapter uploads `ZYGOS_CONFIG` and passes it as `--config`. Trial adapter version is now `0.2.0`.
- `eval/campaign.py`: `build` a Linux arm from a clean worktree, `run` a matched two-arm experiment (`eval/experiments/*.json`; variable `build`, `config`, or `trim`) through Harbor with resume and fail-closed stop conditions, and `report` a durable comparison with a verdict or an explicit inconclusive reason. Contract: `docs/specs/campaign.md`.
- `zygos mission trace <target> --format agui|html`. `agui` writes the run's `events.jsonl` as AG-UI 1.0 JSONL. Role turns become subagent runs, tool calls pair with their results, policy and approval refusals are flagged, and a terminal mission or task state becomes `RUN_FINISHED` or `RUN_ERROR`. `html` writes a self-contained viewer with that projection inlined. Both are offline and deterministic, and they redact secret-shaped values. The target may be a Harbor trial's `agent/` directory, whose `trial.json` supplies the thread id. `--format text` (the default) is the existing render. An unknown `--format`, or `--format` on another verb, exits 2.

## [4.0.4] - 2026-10-07

### Fixed

- Anthropic-dialect replies no longer dispatch or embed invalid tool input. A `max_tokens` cutoff omits partial tool blocks and stops the turn as `max_tokens`. Truncated, whitespace-only, or non-object tool input stops as `unknown`, which fails the turn without dispatch. In both cases the terminal payload stays valid JSON, so usage is recorded and `turn_end` is traced.

## [4.0.3] - 2026-10-07

### Fixed

- A fresh `zygos::missions::start` without a `brief` removes a `BRIEF.md` left by an earlier mission instead of handing it to every role as the authoritative brief. If the stale file cannot be removed, the start fails before any role runs. Resume still keeps the original brief, and a fresh start with a `brief` replaces it.

## [4.0.2] - 2026-10-07

### Fixed

- `zygos task score` refuses a trim-off trial whose present trim snapshot has any nonzero counter as `MalformedTrial`, instead of reporting its recorded reduction. A trim-off trial with no snapshot still scores reduction 0.

## [4.0.1] - 2026-10-07

### Fixed

- `zygos task score` computes the trim reduction percentage in 128-bit arithmetic, so a parseable raw byte count near the integer limit no longer panics or wraps.

## [4.0.0] - 2026-10-01

### Breaking

- Browser WebSocket peers must use an explicitly allowed Origin; local peers must supply the shared token when `ZYGOS_TOKEN` is set.
- Shell children receive an environment allowlist rather than inheriting provider keys and arbitrary operator variables. Commands have a local two-minute deadline and their process group is terminated when the handler exits.
- `web_fetch` refuses recognized literal private hosts and localhost unless the explicit override is enabled. DNS resolution and redirects remain outside this screening.

### Fixed

- Delivery lifetime barriers keep in-process workers and WebSocket connection entries alive until in-flight sends finish.
- Duplicate invocation IDs receive an error without replacing the original request, trigger unregister checks ownership, and provider token limits reject u32 overflow.
- Planning roots retain an OS lock through execution; run stamps contain only formatted timestamp/PID bytes. Atomic writers use unique exclusive temporary files and fsync their data.
- SSE event storage, provider payloads, tool indexes, MCP reply lines/read waits, and TUI previews have limits. Decoded trace text and streamed tool names are scrubbed before terminal rendering.

### Added

- MIT license and dependency notice, public provider/brief examples, contribution and security policies, issue/PR templates, and macOS/Linux CI with fixture integrations.
- Reviewed audit and readiness report distinguish implemented fixes, trusted-local-operator limits, remaining engineering work, and publication tasks.

## [3.5.3] - 2026-09-24

### Fixed

- Orient and session open stop reading SESSIONS.md after the entries they use. Session close still reads the whole file so it can prepend. (81ce552)

## [3.5.2] - 2026-09-24

### Fixed

- A context git digest stops reading git ls-files once it has digest_bytes. (f4cdf43)

## [3.5.1] - 2026-09-24

### Fixed

- Mission attach reads only the new tail of events.jsonl on each poll. (82ab22b)

## [3.5.0] - 2026-08-06

### Added

- web_fetch strips boilerplate from HTML and returns the readable text. (1ba5bbf)

## [3.4.3] - 2026-08-05

### Fixed

- git log output is compressed again. A file location or the word Traceback inside a sentence is not treated as a failed command. (5cfff2e)

## [3.4.2] - 2026-08-05

### Fixed

- An oversized JSON array drops whole entries and reports how many were dropped, so the model still receives parseable JSON. (80771f6)

## [3.4.1] - 2026-08-05

### Fixed

- The error guard matches a diagnostic at the start of a line, and repeated identical lines collapse. Prose that only mentions an error still goes through the filter. (f47d8d4)

## [3.4.0] - 2026-08-05

### Added

- LEDGER.md records the compression ratio for the run. (e2ec487)

## [3.3.2] - 2026-08-05

### Fixed

- Envelopes that store their text under output, text, or content stay valid JSON after trimming. (720ee44)

## [3.3.1] - 2026-08-05

### Fixed

- A tool reply wrapped in an envelope is unwrapped before the filters see it. (5a4c032)

## [3.3.0] - 2026-08-05

### Added

- Those filters, a dedup cache, and trim stats run on the compress seam. (a3eb78c)

## [3.2.0] - 2026-08-05

### Added

- Command-aware filters for git, directory listings, test runs, and build lint choose what tool output to keep. (8394ce1)

## [3.1.0] - 2026-08-05

### Added

- A compress request carries the tool name and the tool input. raw: true on a tool call skips compression and keeps the bytes exact. (3b2b3a7)

## [3.0.1] - 2026-07-25

### Fixed

- The token budget declared in the brief is enforced. An explicit environment cap still wins over the brief, and the brief wins over the default. (63710f7)

## [3.0.0] - 2026-07-25

### Breaking

- An unanswered completion gate parks the mission in gating. Resume asks the gate again. A deny that was actually answered still sends the mission back to planning. (d6dfad2)

## [2.33.0] - 2026-07-22

### Added

- ZYGOS_WORKTREE=1 runs the executor in a detached git worktree under the planning root and leaves the main tree clean. A repo that cannot make a worktree refuses the run. (43ef187)

## [2.32.0] - 2026-07-22

### Added

- The CLI queues more than one mission and shows a dashboard from missions::list. (503533a)

## [2.31.0] - 2026-07-22

### Added

- The TUI takes a steer line, pause, and resume, and shows a band while the mission is paused. (f070b0a)

## [2.30.0] - 2026-07-22

### Added

- Each connection writes through a bounded queue, and SIGINT drains that queue on the way down. (40b2c51)

## [2.29.0] - 2026-07-22

### Added

- A role-<step>.md file in the planning root overrides that role's prompt. A blank file leaves the built-in prompt. The file does not change what output the mission accepts. (4e3c149)

## [2.28.0] - 2026-07-22

### Added

- The mission writes its budget ledger to LEDGER.md. (4c6f98e)

## [2.27.0] - 2026-07-22

### Added

- The product-owner appends its decisions to DECISIONS.md in the planning root. (ca91f41)

## [2.26.0] - 2026-07-22

### Added

- zygos mission attach follows a file control channel for approve, steer, pause, and resume. (f4df8e2)

## [2.25.0] - 2026-07-21

### Added

- A running mission accepts steer, pause, and resume on the bus. (afa3a49)

## [2.24.0] - 2026-07-21

### Added

- The thread strategy keeps a narrow, deep context for long factory runs. (b54a981)

## [2.23.0] - 2026-07-21

### Added

- The recall strategy keeps a wide, shallow context for research runs. (cb6748f)

## [2.22.0] - 2026-07-21

### Added

- Mission context is selected by a strategy. The substrate strategy uses the brief and the planning files. (55eeea7)

## [2.21.1] - 2026-07-21

### Fixed

- The search key named by key_env is resolved at boot, so a Brave search works when that variable is set. (1ebe1aa)

## [2.21.0] - 2026-07-17

### Added

- JSON role payloads collapse, and narration and task-done lines are clipped to a readable length. (b64f1fe)

## [2.20.2] - 2026-07-17

### Fixed

- Narration that introduces a tool call is committed before that tool box. (23a1353)

## [2.20.1] - 2026-07-17

### Fixed

- Token usage is read from Anthropic message_delta events and from OpenAI-style field names. (3a2c287)

## [2.20.0] - 2026-07-17

### Added

- Fenced code highlights a small set of keywords. (35b891c)

## [2.19.0] - 2026-07-17

### Added

- Numbered lists render, and fenced code sits on a panel. (f870518)

## [2.18.0] - 2026-07-17

### Added

- A status line shows the mission phase and the turn timers. (99cfcb1)

## [2.17.0] - 2026-07-17

### Added

- The TUI echoes the objective and shows how long the work has been running. (997cadd)

## [2.16.0] - 2026-07-17

### Added

- The TUI shows the current task and collapses the line when the task is done. (9dee06a)

## [2.15.0] - 2026-07-17

### Added

- The executor emits task_start and task_done on the trace. (944c930)

## [2.14.0] - 2026-07-17

### Added

- A running TUI entry shows a rail and collapses when it finishes. (b0107b6)

## [2.13.0] - 2026-07-17

### Added

- The TUI uses truecolor where the terminal has it, and 256 colors otherwise. (64c2a38)

## [2.12.0] - 2026-07-16

### Added

- Interim narration collapses, and answers render a small markdown subset. (d57d454)

## [2.11.0] - 2026-07-16

### Added

- Later executor turns see the outcome of tasks that already finished. (9b4be8d)

## [2.10.6] - 2026-07-16

### Fixed

- Streamed tool arguments that repeat a key keep the last value, so the result frame stays legal JSON. (3475a6f)

## [2.10.5] - 2026-07-16

### Fixed

- An in-process result the wire cannot parse is returned to the caller as an error, instead of parking the call until timeout. (3cc939b)

## [2.10.4] - 2026-07-16

### Fixed

- The executor is told its workspace path and told to stay there with relative paths. (45162f2)

## [2.10.3] - 2026-07-16

### Fixed

- The approval band leads with the y/N keys, and chat text wraps at the terminal width. (e13bbfa)

## [2.10.2] - 2026-07-16

### Fixed

- In-process channels are stamped with the kernel clock, so a live stream is not reaped as idle on the first tick. (92b6c2f)

## [2.10.1] - 2026-07-16

### Fixed

- The first timer tick is posted at startup, so kernel time is real before the first interval elapses. (47f9e52)

## [2.10.0] - 2026-07-16

### Added

- Finished tool boxes collapse, roles are spaced, footnotes wrap, and stream diagnostics stay on screen. (1afc27b)

## [2.9.1] - 2026-07-16

### Fixed

- While the TUI owns the screen, raw stderr goes to tui-stderr.log. A panic still prints on the terminal. (5ab43f5)

## [2.9.0] - 2026-07-16

### Added

- Mission runs feed that stream tap into the TUI. (edebd87)

## [2.8.0] - 2026-07-16

### Added

- The TUI shows a live thinking block, streaming tool boxes, and the answer as it arrives. (bcef61f)

## [2.7.0] - 2026-07-16

### Added

- Thinking text and in-progress tool arguments are tapped off the provider stream. (c4b237e)

## [2.6.0] - 2026-07-15

### Added

- zygos mission opens a live TUI: raw mode, width-aware cells, line-diff repaint, and the mission, role, and tool. --no-tui or ZYGOS_NO_TUI keeps the plain log. (4b6c859)

## [2.5.0] - 2026-07-15

### Added

- A panic while the TUI owns the terminal restores the terminal before the crash text is printed. (0922a8f)

## [2.4.0] - 2026-07-15

### Added

- A turn publishes streaming deltas and a usage event on that trace. (aaa25c7)

## [2.3.0] - 2026-07-15

### Added

- Trace events fan out to in-process listeners as well as events.jsonl. (da71507)

## [2.2.0] - 2026-07-15

### Added

- A function can override the default invocation timeout. (b6f8465)

## [2.1.0] - 2026-07-15

### Added

- A provider stream that stays silent past the idle watchdog is aborted. (3557517)

## [2.0.2] - 2026-07-15

### Fixed

- The mission CLI pumps invocation timeouts, so a hung provider call is swept instead of stalling the mission. (49b3923)

## [2.0.1] - 2026-07-15

### Fixed

- Bash, web search, web fetch, and MCP tools send their description and input schema to the provider. (8eb6bb3)

## [2.0.0] - 2026-07-14

### Breaking

- An executor that stops because it hit max_steps is run again with feedback, instead of failing the mission on that attempt. Past the failure threshold the mission escalates. Other roles still fail on the first bad turn. (e5c0679)

## [1.8.0] - 2026-07-14

### Added

- MCP servers named in zygos.zon are spawned on stdio and their tools register as zygos::mcp/<server>/<tool>, through policy, trim, and budget. A server that fails at boot refuses the run. (7f5007a)

## [1.7.0] - 2026-07-11

### Added

- Every run appends events.jsonl under the planning root, and zygos mission trace prints it. A trace that cannot be written does not change the mission. (0d08a03)

## [1.6.0] - 2026-07-11

### Added

- Search retries a 429 once, after a short delay. Any other HTTP status still fails immediately, and the status is logged. (6872957)

## [1.5.1] - 2026-07-10

### Fixed

- A role reply that is one markdown fence around JSON is accepted. The inside still has to be strict JSON. (d1d31b9)

## [1.5.0] - 2026-07-10

### Added

- Role output that fails to parse is saved as REJECTED-<role>.md in the planning root before the mission fails. (e93d50e)

## [1.4.0] - 2026-07-10

### Added

- When ZYGOS_VAULT_ROOT is set, the run takes a tessera-undo checkpoint before the mission starts, and refuses to start if that checkpoint cannot be taken. (9245c18)

## [1.3.0] - 2026-07-10

### Added

- ZYGOS_LOG filters runtime logs, and mission progress is emitted at info. (8becb37)

## [1.2.0] - 2026-07-10

### Added

- Mission runs boot the web tools and send them through the policy gate. The search engine and key come from the environment. With no engine set, search fails on that call and fetch still works. (3adf13d)

## [1.1.0] - 2026-07-10

### Added

- web_search and web_fetch are bus tools. Fetch returns size-capped text. A non-2xx response, an oversize body, a non-text body, or a malformed payload fails closed. (471d82d)

## [1.0.0] - 2026-07-10

### Breaking

- zygos mission start exits 2 when the planning root already holds a mission, and no longer replaces it. --run-stamp gives a scheduled run its own planning root. (44c8ca7)

## [0.33.0] - 2026-07-10

### Added

- A catalog entry may set type = anthropic_compatible and boot the Anthropic Messages backend. Other entries stay on chat completions. (8c64224)

## [0.32.2] - 2026-07-10

### Fixed

- The mission CLI allows 24 steps per role turn and 48 role turns, enough for a real executor. ZYGOS_ROLE_MAX_STEPS and ZYGOS_MAX_ROLE_TURNS override them. (4489626)

## [0.32.1] - 2026-07-10

### Fixed

- A stream warning names the provider that failed. (a488484)

## [0.32.0] - 2026-07-10

### Added

- zygos mission start <brief> and zygos mission resume run a mission from the terminal. Approvals are read from stdin. End of file denies. (d013d9e)

## [0.31.0] - 2026-07-09

### Added

- The provider catalog TOML boots one zygos::providers/<slug> worker per entry. A route that names an unknown slug refuses to boot. (fb7d8e9)

## [0.30.0] - 2026-07-09

### Added

- zygos mcp-gateway serves the tessera functions as MCP tools over stdio. (b43d979)

## [0.29.0] - 2026-07-09

### Added

- Tessera capture files a note using the taxonomy in zygos.zon. A bad classification still lands, in the ideas note, tagged needs-review. (a1717f5)

## [0.28.0] - 2026-07-09

### Added

- Session open returns the last session's leaving-behind notes and open threads. Session close prepends an entry and promotes action items onto PROJECT.md. (f454093)

## [0.27.0] - 2026-07-09

### Added

- A mission writes a session entry when a phase ends, without asking the model to remember the phase. (ad608a1)

## [0.26.0] - 2026-07-09

### Added

- Tessera undo takes a shadow-git checkpoint before a vault write, and one call restores it. Undo with no checkpoint is an error. (81e5dd7)

## [0.25.0] - 2026-07-09

### Added

- Tessera orient reads a vault's SESSIONS.md and PROJECT.md: project status, open threads, projects stale for more than 14 days, and stalled loops. (f292ab8)

## [0.24.0] - 2026-07-09

### Added

- Mission start rejects a brief with no verifiable success criteria, no non-goals, or no budgets and gates. (bb3516b)

## [0.23.0] - 2026-07-07

### Added

- Product-owner, planner, executor, and verifier each run as their own routed turn. Malformed role JSON fails the mission. Done requires an approval gate. Too many failed verifies, or too many denied gates, fails the mission. Resume continues from the saved state. (1d05862)

## [0.22.0] - 2026-07-07

### Added

- A mission moves through defining, planning, executing, verifying, and gating, and saves that state atomically under .planning/. (06ff5c0)

## [0.21.0] - 2026-07-07

### Added

- OpenAI-compatible streams assemble into the same terminal message as Anthropic: finish reason, tool-call arguments, and usage. (e6ea446)

## [0.20.0] - 2026-07-07

### Added

- Oversized tool output is trimmed from the head and the tail, and the bytes saved are recorded on the budget. (9e17a9d)

## [0.19.0] - 2026-07-07

### Added

- Budgets are counted per scope. Crossing the limit stops the turn. A configured budget worker that cannot be reached also stops the turn. (e8f41f1)

## [0.18.0] - 2026-07-07

### Added

- zygos.zon picks the provider and model for each step. A failed provider advances to the next route, and an exhausted ladder fails the turn. (4dee3ce)

## [0.17.0] - 2026-07-07

### Added

- The turn consults policy before dispatch, waits on a real approval when the verdict is ask, and accepts abort and steer. (2f84074)

## [0.16.0] - 2026-07-07

### Added

- Approvals can be requested, listed, and resolved. An approval that times out unanswered denies the tool. (04bb773)

## [0.15.0] - 2026-07-07

### Added

- A policy worker can deny or ask before a tool runs. A missing worker, a malformed verdict, or a handler error denies the call. (2f7c522)

## [0.14.0] - 2026-07-07

### Added

- Every successful tool result is offered to output::compress before it reenters the transcript. With no compressor registered, the text passes through. (ed4567d)

## [0.13.0] - 2026-07-07

### Added

- Bash, read_file, and write_file stay inside the workspace. A two-step tool-use turn runs to a clean stop. (28c6e32)

## [0.12.0] - 2026-07-07

### Added

- The Anthropic provider is a bus worker. Incremental SSE becomes deltas and a terminal message with stop reason, usage, and tool-use JSON. A malformed event does not crash the decoder. (9f196ea)

## [0.11.0] - 2026-07-07

### Added

- A turn runs from provisioning through streaming, tool dispatch, approval, and steering, and ends stopped or failed. The tool result is fed back into the next step. (509dc56)

## [0.10.0] - 2026-07-07

### Added

- In-process workers register and invoke through the same frames as WebSocket workers. (38c618c)

## [0.9.0] - 2026-07-07

### Added

- Kernel completions return the real payload, and in-process channel traffic shares the actor's clock. (8180328)

## [0.8.0] - 2026-07-07

### Added

- A WebSocket worker can connect with the unmodified iii Node SDK, register a function, and call another worker. (35cc754)

## [0.7.0] - 2026-07-06

### Added

- The catalog, calls, triggers, and channels run on one kernel thread. (dfee1b2)

## [0.6.0] - 2026-07-06

### Added

- A keyed channel delivers its bytes to one consumer, rejects the wrong access key, and expires on its TTL. (85fdc46)

## [0.5.0] - 2026-07-06

### Added

- A call is matched by its id, may finish later, and times out with an error instead of hanging. Disconnect on either side settles it. (dd67cf4)

## [0.4.0] - 2026-07-06

### Added

- Triggers keep durable bindings across reconnects, replay them when a type is registered again, and drop connection-owned triggers when the worker leaves. (f8ddd73)

## [0.3.0] - 2026-07-06

### Added

- Registration frames round-trip, including the looser JSON the iii Node SDK sends. (9207403)

## [0.2.0] - 2026-07-06

### Added

- Functions register on a catalog. The newest registration wins, and a stale worker's disconnect cannot remove it. (c84f407)

## [0.1.0] - 2026-07-06

### Added

- Invocation, keepalive, and worker-registered frames parse and serialize on the iii wire. (0e153ea)
