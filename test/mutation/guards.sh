#!/usr/bin/env bash
# Mutation check for the M8 filter guards.
#
# A guard that no test can detect the removal of is indistinguishable from a
# vacuous one. Three separate times during M8 a fully green suite was hiding a
# real defect, so each load-bearing condition gets an explicit kill test.
#
# Each mutation below breaks one invariant; `zig build test` MUST fail for it.
# A surviving mutant means the invariant is unpinned, not that the code is
# fine. Not part of `zig build test` (it edits sources); run it when touching
# the guards.
set -uo pipefail
cd "$(dirname "$0")/../.."

fail=0

mutate() {
  local label="$1" file="$2" pattern="$3"
  cp "$file" "$file.mutbak"
  perl -0pi -e "$pattern" "$file"
  if cmp -s "$file" "$file.mutbak"; then
    echo "SKIP  $label (pattern did not apply — was the code refactored?)"
    fail=1
  elif zig build test > /dev/null 2>&1; then
    echo "ALIVE $label — mutation survived, the invariant is NOT pinned"
    fail=1
  else
    echo "KILLED $label"
  fi
  mv "$file.mutbak" "$file"
}

G=src/worker/filter/guard.zig
T=src/worker/trim.zig
U=src/worker/turn.zig

mutate "guard: diff-payload skip in hasErrorSignal" "$G" \
  "s/\(t\[0\] == .\+. or t\[0\] == .-.\) and !\(t\.len > 1 and \(t\[1\] == .-. or t\[1\] == .\+.\)\)/false/"

mutate "guard: error signals bail out git/listing" "$G" \
  "s/pub fn shouldSkipOrErrored\(text: \[\]const u8\) bool \{\n    return shouldSkip\(text\) or hasErrorSignal\(text\);/pub fn shouldSkipOrErrored(text: []const u8) bool {\n    return shouldSkip(text);/"

mutate "guard: small-output threshold" "$G" \
  "s/    if \(text\.len < min_bytes\) return true;\n//"

mutate "guard: structured output is never reshaped" "$G" \
  "s/    if \(looksStructured\(text\)\) return true;\n//"

mutate "guard: keepIfSmaller rejects non-savings" "$G" \
  "s/    return if \(compressed\.len < original\.len\) compressed else null;/    return compressed;/"

mutate "trim: UTF-8 boundary walk in byteFallback" "src/worker/trim/text.zig" \
  "s/    while \(front_end > 0 and \(text\[front_end\] & 0xC0\) == 0x80\) front_end -= 1;\n//"

mutate "trim: stats mutex in note()" "$T" \
  "s/        self\.mutex\.lock\(\);\n        defer self\.mutex\.unlock\(\);\n        if \(ev\.filtered\)/        if (ev.filtered)/"

mutate "turn: raw:true bypasses the seam" "$U" \
  "s/if \(input == \.object\) if \(input\.object\.get\(\x22raw\x22\)\) \|v\|/if (false) if (input.object.get(\x22raw\x22)) |v|/"

mutate "turn: seam carries the tool name" "$U" \
  "s/json\.fmt\(tool_name, \.\{\}\), json\.fmt\(function_id/json.fmt(\x22\x22, .{}), json.fmt(function_id/"

D=src/worker/filter/dispatch.zig
C=src/worker/filter/cache.zig

mutate "dispatch: mutation check sees through a cd prefix" "$D" \
  "s/    while \(true\) \{\n        const split = splitCd\(cmd\);.*?\n    \}\n//s"

mutate "cache: dedup key carries the full original command" "$C" \
  "s/    if \(command\) \|c\| h\.update\(c\);\n//"

mutate "dispatch: only a whitespace-separated trailing 2>&1 is stripped" "$D" \
  "s/ and \(t\[t\.len - 5\] == ' ' or t\[t\.len - 5\] == '\x5ct'\)//"

mutate "dispatch: what follows a cd prefix still fails open on shell syntax" "$D" \
  "s/ or hasShellMeta\(rest\)//"

S=src/worker/filter/search.zig
R=src/worker/filter/read.zig
L=src/worker/filter/listing.zig

mutate "search: grep/rg/fatal stderr lines bail out" "$S" \
  "s|        if \(std\.mem\.startsWith\(u8, line, \x22grep:\x22\) or\n.*?return true;\n||s"

mutate "dispatch: long output-changing grep flags bypass the filter" "$D" \
  "s|            if \(longBypass\(engine, name\)\) return null;\n||"

mutate "dispatch: short output-changing grep flags bypass the filter" "$D" \
  "s|            if \(shortBypass\(engine, c\)\) return null;\n||"

mutate "dispatch: an unbalanced quote is shell syntax" "$D" \
  "s|    return q != \.none;|    return false;|"

mutate "read: lockfile match is an exact basename" "$R" \
  "s|std\.mem\.eql\(u8, basename, e\[0\]\)|std.mem.endsWith(u8, basename, e[0])|"

mutate "dispatch: read_file lockfiles are keyed by basename" "$D" \
  "s|lockfileFor\(basename\(path\)\)|lockfileFor(path)|"

mutate "listing: a closing total survives the entry cap" "$L" \
  "s|if \(t\.ptr == tt\.ptr\)|if (false)|"

mutate "trim: the file path is part of the dedup key" "$T" \
  "s|\.key = command orelse path,|.key = command,|"

mutate "trim: reads use read-mode elision, not the generic trim" "$T" \
  "s|\.read_mode = harness_read or cat,|.read_mode = false,|"

mutate "trim: bash cat FILE is a read" "$T" \
  "s|\.read_mode = harness_read or cat,|.read_mode = harness_read,|"

mutate "trim: read_file treatment is gated on the bus function id (select)" "$T" \
  "s|\(if \(harness_read and !numbered_read\) dispatch\.selectRead\(tool, path\) else null\)|dispatch.selectRead(tool, path)|"

mutate "trim: read_file treatment is gated on the bus function id (elision)" "$T" \
  "s|const harness_read = numbered_read or std\.mem\.eql\(u8, function_id, read_function\);|const harness_read = std.mem.eql(u8, tool, \x22read_file\x22);|"

mutate "turn: seam carries the bus function id" "$U" \
  "s|json\.fmt\(function_id, \.\{\}\), try rawJson\(arena, input\)|json.fmt(\x22\x22, .{}), try rawJson(arena, input)|"

mutate "trim: a filtered read gets the plain trim, not read-mode elision" "$T" \
  "s|if \(read_mode and !did_filter\)|if (read_mode)|"

mutate "search: filename-less N:content lines fall back to flat" "$S" \
  "s|        if \(d > 0 and d < line\.len and line\[d\] == [^\n]*\n||"

mutate "dispatch: dollar-quote opens ANSI-C quoting only outside quotes" "$D" \
  "s| and q == \.none\) or|) or|"

mutate "dispatch: an unquoted glob or brace cat operand is not a plain read" "$D" \
  "s|    if \(path\.len == operand\.len and [^\n]*\n||"

mutate "read: an incomplete lockfile record never yields a collapsed count" "$R" \
  "s|if \(!complete or pkgs\.items\.len == 0\)|if (!complete and false or pkgs.items.len == 0)|"

mutate "dispatch: grep flags are classified after the shell strips their quotes" "$D" \
  "s|            if \(c == \x27\x5c\x27\x27 or c == \x27\x22\x27\) \{\n                quote = c;|            if (false) {\n                quote = c;|"

mutate "dispatch: filename-less flags (-h, -I, --no-filename) select flat" "$D" \
  "s| and !no_filename\)|)|"

mutate "dispatch: a cat operand is judged after unquoting (dash check)" "$D" \
  "s|path\.len == 0 or path\[0\] == \x27-\x27|path.len == 0 or operand[0] == \x27-\x27|"

mutate "dispatch: a cat operand with parameter expansion is not a plain read" "$D" \
  "s|    if \(std\.mem\.indexOfScalar\(u8, path, [^\n]*\n||"

mutate "search: grouped output stays under its byte budget" "$S" \
  "s|max_output_bytes: usize = 12 \* 1024;|max_output_bytes: usize = 1 << 30;|"

mutate "trim: capped bash output gets no completeness-claiming treatment" "$T" \
  "s|raw\.len >= tools_ops\.output_cap|false|"

mutate "search: grouped output stays under its line budget at record boundaries" "$S" \
  "s|out_lines \+ record_lines > max_output_lines - marker_reserve_lines|false|"

mutate "dispatch: escaped or expanded search tokens fail open" "$D" \
  "s|        if \(escapedOrExpanded\(raw_tok\)\) return null;\n||"

mutate "dispatch: git global option values are not the subcommand" "$D" \
  "s|            if \(gitOptionTakesValue\(t\)\) _ = it\.next\(\) orelse return null;\n||"

mutate "trim: bash cat read mode is gated on the bus function id" "$T" \
  "s|const cat = harness_bash and|const cat = std.mem.eql(u8, tool, \x22bash\x22) and|"

mutate "dispatch: find with -exec/-ok output is not a listing" "$D" \
  "s|    if \(std\.mem\.eql\(u8, exe, \x22find\x22\) and findRunsCommands\(cmd\)\) return null;\n||"

mutate "git: log needs a commit header line" "src/worker/filter/git.zig" \
  "s|    if \(!has_header\) return null;|    if (false) return null;|"

mutate "dispatch: an unquoted expansion in a flag value fails open" "$D" \
  "s|            if \(unquotedExpansion\(raw_tok\)\) return null;\n||"

mutate "search: a prefix-less file list over the byte budget is still cut" "$S" \
  "s| and text\.len <= max_output_bytes - marker_reserve_bytes\) return null;|) return null;|"

mutate "trim: a bare-text reply never grows" "$T" \
  "s|        if \(compressed\.len >= raw\.len\) return self\.sentRaw\(compressed\.len, raw\.len, raw\);\n||"

mutate "dispatch: the executable must be literal (select)" "$D" \
  "s|        if \(!literalExecutable\(first\.next\(\) orelse return null\)\) return null;|        _ = first.next() orelse return null;|"

mutate "dispatch: cat executable is checked for literalness (plainCatPath)" "$D" \
  "s|(    const head = argv\.next\(\) orelse return null;\n)    if \(!literalExecutable\(head\)\) return null;\n(    if \(!std\.mem\.eql\(u8, basename\(head\), \"cat\"\)\))|\$1\$2|"

mutate "dispatch: git log with an explicit format bypasses the filter" "$D" \
  "s|            if \(explicitLogFormat\(&argv\)\) return null;\n||"

mutate "git: a log header is commit plus hex" "src/worker/filter/git.zig" \
  "s|    if \(n < 7 or n > 40\) return false;\n    return n == rest\.len or rest\[n\] == ' ';|    return true;|"

mutate "regex: an exhausted budget is an error, not a quiet no-match" "src/worker/filter/regex.zig" \
  "s|if \(steps\.\* > budget\) return error\.BudgetExhausted;|if (steps.* > budget) return false;|"

mutate "longtail: a budget or pattern failure aborts the whole entry" "src/worker/filter/longtail.zig" \
  "s|error\.BudgetExhausted, error\.InvalidPattern => return null,|error.BudgetExhausted, error.InvalidPattern => return text,|"

mutate "longtail: a match_output unless that also matches skips the short-circuit" "src/worker/filter/longtail.zig" \
  "s|if \(try unless_re\.isMatchIn\(arena, blob, budget\)\) continue;||"

mutate "trim: a capped bash reply is never table-filtered" "$T" \
  "s/ or sel\.family == \.long_tail\)\) null/)) null/"

mutate "trim: the long-tail table runs only on a proven exit 0 from the harness shell" "$T" \
  "s|sel\.family == \.long_tail and !\(call\.harness_bash and call\.exit_zero\)|sel.family == .long_tail and false|"

mutate "dispatch: state-changing long-tail commands are mutating" "$D" \
  "s|    return longTailMutates\(exe, &argv\);|    return false;|"

mutate "dispatch: the table is consulted after the other families (du stays listing)" "$D" \
  "s#    // Only these two[^\n]*\n    inline for \(\.\{ \"du\", \"wc\" \}\) \|t\| \{\n        if \(std\.mem\.eql\(u8, exe, t\)\) return \.\{ \.family = \.listing, \.filter = &listing\.runWithTotal \};\n    \}\n##"

LT=src/worker/filter/longtail.zig

mutate "longtail: the short-circuit fires only when little content survives the strip" "$LT" \
  "s| and countNonBlank\(shown\.items\) <= shortCircuitMax\(entry\)||"

mutate "longtail: output that parses as JSON passes through" "$LT" \
  "s|    if \(try parsesAsJson\(arena, seen\)\) return null;\n||"

mutate "longtail: the guards judge ANSI-stripped text" "$LT" \
  "s|const seen = try stripAnsi\(arena, text\);|const seen = text;|"

mutate "longtail: argv[0] must be exactly a tool word" "$LT" \
  "s|hasTool\(&e, word\) and ||"

mutate "dispatch: relative and non-system executables never route to the table" "$D" \
  "s|    if \(std\.mem\.indexOfScalar\(u8, head, '/'\) != null and !systemExecutable\(head\)\) return null;\n||"

mutate "dispatch: yadm diff/show/log use the git filters" "$D" \
  "s|if \(std\.mem\.eql\(u8, exe, \"yadm\"\)\) \{|if (false) {|"

mutate "dispatch: terraform verbs are mutating unless allow-listed" "$D" \
  "s|\"plan\", \"show\", \"validate\"|\"plan\", \"apply\", \"show\", \"validate\"|"

mutate "dispatch: a --write or --apply flag is mutating" "$D" \
  "s|\"--write\", \"--apply\", \"--apply-unsafe\", \"--unsafe\"|\"--nothing\"|"

mutate "dispatch: a --fix-prefixed flag is mutating" "$D" \
  "s|or std\.mem\.startsWith\(u8, t, \"--fix\"\)|or false|"

mutate "dispatch: markdownlint -f is mutating" "$D" \
  "s|std\.mem\.eql\(u8, t, \"-f\"\)\) return true;|false) return true;|"

mutate "dispatch: a quoted mutating flag is decoded before the compare" "$D" \
  "s|const t = decoded orelse continue;|const t = raw;|"

mutate "dispatch: an undecodable argument is not mutating by itself" "$D" \
  "s|const t = decoded orelse continue;|const t = decoded orelse return true;|"

mutate "dispatch: an expanding argument is checked for flag text" "$D" \
  "s| or std\.mem\.indexOfScalar\(u8, raw, '\\\$'\) != null||"

mutate "dispatch: an escaped flag spelling is still mutating" "$D" \
  "s|if \(c == [^\n]* or c == [^\n]* or c == [^\n]*\) continue;||"

mutate "dispatch: a glob in argv[0] never routes to the table" "$D" \
  "s|    if \(std\.mem\.indexOfAny\(u8, head, \"\*\?\[\{~\"\) != null\) return null;\n||"

mutate "longtail: brew install collapses only the up-to-date case" "$LT" \
  "s|return if \(std\.mem\.eql\(u8, entry\.name, \"brew-install\"\)\) \"already installed and up-to-date\" else null;|return null;|"

mutate "longtail: the up-to-date phrase is read from the surviving lines" "$LT" \
  "s|std\.mem\.indexOf\(u8, surviving, n\)|std.mem.indexOf(u8, blob, n)|"

mutate "longtail: stripAnsi accepts colon-form SGR parameters" "$LT" \
  "s| or line\[j\] == ':'\)|)|"

mutate "regex: a loop over an empty-able sub-pattern is rejected" "src/worker/filter/regex.zig" \
  "s|if \(loops and nullable\(atom\)\) return error\.InvalidPattern;|if (loops and false) return error.InvalidPattern;|"

mutate "regex: the budget is shared across calls" "src/worker/filter/regex.zig" \
  "s|defer shared\.used = start_used \+ steps;|defer shared.used = start_used;|"

CT=src/worker/filter/container.zig
LG=src/worker/filter/logs.zig
GH=src/worker/filter/gh.zig

mutate "dispatch: a cut pipeline keeps only line-oriented families" "$D" \
  "s|    if \(!line_oriented\) return null;\n||"

mutate "dispatch: a cut listing excludes the totals variant (du, wc)" "$D" \
  "s|\.listing => sel\.filter == &listing\.run,|.listing => true,|"

mutate "dispatch: a cut long-tail entry must be line-oriented (no on_empty, no short-circuit)" "$D" \
  "s|\.long_tail => longtail\.isLineOriented\(sel\.filter\),|.long_tail => true,|"

mutate "dispatch: a cut count must be digits (no tail -f, -F)" "$D" \
  "s|        if \(!std\.ascii\.isDigit\(c\)\) return null;\n        n = n \* 10|        n = n * 10|"

mutate "dispatch: only head and tail consume a cut" "$D" \
  "s|    if \(!tail and !std\.mem\.eql\(u8, prog, \"head\"\)\) return null;\n||"

mutate "dispatch: a cut input is marked as cut" "$D" \
  "s|    const cut = sel\.cut orelse return filtered;|    return filtered;|"

mutate "trim: gh, docker and kubectl run only on a proven exit 0 and the whole output" "$T" \
  "s|sel\.family\.needsCleanWholeOutput\(\) and \(capped or !\(call\.harness_bash and call\.exit_zero\)\)|sel.family.needsCleanWholeOutput() and false|"

mutate "dispatch: gh --json and friends bypass the filter" "$D" \
  "s|const gh_json_flags = \.\{ \"json\", |const gh_json_flags = .{ |"

mutate "dispatch: docker ps --format and -q bypass the filter" "$D" \
  "s|if \(hasBypassFlag\(it, &\.\{ \"format\", \"quiet\", \"no-trunc\", \"size\" \}, \"qs\"\)\) return null;\n        return .{ .family = .docker, .filter = &container.dockerPs };|return .{ .family = .docker, .filter = &container.dockerPs };|"

mutate "dispatch: kubectl get -o and -w bypass the filter" "$D" \
  "s|\"ignore-not-found\" \}, \"owL\"|\"ignore-not-found\" }, \"L\"|"

mutate "dispatch: gh, docker and kubectl route only as the tool itself" "$D" \
  "s|        if \(userExecutable\(head\)\) return null;\n||"

mutate "dispatch: state-changing gh commands are mutating" "$D" \
  "s|    if \(std\.mem\.eql\(u8, exe, \"gh\"\)\) return ghMutates\(&argv\);\n||"

mutate "dispatch: state-changing docker commands are mutating" "$D" \
  "s|    if \(std\.mem\.eql\(u8, exe, \"docker\"\) or std\.mem\.eql\(u8, exe, \"docker-compose\"\)\) return dockerMutates[^\n]*\n||"

mutate "dispatch: state-changing kubectl commands are mutating" "$D" \
  "s|    if \(std\.mem\.eql\(u8, exe, \"kubectl\"\)\) return kubectlMutates\(&argv\);\n||"

mutate "logs: output of one JSON value per line passes through" "$LG" \
  "s|    if \(try longtail\.parsesAsJson\(arena, text\)\) return null;\n||"

mutate "logs: logs with a JSON object on any line pass through" "$LG" \
  "s|    if \(anyLineIsJsonObject\(text\)\) return null;\n||"

mutate "logs: error words are filed as errors, not dropped" "$LG" \
  "s|\"error\",\\s+\"fatal\"|\"fatal\"|"

mutate "container: a container that is not up survives the row cap" "$CT" \
  "s|if \(i < max_containers or e\.attention\)|if (i < max_containers)|"

mutate "container: a pod that is Running but not ready is listed as an issue" "$CT" \
  "s| and readyAll\(t\.cell\(row, c_ready\)\)||"

mutate "container: a compose build with an error line is left alone" "$CT" \
  "s|    if \(guard\.shouldSkipOrErrored\(text\)\) return null;\n\n    var summary|    if (guard.shouldSkip(text)) return null;\n\n    var summary|"

mutate "gh: a run view drops only the successful job and step lines" "$GH" \
  "s|std\.mem\.startsWith\(u8, t, \"[^\"]*2713[^\"]*\"\)|t.len > 0|"

mutate "logs: a klog error line is an error" "$LG" \
  "s|    if \(isKlogError\(line\) or isServerErrorAccess\(line\)\) return \.error_line;\n||"

mutate "logs: crash words are errors (denied, segmentation fault)" "$LG" \
  "s|\"denied\", |\"\", |"

mutate "logs: stack frames after an error are kept" "$LG" \
  "s|        if \(\(kind != \.error_line or go_frame\) and in_trace != null and isContinuation\(line, go_trace\)\) \{|        if (false and go_frame) {|"

mutate "logs: a source line number after a colon is not normalised" "$LG" \
  "s| and !\(i > 0 and line\[i - 1\] == ':'\)||"

mutate "gh: cancelled checks are counted apart and named" "$GH" \
  "s|        else if \(std\.mem\.eql\(u8, status_word, \"cancel\"\)\)\n            \.cancelled\n||"

mutate "gh: a rule under a text line is a heading, not a rule" "$GH" \
  "s|\(isRule\(t\) and !setext\)|isRule(t)|"

mutate "container: an untagged image keeps its id" "$CT" \
  "s|if \(std\.mem\.eql\(u8, repo, \"<none>\"\) or std\.mem\.eql\(u8, tag, \"<none>\"\)\) try|if (false) try|"

mutate "dispatch: a word-initial # makes the pipe a comment, not a cut" "$D" \
  "s|                '#' => if \(i == 0 or[^\n]*\n||"

mutate "dispatch: kubectl get -L adds columns and bypasses the filter" "$D" \
  "s|\"ignore-not-found\" \}, \"owL\"|\"ignore-not-found\" }, \"ow\"|"

mutate "turn: an output_recall reply bypasses the trim seam" "$U" \
  "s|        if \(std\.mem\.eql\(u8, function_id, recall_function\)\) return \.\{ \.text = try arena\.dupe\(u8, out\) \};\n||"

mutate "trim: recall is off until a mission turns it on" "$T" \
  "s|if \\(!self\\.recall_on or !recall_mod|if (false or !recall_mod|"

mutate "trim: a recall that mentions zygos in the tool's bytes is appended, never folded into a tool line" "$T" \
  "s|        if \(guardsClear\(guards, json_decoded\)\) \{\n            if \(std\.mem\.indexOf\(u8, shown|        if (true) {\n            if (std.mem.indexOf(u8, shown|"

RC=src/worker/trim/recall.zig
PC=src/worker/policy_config.zig

mutate "trim: an id never makes a reply reach the raw size (plain and enveloped)" "$T" \
  "s|        if \(out\.len >= raw_len\) return null;\n||"

mutate "trim: a refused id evicts no live entry (fit is decided before the store is touched)" "$T" \
  "s|        if \(out\.len >= raw_len\) return null;\n        const put = self\.recall\.put\(self\.gpa, stored\) catch return null;|        const put = self.recall.put(self.gpa, stored) catch return null;\n        if (out.len >= raw_len) return null;|"

mutate "trim: resetRecall forgets the previous mission's outputs" "$T" \
  "s|        self\.recall\.clear\(self\.gpa\);\n||"

mutate "recall: the store evicts oldest-first past the entry cap" "$RC" \
  "s|self\.entries\.items\.len >= max_entries|false|"

mutate "recall: a long line is cut on a codepoint boundary" "$RC" \
  "s|            while \(end > start and isContinuation\(line\[end\]\)\) end -= 1;\n||"

mutate "recall: byte_offset starts the first line inside a long line" "$RC" \
  "s|            start = \@min\(win\.byte_offset, line\.len\);|            start = 0;|"

mutate "recall: trailing blank lines come back" "$RC" \
  "s|text\\[0 \\.\\. text\\.len - 1\\] else text;|std.mem.trimEnd(u8, text, \x22\x5cn\x22) else text;|"

mutate "policy_config: an id is advertised only when the policy allows output_recall" "$PC" \
  "s|        if \(r\.verdict == \.allow\) return true;|        _ = r;\n        return true;|"

mutate "policy_config: an MCP tool named like a built-in is refused" "$PC" \
  "s|if \(std\.mem\.eql\(u8, m\.name, b\.name\)\) return m\.name;|if (false) return m.name;|"

CP=src/worker/turn/compact.zig
CL=src/worker/context_limit.zig

mutate "turn: an error result is never a compressible part" "$U" \
  "s|\\.eligible = !is_error,|.eligible = true,|"

mutate "turn: a result the trim changed without a recall id is never compressed" "$U" \
  "s|if \\(seamed\\.recall_id == null and !std\\.mem\\.eql\\(u8, seamed\\.text, out\\)\\)|if (false)|"

mutate "turn: an output_recall reply is never compressed into a new recall entry" "$U" \
  "s|if \\(std\\.mem\\.eql\\(u8, route\\.function_id, TurnOrchestrator\\.recall_function\\)\\)|if (false)|"

mutate "turn: history is compressed only where the model has output_recall" "$U" \
  "s|        if \\(compress_history\\) \\{\n            const saved = try history\\.maybeShrink|        if (true) {\n            const saved = try history.maybeShrink|"

mutate "compact: history compression waits for the high-water mark" "$CP" \
  "s|if \\(size\\(transcript\\.items\\) <= \\@max\\(cfg\\.high_water, self\\.next_at\\)\\) return 0;|if (size(transcript.items) <= 0) return 0;|"

mutate "compact: a jump that cannot reach the low mark waits before the next one" "$CP" \
  "s|if \\(size\\(transcript\\.items\\) <= \\@max\\(cfg\\.high_water, self\\.next_at\\)\\)|if (size(transcript.items) <= cfg.high_water)|"

mutate "turn: a too-long refusal that shortening cannot cure tries the next router rung" "$U" \
  "s|                        if \\(router_fn != null\\) \\{\n(                            try tx\\.failure[^\n]*\n)                            attempt \\+= 1;|                        if (false) {\n\$1                            attempt += 1;|"

mutate "turn: the too-long resend is marked in the trace" "$U" \
  "s|\\.retry = retry_reason,|.retry = null,|"

mutate "trim: a recall id counts only for the entry this call stored" "$T" \
  "s|            if \\(std\\.mem\\.eql\\(u8, text, raw\\) or|            if (true or|"

mutate "turn: a too-long reply with nothing left to shorten stops the turn" "$U" \
  "s|                    if \\(saved == 0\\) \\{|                    if (false) {|"

mutate "compact: the too-long retry shortens harder than the normal jump" "$CP" \
  "s|const saved = try self\\.shrink\\(arena, transcript, stasher, 0, keep\\);|const saved = try self.shrink(arena, transcript, stasher, 1 << 40, keep);|"

mutate "compact: a too-long shrink lets the normal jump work again" "$CP" \
  "s|if \\(saved > 0\\) self\\.next_at = 0;||"

mutate "compact: the last steps' results stay whole" "$CP" \
  "s|if \\(self\\.batches\\.items\\.len > keep\\) self\\.batches\\.items\\.len - keep else 0|self.batches.items.len|"

mutate "compact: a shortened block is never rewritten" "$CP" \
  "s| or p\\.state != \\.whole||"

mutate "compact: a tool envelope keeps its shape" "$CP" \
  "s|const env = envelope\\(arena, p\\.content\\);|const env: ?Envelope = null;|"

mutate "compact: a result the seam already stored reuses its id" "$CP" \
  "s|const reused = p\\.recall_id;|const reused: ?[]const u8 = null;|"

mutate "compact: a structured JSON result with no text payload stays whole" "$CP" \
  "s|if \\(env == null and isStructured\\(arena, p\\.content\\)\\) \\{|if (false) {|"

mutate "compact: a result that cannot be stored stays whole" "$CP" \
  "s|const id = reused orelse stasher\\.stash\\(arena, text\\) orelse \\{\n                    p\\.state = \\.skipped;\n                    continue;\n                \\};|const id = reused orelse stasher.stash(arena, text) orelse \"r0\";|"

mutate "compact: a preview is cut on codepoint boundaries" "$CP" \
  "s|        while \\(head_end > 0 and isContinuation\\(content\\[head_end\\]\\)\\) head_end -= 1;\n||"

mutate "trim: stash is refused while recall is off" "$T" \
  "s|        if \\(!self\\.recall_on\\) return recallReply\\(arena, \"error\", \"output recall is off\"\\);\n||"

mutate "context_limit: only a 400 is read for the provider's wording" "$CL" \
  "s|    if \\(status != 400\\) return false;\n    const needles|    const needles|"

mutate "context_limit: 413 is always too long" "$CL" \
  "s|    if \\(status == 413\\) return true;\n    if \\(status != 400\\) return false;\n    const needles|    if (status != 400) return false;\n    const needles|"

# --- cut-off replies, bad tool arguments, no silent max_tokens ----------------

mutate "turn: the third cut-off in a row stops the turn" "$U" \
  "s|if \\(cutoffs < max_cutoffs and more_steps\\) \\{|if (more_steps) {|"

mutate "turn: a normal reply resets the cut-off count" "$U" \
  "s|\\} else \\{\n                    cutoffs = 0;\n                \\}|} else {\n                }|"

mutate "turn: a cut-off note names the tool call that was not run" "$U" \
  "s|            dropped \\+= 1;\n            continue;|            dropped += 0;\n            continue;|"

mutate "turn: a cut reply that kept nothing sends no assistant message" "$U" \
  "s|if \\(kept\\.items\\.len > 0\\) \\{|if (true) {|"

mutate "turn: whitespace-only text is not kept from a cut reply" "$U" \
  "s|        if \\(std\\.mem\\.trim\\(u8, text, \" \\\\t\\\\r\\\\n\"\\)\\.len == 0\\) continue;\n||"

mutate "turn: the continued step is marked in the trace" "$U" \
  "s|retry_reason = \"cut_off\";|retry_reason = null;|"

mutate "turn: a call with invalid arguments is answered, not run" "$U" \
  "s#if \\(invalidWhy\\(invalid_calls, tool_id\\)\\) \\|why\\| \\{#if (\@as(?[]const u8, null)) |why| {#"

mutate "turn: only the flagged call is refused" "$U" \
  "s#        if \\(!std\\.mem\\.eql\\(u8, cid, id\\)\\) continue;\n##"

mutate "anthropic assembler: invalid tool input is flagged" "src/worker/anthropic.zig" \
  "s|\\.invalid = bad,|.invalid = null,|"

mutate "anthropic assembler: a cut reply counts the tool calls it drops" "src/worker/anthropic.zig" \
  "s|\\.dropped_tool_calls = self\\.dropped,|.dropped_tool_calls = 0,|"

mutate "openai assembler: invalid tool arguments are flagged" "src/worker/openai.zig" \
  "s|\\.invalid = bad,|.invalid = null,|"

mutate "openai assembler: a cut reply counts the tool calls it drops" "src/worker/openai.zig" \
  "s|\\.dropped_tool_calls = self\\.dropped,|.dropped_tool_calls = 0,|"

mutate "net anthropic: the wire message carries the invalid-call flags" "src/net/anthropic.zig" \
  "s|const extras = try assembler_mod\\.renderExtras\\(gpa, msg\\);|const extras = try gpa.dupe(u8, \"\");|"

mutate "net openai: the wire message carries the invalid-call flags" "src/net/openai.zig" \
  "s|const extras = try assembler_mod\\.renderExtras\\(gpa, msg\\);|const extras = try gpa.dupe(u8, \"\");|"

mutate "assembler: the invalid-call ids reach the wire" "src/worker/assembler.zig" \
  "s#\\.tool_use => \\|tu\\| if \\(tu\\.invalid\\) \\|why\\| \\{#.tool_use => |tu| if (\@as(?InvalidArgs, null)) |why| {#"

mutate "providers: a row without max_tokens is refused" "src/config/providers.zig" \
  "s|const mt = b\\.max_tokens orelse \\{|const mt = b.max_tokens orelse if (true) \@as(i64, 1024) else {|"

mutate "provider merge: no max_tokens on either side is a failure, not 1024" "src/net/provider_openai.zig" \
  "s|default_max_tokens orelse return error\\.Failed|default_max_tokens orelse 1024|"

mutate "turn: a cut on the last allowed step stops as max_tokens" "$U" \
  "s|const more_steps = steps < max_steps;|const more_steps = true;|"

mutate "turn: a cut-off note joins only a user message" "$U" \
  "s#        if \\(!std\\.mem\\.eql\\(u8, role, \"user\"\\)\\) break :merge;#        if (role.len == 0) break :merge;#"

mutate "turn: a truncated call's error carries the smaller-pieces hint" "$U" \
  "s|if \\(std\\.mem\\.eql\\(u8, why, \"truncated\"\\)\\) return|if (false) return|"

mutate "turn: valid non-object arguments are named as such" "$U" \
  "s|if \\(std\\.mem\\.eql\\(u8, why, \"not_object\"\\)\\) return|if (false) return|"

mutate "assembler: truncated arguments are told apart from garbage" "src/worker/assembler.zig" \
  "s|error\\.UnexpectedEndOfInput => return \\.truncated,|error.UnexpectedEndOfInput => return .not_json,|"

mutate "compact: a note is added to its own step message only" "$CP" \
  "s|            if \\(b\\.msg_index != msg_index\\) continue;\n||"

mutate "providers: the diagnostic names the row" "src/config/providers.zig" \
  "s|        return \\(if \\(r\\.len > 0\\)|        return (if (false)|"

mutate "openai translate: text blocks of one user message are separated" "src/worker/openai.zig" \
  "s|if \\(texts\\.items\\.len > 0\\) try texts\\.appendSlice\\(arena, \"\\\\n\\\\n\"\\);\n||"

mutate "retry: a 400 is not a retryable status" "src/net/retry.zig" \
  "s|429, 500, 502, 503, 529 => true|400, 429, 500, 502, 503, 529 => true|"

mutate "retry: a provider's Retry-After replaces the backoff" "src/net/retry.zig" \
  "s#    if \\(retry_after_ms\\) \\|ra\\| return \@min\\(ra, retry_after_cap_ms\\);#    if (retry_after_ms) |ra| if (false) return \@min(ra, retry_after_cap_ms);#"

mutate "retry: a provider's Retry-After is capped at 60 s" "src/net/retry.zig" \
  "s#return \@min\\(ra, retry_after_cap_ms\\);#return ra;#"

mutate "retry: at most three retries" "src/net/retry.zig" \
  "s|            if \\(retries >= max_retries\\) return err;\n||"

mutate "retry: a wait never runs past the caller's wall clock" "src/net/retry.zig" \
  "s#if \\(elapsed \\+\\| wait \\+\\| min_attempt_ms > budget\\) return err;#if (false and elapsed +| wait +| min_attempt_ms > budget) return err;#"

mutate "retry: output that already streamed is never asked again" "src/net/retry.zig" \
  "s|return self\\.dropped and !self\\.output;|return self.dropped;|"

mutate "trace: a provider_retry line keeps its try number" "src/worker/trace_event.zig" \
  "s|\\.try_no = int\\(obj, \"try\"\\),|.try_no = 0,|"

mutate "turn: the provider's retries are traced" "$U" \
  "s|    try emitProviderRetries\\([^\n]*\n||"

mutate "turn: the provider is told the wall clock left" "$U" \
  "s#\\.\\{wall -\\| elapsedMs\\(started_ms\\)\\}#.{\@as(u64, 0) *\\| wall}#"

mutate "net openai: a retryable status is asked again" "src/net/openai.zig" \
  "s#if \\(retry\\.retryableStatus\\(status\\)\\) \\{#if (false) {#"

mutate "net openai: Retry-After is read from the response" "src/net/openai.zig" \
  "s#\\.retry_after_ms = retry\\.retryAfterFromHeaders\\(&it, self\\.env\\.wallMs\\(\\)\\)#.retry_after_ms = null#"

mutate "net openai: a stream cut after output is not asked again" "src/net/openai.zig" \
  "s#err == error\\.BadStream and progress\\.retryable\\(\\) and !idle_cut#err == error.BadStream and !idle_cut#"

mutate "net anthropic: a retryable status is asked again" "src/net/anthropic.zig" \
  "s#if \\(retry\\.retryableStatus\\(status\\)\\) \\{#if (false) {#"

mutate "net anthropic: Retry-After is read from the response" "src/net/anthropic.zig" \
  "s#\\.retry_after_ms = retry\\.retryAfterFromHeaders\\(&it, self\\.env\\.wallMs\\(\\)\\)#.retry_after_ms = null#"

mutate "net anthropic: a stream cut after output is not asked again" "src/net/anthropic.zig" \
  "s#err == error\\.BadStream and progress\\.retryable\\(\\) and !idle_cut#err == error.BadStream and !idle_cut#"

mutate "net openai: a connection that closes before any reply is asked again" "src/net/openai.zig" \
  "s#error\\.ReadFailed, error\\.WriteFailed, error\\.HttpConnectionClosing, error\\.HttpRequestTruncated => true,#error.ReadFailed, error.WriteFailed, error.HttpRequestTruncated => true,#"

mutate "net openai: a head that is not a connection failure is not asked again" "src/net/openai.zig" \
  "s#(error\\.HttpRequestTruncated => true,\n\\s+)else => false,#\$1else => true,#"

mutate "net openai: a 200 that is not an event stream is not asked again" "src/net/openai.zig" \
  "s#if \\(!retry\\.isEventStream\\(&head_it\\)\\) \\{#if (false) {#"

mutate "net openai: an HTTP-date Retry-After uses the injected wall clock" "src/net/openai.zig" \
  "s#retry\\.retryAfterFromHeaders\\(&it, self\\.env\\.wallMs\\(\\)\\)#retry.retryAfterFromHeaders(&it, 0)#"

mutate "net openai: a drop after thinking or a tool call is not asked again" "src/net/openai.zig" \
  "s#    defer progress\\.output = progress\\.output or assembler\\.streamed;\n##"

mutate "openai assembler: anything shown live counts as streamed output" "src/worker/openai.zig" \
  "s#        self\\.streamed = true;\n        stream_tap\\.emit#        stream_tap.emit#"

mutate "net anthropic: a connection that closes before any reply is asked again" "src/net/anthropic.zig" \
  "s#error\\.ReadFailed, error\\.WriteFailed, error\\.HttpConnectionClosing, error\\.HttpRequestTruncated => true,#error.ReadFailed, error.WriteFailed, error.HttpRequestTruncated => true,#"

mutate "net anthropic: a head that is not a connection failure is not asked again" "src/net/anthropic.zig" \
  "s#(error\\.HttpRequestTruncated => true,\n\\s+)else => false,#\$1else => true,#"

mutate "net anthropic: a 200 that is not an event stream is not asked again" "src/net/anthropic.zig" \
  "s#if \\(!retry\\.isEventStream\\(&head_it\\)\\) \\{#if (false) {#"

mutate "net anthropic: an HTTP-date Retry-After uses the injected wall clock" "src/net/anthropic.zig" \
  "s#retry\\.retryAfterFromHeaders\\(&it, self\\.env\\.wallMs\\(\\)\\)#retry.retryAfterFromHeaders(&it, 0)#"

mutate "net anthropic: a drop after thinking or a tool call is not asked again" "src/net/anthropic.zig" \
  "s#    defer progress\\.output = progress\\.output or assembler\\.streamed;\n##"

mutate "anthropic assembler: anything shown live counts as streamed output" "src/worker/anthropic.zig" \
  "s#        self\\.streamed = true;\n        stream_tap\\.emit#        stream_tap.emit#"

mutate "retry: a retry needs 5 s left for its attempt" "src/net/retry.zig" \
  "s#elapsed \\+\\| wait \\+\\| min_attempt_ms > budget#elapsed +| wait > budget#"

mutate "retry: an HTTP-date year out of range is refused" "src/net/retry.zig" \
  "s#    if \\(year < 1970 or year > 9999\\) return null;\n##"

mutate "retry: a clock far from the date cannot overflow the wait" "src/net/retry.zig" \
  "s#std\\.math\\.sub\\(i64, at, now_wall_ms\\) catch return null#at - now_wall_ms#"

mutate "logs: an access-log 5xx is an error" "$LG" \
  "s| or isServerErrorAccess\(line\)||"

mutate "logs: line prefixes are read through when classifying" "$LG" \
  "s|const stripped = classifyBody\(stripPrefixes\(line\)\);|const stripped = Kind.other;|"

mutate "logs: line prefixes are read through when following a trace" "$LG" \
  "s| or continuationBody\(stripPrefixes\(line\), go_trace\)||"

mutate "logs: Go frames continue a trace after a goroutine line" "$LG" \
  "s|    if \(!go_trace\) return false;\n||"

mutate "logs: a summary with more lines than the log is not returned" "$LG" \
  "s|    if \(guard\.countLines\(out\.items\) > guard\.countLines\(text\)\) return null;\n||"

mutate "container: a container still starting its health check survives the row cap" "$CT" \
  "s| or\n        std\.ascii\.indexOfIgnoreCase\(status, \"health: starting\"\) != null;|;|"

mutate "dispatch: a kubectl bypass flag before the verb or the resource is seen" "$D" \
  "s|hasBypassFlag\(all_args, (\&\.\{ \x22output\x22)|hasBypassFlag(it, \$1|"

mutate "dispatch: a compose bypass flag before the verb is seen" "$D" \
  "s|hasBypassFlag\(all_args, \&\.\{ \"quiet\", \"print\", \"progress\" \}, \"\"\)|hasBypassFlag(it, \&.{ \"quiet\", \"print\", \"progress\" }, \"\")|"

mutate "dispatch: docker images --digests bypasses the filter" "$D" \
  "s|\"no-trunc\", \"digests\" \}|\"no-trunc\" }|"

mutate "dispatch: gh run view --verbose bypasses the filter" "$D" \
  "s|\x22log-failed\x22, \x22verbose\x22 \}\), \x22qtwv\x22|\x22log-failed\x22 }), \x22qtw\x22|"

mutate "dispatch: docker compose ps --no-trunc bypasses the filter" "$D" \
  "s|\x22services\x22, \x22json\x22, \x22no-trunc\x22 \}|\x22services\x22, \x22json\x22 }|"

mutate "dispatch: find -delete and -fprint are not a listing" "$D" \
  "s|\x22-okdir\x22, \x22-delete\x22, \x22-fprint\x22|\x22-okdir\x22, \x22-fprint\x22|"

mutate "dispatch: find with a state-changing action is mutating" "$D" \
  "s| and findAction\(cmd, false\)\) return true;|and false) return true;|"

mutate "trim: a capped reply behind a pipeline cut runs no filter" "$T" \
  "s|if \(capped and sel\.cut != null\) null else ||"

mutate "listing: a find, ls or tree diagnostic keeps the listing whole" "src/worker/filter/listing.zig" \
  "s|if \(isToolDiagnostic\(line\)\) return null;||"

mutate "listing: a path-qualified GNU diagnostic keeps the listing whole" "src/worker/filter/listing.zig" \
  "s|std\.fs\.path\.basename\(head\)|head|"

mutate "listing: tree's inline error keeps the listing whole" "src/worker/filter/listing.zig" \
  "s|    if \(std\.mem\.indexOf\(u8, t, \x22\[error opening dir\]\x22\) != null\) return true;\n||"

mutate "container: a build error behind a step prefix leaves compose build alone" "src/worker/filter/container.zig" \
  "s|if \(body\.ptr != line\.ptr and stepBodyFailed\(body\)\) return null;||"

mutate "container: a shell not-found diagnostic in a step leaves compose build alone" "src/worker/filter/container.zig" \
  "s|\x22not found\x22, ||"

mutate "container: npm ERR! behind a step prefix leaves compose build alone" "src/worker/filter/container.zig" \
  "s|, \x22ERR!\x22 \}| }|"

mutate "gh: a markdown fence closes only on a run at least as long" "src/worker/filter/gh.zig" \
  "s|f\.len >= len and ||"

mutate "logs: a line blank after its prefix is skipped" "src/worker/filter/logs.zig" \
  "s|if \(isBlankBody\(line\)\) continue;\n        total|total|"

mutate "logs: a Go frame with an error word stays in its trace" "src/worker/filter/logs.zig" \
  "s|\(kind != \.error_line or go_frame\)|(kind != .error_line or (false and go_frame))|"

mutate "logs: prefixed JSON records are structured logs" "src/worker/filter/logs.zig" \
  "s|stripPrefixes\(std\.mem\.trim\(u8, l, \x22 \\\\t\\\\r\x22\)\)|(std.mem.trim(u8, l, \x22 \\\\t\\\\r\x22))|"

mutate "logs: a Go frame needs a qualified symbol, so an ERROR(...) line is an error" "src/worker/filter/logs.zig" \
  "s|\(std\.mem\.indexOfScalar\(u8, sym, '\.'\) != null or |(true or |"

mutate "logs: a Go frame without an offset stays in its trace" "src/worker/filter/logs.zig" \
  "s|        if \(std\.mem\.indexOfScalar\(u8, t, ' '\) != null\) return false;|        if (std.mem.indexOfScalar(u8, t, ' ') != null or std.mem.indexOf(u8, line, \" +0x\") == null) return false;|"

mutate "logs: a prefixed line that reads as an error is never blank" "src/worker/filter/logs.zig" \
  "s|    return classify\(line\) != \.error_line;|    return true;|"

mutate "logs: blank and prefix-only lines do not count toward the minimum" "src/worker/filter/logs.zig" \
  "s|    if \(total < min_lines\) return null;\n||"

mutate "gh: a fence behind a blockquote marker is still a fence" "src/worker/filter/gh.zig" \
  "s| or line\[i\] == '>'\)|)|"

mutate "dispatch: gh pr diff --patch is not filtered" "$D" \
  "s|\x22name-only\x22, \x22color\x22, \x22patch\x22|\x22name-only\x22, \x22color\x22|"

X=src/worker/transcript.zig

mutate "transcript: every string of a line is redacted on its decoded text" "$X" \
  "s#const clean = try agui\\.redact\\(arena, text\\);#const clean = text;#"

mutate "transcript: a string holding JSON is redacted level by level" "$X" \
  "s#(if \\(try redactValue\\(arena, &inner, depth \\+ 1\\)\\)) text = try jsonx\\.rawJson\\(arena, inner\\);#\$1 text = s;#"

mutate "transcript: a secret-named field loses its value whole" "$X" \
  "s#if \\(e\\.value_ptr\\.\\* == \\.string and secretKey#if (false and e.value_ptr.* == .string and secretKey#"

mutate "transcript: the size cap counts what an earlier run wrote" "$X" \
  "s#self\\.written = fileSize\\(path\\);#self.written = 0;#"

mutate "transcript: a subtree past the depth limit is replaced, siblings still redacted" "$X" \
  "s#v\\.\\* = \\.\\{ \\.string = too_deep \\};#v.* = .null;#"

mutate "transcript: a suffixed key never overwrites an existing key" "$X" \
  "s#if \\(!out\\.contains\\(key\\)\\) break;#break;#"

mutate "transcript: a directory named like an events file is the planning folder" "$X" \
  "s# or isDirectory\\(trimmed\\)##"

mutate "transcript: a non-UTF-8 output written as byte numbers is redacted" "$X" \
  "s#if \\(try redactBytes\\(arena, arr\\.items, depth\\)\\) \\|clean\\|#if (\\@as(?[]const u8, null)) |clean|#"

mutate "transcript: a resumed writer on a full file writes no second marker" "$X" \
  "s#            if \\(self\\.written >= self\\.cap\\) self\\.truncated = true;\n##"

mutate "transcript: a cut-off reply nested past the depth limit is not serialized" "$X" \
  "s#if \\(nestsWithin\\(content, 0\\)\\)#if (true)#"

mutate "transcript: a secret used as an object key is redacted" "$X" \
  "s#if \\(try redactString\\(arena, e\\.key_ptr\\.\\*, depth \\+ 1\\)\\) \\|_\\| key_changed = true;#if (try redactString(arena, e.key_ptr.*, depth + 1)) |_| key_changed = false;#"

mutate "transcript: the file is private to the operator" "$X" \
  "s#\@as\\(c\\.mode_t, 0o600\\)#\@as(c.mode_t, 0o644)#"

mutate "transcript: the folder exists before the first line, whatever it is" "$X" \
  "s#            makeDir\\(path\\);\n            self\\.written#            self.written#"

mutate "transcript: a directory is not a transcript" "$X" \
  "s#    if \\(!fdstat\\.isRegular\\(mode\\)\\) return error\\.NotAFile;\n#    _ = mode;\n#"

mutate "transcript: a long step id is cut to a readable file name" "$X" \
  "s#step_id\\[0\\.\\.\@min\\(step_id\\.len, max_id_bytes -\\| prefix\\.len\\)\\]#step_id#"

mutate "turn: a provider error that moved to the next rung is written" "$U" \
  "s#                    try tx\\.failure\\(arena, steps \\+ 1, code\\);\n##"

mutate "turn: a too-long refusal that moved to the next rung is written" "$U" \
  "s#                            try tx\\.failure\\(arena, steps \\+ 1, context_limit\\.stop_reason\\);\n##"

mutate "transcript: a line past the size cap is dropped" "$X" \
  "s#if \\(!closing and self\\.written \\+ line\\.len > self\\.cap\\) \\{#if (false) {#"

mutate "transcript: after the cap only the end line is written" "$X" \
  "s#if \\(self\\.truncated and !closing\\) return;#if (self.truncated and false) return;#"

mutate "transcript: a turn id cannot climb out of the folder" "$X" \
  "s#return std\\.mem\\.indexOf\\(u8, id, \"\\.\\.\"\\) == null;#return true;#"

mutate "transcript: a leading dot is not a turn id" "$X" \
  "s# or id\\[0\\] == '\\.'##"

mutate "transcript: the printed text has terminal controls removed" "$X" \
  "s#try scrub\\.appendScrubbed\\(gpa, &out, raw\\);#try out.appendSlice(gpa, raw);#"

mutate "transcript: a result names the recall id of its full text" "$X" \
  "s#const id = p\\.recall_id orelse continue;#const id: []const u8 = if (p.recall_id) |_| \\\"\\\" else continue;#"

mutate "turn: the transcript starts with the system prompt, tools and seed messages" "$U" \
  "s#    try tx\\.start\\([^\n]*\n##"

mutate "turn: the model's reply is written to the transcript" "$U" \
  "s#                try tx\\.message\\(arena, steps, stop_reason[^\n]*\n##"

mutate "turn: the tool results are written to the transcript" "$U" \
  "s#                try tx\\.results\\([^\n]*\n##"

mutate "turn: a history compression jump is written to the transcript" "$U" \
  "s#                try tx\\.compressed\\(arena, steps \\+ 1, saved, \"high_water\"\\);\n##"

mutate "turn: a cut-off reply and its note are written to the transcript" "$U" \
  "s#                        try tx\\.cutOffReply\\([^\n]*\n##"

mutate "turn: the cut-off note is written to the transcript" "$U" \
  "s#                        try tx\\.note\\(arena, steps, note\\);#                        _ = note;#"

mutate "turn: a too-long shortening is written to the transcript" "$U" \
  "s#                    try tx\\.compressed\\(arena, steps \\+ 1, saved, \"context_too_long\"\\);\n##"

mutate "turn: a failed turn still ends the transcript" "$U" \
  "s#                        try tx\\.end\\(arena, \"failed\", steps, \"context_too_long\"\\);\n##"

mutate "turn: the transcript ends with an end line" "$U" \
  "s#    try tx\\.end\\(arena, stop, steps, null\\);\n##"

mutate "mission: a role turn is given a transcript path" "src/worker/mission.zig" \
  "s#\\.transcript_path = if \\(cfg\\.trace_path != null\\) try#.transcript_path = if (false) try#"

mutate "mission_boot: --transcript and --format together are usage" "src/worker/mission_boot.zig" \
  "s#    if \\(out\\.transcript != null and format_set\\) return error\\.Usage;\n##"

mutate "mission_boot: --transcript belongs to trace only" "src/worker/mission_boot.zig" \
  "s#if \\(out\\.verb != \\.trace or i >= argv\\.len\\) return error\\.Usage;\n            out\\.transcript#if (i >= argv.len) return error.Usage;\n            out.transcript#"

OPS=src/worker/tools_ops.zig
TL=src/worker/tools.zig
ST=src/worker/mission/start.zig

mutate "file tools: edit_file refuses an old that matches several times without replace_all" "$OPS" \
  "s| or \(count > 1 and !replace_all\)||"

mutate "file tools: edit_file refuses an old that matches nowhere" "$OPS" \
  "s|if \(count == 0 or|if (false or|"

mutate "file tools: edit_file refuses an unchanged text" "$OPS" \
  "s|    if \(std\.mem\.eql\(u8, old, new\)\) return reject\([^\n]*\n||"

mutate "file tools: edit_file refuses a binary or non-UTF-8 file" "$OPS" \
  "s|    if \(!isText\(content\)\) \{\n        return reject|    if (false) {\n        return reject|"

mutate "file tools: edit_file matches old in the file's line endings" "$OPS" \
  "s|const old_eff = try withEol\(gpa, old, eol\);|const old_eff = old;|"

mutate "file tools: edit_file writes new in the file's line endings" "$OPS" \
  "s|const new_eff = try withEol\(gpa, new, eol\);|const new_eff = new;|"

mutate "file tools: a line-ending-only edit reports no change" "$OPS" \
  "s|    if \(std\.mem\.eql\(u8, old_eff, new_eff\)\) \{|    if (false) {|"

mutate "file tools: a symlink to a file outside the workspace is refused" "$OPS" \
  "s|        if \(!isInside\(root_real, real\)\) return error\.OutsideWorkspace;\n||"

mutate "file tools: a new file under a symlinked directory outside is refused" "$OPS" \
  "s|    if \(!isInside\(root_real, anc\)\) return error\.OutsideWorkspace;\n||"

mutate "file tools: a dangling symlink is not written through" "$OPS" \
  "s|if \(readlink\(first_z, &link_buf, link_buf\.len\) >= 0\)|if (false and readlink(first_z, \&link_buf, link_buf.len) >= 0)|"

mutate "file tools: a NUL byte in a path is refused" "$OPS" \
  "s|if \(std\.mem\.indexOfScalar\(u8, rel_path, 0\) != null\) return|if (false and std.mem.indexOfScalar(u8, rel_path, 0) != null) return|"

mutate "file tools: a write or edit under the planning folder is refused" "$OPS" \
  "s|if \(isInside\(p, real\)\) return error\.ProtectedPath;|if (false and isInside(p, real)) return error.ProtectedPath;|"

mutate "file tools: a queue protects every item's folder" "$TL" \
  "s|if \(queue_mode\) return self\.protectAll\(queue_roots\);|if (queue_mode) { _ = queue_roots; return; }|"

mutate "file tools: a queue protects all its folders, not only the first" "$TL" \
  "s#for \(roots\) \|r\| try self\.protect\(r\);#for (roots[0..\@min(roots.len, 1)]) |r| try self.protect(r);#"

mutate "file tools: a single mission protects its planning folder" "$TL" \
  "s|        return self\.protect\(planning\);|        _ = planning;|"

mutate "file tools: a planning folder that cannot be made real is an error" "$TL" \
  "s|const real = try ops\.realPath\(self\.gpa, planning_root\);|const real = ops.realPath(self.gpa, planning_root) catch return;|"

mutate "file tools: a read of a FIFO or directory is refused" "$OPS" \
  "s|\n    if \(!fdstat\.isRegular\(mode\)\) return error\.NotRegular;\n|\n|"

mutate "file tools: a write to a FIFO or directory is refused" "$OPS" \
  "s|\} else if \(errnoIs\(\.NXIO\) or errnoIs\(\.ISDIR\)\) \{|} else if (false) {|"

mutate "file tools: edit_file renames the temp file over the original" "$OPS" \
  "s|        if \(c\.rename\(tmp, real_z\) != 0\) return error\.AccessDenied;\n||"

mutate "file tools: edit_file keeps the original's mode" "$OPS" \
  "s|            if \(c\.fchmod\(fd, \@intCast\(mode\)\) != 0\) break :blk error\.AccessDenied;\n|            _ = mode;\n|"

mutate "file tools: a failed edit removes its temp file" "$OPS" \
  "s|_ = c\.unlink\(tmp\);|_ = &tmp;|"

mutate "file tools: the mission read default fits the trim budget" "$OPS" \
  "s|pub const read_default_limit: usize = 300;|pub const read_default_limit: usize = 2000;|"

mutate "file tools: the mission file tools stay out of zygos::tools::" "$PC" \
  "s|\.function_id = \x22zygos::files::read_file\x22|.function_id = \x22zygos::tools::read_file\x22|"

mutate "file tools: mission write_file stays out of zygos::tools::" "$PC" \
  "s|\.function_id = \x22zygos::files::write_file\x22|.function_id = \x22zygos::tools::write_file\x22|"

mutate "file tools: a numbered elision marker names a limit that fits" "src/worker/trim/text.zig" \
  "s|\.limit = \@min\(last - first \+ 1, \@max\(1, limits\.max_lines / 2\)\)|.limit = last - first + 1|"

mutate "file tools: edit_file refuses a result over the read cap" "$OPS" \
  "s|    if \(new_len > read_cap\) return error\.TooLarge;\n||"

mutate "file tools: a numbered read says where the next window starts" "$OPS" \
  "s|    if \(last < total\) \{|    if (false) {|"

mutate "file tools: a numbered read refuses a binary or non-UTF-8 file" "$OPS" \
  "s|    if \(!isText\(content\)\) return error\.NotText;\n||"

mutate "file tools: a long line is cut on a codepoint boundary" "$OPS" \
  "s|    while \(end > 0 and \(s\[end\] & 0xc0\) == 0x80\) end -= 1;|    while (false and end > 0 and (s[end] \& 0xc0) == 0x80) end -= 1;|"

mutate "file tools: the bench read_file keeps its raw reply" "$TL" \
  "s|registerFunction\(\x22zygos::tools::read_file\x22, self, &readHandler\)|registerFunction(\x22zygos::tools::read_file\x22, self, &readNumberedHandler)|"

mutate "file tools: edit_file is registered on the bus" "$TL" \
  "s|        try self\.worker\.registerFunction\(ops\.edit_function, self, &editHandler\);\n||"

mutate "file tools: the mission write_file is the contained one" "$TL" \
  "s|registerFunction\(ops\.write_contained_function, self, &writeContainedHandler\)|registerFunction(ops.write_contained_function, self, &writeHandler)|"

mutate "file tools: a mission is offered edit_file" "$ST" \
  "s|\{\{\x22name\x22:\x22edit_file\x22,|{{\x22name\x22:\x22edit_fil\x22,|"

mutate "file tools: a mission is offered read_file (numbered)" "$ST" \
  "s|\x22function_id\x22:\x22zygos::files::read_file\x22|\x22function_id\x22:\x22zygos::tools::read_file\x22|"

mutate "file tools: the seed and the offered list name edit_file" "$PC" \
  "s|    \.\{ \.name = \x22edit_file\x22, \.function_id = \x22zygos::files::edit_file\x22 \},\n||"

mutate "file tools: a numbered read is never collapsed as a lockfile" "$T" \
  "s| and !numbered_read\) dispatch\.selectRead| ) dispatch.selectRead|"

mutate "file tools: the numbered read function id is a harness read" "$T" \
  "s|const harness_read = numbered_read or |const harness_read = |"

mutate "file tools: the trim seam knows a numbered read" "$T" \
  "s|\n                \.numbered_read = numbered_read,||"

mutate "file tools: edit_file invalidates the dedup cache" "$D" \
  "s| or std\.mem\.eql\(u8, tool, \x22edit_file\x22\)||"

mutate "executor prompt: names every built-in tool (output_recall dropped)" "src/worker/mission/agents/executor.md" \
  "s#\x60output_recall\x60#output_recall#"

P=src/worker/turn/pace.zig

mutate "pace: the steps-left note is said once per turn" "$P" \
  "s#if \\(self\\.warned or max_steps <= warn_at#if (max_steps <= warn_at#"

mutate "pace: a cap of five or less gets no steps-left note" "$P" \
  "s#self\\.warned or max_steps <= warn_at or steps#self.warned or steps#"

mutate "pace: the steps-left note comes only within five of the end" "$P" \
  "s#if \\(left > warn_at\\) return null;\\n##"

mutate "pace: a step equal to the last extends the run" "$P" \
  "s#self\\.run > 0 and now == self\\.last#self.run > 0#"

mutate "pace: a result is part of a step's identity" "$P" \
  "s#self\\.field\\('r', raw\\);#_ = raw;#"

mutate "pace: a step's input is part of its identity" "$P" \
  "s#self\\.field\\('i', input_json\\);#_ = input_json;#"

mutate "pace: the nudge starts at the third run" "$P" \
  "s#run < nudge_at or#run < 2 or#"

mutate "pace: the sixth run is stopped, not nudged" "$P" \
  "s#run < nudge_at or run >= stop_at#run < nudge_at#"

mutate "pace: the sixth run stops the turn" "$P" \
  "s#return run >= stop_at;#return run > stop_at;#"

mutate "pace: a reply without calls ends a run" "$P" \
  "s#if \\(sig\\.calls == 0 or sig\\.broken\\) \\{#if (sig.broken) {#"

mutate "turn: each call joins the step's identity" "$U" \
  "s#results\\.sig\\.call\\(tool_name, input_json\\);##"

mutate "turn: six equal steps end the turn" "$U" \
  "s#if \\(pace_mod\\.Pace\\.shouldStop\\(run\\)\\) repeat_stop = true;#if (pace_mod.Pace.shouldStop(run)) repeat_stop = false;#"

mutate "turn: the repeat stop is checked at the top of the loop" "$U" \
  "s#if \\(steps == max_steps or repeat_stop\\)#if (steps == max_steps)#"

mutate "turn: the steps-left note reaches the model" "$U" \
  "s#if \\(try pace\\.stepsLeft\\(arena, steps, max_steps\\)\\) \\|note\\|#if (\@as(?[]const u8, null)) |note|#"

mutate "turn: the repeat nudge reaches the model" "$U" \
  "s#if \\(try pace_mod\\.Pace\\.nudge\\(arena, run\\)\\) \\|note\\|#if (\@as(?[]const u8, null)) |note|#"

mutate "turn: every step is observed for repeats" "$U" \
  "s#const run = pace\\.observe\\(&results\\.sig\\);#const run: usize = 0;#"

mutate "mission boot: a role turn gets 60 steps by default" "src/worker/mission_boot.zig" \
  "s#role_max_steps: i64 = 60,#role_max_steps: i64 = 24,#"

mutate "pace: a broken step (malformed call, steering) is never a repeat" "$P" \
  "s#if \\(sig\\.calls == 0 or sig\\.broken\\)#if (sig.calls == 0)#"

mutate "turn: a malformed call makes its step incomparable" "$U" \
  "s#if \\(invalidWhy\\(invalid_calls, tool_id\\) != null\\) results\\.sig\\.broken = true;##"

mutate "turn: the repeat signature hashes the raw tool output" "$U" \
  "s#self\\.sig\\.result\\(raw\\);#_ = raw;\\n        self.sig.result(content);#"

mutate "turn: operator steering makes its step incomparable" "$U" \
  "s#results\\.sig\\.broken = true; // the operator[^\\n]*\\n##"

mutate "turn: a repeat stop is marked with its cause" "$U" \
  "s#if \\(repeat_stop\\) cause = \x22repeat\x22;#if (repeat_stop) cause = null;#"

mutate "turn: the reply carries the cause" "$U" \
  "s#if \\(cause != null\\) \x22,\\\\\x22cause\\\\\x22:\\\\\x22repeat\\\\\x22\x22 else \x22\x22#\x22\x22#"

mutate "trace: turn_end writes the cause" "src/worker/trace_event.zig" \
  "s#if \\(te\\.cause != null\\) \x22,\\\\\x22cause\\\\\x22:\x22 else \x22\x22#\x22\x22#"

mutate "role turn: a repeat cause is read from the reply" "src/worker/mission/role_turn.zig" \
  "s#\\.repeat else \\.steps#.steps else .steps#"

mutate "mission: a repeat stop gets its own feedback" "src/worker/mission.zig" \
  "s#the previous attempt repeated the same tool call 6 times#the previous attempt ran out of steps#"

# --- command steps (docs/specs/mission.md "Command steps") ---
PL=src/worker/mission/pipeline.zig
MS=src/worker/mission_store.zig
M=src/worker/mission.zig

mutate "check: only exit 0 passes" "$PL" \
  "s#if \\(code\\.integer == 0\\) return#if (code.integer >= 0) return#"

mutate "check: a timed-out or unstartable command fails" "$PL" \
  "s#(parsed\\.object\\.get\\(\x22error\x22\\)\\) \\|e\\| \\{\n        const what = if \\(e == \\.string\\) e\\.string else \x22unknown\x22;\n        return \\.\\{\n            \\.passed = )false#\$1true#"

mutate "check: a failed check does not advance the cursor" "$M" \
  "s#    if \\(run\\.passed\\) return advanceCursor\\(m\\);#    if (true) return advanceCursor(m);#"

mutate "check: an unreachable shell fails the check" "$M" \
  "s#(\\.err => \\|code\\| \\{\n                defer self\\.gpa\\.free\\(code\\);\n                break :blk \\.\\{\n                    \\.passed = )false#\$1true#"

mutate "check: a failure counts toward the failure threshold" "$M" \
  "s#(\x22check\x22, try std\\.fmt\\.allocPrint\\(arena, \x22\\{s\\} \\{s\\}\x22, \\.\\{ step\\.id, run\\.verdict \\}\\)\\);\n)    m\\.fail_count \\+= 1;\n#\$1#"

mutate "check: the failure threshold escalates a check" "$M" \
  "s#(    m\\.fail_count \\+= 1;\n    if \\()m\\.fail_count >= cfg\\.fail_threshold(\\) \\{\n        m\\.stop = \\.escalated;\n        m\\.detail = try std\\.fmt\\.allocPrint\\(\n            arena,\n            \x22check )#\$1false\$2#"

mutate "check: the fix task carries the check output" "$M" \
  "s#try pipeline\\.checkFeedback\\(arena, step\\.id, safe_command, run, artifact\\)#\x22the check failed\x22#"

mutate "check: the fix task carries only the last 200 lines" "$PL" \
  "s#fixTail\\(run\\.output\\)#run.output#"

mutate "check: the output is redacted before it is kept" "$M" \
  "s#\\.output = try agui\\.redact\\(arena, raw\\.output\\),#.output = raw.output,#"

mutate "check: the command is redacted before it is kept" "$M" \
  "s#const safe_command = try agui\\.redact\\(arena, command\\);#const safe_command = command;#"

mutate "check: the default time limit is ten minutes" "$PL" \
  "s#pub const default_check_timeout_ms: u32 = 600_000;#pub const default_check_timeout_ms: u32 = 1;#"

mutate "check: the shell honours the caller's limit" "$TL" \
  "s#ws\\.shell_timeout_ms = \\@intCast\\(limit\\);#ws.shell_timeout_ms = 120_000;#"

mutate "check: the shell refuses a request with no limit" "$TL" \
  "s#jsonx\\.uintField\\(obj, \x22timeout_ms\x22\\) orelse return error\\.Failed;\n        if \\(limit == 0#jsonx.uintField(obj, \x22timeout_ms\x22) orelse 5000;\n        if (limit == 0#"

mutate "check: later steps read a check's output" "$PL" \
  "s# and s\\.kind != \\.check\\) or idSeenBefore#) or idSeenBefore#"

mutate "check: resume compares the command pin" "$PL" \
  "s#        // A command step pins its command the way a definition is pinned\\.\n.*?return false;\n    \\}\n    return true;#    }\n    return true;#s"

mutate "check: the command pin is persisted" "$MS" \
  "s#        if \\(step\\.command_sha256\\) \\|sha\\| \\{\n            pins\\.writer\\.print\\([^\n]*\n        \\}\n##"

mutate "check: a stored command pin reloads as a check step" "$MS" \
  "s#\\.kind = if \\(command_sha == \\.string\\) \\.check else pipeline_mod\\.kindOf\\(id\\),#.kind = pipeline_mod.kindOf(id),#"

mutate "check: the command rides the start request" "$ST" \
  "s#        if \\(step\\.command\\) \\|command\\| \\{\n            w\\.print.*?            continue;\n        \\}\n##s"

mutate "check: a command step refuses a role id" "$PL" \
  "s#if \\(kindOf\\(id\\) != \\.custom\\) return \\.\\{ \\.refused#if (false) return .{ .refused#"

mutate "check: a command step refuses a definition" "$PL" \
  "s#if \\(e\\.definition_path != null or e\\.system != null or e\\.definition_sha256 != null\\) \\{#if (false) {#"

mutate "check: a command step refuses tools" "$PL" \
  "s#if \\(e\\.tools != null\\) return \\.\\{ \\.refused#if (false) return .{ .refused#"

mutate "check: a command step refuses a blank command" "$PL" \
  "s#if \\(std\\.mem\\.trim\\(u8, command, &std\\.ascii\\.whitespace\\)\\.len == 0\\) \\{#if (false) {#"

mutate "check: a zero or oversized limit is refused" "$PL" \
  "s#if \\(t == 0 or t > max_check_timeout_ms\\)#if (false)#"

mutate "check: a limit without a command is refused" "$PL" \
  "s#if \\(e\\.bad_timeout or e\\.timeout_ms != null\\) return refuse#if (false) return refuse#"
mutate "check: a command step needs an executor before it" "$PL" \
  "s#\\.ok => \\|step\\| if \\(has_executor\\) \\{#.ok => |step| if (true) {#"

mutate "check: a command step after a verifier is refused" "$PL" \
  "s#if \\(verifier_since_executor\\) return refuse\\(#if (false) return refuse(#"

mutate "check: a check is exempt from the role-turn budget" "$M" \
  "s#m\\.state != \\.gating and !at_check and m\\.role_turns_used >= cfg\\.max_role_turns#m.state != .gating and m.role_turns_used >= cfg.max_role_turns#"

mutate "check: fixTail keeps a line the cut lands just before" "$PL" \
  "s#if \\(lines\\[start - 1\\] == .\\\\n.\\) return lines\\[start\\.\\.\\];#if (false) return lines[start..];#"

mutate "check: a failed check never reworks forward to a later executor" "$PL" \
  "s#return lastExecutorBefore\\(steps, check_index\\);#return verifyReworkTarget(steps, check_index);#"

mutate "check: the fix task output is capped in bytes" "$PL" \
  "s#if \\(lines\\.len <= check_fix_max_bytes\\) return lines;#return lines;#"
mutate "check: a trailing comment cannot swallow the wrapper's closing paren" "$OPS" \
  "s#\\( \{s\}\\\\n\\) 2>&1#( {s} ) 2>&1#"

mutate "check: the shell reply is lossy UTF-8" "$TL" \
  "s#const text = try lossyUtf8\\(arena, result\\.output\\);#const text = result.output;#"

mutate "check: the exit code is read without the output" "$PL" \
  "s#\\(if \\(o == \\.string\\) (try arena\\.dupe\\(u8, o\\.string\\)) else \x22\x22\\)#\$1#"

mutate "check: a steer survives a check step" "$M" \
  "s#if \\(!keep_steer\\) m\\.steer = \x22\x22;#m.steer = \x22\x22;#"

mutate "check: the check bus timeout outlasts the longest limit" "src/worker/mission_boot.zig" \
  "s#max_check_timeout_ms\\) \\+ 60_000#max_check_timeout_ms) - 60_000#"
# --- end command steps ---
# Step 10a: command risk (docs/specs/command-risk.md) and the `.policy` risk rule.
CR=src/worker/command_risk.zig
POL=src/worker/policy.zig
ST=src/worker/mission/start.zig

mutate "command_risk: a substitution inside double quotes is unreadable" "$CR" \
  "s#q == \x27\x24\x27 and#false and#"

mutate "command_risk: a backtick is unreadable" "$CR" \
  "s#\x27\x60\x27, \x27\\(\x27, \x27\\)\x27 =>#\x27\\(\x27, \x27\\)\x27 =>#"

mutate "command_risk: a subshell parenthesis is unreadable" "$CR" \
  "s#\x27\x60\x27, \x27\\(\x27, \x27\\)\x27 =>#\x27\x60\x27 =>#"

mutate "command_risk: a line the parser fails on is destructive" "$CR" \
  "s#split\\(arena, command\\) catch return \\.destructive#split(arena, command) catch return .safe#"

mutate "command_risk: a semicolon ends a piece" "$CR" \
  "s#\x27\\\\n\x27, \x27;\x27 =>#\x27\\\\n\x27 =>#"

mutate "command_risk: a pipe ends a piece" "$CR" \
  "s#(\x27\\|\x27 => \\{\n\\s+if \\(spliceBefore[^\n]*\n\\s+try endWord\\([^\n]*\n)\\s+try endPiece\\([^\n]*\n#\$1#"

mutate "command_risk: double quotes hide a semicolon" "$CR" \
  "s#\x27\x22\x27 => \\{#\x27\\\\x01\x27 => {#"

mutate "command_risk: an absolute path is outside" "$CR" \
  "s#if \\(path\\[0\\] == \x27/\x27 or path\\[0\\] == \x27~\x27 or#if (path[0] == \x27~\x27 or#"

mutate "command_risk: a path with a variable is outside" "$CR" \
  "s# or std\\.mem\\.indexOfScalar\\(u8, path, \x27\x24\x27\\) != null##"

mutate "command_risk: a path that climbs out is outside" "$CR" \
  "s#if \\(w\\.depth < 0 or st\\.uncertain\\)#if (st.uncertain)#"

mutate "command_risk: a .git component is flagged" "$CR" \
  "s#        if \\(couldBeGit\\(comp\\)\\) w\\.git = true;\n##"

mutate "command_risk: rm of the workspace root is destructive" "$CR" \
  "s#    if \\(w\\.depth == 0\\) return true;\n##"

mutate "command_risk: rm of a bare glob in the root is destructive" "$CR" \
  "s#return w\\.glob_run > 0 and w\\.depth == w\\.glob_run;#return false;#"

mutate "command_risk: /dev/null is a fine redirect target" "$CR" \
  "s#    if \\(isStdDevice\\(path\\)\\) return false;\n##"

mutate "command_risk: mv is a writer" "$CR" \
  "s#\\{ \x22mv\x22, #{ #"

mutate "command_risk: chmod is a writer" "$CR" \
  "s#\x22chmod\x22, ##"

mutate "command_risk: tee is a writer" "$CR" \
  "s#\x22tee\x22, ##"

mutate "command_risk: cp judges its destination" "$CR" \
  "s#if \\(!every\\) return destBad\\(st, is_rsync, ops\\.items\\[ops\\.items\\.len - 1\\]\\);#if (!every) return false;#"

mutate "command_risk: cp -t names the destination" "$CR" \
  "s#        if \\(targetDir\\(args\\)\\) \\|dir\\| return writeBad\\(st, dir\\) or cpGitSource\\(st, cmd, args\\);\n##"

mutate "command_risk: dd is irreversible" "$CR" \
  "s#always_destructive = \\[_\\]\\[\\]const u8\\{ \x22dd\x22, #always_destructive = [_][]const u8{ #"

mutate "command_risk: shred is irreversible" "$CR" \
  "s#\x22shred\x22, ##"

mutate "command_risk: sudo is irreversible" "$CR" \
  "s#\x22sudo\x22, ##"

mutate "command_risk: doas is irreversible" "$CR" \
  "s#\x22doas\x22, ##"

mutate "command_risk: eval is unreadable" "$CR" \
  "s#\x22eval\x22, ##"

mutate "command_risk: source is unreadable" "$CR" \
  "s#\x22source\x22, ##"

mutate "command_risk: mkfs is irreversible" "$CR" \
  "s# or std\\.mem\\.startsWith\\(u8, cmd, \x22mkfs\x22\\)##"

mutate "command_risk: env is a wrapper" "$CR" \
  "s#\\{ \x22env\x22, #{ #"

mutate "command_risk: nohup is a wrapper" "$CR" \
  "s#\x22nohup\x22, ##"

mutate "command_risk: timeout is a wrapper" "$CR" \
  "s#\x22timeout\x22, ##"

mutate "command_risk: a leading assignment is skipped" "$CR" \
  "s#if \\(isAssignment\\(w\\) or in\\(&prefix_words, w\\)\\)#if (in(\&prefix_words, w))#"

mutate "command_risk: do is skipped to find the command" "$CR" \
  "s#\x22do\x22, ##"

mutate "command_risk: then is skipped to find the command" "$CR" \
  "s#\x22then\x22, ##"

mutate "command_risk: a command word with a variable is unreadable" "$CR" \
  "s#    if \\(std\\.mem\\.indexOfScalar\\(u8, word, \x27\x24\x27\\) != null\\) return true;\n##"

mutate "command_risk: a shell is judged" "$CR" \
  "s#return shellDestructive\\(cmd, args\\);#return false;#"

mutate "command_risk: sh -c is unreadable" "$CR" \
  "s#if \\(b == \x27c\x27 or b == \x27s\x27\\) return true;##; s#= \x22abefhiklm#= \x22cabefhiklm#"

mutate "command_risk: a shell that reads stdin is unreadable" "$CR" \
  "s#\\}\n    return true;\n\\}\n\n/// The \x60-t DIR\x60 operand#}\n    return false;\n}\n\n/// The \x60-t DIR\x60 operand#"

mutate "command_risk: cd moves the tracked directory" "$CR" \
  "s#    st\\.depth = w\\.depth;\n##"

mutate "command_risk: cd out of the workspace is tracked" "$CR" \
  "s#        cd\\(st, ops\\);#        {}#"

mutate "command_risk: a bare cd leaves the workspace" "$CR" \
  "s#st\\.cwd_out = true; // home#// home#"

mutate "command_risk: git push --force is destructive" "$CR" \
  "s#\x22--force\x22, \x22--force-with-lease\x22, \x22--force-if-includes\x22, ##"

mutate "command_risk: git push -f is destructive" "$CR" \
  "s#            if \\(opts and isFlag\\(a\\) and a\\[1\\] != \x27-\x27 and std\\.mem\\.indexOfAny\\(u8, a, \x22fd\x22\\) != null\\) return true;\n##"

mutate "command_risk: a +ref push is a force" "$CR" \
  "s#            if \\(a\\.len > 1 and \\(a\\[0\\] == \x27\\+\x27 or a\\[0\\] == \x27:\x27\\)\\) return true;\n##"

mutate "command_risk: git reset --hard is destructive" "$CR" \
  "s#\x22--hard\x22#\x22--hrad\x22#"

mutate "command_risk: git clean is destructive unless a dry run" "$CR" \
  "s#return !cleanIsDryRun\\(rest\\);#return false;#"

mutate "command_risk: git checkout -f is destructive" "$CR" \
  "s#        if \\(hasFlag\\(rest, \x22--force\x22, \x27f\x27\\)\\) return true;\n##"

mutate "command_risk: git checkout . is destructive" "$CR" \
  "s#(hasFlag\\(rest, \x22--force\x22, \x27f\x27\\)\\) return true;\n        )return dotPathspec\\(rest\\);#\$1return false;#"

mutate "command_risk: git restore . is destructive" "$CR" \
  "s#return !staged_only and dotPathspec\\(rest\\);#return false;#"

mutate "command_risk: git restore --staged is only the index" "$CR" \
  "s#\\) staged_only = true;#) staged_only = false;#"

mutate "command_risk: git -C outside is destructive" "$CR" \
  "s#if \\(k >= args\\.len or walk\\(st, args\\[k\\]\\)\\.outside\\) return true;#if (k >= args.len) return true;#"

mutate "command_risk: xargs runs an unknown command" "$CR" \
  "s#return !isReader\\(a\\);#return false;#"

mutate "command_risk: xargs of a reader is left alone" "$CR" \
  "s#return !isReader\\(a\\);#return true;#"

mutate "command_risk: find -delete is destructive" "$CR" \
  "s#        if \\(std\\.mem\\.eql\\(u8, a, \x22-delete\x22\\)\\) return true;\n##"

mutate "command_risk: find -exec of a writer is destructive" "$CR" \
  "s#            if \\(!isReader\\(args\\[k \\+ 1\\]\\)\\) return true;\n##"

mutate "command_risk: ANSI-C quoting is unreadable" "$CR" \
  "s#nextIs\\(cmd, i \\+ 1, \x27\\\\\x27\x27\\)\\) return error\\.Unreadable;#nextIs(cmd, i + 1, \x27\\\\\x27\x27)) {}#"

mutate "command_risk: a NUL byte is destructive" "$CR" \
  "s#indexOfScalar\\(u8, command, 0\\) != null\\) return \\.destructive;#indexOfScalar(u8, command, 0) != null) return .safe;#"

mutate "command_risk: a function definition is unreadable" "$CR" \
  "s#    if \\(std\\.mem\\.eql\\(u8, ws\\[0\\], \x22function\x22\\)\\) return true;\n##"

mutate "command_risk: a shell reading a script from stdin via - is unreadable" "$CR" \
  "s#        if \\(std\\.mem\\.eql\\(u8, a, \x22-\x22\\)\\) return true;[^\n]*\n##"

mutate "command_risk: env -S and -C hide the command" "$CR" \
  "s#                if \\(is_env and \\(w\\[idx\\] == \x27S\x27 or w\\[idx\\] == \x27C\x27\\)\\) return null;\n##"

mutate "command_risk: env --split-string and --chdir hide the command" "$CR" \
  "s#            if \\(is_env and \\(lp\\(w, \x22--split-string\x22\\) or lp\\(w, \x22--chdir\x22\\)\\)\\) return null;\n##"

mutate "command_risk: env - is skipped" "$CR" \
  "s#if \\(is_env and std\\.mem\\.eql\\(u8, w, \x22-\x22\\)\\) \\{#if (false and is_env and std.mem.eql(u8, w, \x22-\x22)) {#"

mutate "command_risk: timeout's duration is skipped" "$CR" \
  "s#if \\(is_timeout and !duration_seen#if (!is_timeout and !duration_seen#"

mutate "command_risk: timeout -s takes an argument" "$CR" \
  "s#return c == \x27s\x27 or c == \x27k\x27;#return c == \x27k\x27;#"

mutate "command_risk: timeout -k takes an argument" "$CR" \
  "s#return c == \x27s\x27 or c == \x27k\x27;#return c == \x27s\x27;#"

mutate "command_risk: env -u takes an argument" "$CR" \
  "s#return c == \x27u\x27 or c == \x27P\x27 or c == \x27a\x27;#return c == \x27P\x27 or c == \x27a\x27;#"

mutate "command_risk: nice -n takes an argument" "$CR" \
  "s#return c == \x27n\x27;#return false;#"

mutate "command_risk: time -f takes an argument" "$CR" \
  "s#return c == \x27f\x27 or c == \x27o\x27;#return c == \x27o\x27;#"

mutate "command_risk: time -o takes an argument" "$CR" \
  "s#return c == \x27f\x27 or c == \x27o\x27;#return c == \x27f\x27;#"

mutate "command_risk: stdbuf -o takes an argument" "$CR" \
  "s#return c == \x27i\x27 or c == \x27o\x27 or c == \x27e\x27;#return c == \x27i\x27 or c == \x27e\x27;#"

mutate "command_risk: ionice -c takes an argument" "$CR" \
  "s#return c == \x27c\x27 or c == \x27n\x27 or c == \x27p\x27;#return c == \x27n\x27 or c == \x27p\x27;#"

mutate "command_risk: exec -a takes an argument" "$CR" \
  "s#return c == \x27a\x27;#return false;#"

mutate "command_risk: timeout --signal takes an argument" "$CR" \
  "s#lp\\(flag, \x22--signal\x22\\) or ##"

mutate "command_risk: env --unset takes an argument" "$CR" \
  "s#return lp\\(flag, \x22--unset\x22\\) or lp\\(flag, \x22--argv0\x22\\);#return lp(flag, \x22--argv0\x22);#"

mutate "command_risk: nice --adjustment takes an argument" "$CR" \
  "s#return lp\\(flag, \x22--adjustment\x22\\);#return false;#"

mutate "command_risk: time --format takes an argument" "$CR" \
  "s#return lp\\(flag, \x22--format\x22\\) or lp\\(flag, \x22--output\x22\\);#return lp(flag, \x22--output\x22);#"

mutate "command_risk: time is a wrapper" "$CR" \
  "s#\x22stdbuf\x22, \x22time\x22, #\x22stdbuf\x22, #"

mutate "command_risk: ionice is a wrapper" "$CR" \
  "s#, \x22ionice\x22 \\};#};#"

mutate "command_risk: git -c alias is a shell command" "$CR" \
  "s#            if \\(k < args\\.len and gitConfigRuns\\(args\\[k\\], false\\)\\) return true;\n##"

mutate "command_risk: git -calias attached is a shell command" "$CR" \
  "s#\\} else if \\(std\\.mem\\.startsWith\\(u8, a, \x22-c\x22\\) and#} else if (false and std.mem.startsWith(u8, a, \x22-c\x22) and#"

mutate "command_risk: git --namespace takes an argument" "$CR" \
  "s#std\\.mem\\.eql\\(u8, a, \x22--namespace\x22\\) or ##"

mutate "command_risk: git --super-prefix takes an argument" "$CR" \
  "s#std\\.mem\\.eql\\(u8, a, \x22--super-prefix\x22\\) or\n\\s+##"

mutate "command_risk: git push -d is destructive" "$CR" \
  "s#indexOfAny\\(u8, a, \x22fd\x22\\)#indexOfAny(u8, a, \x22f\x22)#"

mutate "command_risk: git switch -f is destructive" "$CR" \
  "s#return hasFlag\\(rest, \x22--force\x22, \x27f\x27\\) or hasFlag\\(rest, \x22--discard-changes\x22, \x27f\x27\\);#return false;#"

mutate "command_risk: git switch --discard-changes is destructive" "$CR" \
  "s# or hasFlag\\(rest, \x22--discard-changes\x22, \x27f\x27\\);#;#"

mutate "command_risk: git checkout -- * is destructive" "$CR" \
  "s#\x22\\./\x22, \x22\\*\x22, #\x22./\x22, #"

mutate "command_risk: pkexec is irreversible" "$CR" \
  "s#\x22pkexec\x22, ##"

mutate "command_risk: sudoedit is irreversible" "$CR" \
  "s#\x22sudoedit\x22, ##"

mutate "command_risk: diskutil is irreversible" "$CR" \
  "s#\x22diskutil\x22, ##"

mutate "command_risk: mke2fs is irreversible" "$CR" \
  "s#\x22mke2fs\x22, ##"

mutate "command_risk: mkswap is irreversible" "$CR" \
  "s#, \x22mkswap\x22 \\};#};#"

mutate "command_risk: newfs is irreversible" "$CR" \
  "s# or std\\.mem\\.startsWith\\(u8, cmd, \x22newfs\x22\\)##"

mutate "command_risk: .git is matched in any case" "$CR" \
  "s#std\\.ascii\\.eqlIgnoreCase\\(comp, \x22\\.git\x22\\)#std.mem.eql(u8, comp, \x22.git\x22)#"

mutate "command_risk: a dot-led glob could be .git" "$CR" \
  "s#return comp\\[0\\] == \x27\\.\x27 and globMatchesGit\\(comp, \x22\\.git\x22\\);#return false;#"

mutate "command_risk: a brace set could be .git" "$CR" \
  "s#\\) return comp\\[0\\] == \x27\\.\x27 or comp\\[0\\] == \x27\\{\x27;#) return comp[0] == \x27.\x27;#"

mutate "command_risk: a plain name is not .git" "$CR" \
  "s#    if \\(std\\.mem\\.indexOfAny\\(u8, comp, \x22\\*\\?\\[\\{\x22\\) == null\\) return false;\n##"

mutate "command_risk: a cd before || leaves the depth unknown" "$CR" \
  "s#if \\(next_or or piece\\.after_or or #if (false and next_or or piece.after_or or #"

mutate "command_risk: a cd after || leaves the depth unknown" "$CR" \
  "s#if \\(next_or or piece\\.after_or or #if (next_or or false and piece.after_or or #"

mutate "command_risk: an unknown depth makes .. outside" "$CR" \
  "s# or st\\.uncertain\\) w\\.outside#) w.outside#"

mutate "command_risk: || marks the next piece" "$CR" \
  "s#                    if \\(cmd\\[i\\] == \x27\\|\x27\\) pending_or = true;\n##"

mutate "command_risk: a piece records that it follows ||" "$CR" \
  "s#\n        \\.after_or = pending_or\\.\\*,##"

mutate "command_risk: || applies to one piece only" "$CR" \
  "s#    pending_or\\.\\* = false;\n##"

mutate "policy: a risk rule needs a classified call" "$POL" \
  "s#risk == null or risk\\.\\? != want#risk == null or want == .safe#"

mutate "policy: only a bash call is classified" "$POL" \
  "s#(bash_function_id\\)\\)) return null;#\$1 return .destructive;#"

mutate "policy: a bash call without input is destructive" "$POL" \
  "s#get\\(\x22input\x22\\) orelse return \\.destructive;#get(\x22input\x22) orelse return .safe;#"

mutate "policy: a bash call with a non-object input is destructive" "$POL" \
  "s#if \\(input != \\.object\\) return \\.destructive;#if (input != .object) return .safe;#"

mutate "policy: a bash call without a string command is destructive" "$POL" \
  "s#\x22command\x22\\) orelse return \\.destructive;#\x22command\x22) orelse return .safe;#"

mutate "policy: the worker keeps a rule's risk" "$POL" \
  "s#, \\.risk = r\\.risk \\};#};#"

mutate "policy_config: a risk other than destructive refuses" "$PC" \
  "s#if \\(!std\\.mem\\.eql\\(u8, lit\\.get\\(zoir\\), \x22destructive\x22\\)\\) return#if (lit.get(zoir).len == 0) return#"

mutate "policy_config: a risk rule that cannot match bash refuses" "$PC" \
  "s#if \\(!policy\\.matches\\(tool, bash\\.name\\) and !policy\\.matches\\(tool, bash\\.function_id\\)\\)#if (false and !policy.matches(tool, bash.name) and !policy.matches(tool, bash.function_id))#"

mutate "policy_config: a parsed rule keeps its risk" "$PC" \
  "s#\\.step = step, \\.risk = risk \\} \\};#.step = step } };#"

mutate "start: the policy record carries a rule's risk" "$ST" \
  "s#pub const policy_risk_key = \x22risk\x22;#pub const policy_risk_key = \x22rsk\x22;#"

mutate "start: a policy record with another risk refuses" "$ST" \
  "s#std\\.mem\\.eql\\(u8, t, \\@tagName\\(policy_mod\\.Risk\\.destructive\\)\\)#true#"

mutate "trace: the policy event writes a rule's risk" "src/worker/trace_event.zig" \
  "s#,\\\\\x22risk\\\\\x22:\\{f\\}#,\\\\\x22rsk\\\\\x22:{f}#"

mutate "trace: the policy event reads a rule's risk" "src/worker/trace_event.zig" \
  "s#\\.risk = str\\(item\\.object, \x22risk\x22\\),#.risk = null,#"

mutate "trace: the text render marks a rule's risk" "src/worker/trace.zig" \
  "s#\x22\\?\\{s\\}\x22, \\.\\{try safe\\(arena, risk\\)#\x22{s}\x22, .{try safe(arena, risk)#"

mutate "agui: the policy projection carries a rule's risk" "src/worker/agui.zig" \
  "s#if \\(r\\.risk\\) \\|risk\\| try rules\\.print\\(a, \x22,\\\\\x22risk\\\\\x22:\\{f\\}\x22#if (r.risk) |risk| try rules.print(a, \x22,\\\\\x22rsk\\\\\x22:{f}\x22#"

# Step 10b: the built-in seed asks on a destructive bash command.
mutate "policy_config: the seed asks on destructive bash" "$PC" \
  "s#\\.verdict = \\.ask, \\.risk = \\.destructive \\};#.verdict = .allow, .risk = .destructive };#"

mutate "policy_config: the seed's ask is limited to destructive commands" "$PC" \
  "s#\\.verdict = \\.ask, \\.risk = \\.destructive \\};#.verdict = .ask };#"

# A broken reply event fails the call (docs/specs/sse.md, retry.md).
mutate "net anthropic: a broken reply event fails the call" "src/net/anthropic.zig" \
  "s#return error\\.BrokenEvent;#continue;#"

mutate "net openai: a broken reply chunk fails the call" "src/net/openai.zig" \
  "s#return error\\.BrokenEvent;#continue;#"

mutate "net anthropic: a broken event after output is StreamBroken" "src/net/anthropic.zig" \
  "s#if \\(progress\\.output\\) error\\.StreamBroken else error\\.BadStream#error.BadStream#"

mutate "net openai: a broken chunk after output is StreamBroken" "src/net/openai.zig" \
  "s#if \\(progress\\.output\\) error\\.StreamBroken else error\\.BadStream#error.BadStream#"

mutate "provider openai: a broken stream after output answers stream_broken" "src/net/provider_openai.zig" \
  "s#if \\(err == error\\.StreamBroken\\) return arena\\.dupe\\(u8, stream_broken\\.reply\\);#if (false) return arena.dupe(u8, stream_broken.reply);#"

mutate "provider anthropic: a broken stream after output answers stream_broken" "src/net/provider_anthropic.zig" \
  "s#if \\(err == error\\.StreamBroken\\) return arena\\.dupe\\(u8, stream_broken\\.reply\\);#if (false) return arena.dupe(u8, stream_broken.reply);#"

mutate "turn: a stream_broken reply fails the turn, no next rung" "$U" \
  "s#if \\(std\\.mem\\.eql\\(u8, stop_reason, stream_broken\\.stop_reason\\)\\) \\{#if (false) {#"

if [ "$fail" -ne 0 ]; then
  echo
  echo "MUTATION CHECK FAILED: at least one invariant is unpinned."
  exit 1
fi
echo
echo "MUTATION CHECK OK: every guard is pinned by a test that detects its removal."
