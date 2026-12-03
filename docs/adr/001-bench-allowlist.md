# ADR 001: Bench allowlist versus mission fail-closed

## Status

Accepted.

## Context

A Terminal-Bench task needs bash, read, and write inside its workspace. The mission policy seed allows bash, web fetch, web search, and MCP tools, and it does not name read_file or write_file. Defaulting the bench at that seed would either deny the tools the benchmark calls or widen what a mission may do.

Policy failures already deny. An unknown verdict, a missing policy worker, and a rule that does not match are denials. That fail-closed behavior is the mission contract and stays there.

## Decision

The headless task command installs its own rules: bash, read_file, and write_file are allowed, and every other tool name is denied. Path escapes stay inside `Workspace.resolve` and come back as tool results, not as a crashed process. Mission policy is a different function and is not edited by this command.

## Consequences

A bench run cannot reach web_fetch, web_search, or an unlisted MCP tool. A mission run does not gain read_file or write_file from this allowlist. Changing either list is a separate decision.

## Note, 2026-11-30 (file tools in missions)

Missions get `read_file`, `write_file`, `edit_file` and, since 8.1.0, `grep` and `glob` (operator decision 2026-11-29; 7.0.0). They are offered by `src/worker/mission/start.zig`, listed in `policy_config.base_offered` and seeded as `allow`. `zygos task run` is unchanged: its tool list, prompt and allowlist stay bash, read_file and write_file, and the bench `read_file` keeps its raw `{"content":...}` reply. The mission tools are separate bus functions in their own namespace, `zygos::files::{read_file,write_file,edit_file,grep,glob}` (`read_file` returns numbered lines with `offset` and `limit`), offered under the same model-facing names. That keeps the bench output unchanged and means a pre-7.0 rule on `zygos::tools::*` cannot allow them. `edit_file` is not offered to the bench and is denied there like any unlisted tool. The statement above that a mission "does not gain read_file or write_file from this allowlist" still holds: the bench allowlist gave missions nothing, this decision did.

## Note, 2026-11-30

`output_recall` (5.9.0) is offered to mission steps and seeded in `policy_config.base_offered`. It is deliberately not added to the bench allowlist or `benchRules()`: `zygos task run` keeps bash, read_file and write_file, and a `output_recall` call there is denied like any other unlisted tool. The bench trim worker does not turn recall on, so its markers carry no id for a tool the model lacks. Changing the bench list stays a separate decision.
