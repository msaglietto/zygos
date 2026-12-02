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
- In a mission the same marker also carries `; full output: output_recall
  id=rN`, which reads the shortened text back without re-running the command
  (`docs/specs/output-recall.md`).
- Older results already in the conversation are shortened the same way by the
  turn itself, with the same ids (`docs/specs/turn.md`, "History compression");
  that is not part of this seam.
- The MCP bridge drops a top-level `"raw"` from the arguments it forwards,
  unless the tool's schema declares its own `raw` property.
- Reply shape: `{"content": <str>}`, plus the optional `"recall_id":"rN"` and
  `"recall_bytes":N` when this call stored a recall entry (`docs/specs/turn.md`,
  "History compression").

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
| `filter/git.zig` | `git diff`, `git log`, `git status` | hunk headers + `+`/`-` lines, commit subjects, changed paths | `index abc..def`, `old/new mode`, `similarity index`, context lines beyond 1, log bodies/authors. `git log` is touched only when a line is a `commit <7-40 hex>` header (optionally followed by ` (decorations)`): `--oneline` output and a subject that merely starts with "commit " pass through, and an explicit `--format=…`/`--pretty=…` (or the flag followed by its value) other than `medium` is not selected at all |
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
- **Mutating commands invalidate.** `git add`/`commit`/`checkout`, `write_file`, `edit_file`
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

Bench runs have **no Edit tool**: `write_file` overwrites whole files. A model
that reads a file, sees a silently altered view, and writes it back destroys the
file. So read output must never silently change bytes. (A mission also has
`edit_file`, which needs only the text it replaces; its `read_file` reply is
numbered, see "Numbered mission reads" below.)

- No comment stripping and no `FilterLevel`. Source files are never reshaped.
- A read gets only (a) the lockfile collapse below and (b) the existing generic
  head/tail elision. For `read_file`, the elision marker states the **exact
  dropped line range** and tells the model to re-read with `"raw":true` before
  any `write_file`. `src/worker/trim/text.zig` gains a line-range marker variant
  for this; the default marker text is unchanged for every other tool.
- In read mode the byte-fallback cut (one giant line, or head+tail still over
  the cap) inserts no line break: the marker sits inline between the two kept
  slices, so the kept bytes are exact slices of the file and no break appears
  that the file lacks.
- `head` and `tail` get no filter: the agent picked the window.
- **Numbered mission reads.** A mission's `read_file` is the bus function
  `zygos::files::read_file` (docs/specs/file-tools.md): its payload is
  numbered lines, not the file's text. The seam treats it as a read (exact-slice
  elision, no ANSI strip, no blank-run collapse) but never as a lockfile: the
  collapse parses the file's own bytes and would misread the number prefixes,
  so `selectRead` is not consulted for that id. The elision marker reads
  the file line numbers off the number prefixes at the cut: `[... zygos elided
  lines 121-1920 (1800 lines, B bytes); read them with offset=121 limit=200,
  or "raw":true for the whole reply ...]`, where `limit` is half the line
  budget at most. Lines without a number prefix get a plain marker (`elided N
  of M lines ...; read the missing lines with offset and limit ...`). It does
  not mention `write_file`. A default mission read (300 lines and its note) is
  inside the 400-line mission budget, so only an explicit large `limit` is
  elided (or very long lines, which can still pass the 64 KiB byte cap). The bench function id `zygos::tools::read_file` is unchanged.
- `cat FILE` with exactly one operand and no flags shares the `read_file` path
  (same read table, same read-mode elision and marker). Like `read_file`, the
  read mode is gated on the bus function id (`zygos::tools::bash`), not the tool
  name: an MCP tool named `bash`, or a reply with no function id, gets none. Its cache key is the
  full command under tool `bash`; `read_file` is keyed by its path.
  The operand is unquoted first and must be non-empty and not start with `-`
  (so `cat '-n'` and `cat ''` are not plain reads). An **unquoted** operand
  containing `*`, `?`, `[`, `{` or `~` expands to several files and is not a
  plain read; the same characters inside quotes are literal. A `$` in the
  operand (`cat $D/Cargo.lock`, `cat "$F"`, `cat ${F}`) names a path the shell
  chooses and is not a plain read unless the whole operand is single-quoted.
  The executable must be literal here too (same check as `select`): `$X/cat f`,
  `'/bin'/cat f` and `/b\in/cat f` are not plain reads.
- **Capped bash output.** `bash` output is cut at `output_cap` (1 MiB,
  `tools_ops.zig`). A payload at least that long is a prefix, so no treatment
  may claim completeness: for `bash` (function id `zygos::tools::bash`) it gets no read-mode elision and no
  `lockfile` or `search` selection, only the plain generic trim. Other families
  are unchanged.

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
A record the parser started but could not complete (a `[[package]]` with a name
and no version, a `[[package...` line that is not the exact header (a trailing
`# comment` is fine), a yarn entry with no `version` line, a top-level yarn
line not ending in `:` or a `version "1.0` with no closing quote, a composer or npm entry
without a version; npm workspace `link` entries excepted; a go.sum line with
fewer than three fields, no `h1:` hash, an empty hash after `h1:`, or a version
that does not start with `v`; a bun.lock `"name": [` entry whose
`"name@version"` string is unclosed or has no version; a pnpm package key with
no parseable `name@version`) ⇒ null, and so is any record whose name or version
is empty, so the marker count is never a silent undercount. Each parser is written from the file format
itself.

The collapse marker carries the same `write_file` warning as the elision
marker: `...; checksums/sources/deps dropped; this is not the file: re-read with
"raw":true before write_file ...]`. A collapsed text is a summary, not the
file, so when it is still over the generic line or byte cap it gets the **plain**
trim marker (`zygos trimmed ...`), never the read-mode line range: the
summary's line numbers are not the file's.

### `filter/search.zig`

Covers `grep`, `egrep`, `fgrep`, `rg`, `git grep`. Three output shapes:

- **`grouped`**: chosen when every line parses as `PATH:DIGITS:rest`. PATH ends
  at the first `:DIGITS:`; `git grep` `rev:path:N:rest` is handled. Output is a
  `PATH (K matches)` header followed by `N:rest` lines. Caps: 25 matches per
  file, 200 total, each line cut at 240 bytes on a UTF-8 boundary. Any line that
  does not parse ⇒ fall back to `flat` for the whole output. Output is held to
  `max_output_bytes` (12 KiB) and `max_output_lines` (240, headers and markers
  included), both under the generic trim's 16 KiB / 256-line caps, which would
  cut mid-record and strip the path header from the tail (a test pins the line
  budget below the generic default): `grouped` stops at a whole file record,
  never emitting a match line without its header, and ends with
  `N more matches in M more files not shown`. Room for the closing markers is
  reserved before a record is admitted, so the budgets hold with them. So does any line
  that starts with `DIGITS:` (filename-less `N:content` output, whose content
  may itself hold `:DIGITS:` such as a timestamp).
- **`flat`**: per-line truncation (240 bytes, UTF-8 safe) plus the 200-line total
  cap and the byte budget (stopping at a line boundary, markers included), with
  an honest marker.
- **`fileList`**: fold the shared directory prefix, cap 200 entries and the byte
  budget (line boundary, marker included). With no shared prefix the list is
  still emitted, cut at whole entries with the marker, when it exceeds the cap
  or the byte budget; null only when nothing would shrink.

Output containing a NUL byte ⇒ null (binary or `--null-data` output).

Output with a line starting `grep:`, `egrep:`, `fgrep:` or `rg:`, or with
git-grep `fatal:`, ⇒ null.

**Shape and bypass, decided from the flags** (parsed per engine, including
bundled short flags such as `-rnc`):

- Bypass (`select` returns null, because the flag alters the line format):
  grep `-c -o -q -b -Z -z -T --silent`; rg `-c --count-matches -o -q -b -0
  --json --vimgrep --column --passthru -r/--replace`. (rg `-L` is *follow*, not
  a bypass.)
- `-l`, `-L` (grep only), `--files` ⇒ `fileList`.
- `-n` without context flags ⇒ `grouped`, unless the invocation drops the
  filename (grep and `git grep` `-h`/`--no-filename`, rg `-I`/`--no-filename`),
  which ⇒ `flat`.
- Anything else ⇒ `flat`.
- Each token is unquoted before it is classified (quoted spans are
  concatenated, as the shell does), so `grep "-o" x f` bypasses like
  `grep -o x f`. A token that starts with `-` or a quote and cannot be decoded
  (a backslash, concatenated spans that overflow) ⇒ `select` returns null.
- rg also bypasses on `--null-data`, as grep and `git grep` already do.
- A token the shell would rewrite before the program sees it makes `select`
  return null: a backslash outside quotes (`grep \-o x f`), or a parameter
  expansion (`$PAT`, `${VAR:--o}`, `$1`, `$@`) outside single quotes, including
  inside double quotes. Single-quoted `'$x'` and `'a\b'` stay literal; a lone or
  trailing `$` (`"foo$"`) is not an expansion. A backslash inside double quotes
  skips the next byte (`\"` does not close them). The value of `-e`, `-A` and
  the other value-taking flags is not a flag position, so it is not classified,
  but an expansion outside every quote there (`rg -e $PAT src`) word-splits
  into extra arguments and ⇒ null; `-e "$P"` stays allowed.
- `argv[0]` must be literal: a `$`, backslash or quote in it (`$DIR/cat`,
  `'/usr/bin'/git`) ⇒ null for every route.
- `git log` with `--format`/`--pretty` set to anything but `medium` ⇒ null: custom
  formats pass through untouched.
- `find` with `-exec`, `-execdir`, `-ok` or `-okdir` ⇒ null: its output is the
  command's, not a listing.
- rg `-N` / `--no-line-number` turn line numbers off and the last of
  `-n`/`-N` wins, so `rg -n -N` is `flat`.
- `git` global options that take a value (`-C`, `-c`, `--git-dir`,
  `--work-tree`, `--namespace`, `--config-env`, `--super-prefix`, as a separate
  token) have it consumed before the subcommand is resolved, so
  `git -C grep log` is `log`, not `git grep`. `--opt=value` forms need nothing;
  other flags are skipped as before.

Pipeline detection treats `$'` as ANSI-C quoting only outside quotes: inside
single or double quotes it is a literal (`grep -rn 'foo$' src` selects), while
`$(` still fails open outside single quotes.

**Deviation from the universal error rule**, as `testrun` has: search uses
`shouldSkip` plus its own stderr bail, **not** `shouldSkipOrErrored`. A match
line containing `error:` is search content and must still compress; only
`grep:`/`egrep:`/`fgrep:`/`rg:`/`fatal:` diagnostics bail.

### Listing change

`wc` is routed to `listing`. A trailing `total` line (from `wc`, `du -c`) is
kept **outside** the 200-entry cap, so the grand total is never dropped. The
line counts as a total only when its first column is a count or size (`wc`:
digits; `du`: digits, optional fraction, optional `K/M/G/T/P/B`) and its last
token is `total`; a `find` path such as `./src/monthly total` is an entry.
Only `wc` and `du` are routed to the variant that keeps a total
(`listing.runWithTotal`); `ls`, `find` and `tree` use `listing.run`, which
never promotes one, so a `find` path named `123 total` is an entry too.

### Envelope size

The same strict-size rule covers a bare-text (non-envelope) reply: if the
trimmed text is not strictly shorter than the original (a line one byte over
the cap whose byte cut plus marker is longer), the original goes out and
`sent_bytes` counts it.

A tool reply envelope that was trimmed is sent only when it is strictly shorter
than the original once the marker is JSON-escaped; otherwise the original goes
out untouched, and `sent_bytes` counts that untouched payload, not the discarded
compression.

### Test contract

Per filter (`search`, `read`), on top of S8.3's list, tests live in each file:
1. `<filter> golden fixture compresses` (inline const)
2. `error / stderr output passes through (null)`; search: a match line with
   `error:` still compresses, `grep:`/`egrep:`/`fgrep:`/`rg:`/`fatal:` ⇒ null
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

**Mutation guards** (`test/mutation/guards.sh`): the search line budget, the
escaped/expanded token bail, git option-value consumption and the `bash`
function-id gate for `cat` each have a mutant too. Also removing the search
stderr bail; removing the bypass-flag check; removing the unbalanced-quote
check; relaxing the lockfile basename gate; dropping the path from the cache
key; dropping the listing total keep; the `find -exec` rejection; the `git log`
commit-header requirement; the unquoted-expansion check on a flag value; the
literal `argv[0]` check; capping a prefix-less file list; the bare-text
strict-size rule. Each must turn a test red.

---

## S8.7 — Long-tail table

rtk ships 62 small TOML filters (`brew install`, `df`, `ps`, `systemctl
status`, `shellcheck`, `terraform plan`, `helm`, `pulumi`, ...). Zygos carries
them as a **built-in, compiled-in table** applied to `bash` output. It is not
configurable: there is no filter file, no `zygos.zon` hook, no environment
switch. Changing the table means regenerating it from rtk and shipping a new
binary.

Source: rtk (https://github.com/rtk-ai/rtk) commit
`1c6fe07c82acff1ef703fc9b750a91776583c5e3`, `src/filters/*.toml` and the
pipeline of `src/core/toml_filter.rs` (Apache-2.0; attribution in
`THIRD_PARTY_NOTICES.md` and the headers of the two files below). Nothing from
rtk's `engine/` or `proxy/` (BUSL-1.1) was read or used.

| File | Role |
|---|---|
| `scripts/gen_longtail_table.py` | Reads an rtk checkout, writes `longtail_table.zig` (run `zig fmt` on it). Needs Python 3.11+. Not part of the build. |
| `src/worker/filter/longtail_table.zig` | Generated, do not edit. 62 entries, 151 ported test cases. |
| `src/worker/filter/longtail.zig` | The engine: `apply` (rtk's pipeline) and `runEntry` (the seam-facing wrapper). |
| `src/worker/filter/regex.zig` | The std-only matcher the table's patterns run on. |

### Engine

Stage order is rtk's: `strip_ansi`, `match_output` short-circuit (a rule is
skipped when its `unless` also matches), `strip_lines_matching` or
`keep_lines_matching`, `truncate_lines_at`, `head_lines`/`tail_lines`,
`max_lines`, `on_empty`. `replace` is not implemented because no rtk filter
uses it (the generator asserts that). `filter_stderr` is carried but inert:
Zygos's `bash` already merges stderr into the output.

`apply` is rtk's pipeline plus the short-circuit rule below, so the ported
cases pin it. `runEntry` wraps
it with the universal invariants of S8.3:

- `guard.shouldSkipOrErrored`: under 80 bytes, structured data and error
  signals pass through untouched. "Structured" is checked by parsing: output
  that is one JSON value, or one JSON value per non-blank line (`jq -c`), is
  data and passes through (`jq .description package.json` printing a long JSON
  string must not be cut into invalid JSON).
- The result ends with an honest marker,
  `[... zygos long-tail NAME: N lines in, M out ...]`, and is taken only when
  strictly smaller than the input (`keepIfSmaller`).
- rtk's own `... (N lines omitted)` / `... (N lines truncated)` lines are
  kept as rtk writes them: the ported tests pin that text.

### The short-circuit rule

rtk's `match_output` replaces the whole output with one message when a pattern
matches anywhere in it. rtk saw stdout only; Zygos merges stderr in, so one
matching line can sit next to content it says nothing about (`brew install
ripgrep jq`: a ripgrep install, its Caveats block, and `jq ... is already
installed`, which would collapse to `ok (already installed)`).

**Rule:** a short-circuit fires only when at most `short_circuit_max_lines` (4;
`brew-install` uses 3, since a lone already-installed package leaves exactly
three lines and a second installed package adds a cellar line)
non-blank lines survive the entry's own `strip_lines_matching` /
`keep_lines_matching`. Lines the entry would strip anyway (downloads, `Using`
lines, blanks) are not content; anything beyond that cap is, so the
entry filters line by line instead and the matched line is just one of them.
The `unless` check is unchanged. A single install of `jq` whose only
surviving lines are the warning and the reinstall hint still collapses; an
install of anything else next to it does not. `brew-install` also needs
`already installed and up-to-date` in a surviving line: an already-installed package that is unlinked or
has an upgrade waiting prints the same three lines, and the `brew link` or
`brew upgrade` command stays visible.

### Failure and exit status

The table rewrites or replaces whole outputs (`ok (already installed)`, an
`on_empty` message), so it must never run on a failing command. The seam
(`trim.zig`) therefore selects a `long_tail` filter only when the reply is the
harness shell's own envelope (`function_id` `zygos::tools::bash`) **and** its
`exit_code` field is the integer 0. A non-zero exit, a missing `exit_code`, a
bare-text reply, an MCP tool that merely calls itself `bash`, or a reply cut at
the 1 MiB output cap all get no table filter: the output goes to the generic
trim as the command wrote it. The text guards above are a second line.

### Regex subset and budget

`regex.zig` is a backtracking matcher over a compiled program. Supported:
`^ $ .`, `* + ?`, `{n} {n,} {n,m}`, `|`, `(...)`, `(?:...)`, `(?i:...)`,
`\s \S \d \D \w \W \b`, escaped punctuation and `\n \t \r`, bracket classes
(members, ranges, `^` negation, `\s \d \w`, UTF-8 members). Groups never
capture. Anything else (lazy quantifiers, lookaround, backreferences, `\B`,
named groups, a negated shorthand inside a class) is `InvalidPattern`, and a
test compiles every pattern in the table. Differences from the Rust `regex`
crate: `\s \d \w \b` and `(?i)` are ASCII-only; `.` is one UTF-8 codepoint and
excludes only `\n`; `^`/`$` anchor the whole text.

Every match call has a step budget (`100000 + 16 * haystack_bytes`) and a
bound on pending alternatives. **Exhaustion is an error, not "no match"**:
"no match" would drop a line under `keep_lines_matching` and let a `unless`
fall through to a short-circuit that replaces the whole output. Any budget or
pattern failure while applying an entry aborts that entry, `runEntry` returns
null, and the command's output is left as it was. The same holds for
`match_command` selection: a command that cannot be decided is not selected.
Empty-able loops (`(a?)*`, `(x*)*y`), which never have to advance, are rejected
at compile time as `InvalidPattern`. The budget is one counter per `apply`
(`1000000 + 64 * output_bytes` steps, with the per-call cap on top), shared by
every line and every pattern, so lines times patterns cannot multiply.

### Dispatch, precedence and dedup

`select` consults the table last, after git, test runners, listings, build and
lint, search and reads, so Zygos's own filters keep precedence. The command is
the same normalised one the other families see (a leading `cd DIR &&` and a
trailing `2>&1` removed; a pipeline (but for the S8.8 cut forms), a second
command, a redirect or a non-literal `argv[0]` is never selected), with `argv[0]` reduced to its
basename so `/opt/homebrew/bin/brew install` matches `^brew\s+install`. Only
the tool itself routes: the basename must be exactly one of the entry's tool
words (generated from `match_command`; `make.sh`, `stat.py` and `jq-wrapper`
are not `make`, `stat` and `jq`), and an executable with a `/` must be an
absolute path under `/bin`, `/sbin`, `/usr`, `/opt/homebrew`, `/opt/local`,
`/snap/bin` or `/run/current-system/sw/bin`. `./scripts/make.sh`, `bin/helm.sh`
and `~/bin/df` are the user's programs and are never routed. The first entry whose `match_command` matches wins, in rtk's order (by filter
name). `pnpm nx ...` reaches the table through the `pnpm` branch. `yadm diff`, `yadm
show` and `yadm log` are routed to the git diff and log filters, not the table
(its blank-line strip would break whitespace-only diff context lines);
`yadm status` uses the table; other `yadm` verbs are unfiltered.

Overlaps with Zygos's own families: only `du` (rtk `du.toml`); `du` stays the
`listing` family. rtk's `make`, `gcc`, `ty`, `biome` and the rest have no Zygos
counterpart.

`Family.long_tail` has a 30 s dedup TTL. State-changing commands are
`isMutating`: a table tool is mutating unless it is known read-only (`df`,
`ps`, `stat`, `ping`, `jq`, linters) or its verb is. `terraform`/`tofu` use an
allow-list (`plan`, `show`, `validate`, `output`, `version`, `providers`,
`graph`, `help`, `state list|show|pull`, `fmt -check`): every other verb is
mutating. `pulumi preview`, `helm list|status|template|...`, `systemctl
status|show|...` and `brew list|info|...` are read-only. `pnpm`/`npm`/`yarn`
`install|add|remove|update|...` are mutating, and so is any command carrying
`--fix`, `--write`, `--apply` or `--unsafe` (oxlint, markdownlint, biome,
eslint, ...). A mutating command is
never answered with "unchanged" and clears the cache; this also covers
`terraform apply` and similar commands the table has no filter for.

### Excluded rtk cases

149 of 151 ported cases pass against `apply`. Two are excluded, by name in
`longtail.zig` (`excluded`), because of the short-circuit rule above; a test
asserts they still never short-circuit:

- `bundle-install` / "mixed install keeps Fetching and Installing lines": rtk
  collapses the log to `ok bundle: complete`; 5 lines survive the strip.
- `dotnet-build` / "successful build short-circuits to ok": rtk answers `ok
  (build succeeded)`; 6 lines survive the strip (the project output line and
  the timing).

### Lossy entries

These entries cut content on purpose (rtk's design, kept): whoever reads a
long-tail result should know that the output may be shorter than what the
command printed. The marker line says how many lines went.

- **Cut within a line** (`truncate_lines_at`, an ellipsis replaces the rest):
  df, du, gcloud, hadolint, helm, iptables, jira, jj, jq, just, markdownlint, mise, nx, ps, skopeo, ssh, stat, task, turbo, yadm, yamllint. `ssh` is the sharpest: it cuts remote output at 120 characters
  per line and 200 lines.
- **Capped line count** (`max_lines`, `head_lines`, `tail_lines`): ansible-playbook, basedpyright, biome, brew-install, bundle-install, composer-install, df, dotnet-build, du, fail2ban-client, gcc, gcloud, hadolint, iptables, jira, jj, jq, just, liquibase, make, markdownlint, mise, mix-compile, mix-format, nx, oxlint, ping, pio-run, poetry-install, pre-commit, ps, quarto-render, rsync, shellcheck, shopify-theme, skopeo, sops, spring-boot, ssh, stat, swift-build, systemctl-status, task, terraform-plan, tofu-fmt, tofu-init, tofu-plan, trunk-build, turbo, ty, uv-sync, xcodebuild, yadm, yamllint.
  `sops` keeps 40 lines, so `sops -d` of a long file is cut.
- **Short-circuit to a message** (the rule above): brew-install,
  bundle-install, composer-install, dotnet-build, poetry-install, pulumi-stack,
  quarto-render, rsync, swift-build, tofu-validate, uv-sync.
- **Strip** entries drop lines their patterns name (blank lines, progress,
  hints); `jq` and any output that parses as JSON are exempt.

### Test contract

1. `every ported rtk test case passes against the shipped engine` (149 of 151, exact
   match after trimming trailing newlines, as rtk's verifier does).
2. Every table pattern compiles; every `match_command` is `^`-anchored; a loop
   over an empty-able sub-pattern is `InvalidPattern`.
3. Budget exhaustion aborts the entry in `strip_lines_matching`,
   `keep_lines_matching`, a `match_output` `unless` and a `match_output`
   pattern; a pattern that cannot compile aborts too.
4. Guards: small, structured and diagnostic output pass through; a result that
   is not smaller is not taken; the marker counts lines.
5. The short-circuit rule (multi-package brew install), JSON passthrough
   (a long JSON string, a pretty-printed object, `jq -c` lines), one shared
   budget per `apply`.
6. `select`: table commands pick `long_tail`; scripts named like a tool and
   relative executables do not; `yadm diff|show|log` use the git filters; `git status`, `ls`, `zig build`,
   `du -sh`, `grep` keep their families; pipelines and non-literal executables
   fail open.
7. `trim`: filtered on exit 0; untouched on exit 1; a failing run never reads
   as `ok (already installed)` or an `on_empty` message; no filter for an MCP
   `bash`, bare text or an envelope without `exit_code`; a repeated mutating
   command is not deduped, a repeated read-only one is.
8. `isMutating`: the table's state-changing commands are, the read-only ones
   are not; terraform/tofu allow-list; installs and `--fix`.

**Mutation guards** (`test/mutation/guards.sh`): the regex budget error, the
entry abort on a budget failure, the `unless` skip, the exit-0 gate, the
long-tail mutating list and the `du` precedence each have a mutant.

The filter probe (`test/probe/filter`) runs `df -h` and `ps aux` through the
seam with the harness function id.

---

## S8.8 — gh, containers, kubectl, pipes

Item 3 of the rtk parity milestone. Source: rtk (https://github.com/rtk-ai/rtk)
commit `1c6fe07c82acff1ef703fc9b750a91776583c5e3`, `src/cmds/git/gh_cmd.rs`,
`src/cmds/cloud/container.rs` and `src/cmds/system/log_cmd.rs` (Apache-2.0;
attribution in `THIRD_PARTY_NOTICES.md` and the file headers). Nothing from
rtk's `engine/` or `proxy/` (BUSL-1.1) was read or used.

| File | Role |
|---|---|
| `src/worker/filter/gh.zig` | `gh pr checks`, `run view`, `pr view` / `issue view`, `pr list` / `issue list` / `run list`; the markdown body filter. |
| `src/worker/filter/container.zig` | `docker ps`, `docker images`, `docker compose ps`, `docker compose build`; `kubectl get pods`, `kubectl get svc`. |
| `src/worker/filter/logs.zig` | The log summary for `docker logs`, `docker compose logs`, `kubectl logs`. |
| `src/worker/filter/dispatch.zig` | Routing, `isMutating`, the cut-pipeline allowlist, `run`. |

### What rtk does that Zygos does not

rtk **rewrites** these commands before running them: it adds `--json`,
`--format`, `-o json`, `--tail 100` and parses the structured result. Zygos
post-filters the output the model's own command produced and never changes the
command (the model must be able to rely on `gh`, `docker` and `kubectl` doing
what it typed). So each filter parses the **default, non-TTY output**:

- `gh` prints tab-separated rows for the list commands and for `pr checks`,
  and `key:<TAB>value` header lines, a line holding `--`, then the body for the
  view commands, when stdout is not a terminal (always, for an agent).
- `docker` and `kubectl` print column tables. The header row fixes where each
  column starts (columns are two or more spaces apart in the header); every row
  must line up with those offsets and a table that does not is left alone.
  Columns are found by name, so extra ones (`-A`'s `NAMESPACE`)
  are fine and a missing required one means "not this table".

What therefore differs from rtk, by design: no `--tail 100` on logs, no
`-o json` on `get`, no compact `gh pr list` / `pr view` / `issue list` /
`run list` / `pr status` / `repo view` from JSON (list and view keep gh's own
columns and only lose noise), no `pr create` / `pr comment` / `pr edit` /
`pr merge` confirmation rewriting, no `docker ps -a` running/stopped split, no
`docker images` size total (sizes are not additive: layers are shared), no
service port mapping `80→8080` in `kubectl get svc` (the default table has no
target port). `docker build`, `pull`, `run`, `exec`, `kubectl describe`,
`apply` and every other resource are left alone, as in rtk.

### Where a filter runs, and where it does not

The S8.8 families (`gh`, `docker`, `kubectl`) summarise a whole command's
output, so the seam applies them only when the reply is the harness shell's
envelope (`function_id` `zygos::tools::bash`), its `exit_code` is the integer 0
**and** the output was not cut at the output cap (`Family.needsCleanWholeOutput`).
A failing command, a missing status, bare text, an MCP tool that calls itself
`bash` and a capped prefix all go to the generic trim as the command wrote
them. `gh pr checks` exits 1 when a check failed and 8 while one is pending, so
only an all-green table is ever summarised.

Only the tool itself routes: the executable is `gh`, `docker`, `docker-compose`
or `kubectl`, bare or as an absolute path under a system or package-manager
prefix (the S8.7 rule). `./gh`, `bin/docker` and `~/bin/kubectl` are the user's
programs.

Every filter returns null (output untouched) for text it does not recognise,
and is subject to S8.3: under 80 bytes passes through, the result is taken only
when strictly smaller (`keepIfSmaller`), and it ends in a marker
`[... zygos NAME: N lines in, M out ...]`.

### gh

| Command | Filter | Bypass (output untouched) |
|---|---|---|
| `gh pr checks` | rtk's `format_pr_checks`: every row is one check (`--watch` bypasses, so there are no snapshots to fold, and two checks sharing a name and link stay two), then counts (`Passed`, `Failed`, `Pending`, `Cancelled`, `Skipped/other`) and the failed and cancelled rows by name. A line that is not a tab row makes the whole output "not understood". | `--json`, `--jq`/`-q`, `--template`/`-t`, `--web`/`-w`, `--watch`, `--required` |
| `gh run view` | drops the successful job and step lines (those opening with `✓`) after `JOBS`; keeps the header, failed and cancelled jobs with their steps, annotations and hints | the above plus `--log`, `--log-failed`, `--verbose`/`-v` |
| `gh pr view`, `gh issue view` | keeps the header lines with a value, drops the empty ones; the body goes through rtk's `filter_markdown_body` (HTML comments, badge lines, image-only lines and horizontal rules removed, blank runs collapsed, fenced code untouched: a fence opens after any indent and `>` quote markers (a fence inside a list item or a blockquote is still code; over-protecting only keeps more), with three or more backticks or tildes, and closes only on a line of the same character at least as long, so a fence marker inside a code line or a three-backtick example inside a four-backtick block does not end it; a `---` directly under a text line is a setext heading and stays) | the above plus `--comments`/`-c` |
| `gh pr diff` | the existing git diff filter | the above plus `--name-only`, `--color`, `--patch` (format-patch headers the diff filter would drop) |
| `gh pr list`, `gh issue list`, `gh run list` | fields over 120 bytes are cut with `...`; **no row is dropped** | the JSON flags |

Deviations from rtk: `run view` keeps everything that is not a successful line
(rtk keeps only failure lines and `Status:` / `Conclusion:` headers, which
`gh` does not print; an exit-0 `gh run view` of a failed run is normal, and its
`ANNOTATIONS` carry the reason). Lists are not row-capped: they are bounded by
gh's own `-L` and dropping a `failure` row would hide it. `pr merge` and `api`
pass through.

### docker

| Command | Shape | Bypass |
|---|---|---|
| `docker ps`, `docker container ls` | `[docker] N containers:` then `  id name (image-last-segment) status [host ports]`; COMMAND and CREATED dropped; more than three ports become `a, b, … +N` | `--format`, `-q`/`--quiet`, `--no-trunc`, `-s`/`--size` |
| `docker images`, `docker image ls` | the classic table (Docker 28 and earlier, or an `imagesFormat` table config): `[docker] N images` then `  repo:tag [size]` (`id=IMAGE_ID` added when the repository or tag is `<none>`), first 50, then `… +N more not shown`. Docker 29's default tree view (`IMAGE` / `ID` / `DISK USAGE` / `CONTENT SIZE`) is not recognised and gets the generic trim | `--format`, `-q`/`--quiet`, `--no-trunc`, `--digests` |
| `docker compose ps`, `docker-compose ps` | `[compose] N services:` then `  name (image) status [ports]` | `--format`, `-q`, `--services`, `--json`, `--no-trunc` (a long flag anywhere after `compose`) |
| `docker compose build` | rtk's `format_compose_build`: the `[+] Building ... FINISHED` line (or the first `Building` line), `Services:` from `[svc N/M]` tags, `Steps:`; plain-progress (`#N ...`) output is counted by step id. Lines with `warn` are kept verbatim (10, then a count). Any error signal in the output leaves it alone. A BuildKit step body (after `#N ` and an optional `0.518 `) is checked by a wide, case-insensitive word list (`error`, `fail`, `fatal`, `panic`, `not found`, `denied`, `cannot`, `unable to`, `ERR!`), so `#8 0.518 npm error code ERESOLVE` (npm 10+) and `#3 0.518 /bin/sh: curl: not found` never get summarised from an exit-0 `RUN ... \|\| true`. | `--quiet`, `--print`, `--progress` (also before the verb: `docker compose --progress plain build`) |
| `docker logs`, `docker compose logs` | the log summary below | `-f`/`--follow`, `--json` |

Listings show the first 20 rows; beyond that **every container that is not
simply `Up`** (exited, restarting, paused, created, unhealthy, `health: starting`) is still shown
and only the healthy rows are counted away.

### kubectl

`kubectl get pods`: a table of up to 20 rows is already compact and is left
alone. Longer, it becomes `N pods: A Running, B Pending, ...; K restarts in
total`, then **every pod that is not Running with all containers ready and
fewer than 3 restarts** as its own row (Completed and Succeeded are healthy),
then a count of the pods not listed. `kubectl get svc` over 20 rows becomes
one line per service (`ns/name Type cluster-ip [ext=...] [ports]`), age
dropped, none omitted. `kubectl logs` uses the log summary. Bypass: `-o` /
`--output` (any format), `-w`, `--watch`, `--watch-only`, `--show-labels`,
`--show-kind`, `--no-headers`, `--template`, `--label-columns`/`-L`, `-f`/`--follow`
on logs, wherever they stand in the command, including before the verb or the resource
(`kubectl -owide get pods`, `kubectl get -owide pods`). Other resources (`get deployments`, `get nodes`, `get pod/NAME`, a
comma list) and other verbs pass through. Global flags with a value
(`-n NS`, `--context C`) before or after the verb are skipped.

### The log summary

Lossy by design, so it applies only to a log of at least 100 non-blank lines (a blank or prefix-only line does not count)
that is not JSON (a whole value, one value per line, or any line that is a
JSON object, also behind a compose, kubectl or timestamp prefix: `api-1  | {"level":50,...}`, even when another service's plain-text lines come first). It normalises timestamps, UUIDs, `0x` values and numbers of four
or more digits so repeats fold (status codes and other short numbers stay
distinct, and paths are not normalised: rtk folds those, which would hide which
file failed) and buckets lines by severity:

- **errors** (`error`, `fatal`, `panic`, `critical`, `alert`, `emerg`,
  `severe`, `exception`, `traceback`, `fail`, case-insensitive): **every unique
  line is kept**, in first-seen order, as `[×N] first occurrence`, with no cap. A klog line (`E1130 ...`) is an error, and the keywords include `denied`, `refused`, `unable to`, `cannot`, `killed`, `out of memory`, `segmentation fault`, `core dumped`. The continuation lines after an error (indented lines, `at ...`, `File "..."`, `goroutine N`, `Caused by:`, `... N more`) are kept under its first occurrence, up to 12, then `... N more trace lines not shown`; later occurrences fold with their count. Digits right after a `:` (`handler.go:1042]`) are not normalised, so the same error at two source lines stays two errors.
  Panics and signals count too (`segmentation violation`, `SIGSEGV`), and so
  does an access-log line whose request ended in a 5xx
  (`"POST /api/pay HTTP/1.1" 500 21`). After a `goroutine N [...]:` line the
  unindented Go frames (a Go-qualified symbol, a `.` before the first `(`, or
  bare `panic(`: `main.handler(0xc000010000)`, `main.main()`, so `ERROR(database
  connection refused)` is an error, not a frame), a tab- or space-indented
  `path:line` location with or without ` +0x..` (Go omits it on inlined
  frames: `\t/app/errors.go:18`) and
  `created by ...` lines are trace lines too, even when the frame holds an
  error word (`panic({...})`, `.../runtime/panic.go:770 +0x132`,
  `pkg/errors.Wrap(...)`); elsewhere classification comes first. A line that is
  blank after its prefix (`api-1  | `, `[pod/x/c]`, a bare timestamp) is a blank
  line, unless the printed line reads as an error (`migration_0042 | FAILED |`): it is not counted and does not end the trace, so the blank line Go
  prints before `goroutine 1 [running]:` keeps the frames. The `[pod/...]` and
  timestamp prefixes also match at the end of a line.
  Lines are classified without the prefixes `docker compose logs` (`api-1  | `),
  `kubectl logs --prefix` (`[pod/x/c] `) and `-t` / `--timestamps` add, in any
  combination, so a klog line or a stack frame behind one is still found; the
  line is shown as printed. A summary with more lines than the log is not
  returned (the seam's line limit would elide lines the log would have kept).
  The bucket is wide on purpose: a line wrongly filed as an error is shown, a
  line wrongly left out is not.
- **warnings** (`warn`, `notice`, `deprecat`): the 10 most frequent unique
  lines; the rest are counted (`... N more distinct warnings (M lines) not shown`).
- **everything else** is counted in the header, never silently dropped
  (`Log summary: L lines, E errors (U unique), W warnings (V unique), O other`),
  and the last 5 lines are kept verbatim.
- Lines are cut at 240 bytes. The marker says the log was summarised, how many
  lines, and `pass raw:true for the full log`.

rtk caps errors at 10 and keeps no other line; this keeps every error line and
accounts for the rest.

### curl and make

**curl is not filtered.** rtk leaves `curl` untouched when stdout is not a TTY
(and when the body looks like JSON or is under 500 bytes), which is always the
case for an agent. Zygos does not invent a truncation of API bodies.

**make** needs no new entry: rtk's `make.toml` is already in the S8.7 table
(`^make\b`), applied on exit 0 only, and `make` is `isMutating`. Zygos's own
families do not claim it.

### Mutating commands and dedup

`Family.gh`, `Family.docker` and `Family.kubectl` have a 30 s dedup TTL.
`isMutating` uses allow-lists of read-only verbs, so anything unknown clears the
cache and is never answered "unchanged":

- `gh`: read-only are `pr|issue|run|release|... list|ls|view|status|diff|checks|show|watch`,
  `search`, `status`; `gh api` is mutating (it can POST).
- `docker`: read-only are `ps`, `images`, `logs`, `inspect`, `version`, `info`,
  `top`, `stats`, `history`, `events`, `port`, `diff`, `search`; for the
  management groups (`container`, `image`, `volume`, `network`, `system`, ...)
  `ls|list|ps|inspect|history|df|events|info|version|logs|top|stats|port|diff`;
  for `compose` / `docker-compose` `ps`, `logs`, `config`, `ls`, `top`,
  `images`, `port`, `version`, `events`. `compose up|down|build|restart`,
  `run`, `build`, `rm`, `stop`, `exec`, `pull` are mutating.
- `find` with `-exec`, `-execdir`, `-ok`, `-okdir`, `-delete`, `-fprint`,
  `-fprint0`, `-fprintf` or `-fls` is mutating and selects no filter (its
  output is not a listing, and a repeat must run).
- `kubectl`: read-only are `get`, `describe`, `logs`, `top`, `version`,
  `api-resources`, `api-versions`, `explain`, `cluster-info`, `events`, `diff`,
  `wait`, `rollout status|history`, `config view|get-*|current-context`,
  `auth can-i|whoami`. `apply`, `delete`, `create`, `patch`, `scale`,
  `rollout restart|undo`, `exec`, `config use-context` and the rest are mutating.

### Cut pipelines: `X | head -N`, `X | tail -N`

Until S8.8 any pipeline made every family decline: the output was not the named
command's. An agent writes `grep ... | head -50` constantly, so exactly this
form is now routed, and nothing else.

**Allowlist.** The command is `PRODUCER | CONSUMER` where

- there is exactly one unquoted `|` (not `||`, not `|&`, no second pipe) and no word-initial `#` outside quotes (a comment would make the pipe text);
- CONSUMER is `head` or `tail` followed by `-n N`, `-nN` or `-N`, `N` being 1 to
  6 digits, nothing after it: no file operand, no `-c`, no `-n +N` (which is not
  a suffix), no `-f`, `-F`, `--follow`, no quote, no `$`, no redirect, no `;` or
  `&&` after it;
- PRODUCER, after removing a leading `cd DIR &&` and a trailing `2>&1`, is an
  ordinary command with no shell metacharacter.

A refused shape is an ordinary unselected pipeline (generic trim only).

**Which producers.** Only filters that judge each line on its own survive a
cut:

- `grep`, `egrep`, `fgrep`, `rg`, `git grep` (the search family, any of its
  three shapes);
- `ls`, `find`, `tree` (the listing filter without the closing-total rule);
- long-tail entries with no `match_output` short-circuit, no `on_empty`, and
  no `head_lines`, `tail_lines` or `max_lines` (today `helm` and `ollama run`).

Everything that summarises is refused, because a cut test log, diff or status
could read as a pass or as the whole: test runners, build and lint tools, git
diff / show / log / status, `cat` of a lockfile, `du` and `wc` (whose closing
total `head` removes), `make` and the other table entries with an `on_empty` or
a cap, `gh`, `docker`, `kubectl` and the log summary.

**Capped reply.** A bash reply cut at the output cap behind a `head`/`tail` pipeline runs no filter: its last line may be partial and would count as an entry. A `find`, `ls` or `tree` diagnostic line (`find: /x: No such file or directory`, also with argv[0] as written, `/usr/bin/find: ...`, `gls: ...`, or tree's inline `[error opening dir]`) leaves the listing unfiltered, so `2>&1 | head` never drops it past the cap.

**Marker.** A filter result on cut input is followed by
`[... zygos input may have been cut by `head -n N` before this filter saw it;
its counts describe only the lines it saw ...]`, and the result is taken only if still smaller
than the input.

**Exit status.** A pipeline's exit status is the consumer's (no `pipefail`), so
`exit_code` 0 says nothing about the producer. That is why the exit-0 families
above refuse pipelines, and why only strip-style table entries (which keep every
diagnostic) are admitted.

### Test contract

1. Each filter: a realistic non-TTY fixture, every bypass, a short or
   unrecognised input returning null, and a never-bigger case.
2. Log summary: repeats fold, every unique error survives, short numbers stay
   distinct, warnings beyond the cap are counted, the last lines are kept,
   JSON and short logs pass through.
3. Routing: each routed command, each bypass flag, `./gh`-style paths, other
   verbs and resources.
4. Seam: `gh pr checks` summarised on exit 0 and untouched on 1 and 8; `docker
   logs` summarised on 0 and untouched on 1; no filter for an MCP `bash`, bare
   text or an envelope without `exit_code`; a repeated `docker ps` is
   deduplicated and `docker compose up` clears the cache.
5. `isMutating` for the three tools; TTL.
6. Pipes: every allowed shape routes with its cut, every refused shape selects
   nothing, every summarising producer is refused, the cut note is appended and
   never makes the result larger, a cut `grep` is grouped through the seam and
   a cut `cargo test` is not summarised.

**Mutation guards** (`test/mutation/guards.sh`): the line-oriented restriction,
the `du`/`wc` exclusion, the table-entry restriction, the digit check (`tail
-f`), the head/tail check, the cut note, the exit-0 gate for the new families,
the gh `--json`, docker `--format` and kubectl `-o` bypasses, the user-path
refusal, the three mutating lists, the log JSON passthroughs, the error bucket,
the minimum log size, the attention rows past the cap, the readiness check, the
compose-build error check (also behind a step prefix), the capped-cut
selection drop, the listing diagnostic check, the markdown fence close, the
find-action checks, the prefixed-blank and prefixed-JSON log rules, the run-view success
filter, the BuildKit step-body words, the any-line JSON check, the Go-qualified frame
symbol, the offset-less Go frame (a Go frame holding an error word has a mutant too),
the error-reading prefixed line, the non-blank log minimum, the blockquote fence and the
`gh pr diff --patch` bypass each have a mutant.

Not verified against live tools: `docker` and `kubectl` tables and `gh`'s
non-TTY text were written from their documented and observed formats; the
fixtures are not captured from a running daemon or cluster.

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
