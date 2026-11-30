# File tools: `read_file`, `write_file`, `edit_file`

Status: implemented (5.10.0). Owner: `src/worker/tools_ops.zig` (pure
operations), `src/worker/tools.zig` (bus handlers), `src/worker/mission/start.zig`
(the tool list a mission step is handed), `src/worker/policy_config.zig`
(`base_offered`).

Operator decision 2026-11-29: missions get the file tools; `zygos task run`
does not change (`docs/adr/001-bench-allowlist.md`).

## Bus functions

| Model-facing name | Bus function | Offered to |
|---|---|---|
| `read_file` | `zygos::tools::read_file` | `zygos task run` only. Raw `{"content":...}`, no paging. Extra fields (`offset`, `limit`) are ignored. |
| `read_file` | `zygos::tools::read_file_numbered` | mission steps with tools |
| `write_file` | `zygos::tools::write_file` | both |
| `edit_file` | `zygos::tools::edit_file` | mission steps with tools |

The two `read_file` functions are separate on purpose: the bench tool's
output is a recorded contract (trial `source_lines_read`, the bench trim path)
and must stay byte-identical. A `.policy` rule names the tool (`read_file`),
not the bus id. The verifier step gets no tools.

Every path goes through `Workspace.resolve`: absolute, empty and lexical `..`
escapes are `{"error":"PathEscapesWorkspace"}`. Symlinks are not re-checked
(see `documentation/architecture.md`).

## `read_file` (mission)

Input `{path, offset?, limit?}`. `offset` is the first line, 1-based (default
1; 0 or a non-integer means the default). `limit` is the most lines (default
2000; same fallback). Reply `{"content": TEXT}`.

- Each line is `{number right-aligned in 6 columns}\t{text}\n`, like `cat -n`.
  A trailing `\r` is not shown; a last line without a newline is still a line.
- A line over 2000 bytes is cut on a UTF-8 boundary and ends
  ` [... line cut at 2000 bytes; N more bytes ...]`.
- A window that stops before the end ends with
  `[... N more lines; continue with offset=K ...]` (no trailing newline).
- `offset` past the end: `[... offset 9 is past the end: the file has 2 lines ...]`.
  Empty file: `[... the file is empty ...]`.
- Binary content (a NUL byte) or invalid UTF-8: `{"error":"<path> is not UTF-8 text, so read_file cannot show it. ..."}`.
- Files over `tools_ops.read_cap` (4 MiB): `{"error":"TooLarge"}`. A missing or
  unreadable file: `{"error":"NotFound"}`.
- Not counted in `ToolsWorker.linesRead` (the bench's source-line record).

The trim seam treats the reply as a read (exact bytes, head/tail elision) but
never applies the lockfile collapse to it; see "Numbered mission reads" in
`docs/specs/filter.md`. A reply the trim shortens gets the usual
`output_recall` id.

## `write_file`

Unchanged: `{path, content}`, creates parent directories, creates or truncates.
For new files, or a deliberate full rewrite.

## `edit_file`

Input `{path, old, new, replace_all?}`. Replaces the exact text `old` with
`new`; on success `{"ok":true,"replacements":N}`. Every refusal leaves the file
as it was and is `{"error": MESSAGE}`:

| Case | Message |
|---|---|
| `old` empty | `"old" is empty. To create a file or replace all of it, use write_file.` |
| `old == new` | `"old" and "new" are identical, so there is nothing to change.` |
| no match | `"<old>" appears 0 times in <path>. Copy "old" exactly from the file, whitespace included and without the line-number prefix read_file adds.` |
| several, no `replace_all` | `"<old>" appears 3 times in <path>. Add surrounding lines to "old", or set replace_all.` |
| missing file | `<path> does not exist. Use write_file to create it.` |
| binary / non-UTF-8 | `<path> is not UTF-8 text, so edit_file will not change it. Use bash for binary files.` |
| escape | `PathEscapesWorkspace` |
| result or file over 4 MiB | `TooLarge` |

`<old>` is shortened to 60 bytes (`...`). Matches do not overlap; `replace_all`
replaces them all. An empty `new` deletes the text.

- Line endings: a file whose every newline is CRLF stays CRLF. An `old` or
  `new` that has `\n` and no `\r` is converted to CRLF before matching and
  writing. A file with mixed endings, or an LF file, is matched literally.
- The file is rewritten in place (open without create, truncate, write), so its
  mode and owner are kept. `write_file` is not atomic either, and neither is
  this: a failed write can leave a truncated file. The new content is built in
  memory first, so a refusal never touches the file.
- `edit_file` counts as a mutating tool for the trim dedup cache.

## Policy

The absent-config seed allows all three (they are in `base_offered`, so the
seed and the offered list cannot drift). An existing `.policy` replaces the
seed and denies anything it does not list: add a rule for each of `read_file`,
`write_file` and `edit_file`. This is in the 5.10.0 CHANGELOG entry.

## Tests

`tools_ops.zig` (`readNumbered:`, `editFile:`), `tools.zig` (bench raw reply
pinned, numbered read, edit over the bus), `trim.zig` / `trim/text.zig`
(numbered reads), `mission/start.zig` (tool list), `policy_config.zig`, and
`mission.zig` ("an executor that calls read_file then edit_file leaves the
changed file on disk").
