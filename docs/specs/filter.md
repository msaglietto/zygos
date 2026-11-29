# Spec: command-aware output filters (M8, decision Z-09 second half)

> **Status: implemented 2026-08-06** (commits 3ddba50..8b0af27). All of
> S8.1–S8.5 landed. Modules: `src/worker/filter/{dispatch,guard,git,testrun,
> listing,buildlint,cache}.zig`, wired in `src/worker/trim.zig`.
>
> **Measured three ways, and the numbers differ — trust the last one:**
> fixture corpus 86.6%, e2e leg over real git output 63%, and
> `zig build filter-probe` over a seven-command real mix **51%**. The probe is
> authoritative because it is the only measurement over output nobody wrote
> to be measured.
>
> Two deviations from the draft below, both deliberate:
> - The error-signal guard is **not** part of the universal `shouldSkip`. It
>   lives in `shouldSkipOrErrored`, used by git/listing only. Folding it in
>   would have made `testrun`/`buildlint` no-ops on failing runs — exactly the
>   runs whose output matters most.
> - The S8.5 ratio floor is asserted both in-process in `trim.zig` over a
>   fixture corpus **and** in `test/e2e/m8/` (`zig build e2e-m8`) against real
>   `git` output from a real scratch repo.
>
> **What the probe caught that fixtures and the e2e leg both missed.** The
> first probe run reported **6%**, with four of six filters silently
> declining. `hasErrorSignal` substring-matched the whole text, so any output
> merely *discussing* errors counted as failed — this repo's own `git log`
> disabled the git filter because commit messages say "assertion". It is now
> line-anchored, skips diff payload lines, and parses the located
> `file:line:col:` form. Separately, real runners flood output with identical
> repeated lines (`zig build test` here emits one warning 100+ times), a shape
> no fixture had; `guard.collapseRepeats` folds those with a count. Result:
> 6% → 51%, with `zig build test` going 0% → 78%.
>
> **Guards are mutation-checked.** `test/mutation/guards.sh` deletes each
> load-bearing invariant in turn and requires the suite to go red. This exists
> because M8 produced two tests that *looked* like evidence and were not: a
> concurrency test that passed with the mutex deleted, and a diff-payload-skip
> test that passed with the skip deleted. A guard nothing detects the removal
> of is indistinguishable from a vacuous one. All 9 mutants are currently
> killed; run it when touching the guards.
>
> **Tool reply shapes — the corruption class that shipped twice.** The seam
> mishandled a tool's reply shape three separate times: `bash`'s
> `{"exit_code","output"}` made every filter inert; `web_fetch`'s
> `{"url","text"}` and `web_search`'s `{"results":[...]}` were byte-cut into
> unparseable JSON. Each was found individually, after shipping. All five
> shapes the harness produces are now enumerated in one table test
> (`tool_reply_shapes` in `trim.zig`) asserting valid JSON + valid UTF-8 under
> the hostile case (oversized, multibyte, filterable at once). **Any new tool
> must be added to that table.** Structured replies with no text payload are
> shrunk by dropping whole array entries with a count, never by byte offset.
>
> **Envelope unwrapping — the thing fixtures could not catch.** Tools reply
> with an envelope, not bare text: `bash` gives `{"exit_code":N,"output":...}`
> and `web_fetch` gives `{"url":...,"text":...}`. Feeding that straight into
> the pipeline is wrong three ways: the structured-data guard skips every
> filter (M8 was inert on the real path), the payload is escaped so line-based
> filters see one long line, and a byte-level cut lands inside the JSON and
> hands the model something unparseable. `compressEnvelope` unwraps on
> `output`/`text`/`content`, compresses the payload, and re-wraps. Every unit
> test passed before this fix, because each fed the filters bare text no real
> tool produces — the e2e leg is what found it.

`src/worker/trim.zig` implements the *generic* half of Z-09: ANSI strip,
blank-run collapse, head/tail elision. That is lossy in the middle and blind —
it drops the same fraction of a `git diff` as of a stack trace, and it cannot
tell a passing test suite from a failing one.

M8 adds the half Z-09 actually promised: **filters that know what produced the
output**. `git diff` keeps the hunks and drops the index/mode metadata;
`cargo test` with everything green becomes one line; `ls -la` becomes names
without permission bits. Errors, exit codes, and structured data are never
touched.

## Why Zygos can do this cleanly

ztk has to intercept via `PreToolUse` hooks and rewrite the command line,
because it sits outside the agent. Zygos owns the tool boundary — the turn
driver already calls `zygos::output::compress` on every ok tool result. The
filters are a worker behind that seam, not a shell wrapper.

---

## S8.1 — Seam context (the enabling change)

The current seam request is `{"content": <str>}`. A filter cannot dispatch on
that. Extend it, additively:

```json
{ "content": "<raw tool output>",
  "tool":    "bash",          // tool name from the turn's tool table
  "input":   { "command": "git diff HEAD~5" },
  "function_id": "zygos::tools::bash" }  // S8.2 rule 1; set by the driver
```

- `function_id` is an additive, optional field naming the bus function that
  served the tool call. It exists because a tool name alone is ambiguous (see
  S8.2 rule 1). Still not a `docs/PROTOCOL.md` change.
- `tool` and `input` are **optional**. A request without them still works and
  gets the generic trim — every existing test stays green unchanged.
- The driver already has both at the call site (`turn.zig` `compressSeam`,
  called from the `.ok` arm where `tool_name` and `input` are in scope).
- **Raw escape hatch:** if the model's tool input carries `"raw": true`, the
  driver skips the seam entirely. An agent that needs exact bytes says so.
  The model is told once per run: the first zygos marker in any reply carries
  `; "raw":true for all` just before its closing ` ...]` (`TrimWorker.hinted`,
  inserted in `trim.zig`, counted in `sent_bytes`). Later markers are unchanged,
  and replies with no marker do not spend it. No hint is added when the tool's
  output mentions "zygos" in any case, contains terminal escape codes (ESC),
  or, on the entry-cut (JSON array) path only, contains JSON `\u` escapes
  (stripping ANSI joins split words and JSON decoding turns escapes into
  characters, so either can turn tool text into marker shape). Envelopes are
  guarded on their decoded text instead: an escape such as `\u007aygos` or
  `\u001b` in the wire form is already decoded there and caught by the
  "zygos" and ESC guards, so a literal `\u` in a source file is just text and
  never defers the hint (the tool's bytes are never
  rewritten), or when adding it would not
  keep the reply shorter than the input (on the envelope path: both as decoded
  and as sent; for entry cuts: also within `max_bytes`); it waits for a later
  marker. An allocation failure while building the hint falls back to the
  unhinted compressed reply and leaves the hint unspent.
- The MCP bridge drops a top-level `"raw"` from the arguments it forwards,
  unless the tool's schema declares its own `raw` property.
- Reply shape is unchanged: `{"content": <str>}`.

Not a `docs/PROTOCOL.md` change — `output::compress` is a Zygos function on the
bus, not an iii wire message. No human gate needed.

### Test contract
1. `seam request carries tool and input when the driver knows them`
2. `content-only request still trims (back-compat)`
3. `raw:true in tool input bypasses the seam (byte-identical output)`

---

## S8.2 — Filter dispatcher

`src/worker/filter/dispatch.zig` — a pure lookup, no I/O:

```zig
pub const Filter = *const fn (std.mem.Allocator, []const u8) error{OutOfMemory}!?[]const u8;

/// Null ⇒ no filter applies; caller falls back to the generic trim.
pub fn select(tool: []const u8, input_command: ?[]const u8) ?Filter;

/// read_file lookup, keyed by the file path (S8.6).
pub fn selectRead(tool: []const u8, path: ?[]const u8) ?Filter;
```

Rules, in order:
1. `tool` is `bash` ⇒ continue with the command rules below. `tool` is
   `read_file` ⇒ `selectRead(tool, path)` consults the read table keyed by the
   path's basename (S8.6) and never reaches rules 2–4. The `read_file` branch is
   additionally gated on the function id `zygos::tools::read_file`, passed as the
   additive `function_id` field on the seam request (S8.1): an MCP tool can also
   be named `read_file` (as `<server>_<tool>`) and must not get the read filters.
   Any other tool ⇒ null.
2. Tokenize `command`; take argv[0], **basenamed** so `/usr/bin/git` and
   `/opt/homebrew/bin/git` match `git` (ztk's path-qualified-executable
   lesson — an agent must not dodge compression by spelling a full path).
3. Match argv[0] (+ argv[1] where it disambiguates: `git diff` vs `git log`)
   against the filter table.
4. Shell metacharacters (`|`, `&`, `;`, `` ` ``, `<`, `>`, a newline, `$(`) in the
   command ⇒ null. A pipeline's output is not the named command's output.
   Fail open. Detection is **quote-aware**: inside single quotes everything is
   literal; inside double quotes `$(` and backticks still count and backslash
   escapes apply (`\"` does not close the quote). ANSI-C `$'…'` quoting ⇒ null
   (fail open, its escapes are not modelled), and an unbalanced quote ⇒ null.
   So `grep -rn 'a|b' src` and `rg -n "x > y"` select, while `echo "$(rm x)"`
   is null. Three benign wrappers are removed first, so they do not count:
   1. **Trailing `2>&1`.** A command ending in exactly ` 2>&1` (separated by
      whitespace) is matched as if the suffix were absent. Every other
      redirect (`>`, `2>file`, `<`, `&>`, a `2>&1` in the middle or doubled)
      still fails open.
   2. **`python -m pytest`.** `python` or `python3[.N]` followed by `-m pytest`
      selects the testrun filter, like bare `pytest`.
   3. **One `cd DIR &&` prefix.** A single leading `cd DIR && ` is stripped.
      DIR is one token: bare, or in one pair of matching quotes, with no
      whitespace, no shell metacharacters or quotes inside, and not starting
      with `-`. What remains must pass the checks above, so `cd a && cd b && x`,
      `cd a && x && y` and `cd a && x | y` are all null.

   The dedup cache keys on the full original command, so the directory is part
   of the key: `cd a && git status` and `cd b && git status` never dedup into
   each other. The mutating-command check also peels `cd DIR &&` prefixes, so
   `cd x && rm f` invalidates the cache like `rm f`.

**Composition:** filter output is then run through the existing generic
`trim()` as a backstop, so a filter that under-compresses still can't blow the
budget. A filter returning null ⇒ generic trim alone. Behavior is a superset of
today's; nothing regresses.

### Test contract
1. `select maps git/cargo/ls to their filters`
2. `path-qualified argv[0] still matches (/usr/bin/git)`
3. `unknown command ⇒ null ⇒ generic trim`
4. `piped command ⇒ null (fail open)`
5. `tool other than bash/read_file ⇒ null`; `read_file` selects only through
   `selectRead` with function id `zygos::tools::read_file` (an MCP `<server>_read_file`
   gets null)
6. `benign shell wrappers still select`: selects `pytest -q 2>&1`,
   `python -m pytest -q`, `python3 -m pytest tests/ -v`, `cd /app && pytest -q`,
   `cd /app && git status`, `git diff 2>&1`; stays null for `pytest -q | tail -30`,
   `pytest; rm x`, `pytest > out.txt`, `cd a && cd b && pytest`,
   `cd a && pytest && rm x`, `pytest 2>&1 | tail`, `cd $(pwd) && pytest`.
7. `cd-prefixed mutating command invalidates` and `dedup never confuses the
   directory a command ran in` (worker level, `trim.zig`).
8. `quote-aware metacharacters`: selects `grep -rn 'a|b' src` and
   `rg -n "x > y"`; stays null for `echo "$(rm x)"`, `` echo "`x`" ``, an
   unbalanced quote (`grep 'a src`), and `$'\'' | tr` (ANSI-C quoting).

---

## S8.3 — The filters

One file per family, each with its own `test` block. Every filter is a **pure
function** `(arena, text) !?[]const u8` — null means "I looked and decided not
to touch this". No filter ever sees an errored tool result: the driver only
calls the seam on the `.ok` arm.

### Universal invariants (tested per filter)
- **Never touch error text.** If the output matches an error signal for that
  family (`error:`, `FAILED`, `panic`, `fatal:`, a nonzero-exit marker), the
  filter returns null and the raw text survives to the generic trim.
- **Small outputs pass through.** Under 80 bytes ⇒ null (ztk's threshold; not
  worth the risk).
- **Structured formats are sacred.** Output that parses as JSON ⇒ null. The one
  named, operator-approved exception is the three JSON-or-JSON-like lockfiles in
  S8.6 (`package-lock.json`, `bun.lock`, `composer.lock`).
- **Honest markers.** Anything dropped is announced in the same
  `[... zygos ... ]` style the generic trim uses, with counts.

| File | Covers | Keeps | Drops |
|---|---|---|---|
| `filter/git.zig` | `git diff`, `git log`, `git status` | hunk headers + `+`/`-` lines, commit subjects, changed paths | `index abc..def`, `old/new mode`, `similarity index`, context lines beyond 1, log bodies/authors |
| `filter/testrun.zig` | `zig build test`, `cargo test`, `pytest`, `go test`, `npm/pnpm/yarn test`, `jest`, `vitest` | every failure + its assertion/trace, the final tally line | per-test PASS lines, progress spinners, timing noise |
| `filter/listing.zig` | `ls`, `find`, `tree`, `wc`, `du` | file/dir **names** (bounded head), the total count | permission bits, owner/group, sizes, timestamps |
| `filter/search.zig`, `filter/read.zig` | `grep`/`rg`/`git grep`; `read_file`, `cat FILE` | see S8.6 | see S8.6 |
| `filter/buildlint.zig` | `zig build`, `cargo build/check`, `go build`, `tsc`, `eslint`, `ruff`, `clippy` | diagnostics (file:line:col + message), the summary line | progress/`Compiling …` lines, repeated notes, duplicate diagnostics with counts |

`filter/git.zig` is the highest-value one (ztk's own numbers: 92k → 18k on one
`git diff`) and lands first.

### Per-filter test contract (each file)
1. `<family> golden fixture compresses` — a recorded real output, held as an
   inline `const` in the filter's own file, asserted against an expected
   compressed form
2. `error output passes through untouched (null)`
3. `output under 80 bytes ⇒ null`
4. `JSON output ⇒ null`
5. `dropped counts in the marker are accurate`
6. `no leaks (testing.allocator)`

---

## S8.4 — Session dedup cache

Z-09's third promise. Running `git status` three times unchanged should cost
one full output and two one-liners.

`src/worker/filter/cache.zig`, owned by `TrimWorker` (no new bus function):

- Key: `hash(tool ++ (command orelse path))`: the full original command, or for
  `read_file` the path, so `cd a && git status` and `git status` are different
  keys and two `read_file` calls on different files no longer share one. Value: `hash(raw output)` + timestamp.
- Repeat call, same key, same output hash, within TTL ⇒ reply
  `[... zygos: output unchanged since <N>s ago; see the earlier result ...]`.
- Output differs ⇒ full filtered output, cache updated.
- TTL by command class: volatile (`git status`, `ls`) 30s; medium (test
  runners, and the `search` and `lockfile` families of S8.6) 120s; slow
  (`git log`) 300s.
- **Mutating commands invalidate.** `git add`/`commit`/`checkout`, `write_file`
  ⇒ clear the whole cache. Correctness over hit rate.
- Bounded: 64 entries, LRU eviction. Cleared on `TrimWorker.stop`.

Reuses `context_recall.zig`'s TTL discipline rather than adding a `state`
worker (which does not exist).

### Test contract
1. `identical repeat within TTL ⇒ unchanged marker`
2. `changed output ⇒ full result, cache updated`
3. `expired TTL ⇒ full result`
4. `mutating command invalidates`
5. `cache bounded at 64 entries (LRU)`
6. `no leaks across many turns`

---

## S8.5 — Savings evidence

Z-09 said "savings report to `budget::record` (`rtk gain` for free)". The trim
worker already casts `saved_bytes`. M8 adds:

- `zygos::output::stats` → `{"calls":N,"matched":M,"filtered":F,"deduped":D,"raw_bytes":B,"sent_bytes":b}`
  so a mission's compression ratio is inspectable, and the mission-level budget
  ledger (M7) prints these at terminal state.
- A `test/e2e/m8/` script running a scripted turn whose tool outputs are the
  golden fixtures, asserting the end-to-end ratio clears a floor (**≥60%** on
  the fixture corpus — deliberately below ztk's 90% headline, which is measured
  over a command mix we do not control).

---

## S8.6 — Reads and search

The reads-and-search slice of the rtk port (rtk is Apache-2.0 for the search
ideas; the lockfile parsers are written from the file formats, not from rtk's
BUSL engine code). Two new filters, two new dedup families (`search`,
`lockfile`, TTL 120s), and a small change to `listing`.

### Read safety

There is **no Edit tool**: `write_file` overwrites whole files. A model that
reads a file, sees a silently altered view, and writes it back destroys the
file. So read output must never silently change bytes:

- No comment stripping and no `FilterLevel`. Source files are never reshaped.
- A read gets only (a) the lockfile collapse below and (b) the existing generic
  head/tail elision. For `read_file`, the elision marker states the **exact
  dropped line range** and tells the model to re-read with `"raw":true` before
  any `write_file`. `src/worker/trim/text.zig` gains a line-range marker variant
  for this; the default marker text is unchanged for every other tool.
- `head` and `tail` get no filter: the agent picked the window.
- `cat FILE` with exactly one operand and no flags shares the `read_file` path
  (same read table, same marker, same cache key shape).

### `filter/read.zig` — lockfile collapse

Keyed by the **exact basename** of the path: `Cargo.lock`, `poetry.lock`,
`uv.lock`, `yarn.lock` (v1), `pnpm-lock.yaml`, `go.sum`, and, as a **named,
operator-approved exception** to the "JSON passes through" invariant,
`package-lock.json`, `bun.lock`, `composer.lock`. No other basename (including
`foo.lock`, `Cargo.lock.bak`) selects.

Output is a sorted, deduplicated `name@version` list, one per line, plus a
marker such as
`[... zygos read: Cargo.lock, 214 packages; checksums/sources/deps dropped ...]`.
A parse failure or zero packages ⇒ null (raw text survives to the generic trim).
Each parser is written from the file format itself.

### `filter/search.zig`

Covers `grep`, `egrep`, `fgrep`, `rg`, `git grep`. Three output shapes:

- **`grouped`**: chosen when every line parses as `PATH:DIGITS:rest`. PATH ends
  at the first `:DIGITS:`; `git grep` `rev:path:N:rest` is handled. Output is a
  `PATH (K matches)` header followed by `N:rest` lines. Caps: 25 matches per
  file, 200 total, each line cut at 240 bytes on a UTF-8 boundary. Any line that
  does not parse ⇒ fall back to `flat` for the whole output.
- **`flat`**: per-line truncation (240 bytes, UTF-8 safe) plus the 200-line total
  cap, with an honest marker.
- **`fileList`**: fold the shared directory prefix, cap 200 entries.

Output whose first line starts with `grep:` or `rg:`, or with git-grep `fatal:`,
⇒ null.

**Shape and bypass, decided from the flags** (parsed per engine, including
bundled short flags such as `-rnc`):

- Bypass (`select` returns null, because the flag alters the line format):
  grep `-c -o -q -b -Z -z -T --silent`; rg `-c --count-matches -o -q -b -0
  --json --vimgrep --column --passthru -r/--replace`. (rg `-L` is *follow*, not
  a bypass.)
- `-l`, `-L` (grep only), `--files` ⇒ `fileList`.
- `-n` without context flags ⇒ `grouped`.
- Anything else ⇒ `flat`.

**Deviation from the universal error rule**, as `testrun` has: search uses
`shouldSkip` plus its own stderr bail, **not** `shouldSkipOrErrored`. A match
line containing `error:` is search content and must still compress; only
`grep:`/`rg:`/`fatal:` diagnostics bail.

### Listing change

`wc` is routed to `listing`. A trailing `total` line (from `wc`, `du -c`) is
kept **outside** the 200-entry cap, so the grand total is never dropped.

### Test contract

Per filter (`search`, `read`), on top of S8.3's list, tests live in each file:
1. `<filter> golden fixture compresses` (inline const)
2. `error / stderr output passes through (null)`; search: a match line with
   `error:` still compresses, `grep:`/`rg:`/`fatal:` ⇒ null
3. `output under 80 bytes ⇒ null`
4. `JSON ⇒ null`, except the named lockfiles which collapse
5. `marker counts are accurate` (packages, matches, dropped lines)
6. `regrouped lines reconstruct the originals` (search grouped: header path +
   `N:rest` rejoin to the source lines, for kept lines)
7. `no leaks (testing.allocator)`
8. `read_file marker states the exact dropped line range and the "raw":true
   advice`; the default text marker is unchanged
9. `select`: bypass flags (including bundled `-rnc`), `-l`/`-L`/`--files` ⇒
   fileList, `-n` ⇒ grouped, `rg -L` not a bypass, `cat FILE` shares read path,
   `head`/`tail` ⇒ null
10. `dedup key uses command orelse path` (two files never share a key)
11. `listing keeps a trailing total outside the cap`

**Mutation guards** (`test/mutation/guards.sh`, to add): removing the search
stderr bail; removing the bypass-flag check; removing the unbalanced-quote
check; relaxing the lockfile basename gate; dropping the path from the cache
key; dropping the listing total keep. Each must turn a test red.

---

## Port vs depend

ztk is MIT, Zig 0.16, zero-dep — the same toolchain. But taking it as a
`build.zig.zon` entry is a **human-gated `new_dependency`** (GOAL.md), and its
filter set is coupled to its own hook/CLI shell.

**Decision: port the ideas, not the code.** Each filter here is a small pure
function against a golden fixture, written test-first in Zygos' own style,
attributed to ztk/rtk in the module docstring. No gate needed, no upstream
coupling, and the filters stay shaped by *our* seam (which has structured tool
input ztk never gets to see).
