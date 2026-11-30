---
name: verify-zygos
description: Start, check, drive and stop the zygos agent-harness binary (zygos), with a map of its features and entry points. Use when verifying a change to zygos, or when called from verify-changes.
---

zygos is one Zig binary with four surfaces and no UI: the bare kernel (`zygos`, a WebSocket bus on `127.0.0.1`), `zygos mission ...`, `zygos task ...` and `zygos mcp-gateway` (MCP over stdio). This skill drives the real binary offline, against a localhost provider stub and scratch folders, and captures proof. `zig build test` proves the algorithms; this proves the wiring. The feature map is in [features/index.md](features/index.md).

Used on its own with no change named, run a smoke check: Start, Ready check, each driven feature's Proof, then Stop. Save evidence in a scratch folder outside the repo (the default of `run-init.sh`). Report that it proves the setup works, not any change.

App root: `src/`, `build.zig`, `build.zig.zon`, `examples/providers.toml` (compiled into the provider catalog), `examples/quickstart/zygos.zon`, and the harness files the steps run (`test/e2e/m45/stub.js`, `test/e2e/node-sdk/`, `test/e2e/ws/`). Shared package: `websocket.zig` (pinned in `build.zig.zon`, unpacked under `zig-pkg/`).

All commands run from the repo root. `V` below is shorthand; each command sets it itself, so it works in a fresh shell:

```bash
V=.agents/skills/verify-zygos/scripts
```

Every script prints its usage in its header comment (`head -12 .agents/skills/verify-zygos/scripts/<name>.sh`).

## Rules for a run

- Offline only. No real provider keys, no real `~/.agents/providers.toml`, no real vault, no network. `mission.sh` pins `AI_PROVIDERS_CONFIG` and `ZYGOS_CONFIG` to the run's fixtures and refuses without them; never call `zygos mission start|resume|queue` bare. `mission trace` and `mission dashboard` read only the planning folder and are safe bare (checked: a garbage `AI_PROVIDERS_CONFIG` and `ZYGOS_CONFIG` leave trace output byte-identical). Live `task run --model`, `test/smoke/`, `test/e2e/anthropic` and `test/e2e/openai` are paid and out of scope.
- Bare `zygos` binds loopback and does not authenticate peers. Never change the bind, and never drive or stop a listener this run did not start.
- The mission bash tool is a real shell (not jailed) with the workspace as cwd. Workspaces live in the run folder, never in the repo or `$HOME`.
- Use the real user path. Don't call internals, don't loosen a gate or policy to get a pass. A denied, parked or refused result is a valid observation: record it as such, never as a pass.

## Start

1. **Is something already running?** Run `pgrep -fl 'zig-out/bin/zygos' ; lsof -nP -iTCP:49134 -sTCP:LISTEN` (both exit `1` when nothing matches, which is the normal case). A kernel or mission you see there belongs to someone else: leave it alone and don't stop it. This skill never needs port 49134: `kernel.sh` picks a free port.
2. **Toolchain.** Zig 0.16.x (`build.zig.zon` sets `minimum_zig_version`; 0.17 cannot build it) and Node (any recent version; the stub uses only `http`). `scripts/zig-path.sh` finds Zig 0.16 in `ZYGOS_ZIG`, then `zig` on PATH, then `~/.local/zig/zig-*-0.16.0/zig`. On this machine plain `zig` is 0.17 and 0.16 lives at `~/.local/zig/zig-aarch64-macos-0.16.0/zig`. If none is found, install it: download `https://ziglang.org/download/0.16.0/zig-aarch64-macos-0.16.0.tar.xz`, check sha256 `b23d70deaa879b5c2d486ed3316f7eaa53e84acf6fc9cc747de152450d401489` (the pin in `.github/workflows/ci.yml`), and unpack it into `~/.local/zig`.
3. **Build.** `.agents/skills/verify-zygos/scripts/build.sh` runs `zig build --fetch` (needs the network once per machine, for `websocket.zig`; later runs hit the cache) and `zig build`. About 10 s from a clean clone. Output: `zig-out/bin/zygos`. Build from a clean tree: a dirty `src/` embeds `git_sha` `unknown`, and `task run` then refuses (`task: refusing to write a trial without a git sha`, exit `2`). Ignored files (`.agents/`, `.claude/`, `.zig-cache/`) don't count.
4. **Open a run.** `.agents/skills/verify-zygos/scripts/run-init.sh [evidence-dir]`. It prints `RUN=<temp folder>` and `EVIDENCE=<folder>`. The run folder path is kept in the pointer file `.zig-cache/verify-zygos.run` (the script checks with `git check-ignore` that it is ignored). It exits `1` if a run is already open in this checkout: close that one with `stop.sh` first. Pass the caller's evidence folder when there is one; the default is `${TMPDIR:-/tmp}/zygos-verify-evidence/<stamp>`.
5. **Provider stub (missions only).** Don't start one during Start: each feature's steps call it right before each mission. `.agents/skills/verify-zygos/scripts/stub.sh [default|dedup|raw]` starts a fresh localhost SSE stub, records its pid and port, and writes `providers.toml`, `zygos.zon` and `brief.md` into `<run>/scratch`. The stub answers in script order, so **every mission needs its own `stub.sh` call** (it stops the previous stub first). `task run --offline` and `mcp-gateway` need no stub.
6. **Kernel (bus features only).** `.agents/skills/verify-zygos/scripts/kernel.sh` starts bare `zygos` on a free loopback port and prints `READY port=<p> pid=<n>`. The port is in `<run>/scratch/kernel.port`. `ZYGOS_TOKEN` and `ZYGOS_ALLOW_ORIGIN` pass through from your env. Missions, tasks and the gateway boot their own in-process kernel.

Env vars (names only; tests and this skill never need a secret): `AI_PROVIDERS_CONFIG` and `ZYGOS_CONFIG` (set by `mission.sh` to the run's fixtures), `ZYGOS_APPROVAL_TIMEOUT_MS` (default `3000` in `mission.sh`), `ZYGOS_INVOKE_TIMEOUT_MS` (`60000`), `ZYGOS_LOG` (`info` in `mission.sh` and `kernel.sh`; the binary defaults to `warn`), `ZYGOS_VAULT_ROOT` (removed by `mission.sh`; set to a scratch folder for the gateway), `ZYGOS_PORT`, `ZYGOS_TOKEN`, `ZYGOS_ALLOW_ORIGIN` (kernel). Live keys (`DEEPSEEK_API_KEY`, `OPENROUTER_API_KEY`, `ANTHROPIC_API_KEY`, `OPENAI_API_KEY`) come from the operator's login shell and are never used here.

Test data: all of it is created per run under `<run>/scratch` (stub fixtures, workspaces, planning folders, a scratch vault) and deleted by Stop. Nothing to seed or reset.

Second copy: yes. Each checkout has its own pointer file, so two clones can run at once. Within one checkout only one run is open at a time. Every port is chosen free per run.

## Ready check

```bash
.agents/skills/verify-zygos/scripts/doctor.sh
```

Read-only (it writes only to a mktemp folder it deletes). Exit `0` and a line `OK    binary built from HEAD <sha>` (or `built from <sha>; ... src/ and build files are identical`) means ready. `BLOCK` lines exit `1`: a missing or stale binary proves nothing about a change, so rebuild with `build.sh`. `WARN` lines (no Zig 0.16, missing `iii-sdk`, a listener on 49134, an open run) don't block. Run after Start step 4, it always warns `a verify run is open in this checkout`; that one is expected.

## Drive

The tool is the binary itself, through the scripts in `scripts/`. Handles are CLI commands and flags (`zygos mission start|resume|queue|trace|attach|dashboard`, `zygos task run|score`, `zygos mcp-gateway`), files the run writes (`mission.json`, `LEDGER.md`, `events.jsonl`, `trial.json`), and the bus port. There is no login.

- Each command starts with `V=...` and reads run state from files: `T=$(.agents/skills/verify-zygos/scripts/run-dir.sh)` gives the run folder, `run-dir.sh --evidence` the evidence folder. Nothing depends on a variable from an earlier call.
- Missions: `mission.sh <name> <answers> start|resume [flags]`. `<answers>` is piped to stdin (`'y\n'` approves the completion gate; `none` closes stdin so nobody answers). It saves `<evidence>/mission-<name>.{out,err,exit}` plus copies of `mission.json`, `LEDGER.md`, `events.jsonl`. Set `MISSION_EV=<label>` to rerun a name without overwriting its evidence.
- Any other command: `ev.sh <name> <command...>` saves `<evidence>/<name>.{out,err,exit}` and prints `exit=<n>`. Use it for `task`, `trace` and `mcp-gateway`, so the exit code is the command's own and not that of a pipe.
- Prefer these scripts and the existing harnesses (`test/e2e/node-sdk/e2e.mjs`, `test/e2e/ws/admission.mjs`, `test/e2e/*/run.sh`) over new ones. The `run.sh` scripts call `zig build`, so run them with Zig 0.16 first on PATH: `PATH="$(dirname "$(.agents/skills/verify-zygos/scripts/zig-path.sh)"):$PATH" ./test/e2e/m45/run.sh`.
- Created things: every pid goes in `<run>/scratch/*.pid` as it starts (`stub.sh`, `kernel.sh` do this). Every file the run writes is under `<run>/` or the evidence folder.

Per-feature steps are in [features/](features/index.md). The index is long (every line lists its full Touches). To find the features a change can break, run `.agents/skills/verify-zygos/scripts/touches.sh [path...]` (no paths: the working-tree diff against `HEAD` plus untracked files). It matches file entries exactly and folder entries by prefix, and prints `<path>: none` for a path outside the app.

## Evidence

Write into the evidence folder (`run-dir.sh --evidence`). A proof has:

- the exact command, its stdout, stderr and exit code (`mission.sh` and `ev.sh` save all three; `task` prints only to stderr);
- the resulting state read a second way: `LEDGER.md`, `mission.json`, `events.jsonl`, `zygos mission trace` output, `trial.json`, files the bash tool wrote in the workspace;
- the binary identity: the `doctor.sh` line, or `git_sha` in a `trial.json`.

Copy any workspace file you cite into the evidence folder before Stop, since Stop deletes the run folder.

## Stop

```bash
.agents/skills/verify-zygos/scripts/stop.sh
```

It kills only the pids this run recorded in `<run>/scratch/*.pid`, and only while each is still a `zygos` or `node` process; never `pkill zygos`. It deletes the run folder (only when the pointer names a `zygos-verify-XXXXXX` folder; any other value deletes nothing and exits `1`) and the pointer file, and keeps the evidence folder. It works after a partial run (missing pid files, missing run folder, no pointer) and exits `0` with `no open run` when there is nothing to close. Missions, tasks and the gateway exit on their own; a kernel and stubs are the only long-lived processes. No data outside the run folder is touched, so there is nothing to reset. Check: `pgrep -fl 'stub.js|zig-out/bin/zygos'` exits `1` (nothing found) once the run's processes are gone.

## Limits

- Live provider runs (`task run --model`, `test/smoke/`, `zig build smoke-*`, `test/e2e/anthropic`, `test/e2e/openai`) need paid keys and the network. Not checked here.
- `web_fetch` and `web_search` (Brave) need the network and, for search, a key. Not driven; unit tests cover URL validation offline.
- The TUI (`mission start` on a tty without `--no-tui`) and its approval prompt need a live terminal. Piped runs fall back to the console prompt, so a piped run proves nothing about the TUI.
- `test/mutation/guards.sh` rewrites files under `src/` in place and restores them. Run it only on a clean tree, never as part of a driven step.
- The eval/ benchmark runner (Harbor, Docker, paid keys) is a separate tool, not covered by this skill.
