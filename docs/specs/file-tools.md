# File tools: `read_file`, `write_file`, `edit_file`

Status: implemented (7.0.0). Owner: `src/worker/tools_ops.zig` (pure
operations), `src/worker/tools.zig` (bus handlers), `src/worker/mission/start.zig`
(the tool list a mission step is handed), `src/worker/policy_config.zig`
(`base_offered`).

Operator decision 2026-11-29: missions get the file tools; `zygos task run`
does not change (`docs/adr/001-bench-allowlist.md`).

## Bus functions

| Model-facing name | Bus function | Offered to |
|---|---|---|
| `read_file` | `zygos::tools::read_file` | `zygos task run` only. Raw `{"content":...}`, no paging. Extra fields (`offset`, `limit`) are ignored. |
| `write_file` | `zygos::tools::write_file` | `zygos task run` only. Lexical path rule only. |
| `read_file` | `zygos::files::read_file` | mission steps with tools |
| `write_file` | `zygos::files::write_file` | mission steps with tools |
| `edit_file` | `zygos::files::edit_file` | mission steps with tools |

The bench functions' output is a recorded contract (trial `source_lines_read`,
the bench trim path) and stays byte-identical. The mission functions have their
own namespace so that a `.policy` rule written before they existed
(`zygos::tools::*`) cannot match them by prefix. A `.policy` rule names the
tool (`read_file`), `zygos::files::*` or `*`. A rule naming the bench ids is a
dead rule in a mission and refuses the boot. The verifier step gets no tools.

## Path rules

Every path goes through `Workspace.resolve` first (unchanged): absolute, empty
and lexical `..` escapes are `{"error":"PathEscapesWorkspace"}`. The mission
functions then check what `resolve` cannot (the bench functions do not):

- Symlinks are followed (`realpath`) and the real target must sit inside the
  real workspace root, else `<path>: path resolves outside the workspace
  (through a symbolic link).` For a file that does not exist yet (`write_file`)
  the nearest existing ancestor must be inside, and a dangling link as the
  first missing component is refused (writing through it would create its
  target). A link that stays inside works; `edit_file` edits its target and the
  link remains.
- A path with a NUL byte is `PathEscapesWorkspace` (libc would stop at it).
- Mission `write_file` and `edit_file` refuse a file whose real path is under
  the mission's planning folder when that folder is inside the workspace, else
  `<path> is in the mission's planning folder; file tools cannot change it.`
  (`ToolsWorker.protect`; the control channel lives there). `read_file` still
  reads it, and bash can still write it. The folder must exist: `protect` stores
  its `realpath` (symlinks followed; case, `.`, `//` and a trailing slash
  normalized) and fails with `NotFound` otherwise, and the CLI then refuses to
  start (exit 2). A single mission claims (creates) its folder first. In queue
  mode the CLI creates every item's folder (`<base>-<mission id>`, plus `-<stamp>`
  with `--run-stamp`, one stamp for the whole queue) before the first item runs
  and `protectMission` protects each one exactly; there is no prefix match. With `ZYGOS_WORKTREE=1` the folder is
  outside the workspace and nothing is refused for this rule.
- Files are opened `O_NONBLOCK` and `fstat`ed: a FIFO, device or directory is
  `<path> is not a regular file.` (an unread FIFO would block the run).
- Open failures say what happened: a missing path is `does not exist`, a
  permission error is `permission denied ...`, anything else `could not be opened`.

## `read_file` (mission)

Input `{path, offset?, limit?}`. `offset` is the first line, 1-based (default
1; 0 or a non-integer means the default). `limit` is the most lines (default
300, chosen so a default read plus its note fits the mission trim's line
budget of 400 lines; very long lines can still exceed its 64 KiB byte cap and
be cut; same fallback). Reply
`{"content": TEXT}`.

- Each line is `{number right-aligned in 6 columns}\t{text}\n`, like `cat -n`.
  A trailing `\r` is not shown; a last line without a newline is still a line.
- A line over 2000 bytes is cut on a UTF-8 boundary and ends
  ` [... line cut at N bytes; M more bytes ...]` with the real counts.
- A window that stops before the end ends with
  `[... N more lines; continue with offset=K ...]` (no trailing newline).
- `offset` past the end: `[... offset 9 is past the end: the file has 2 lines ...]`.
  Empty file: `[... the file is empty ...]`.
- Binary content (a NUL byte) or invalid UTF-8: `{"error":"<path> is not UTF-8 text, so read_file cannot show it. ..."}`.
- Files over `tools_ops.read_cap` (4 MiB): `{"error":"TooLarge"}`.
- Not counted in `ToolsWorker.linesRead` (the bench's source-line record).

The trim seam treats the reply as a read (exact bytes, head/tail elision) but
never applies the lockfile collapse to it; see "Numbered mission reads" in
`docs/specs/filter.md`. When an explicit large `limit` is elided, the marker
names the first elided file line and a `limit` that fits. A reply the trim
shortens gets the usual `output_recall` id.

## `write_file` (mission)

`{path, content}`, creates parent directories, creates or truncates. For new
files, or a deliberate full rewrite. Not atomic (as the bench's).

## `edit_file`

Input `{path, old, new, replace_all?}`. Replaces the exact text `old` with
`new`; on success `{"ok":true,"replacements":N}`. Every refusal leaves the file
as it was and is `{"error": MESSAGE}`:

| Case | Message |
|---|---|
| `old` empty | `"old" is empty. To create a file or replace all of it, use write_file.` |
| `old == new` | `"old" and "new" are identical, so there is nothing to change.` |
| same after line endings | `No change: "old" and "new" are identical once their line endings match the file's, so nothing was written.` |
| no match | `"<old>" appears 0 times in <path>. Copy "old" exactly from the file, whitespace included and without the line-number prefix read_file adds.` |
| several, no `replace_all` | `"<old>" appears 3 times in <path>. Add surrounding lines to "old", or set replace_all.` |
| missing file | `<path> does not exist. Use write_file to create it.` |
| binary / non-UTF-8 | `<path> is not UTF-8 text, so edit_file will not change it. Use bash for binary files.` |
| lexical escape | `PathEscapesWorkspace` |
| symlink out, FIFO | see "Path rules" |
| result or file over 4 MiB | `TooLarge` |

`<old>` is shortened to 60 bytes (`...`). Matches do not overlap; `replace_all`
replaces them all. An empty `new` deletes the text.

- Line endings: a file whose every newline is CRLF is CRLF; a file with
  newlines and no `\r` is LF. `old` and `new` are converted to the file's style
  before matching and writing (a `\r\n` sent for an LF file loses its `\r`). A
  mixed file, or one without newlines, is matched literally.
- Atomic: the new content is built in memory, written to a temp file in the
  same directory (`.zygos-edit-N`, mode 0600, a name independent of the target's so a long
  file name cannot overflow `NAME_MAX`), `fchmod`ed to the
  original's mode, and `rename`d over the resolved target. Any failure removes
  the temp file and leaves the original untouched (a read-only directory is
  `permission denied`). Owner and hard links are not preserved. A read-only file
  (e.g. mode 0444) in a writable directory is edited and keeps its mode, since
  a new file is renamed over the old one; `write_file` on it is refused.
- `edit_file` counts as a mutating tool for the trim dedup cache. A call with
  `"raw":true` skips the seam, so it does not clear the cache, as for
  `write_file`.

## Policy

The absent-config seed allows all three (they are in `base_offered`, so the
seed and the offered list cannot drift). An existing `.policy` replaces the
seed and denies anything it does not list: add a rule for each of `read_file`,
`write_file` and `edit_file`, or `*`, or `zygos::files::*`; `zygos::tools::*`
does not match them. A glob on the model-facing name does: `write_*` (meant for
an MCP tool `write_log`) also allows `write_file`, so an existing `.policy` is
to be reviewed. This is in the 7.0.0 CHANGELOG entry.

## Tests

`tools_ops.zig` (`readNumbered:`, `editFile:`), `tools.zig` (bench raw reply
pinned, numbered read, edit over the bus), `trim.zig` / `trim/text.zig`
(numbered reads), `mission/start.zig` (tool list), `policy_config.zig`, and
`mission.zig` ("an executor that calls read_file then edit_file leaves the
changed file on disk").

## `grep` and `glob` (Build Plan 7)

Status: implemented (8.1.0). Owner: the same modules as above
(`tools_ops.zig` for the pure parts and the grep spawn, `tools.zig` for the
bus handlers, `mission/start.zig` for the tool list, `policy_config.zig` for
`base_offered` and the seed).

Operator decision 2026-12-03: missions only. `zygos task run` and the bench
`zygos::tools::*` functions are unchanged (`docs/adr/001-bench-allowlist.md`).
The verifier step gets no tools, as before.

| Model-facing name | Bus function | Offered to |
|---|---|---|
| `glob` | `zygos::files::glob` | mission steps with tools |
| `grep` | `zygos::files::grep` | mission steps with tools |

Both are read-only. Each call goes through `checkPolicy` like every other tool;
there is no carve-out. Both reply `{"content": TEXT}` for a result (including
"no match") and `{"error": MESSAGE}` for a refusal or a failure.

### Path rules

The optional `path` input is resolved exactly as `read_file`'s path: `Workspace.resolve`
(lexical; absolute, empty-after-trim and `..` escapes are `PathEscapesWorkspace`),
then the mission realpath containment (`resolveContained`, `must_exist`): a path
whose symlinks lead outside the workspace is `<path>: path resolves outside the
workspace (through a symbolic link).`, a missing one is `<path> does not exist.`.
An absent or empty `path` means the workspace root. A NUL byte in `path` is
`PathEscapesWorkspace`. Every path in a reply is relative to the workspace root
(the real root, symlinks resolved), never absolute.

Two further refusals apply to both tools. A `path` that is neither a regular file
nor a directory (a FIFO, socket or device) is `<path> is not a regular file.`; it
is opened `O_NONBLOCK` and `fstat`ed, never read. A `path` with a `.git` component
(in any letter case, as given or after symlinks are resolved) is
`"path" must not be inside a .git directory.`: both tools skip `.git` below the
search root, so they do not take it as the root either.

### `glob`

Input `{pattern, path?}`. Lists the regular files under `path` (default the
workspace root) whose path relative to `path` matches `pattern`. Reply text is
the workspace-relative paths, sorted bytewise, one per line.

Pattern syntax, matched against the path with `/` separators:

- `*` matches any run of characters except `/` (including none; a leading `.`
  is not special). `?` matches one character (a UTF-8 character, not a byte),
  never `/`. `[abc]`, `[a-z]`, `[!abc]` match one character in or out of the set;
  a `]` right after `[` or `[!` is a member; an unterminated `[` is a literal `[`.
- `**` as a whole path component matches zero or more directories
  (`src/**/*.zig` matches `src/a.zig` and `src/x/y/a.zig`); a trailing `**` needs at least one component (`src/**` matches what is under `src`, not `src`). Inside a component
  it is the same as `*`.
- Anything else matches itself. There is no brace expansion and no escaping. A
  pattern has no implicit depth: `*.zig` matches only files directly under
  `path`; use `**/*.zig` for any depth.
- An empty pattern, or one with a NUL byte, is
  `"pattern" must be a non-empty glob such as "src/**/*.zig".` A pattern with more
  than `glob_pattern_components_cap` (64) `/`-separated components is
  `"pattern" has more than 64 path components; use a shorter pattern.`
- Matching is bounded: each (pattern component, path component) pair is tried at
  most once, so many `**` in one pattern cannot make a match slow.

The walk is pure Zig (libc `opendir`/`readdir`, no child process):

- It starts at the real path of `path` and never leaves it. Symbolic links are
  not followed and are not listed (neither a link to a directory nor one to a
  file), so there are no escapes and no loops. FIFOs, devices and sockets are
  not listed.
- An entry named `.git`, in any letter case, is skipped wherever it appears,
  whether a directory or a plain file (a linked worktree's `.git` is a file
  holding `gitdir: ...`). Nothing else is ignored (`.gitignore` is not read).
- The walk gives up after `glob_visit_cap` (200 000) directory entries or
  depth `glob_depth_cap` (64); the reply then ends `[... the search stopped
  early; narrow "path" ...]`.
- The walk enters a directory only if the pattern can still reach a file under
  it: the pattern's leading components must match the directory's components,
  and once a `**` component is reached every subdirectory may match. A pattern
  with N components and no `**` never goes deeper than N-1 directories, so `*.md`
  does not walk `node_modules` and `src/*.zig` does not walk `docs/`. This keeps
  an irrelevant tree from using up the entry budget.
- If `path` names a regular file, it is the only candidate, matched by its
  base name.

Argument types: a present `pattern`, `path` (both tools) or `include` that is
not a JSON string, or an `ignore_case` that is not a boolean, is refused with
`"NAME" must be a string.` (`... must be a boolean.`), not treated as omitted,
so a malformed call never widens a search. `null` counts as omitted.

The reply is one path per line, so a name that holds a newline is written with
`\n` in its place (`d/a\nb.txt`).

Reply caps: at most `glob_entry_cap` (300) paths, under the mission trim's
400-line limit so the count note below is never cut off. When there are more the
reply ends `[... N more not shown; narrow the pattern or path ...]`.
When the walk stopped early N is a lower bound and the stop note follows it.
No match: `No files match "PATTERN" under PATH` (`PATH` is `.` for the root; no final period).

### `grep`

Input `{pattern, path?, include?, ignore_case?}`. `pattern` is an extended
regular expression (`grep -E`). `path` is a directory or a file. `include` is a
file-name glob such as `*.zig` (`grep --include`, matched against base names).
`ignore_case` is a boolean, default false.

The system grep is spawned directly, with no shell and no expansion. Its path is
`/usr/bin/grep`, else `/bin/grep`, else the call fails `grep is not installed
(looked for /usr/bin/grep and /bin/grep).`. The argv is fixed:

```
grep -rnIEH [-i] --null --line-buffered -D skip [--include=GLOB] --exclude-dir=.[gG][iI][tT] --exclude=.[gG][iI][tT] -e PATTERN -- REAL_PATH
```

`--exclude-dir` skips a `.git` directory and `--exclude` the `.git` file of a
linked worktree; the bracket form makes both skips case-insensitive, like
glob's, on GNU and BSD grep (both match these as globs).

`--null` (GNU and BSD grep both take it) ends each match record's file name with
a NUL byte instead of `:`. stdout is then strict framing: every record is
`PATH\0LINE:TEXT\n`; the reader takes the path up to the NUL (it may hold
newlines) and the rest up to the next `\n`. The raw workspace root and its `/`
are removed from the whole path first, then each newline left in the name is
written as the two characters `\n` (the same escape `glob` uses), so a root
that itself holds a newline is handled too. A literal backslash and `n` in a
name is not distinguished from the escape. A record always starts with the raw
root and `/`. A line that does not is a note, not a match, and joins grep's
diagnostics with the root removed: old GNU grep (3.4 and before: Ubuntu 20.04,
Debian 10, RHEL 8) prints `Binary file X matches` on stdout with no NUL, shown
as `Binary file X matches` among the `grep reported` text. A trailing piece with
no NUL is never a match.

`--line-buffered` (GNU and BSD grep both take it) makes grep flush after each
line, so a timeout loses little of what it had found. Without it grep
block-buffers into the pipe and up to 16 KiB of matches would still be in grep
when the deadline passed.

`-D skip` (GNU and BSD grep both take it) keeps grep from opening a FIFO, socket
or device met in the tree: BSD grep's default `-D read` would block on a FIFO
until the time limit, or fail on a socket.

`REAL_PATH` is the realpath from the containment check. `-e` makes a pattern
that starts with `-` safe, and `--` does the same for the path. `-H` is added
to the brief's flag set so a search of a single file prints the file name like a
directory search does (both GNU and BSD grep have it); that uniformity is what
lets the output be shaped (below). `-r` (never `-R`) does not follow symbolic
links met while walking, in GNU and BSD grep alike, so a link inside the
workspace cannot lead the search out of it; `REAL_PATH` itself was made real
and checked first. `-I` skips binary files. An empty pattern, one with a NUL
byte or a `include` with a NUL byte is refused, with one of these messages:

- empty pattern: `"pattern" must not be empty.`
- NUL in pattern: `"pattern" must not be empty and cannot contain a NUL byte.`
- NUL in include: `"include" must not contain a NUL byte.`

An empty `include` means none. An `include` containing `/` or `{` is refused
(`"include" matches file base names only and takes one glob (no "/" or "{");
use "path" to pick a directory and call again for another glob.`): grep matches
it against base names, so a path or a brace list would silently match nothing.
The pattern is a POSIX extended regular expression: `[0-9]` rather than `\d`, no
lookaround. A newline in `pattern` or `include` is refused
too (`"pattern" must not contain a newline; ...`): grep splits `-e` on newlines,
so a trailing one would match every line.

Process: the environment is the bash tool's allowlist (`keepEnvName`), stdin is
`/dev/null`, `cwd` is the workspace root, and the child runs in its own process
group that is killed on every return. This is the machinery `bash` uses
(`runCapture`), not a second one. Unlike bash, stderr has its own pipe, read
together with stdout under the same deadline (so neither can block the other),
kept up to 64 KiB. Diagnostics come only from stderr: a line that starts with
`grep: ` begins one, any other line continues it (a file name can hold
newlines, and empty pieces are kept), the root is removed as above and the
newlines in the name are written `\n`. bash keeps its merged stream. The time limit is `grep_timeout_ms` (30 s) or the
workspace shell limit when that is shorter; on expiry the reply is `grep timed
out after N s; narrow "path" or "include", or use a more specific pattern.` When
grep had already printed match lines, the reply is those matches (shaped as
below) followed by `[... grep timed out after N s; the matches above are the
ones found so far and the list may be incomplete; narrow "path" or "include"
...]` instead; when grep also reported errors, their `[... grep reported errors:
... ...]` note comes before the timeout note. A record cut by the deadline (no
NUL yet, or no closing newline) is dropped, never shown as a fragment, and the
same holds when the output hit its size cap or grep was killed by a signal. One
exception: a record that has its NUL and whose line is already longer than
`grep_line_cap` is shown cut (` [... line cut ...]`), like any long line, so a
minified file whose single line runs past the 1 MiB cap still returns its match,
with the size-limit note. A capped run that leaves no record to show is
`grep's output reached its size limit before a complete match could be read;
narrow "path" or "include", or use a more specific pattern.`, never "No
matches".
Matches grep had not yet flushed when the deadline passed can still be missing,
even with `--line-buffered`, so "found so far" is not "all it had read". Only a
deadline that really passed says that; a pipe, fork, poll or read failure is
`grep could not run (its process or output pipe failed).`
stdout is read up to `tools_ops.output_cap` (1 MiB) and the rest drained.
On Linux the child's address space is capped before exec with `RLIMIT_AS` at
`grep_memory_cap_bytes` (1 GiB), best effort: the soft limit becomes the lower
of the cap and the limit already in force, the hard limit likewise, so a limit
is never raised, and a failed `getrlimit` or `setrlimit` is ignored. A runaway
allocation then fails in the child (`grep: memory exhausted`, exit 2) and not
in the host. There is no cap where the OS does not enforce `RLIMIT_AS` (macOS);
nothing else bounds the child's memory there. `bash` is not capped. A
diagnostic whose message, the part after its last `: `, is `memory exhausted`,
`out of memory` or `cannot allocate memory` (any letter case; a file name that
reads like one does not count), with no match, reads `grep failed: grep: memory
exhausted (grep ran out of memory; use a simpler pattern or narrow "path" or
"include")`; with matches it is the matches and the usual `[... grep reported
errors: ... ...]` note. A child the kernel killed with no message is `grep
failed: exit status N.`

Exit status:

| grep exit | Reply |
|---|---|
| 0 | the matches, shaped as below |
| 1 | `{"content":"No matches for \"PATTERN\" in PATH"}` (not an error; `PATH` is `.` for the root); when grep also printed `grep:` diagnostics (for example a warning about `\d`), the text continues on a new line with `[... grep reported: STDERR ...]`. The same holds for exit 0 with no match lines |
| 2, or a signal | `{"error":"grep failed: STDERR"}`; if matches were also printed (grep exits 2 when it could not read one file) the reply is the matches followed by `[... grep reported errors: STDERR ...]` |

STDERR is the `grep:` lines with the real workspace root removed from paths
(`root/` removed, a bare `root` written `.`), trimmed, at most 500 bytes. When
grep exited 2 and printed no `grep:` line, the note reads `exit status N`.
A reply built from a non-UTF-8 diagnostic has the bad bytes replaced like any
other reply text.

Output shaping: each line is `PATH:LINE:TEXT` with `PATH` relative to the
workspace root; a line over `grep_line_cap` (500) bytes is cut on a UTF-8
boundary and ends ` [... line cut ...]`. At most `grep_line_limit` (200) lines
and `grep_byte_limit` (48 KiB) bytes are returned; beyond that the reply ends
`[... N more matching lines not shown; narrow with path, include or a more
specific pattern ...]` ("N or more" when the child's output itself hit
`output_cap`). When the child's output hit `output_cap` but fewer than 200 lines
were left out (a few very long lines), the reply ends `[... grep's output reached
its size limit, so more matching lines may not be shown; ...]`. Invalid UTF-8
bytes are replaced by U+FFFD so the reply stays JSON text. Order is grep's
directory order (not sorted).

### Known limits

- A file name that contains `\ngrep: ` splits one stderr diagnostic into two,
  because a `grep: ` line starts a record. It is only ever a diagnostic, never
  read as a match.
- grep's stderr is kept to 64 KiB. Past that, a final `memory exhausted` line
  can be cut off, and the reply then lacks the out-of-memory hint. (The 500-byte
  cut of the shown diagnostics does not do this: the memory failure is judged
  on the whole text, and named again in the reply when the cut removed it.)
- On grep 3.4 and before, a `Binary file X matches` notice for a file whose name
  contains a newline, where the continuation line starts with the workspace root
  and `/`, can be read as the start of the next record. This needs a crafted
  file name.
- The containment check and the open are separate steps, as for `read_file`: a
  directory swapped for a symbolic link between them by a concurrent process
  could be followed. `bash` is not jailed, so these tools add no boundary a shell
  call does not already cross.
- A socket given as `path` is refused as not a regular file or directory on
  Linux (`ENXIO`) and macOS (`EOPNOTSUPP`) alike; every probe open sets
  `O_CLOEXEC`.
- The grep child's memory is capped only on Linux (`RLIMIT_AS`, 1 GiB, best
  effort). On macOS it is bounded by the time limit and the 1 MiB output read
  alone. On Linux one huge line (a minified file of hundreds of MiB) can reach
  the cap, and a `-r` run then ends `grep: memory exhausted` with the matches
  found before it, instead of reading that line.
- A filename containing a newline is shown with `\n` in its place by both
  tools, so it is not told apart from a name that holds a backslash and `n`. The
  search root named in a `No matches ... in PATH` line is shown as the resolved,
  workspace-relative path (`path="./src"` prints `in src`), so a newline in it
  is not escaped.
- `glob` skips a directory it cannot open or read, when its pattern could reach
  it, and says how many in a final line, `[... 1 directory could not be read;
  the list may be incomplete ...]` (`[... N directories could not be read; the
  list may be incomplete ...]` for N other than 1). An entry whose type the
  filesystem does not report is probed with a no-follow open; a permission
  failure there counts as unreadable too. `grep` reports its own
  `Permission denied` diagnostics.
- Through a workspace symlink to an outside directory, the error for an existing
  outside child ("resolves outside the workspace") differs from the one for a
  missing child ("not found"), so the reply reveals whether an outside path
  exists. `read_file` shares this and it predates 8.1.0; `bash` can list
  outside paths anyway.

### Policy

Both are in `base_offered`, so the absent-config seed allows them: they sit
right after `edit_file`, and after the destructive-bash ask rule, which stays the
first rule. An existing `.policy` replaces the seed and denies anything it does
not list, exactly as in 7.0.0: add a rule for `grep` and `glob`, or `*`, or
`zygos::files::*`. A glob on the model-facing name matches too (`gr*` allows
`grep`). README "### Policy" and the 8.1.0 CHANGELOG entry say so.

### Tests

`tools_ops.zig` (`globMatch:`, `glob:`, `grep:` shaping and spawn),
`tools.zig` (bus: matches, no matches, `../x` refused, symlink out refused,
`include`, `ignore_case`, a `-` pattern, `.git` skipped, caps),
`mission/start.zig` (tool list), `policy_config.zig` and `mission_boot.zig`
(`base_offered`, seed order).
