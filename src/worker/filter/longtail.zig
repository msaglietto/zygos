//! Long-tail filter table engine (S8.7, docs/specs/filter.md).
//!
//! Runs one entry of `longtail_table.zig` (generated from rtk's built-in TOML
//! filters) over a command's output. Ported from rtk
//! (https://github.com/rtk-ai/rtk, commit 1c6fe07c82acff1ef703fc9b750a91776583c5e3,
//! `src/core/toml_filter.rs` and `text/src/lib.rs`, Apache-2.0; see
//! THIRD_PARTY_NOTICES.md). Only the Apache-2.0 parts of rtk were consulted.
//!
//! Stage order is rtk's: strip_ansi, match_output short-circuit (with
//! `unless`), strip_lines_matching or keep_lines_matching, truncate_lines_at,
//! head/tail, max_lines, on_empty. `apply` is that pipeline and nothing else,
//! so the ported rtk test cases pin it exactly; `runEntry` is the seam-facing
//! wrapper that adds Zygos's guards.
//!
//! FAIL TOWARD LESS FILTERING. A regex that runs out of budget aborts the
//! whole entry (`error.BudgetExhausted` out of `apply`, null out of
//! `runEntry`): treating it as "no match" would drop a line under
//! keep_lines_matching or fire a short-circuit under `unless`.

const std = @import("std");
const table = @import("longtail_table.zig");
const regex = @import("regex.zig");
const guard = @import("guard.zig");
const dispatch = @import("dispatch.zig");

pub const Entry = table.Entry;
pub const ApplyError = error{ OutOfMemory, BudgetExhausted, InvalidPattern };

fn compile(arena: std.mem.Allocator, pattern: []const u8) ApplyError!regex.Regex {
    return regex.Regex.compile(arena, pattern) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidPattern => error.InvalidPattern,
    };
}

/// True when any of `res` matches `line`. Budget exhaustion propagates.
fn anyMatches(arena: std.mem.Allocator, res: []const regex.Regex, line: []const u8, budget: *regex.Budget) ApplyError!bool {
    for (res) |re| if (try re.isMatchIn(arena, line, budget)) return true;
    return false;
}

/// Total regex steps one `apply` may spend over all its lines and patterns.
fn applyBudget(text_len: usize) usize {
    return 1_000_000 + 64 * text_len;
}

/// A `match_output` short-circuit replaces the whole output with one line, so
/// it may fire only when little else would have been shown anyway: at most
/// this many non-blank lines survive the entry's own strip/keep stage. More
/// than that and the output holds content the matched line does not speak for
/// (a second package, a caveats block, a warning on stderr, which Zygos merges
/// into the output and rtk did not), so the entry filters line by line instead.
pub const short_circuit_max_lines = 4;

/// `brew-install` is tighter: a lone already-installed package leaves exactly
/// three lines (Warning, To reinstall, brew reinstall), so a fourth surviving
/// line is a second package's install (its cellar line). rtk's own rsync case
/// needs four, so the general cap stays at `short_circuit_max_lines`.
pub const brew_short_circuit_max_lines = 3;

fn shortCircuitMax(entry: *const Entry) usize {
    return if (std.mem.eql(u8, entry.name, "brew-install")) brew_short_circuit_max_lines else short_circuit_max_lines;
}

/// `brew-install` collapses only the lone "already installed and up-to-date"
/// case. An already-installed package that is unlinked or has an upgrade
/// waiting prints the same three lines, and the command to run is the
/// answer; those are not collapsed.
fn shortCircuitNeeds(entry: *const Entry) ?[]const u8 {
    return if (std.mem.eql(u8, entry.name, "brew-install")) "already installed and up-to-date" else null;
}

fn compileAll(arena: std.mem.Allocator, patterns: []const []const u8) ApplyError![]const regex.Regex {
    const out = try arena.alloc(regex.Regex, patterns.len);
    for (patterns, out) |p, *slot| slot.* = try compile(arena, p);
    return out;
}

/// rtk's pipeline over `text`. Returns the filtered text with no trailing
/// newline, exactly what rtk's `apply_filter` returns.
pub fn apply(arena: std.mem.Allocator, entry: *const Entry, text: []const u8) ApplyError![]const u8 {
    var budget: regex.Budget = .{ .limit = applyBudget(text.len) };
    return applyIn(arena, entry, text, &budget);
}

/// `apply` over a caller-owned regex budget, shared by every match it makes.
pub fn applyIn(arena: std.mem.Allocator, entry: *const Entry, text: []const u8, budget: *regex.Budget) ApplyError![]const u8 {
    var lines = try splitLines(arena, text);

    if (entry.strip_ansi) {
        for (lines.items) |*l| l.* = try stripAnsi(arena, l.*);
    }

    // rtk strips after the short-circuit; the stripped set is computed first
    // because the short-circuit rule needs to know what would survive.
    var shown = lines;
    if (entry.strip_lines_matching.len > 0) {
        const set = try compileAll(arena, entry.strip_lines_matching);
        var kept: std.ArrayList([]const u8) = .empty;
        for (lines.items) |l| if (!try anyMatches(arena, set, l, budget)) try kept.append(arena, l);
        shown = kept;
    } else if (entry.keep_lines_matching.len > 0) {
        const set = try compileAll(arena, entry.keep_lines_matching);
        var kept: std.ArrayList([]const u8) = .empty;
        for (lines.items) |l| if (try anyMatches(arena, set, l, budget)) try kept.append(arena, l);
        shown = kept;
    }

    if (entry.match_output.len > 0 and countNonBlank(shown.items) <= shortCircuitMax(entry)) {
        const blob = try std.mem.join(arena, "\n", lines.items);
        const surviving = try std.mem.join(arena, "\n", shown.items);
        const needed = if (shortCircuitNeeds(entry)) |n| std.mem.indexOf(u8, surviving, n) != null else true;
        for (entry.match_output) |rule| {
            if (!needed) break;
            const pat = try compile(arena, rule.pattern);
            if (!try pat.isMatchIn(arena, blob, budget)) continue;
            if (rule.unless) |u| {
                const unless_re = try compile(arena, u);
                if (try unless_re.isMatchIn(arena, blob, budget)) continue;
            }
            return rule.message;
        }
    }
    lines = shown;

    if (entry.truncate_lines_at) |max_chars| {
        for (lines.items) |*l| l.* = try truncateChars(arena, l.*, max_chars);
    }

    const total = lines.items.len;
    if (entry.head_lines != null and entry.tail_lines != null) {
        const head = entry.head_lines.?;
        const tail = entry.tail_lines.?;
        if (total > head + tail) {
            var r: std.ArrayList([]const u8) = .empty;
            try r.appendSlice(arena, lines.items[0..head]);
            try r.append(arena, try std.fmt.allocPrint(arena, "... ({d} lines omitted)", .{total - head - tail}));
            try r.appendSlice(arena, lines.items[total - tail ..]);
            lines = r;
        }
    } else if (entry.head_lines) |head| {
        if (total > head) {
            lines.shrinkRetainingCapacity(head);
            try lines.append(arena, try std.fmt.allocPrint(arena, "... ({d} lines omitted)", .{total - head}));
        }
    } else if (entry.tail_lines) |tail| {
        if (total > tail) {
            const omitted = total - tail;
            var r: std.ArrayList([]const u8) = .empty;
            try r.append(arena, try std.fmt.allocPrint(arena, "... ({d} lines omitted)", .{omitted}));
            try r.appendSlice(arena, lines.items[omitted..]);
            lines = r;
        }
    }

    if (entry.max_lines) |max| {
        if (lines.items.len > max) {
            const dropped = lines.items.len - max;
            lines.shrinkRetainingCapacity(max);
            try lines.append(arena, try std.fmt.allocPrint(arena, "... ({d} lines truncated)", .{dropped}));
        }
    }

    const result = try std.mem.join(arena, "\n", lines.items);
    if (std.mem.trim(u8, result, " \t\r\n\x0b\x0c").len == 0) {
        if (entry.on_empty) |msg| return msg;
    }
    return result;
}

fn countNonBlank(lines: []const []const u8) usize {
    var n: usize = 0;
    for (lines) |l| {
        if (std.mem.trim(u8, l, " \t\r\x0b\x0c").len != 0) n += 1;
    }
    return n;
}

/// True when the whole text is one JSON value, or every non-blank line is one
/// (`jq -c`). Such output is data: cutting it would hand the model invalid JSON.
pub fn parsesAsJson(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!bool {
    const t = std.mem.trim(u8, text, " \t\r\n");
    if (t.len == 0) return false;
    if (try std.json.validate(arena, t)) return true;
    var any = false;
    var it = std.mem.splitScalar(u8, t, '\n');
    while (it.next()) |l| {
        const lt = std.mem.trim(u8, l, " \t\r");
        if (lt.len == 0) continue;
        if (!try std.json.validate(arena, lt)) return false;
        any = true;
    }
    return any;
}

/// Rust's `str::lines`: split on `\n`, no final empty line, `\r` dropped.
fn splitLines(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!std.ArrayList([]const u8) {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| try out.append(arena, std.mem.trimEnd(u8, l, "\r"));
    if (out.items.len > 0 and out.items[out.items.len - 1].len == 0 and
        (text.len == 0 or text[text.len - 1] == '\n')) _ = out.pop();
    return out;
}

/// rtk's `strip_ansi`: removes `ESC [ [0-9;:]* [A-Za-z]` sequences.
fn stripAnsi(arena: std.mem.Allocator, line: []const u8) error{OutOfMemory}![]const u8 {
    if (std.mem.indexOfScalar(u8, line, 0x1b) == null) return line;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < line.len) {
        if (line[i] == 0x1b and i + 1 < line.len and line[i + 1] == '[') {
            var j = i + 2;
            while (j < line.len and (std.ascii.isDigit(line[j]) or line[j] == ';' or line[j] == ':')) j += 1;
            if (j < line.len and std.ascii.isAlphabetic(line[j])) {
                i = j + 1;
                continue;
            }
        }
        try out.append(arena, line[i]);
        i += 1;
    }
    return out.items;
}

/// rtk's `truncate`: counts codepoints; over the cap, keeps `max - 3` of them
/// and appends `...` (a cap under 3 is just `...`).
fn truncateChars(arena: std.mem.Allocator, line: []const u8, max_chars: usize) error{OutOfMemory}![]const u8 {
    var count: usize = 0;
    var cut: usize = 0; // byte offset after `max_chars - 3` codepoints
    var i: usize = 0;
    const keep = if (max_chars < 3) 0 else max_chars - 3;
    while (i < line.len) {
        if (count == keep) cut = i;
        const n = std.unicode.utf8ByteSequenceLength(line[i]) catch 1;
        i += @min(n, line.len - i);
        count += 1;
    }
    if (count <= max_chars) return line;
    if (keep == 0) return "...";
    return std.fmt.allocPrint(arena, "{s}...", .{line[0..cut]});
}

/// True when `command` (already wrapper-stripped, argv[0] reduced to its
/// basename) selects this entry. Any failure to decide, including an
/// exhausted budget, is "no": an unselected command is left unfiltered.
pub fn commandMatches(entry: *const Entry, command: []const u8) bool {
    var buf: [32 * 1024]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    const a = fba.allocator();
    const re = regex.Regex.compile(a, entry.match_command) catch return false;
    return re.isMatch(a, command) catch false;
}

/// The seam-facing filter for one entry. Same guards as the other families
/// that only understand success-shaped output: small, structured and
/// diagnostic text pass through. The result ends in an honest marker and is
/// taken only when strictly smaller than the input.
pub fn runEntry(arena: std.mem.Allocator, entry: *const Entry, text: []const u8) error{OutOfMemory}!?[]const u8 {
    // The guards always judge ANSI-stripped text, whether or not the entry
    // strips it: a coloured `Error:` or coloured JSON must not slip past.
    const seen = try stripAnsi(arena, text);
    if (guard.shouldSkipOrErrored(seen)) return null;
    if (try parsesAsJson(arena, seen)) return null;
    const body = apply(arena, entry, text) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        // A budget or pattern failure anywhere aborts the entry: the output
        // is left as the command wrote it.
        error.BudgetExhausted, error.InvalidPattern => return null,
    };
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, body);
    try out.append(arena, '\n');
    try out.appendSlice(arena, try guard.marker(
        arena,
        "long-tail {s}: {d} lines in, {d} out",
        .{ entry.name, guard.countLines(text), guard.countLines(body) },
    ));
    try out.append(arena, '\n');
    return guard.keepIfSmaller(text, out.items);
}

/// One thin wrapper per entry: `Filter` has no room for the entry itself.
pub fn filterFor(comptime idx: usize) dispatch.Filter {
    return &struct {
        fn run(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]const u8 {
            return runEntry(arena, &table.entries[idx], text);
        }
    }.run;
}

/// The first table entry (rtk's order: by filter name) whose `match_command`
/// matches `command`.
pub fn select(command: []const u8) ?dispatch.Filter {
    const word = command[0 .. std.mem.indexOfAny(u8, command, " \t") orelse command.len];
    inline for (&table.entries, 0..) |e, i| {
        if (hasTool(&e, word) and commandMatches(&e, command)) return filterFor(i);
    }
    return null;
}

/// True when `filter` is a table entry that judges each line on its own: it
/// strips or keeps lines and cuts long ones, but has no short-circuit
/// message, no empty-output message and no head, tail or line cap (S8.8). Such
/// an entry stays correct on a prefix or suffix of the output.
pub fn isLineOriented(filter: dispatch.Filter) bool {
    inline for (&table.entries, 0..) |e, i| {
        if (filter == filterFor(i)) {
            return e.match_output.len == 0 and e.on_empty == null and e.head_lines == null and
                e.tail_lines == null and e.max_lines == null;
        }
    }
    return false;
}

/// argv[0] must be one of the entry's tool words exactly: `make.sh` and
/// `jq-wrapper` are scripts of the user's, not `make` and `jq`.
fn hasTool(entry: *const Entry, word: []const u8) bool {
    for (entry.tools) |t| if (std.mem.eql(u8, t, word)) return true;
    return false;
}

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;

/// Ported rtk cases that cannot pass because of a deliberate Zygos difference.
/// Each carries its reason; the spec (S8.7) lists them too. Never silent.
const excluded = [_]struct { filter: []const u8, case: []const u8, reason: []const u8 }{
    .{
        .filter = "bundle-install",
        .case = "mixed install keeps Fetching and Installing lines",
        .reason = "rtk collapses a 10-line install log to one line; 5 lines survive the strip, above short_circuit_max_lines, so Zygos keeps them",
    },
    .{
        .filter = "dotnet-build",
        .case = "successful build short-circuits to ok",
        .reason = "rtk drops the project output line and timing; 6 lines survive the strip, above short_circuit_max_lines, so Zygos keeps them",
    },
};

fn isExcluded(filter: []const u8, case: []const u8) bool {
    for (excluded) |x| {
        if (std.mem.eql(u8, x.filter, filter) and std.mem.eql(u8, x.case, case)) return true;
    }
    return false;
}

test "S8.7: every ported rtk test case passes against the shipped engine" {
    var ran: usize = 0;
    var failed: usize = 0;
    for (&table.entries) |*entry| {
        for (entry.tests) |case| {
            if (isExcluded(entry.name, case.name)) continue;
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            ran += 1;
            // rtk's verifier compares with trailing newlines trimmed on both sides.
            const got = std.mem.trimEnd(u8, try apply(arena.allocator(), entry, case.input), "\n");
            const want = std.mem.trimEnd(u8, case.expected, "\n");
            if (!std.mem.eql(u8, got, want)) {
                failed += 1;
                std.debug.print("\nrtk case failed: {s} / {s}\n--- want\n{s}\n--- got\n{s}\n", .{ entry.name, case.name, want, got });
            }
        }
    }
    try testing.expectEqual(@as(usize, 0), failed);
    try testing.expectEqual(table.case_count - excluded.len, ran);
}

test "S8.7: the table carries every rtk filter and case" {
    try testing.expectEqual(@as(usize, 62), table.entries.len);
    try testing.expectEqual(@as(usize, 151), table.case_count);
}

test "S8.7: every pattern in the table compiles, and every command pattern is anchored" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (&table.entries) |*e| {
        _ = try regex.Regex.compile(a, e.match_command);
        try testing.expect(std.mem.startsWith(u8, e.match_command, "^"));
        for (e.strip_lines_matching) |p| _ = try regex.Regex.compile(a, p);
        for (e.keep_lines_matching) |p| _ = try regex.Regex.compile(a, p);
        for (e.match_output) |r| {
            _ = try regex.Regex.compile(a, r.pattern);
            if (r.unless) |u| _ = try regex.Regex.compile(a, u);
        }
        try testing.expect(e.strip_lines_matching.len == 0 or e.keep_lines_matching.len == 0);
    }
}

test "S8.7: match_command selects the rtk examples and names the right entry" {
    try testing.expect(select("brew install jq") != null);
    try testing.expect(select("df -h") != null);
    try testing.expect(select("terraform plan") != null);
    try testing.expect(select("terraform plan -out=x") != null);
    try testing.expect(select("pulumi up --yes") != null);
    try testing.expect(select("brew list") == null);
    try testing.expect(select("terraform apply") == null);
    try testing.expect(select("dfx build") == null);
    try testing.expect(select("git status") == null);
}

fn synthetic(comptime fields: anytype) Entry {
    var e: Entry = .{
        .name = "synthetic",
        .match_command = "^x",
        .tools = &.{"x"},
        .strip_ansi = false,
        .match_output = &.{},
        .strip_lines_matching = &.{},
        .keep_lines_matching = &.{},
        .truncate_lines_at = null,
        .head_lines = null,
        .tail_lines = null,
        .max_lines = null,
        .on_empty = null,
        .filter_stderr = false,
        .tests = &.{},
    };
    inline for (std.meta.fields(@TypeOf(fields))) |f| @field(e, f.name) = @field(fields, f.name);
    return e;
}

/// A haystack on which `^(a|aa)+$` exhausts any budget, padded past 80 bytes.
const evil_line = "a" ** 64 ++ "!";
const evil_text = evil_line ++ "\n" ++ "second line of ordinary output, long enough to clear the size floor\n";
const evil_pat = "^(a|aa)+$";

test "S8.7: regex budget exhaustion in strip_lines_matching aborts the entry" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const e = comptime synthetic(.{ .strip_lines_matching = @as([]const []const u8, &.{evil_pat}) });
    try testing.expectError(error.BudgetExhausted, apply(arena.allocator(), &e, evil_text));
    try testing.expect(try runEntry(arena.allocator(), &e, evil_text) == null);
}

test "S8.7: regex budget exhaustion in keep_lines_matching aborts, never drops the line" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const e = comptime synthetic(.{ .keep_lines_matching = @as([]const []const u8, &.{evil_pat}) });
    try testing.expectError(error.BudgetExhausted, apply(arena.allocator(), &e, evil_text));
    try testing.expect(try runEntry(arena.allocator(), &e, evil_text) == null);
}

test "S8.7: regex budget exhaustion in a match_output unless aborts, never fires the short-circuit" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const rules = comptime [_]table.MatchRule{.{ .pattern = "second line", .message = "ok (all good)", .unless = evil_pat }};
    const e = comptime synthetic(.{ .match_output = @as([]const table.MatchRule, &rules) });
    try testing.expectError(error.BudgetExhausted, apply(arena.allocator(), &e, evil_text));
    try testing.expect(try runEntry(arena.allocator(), &e, evil_text) == null);
}

test "S8.7: regex budget exhaustion in a match_output pattern aborts" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const rules = comptime [_]table.MatchRule{.{ .pattern = evil_pat, .message = "ok" }};
    const e = comptime synthetic(.{ .match_output = @as([]const table.MatchRule, &rules) });
    try testing.expect(try runEntry(arena.allocator(), &e, evil_text) == null);
}

test "S8.7: a pattern that cannot compile aborts the entry" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const e = comptime synthetic(.{ .strip_lines_matching = @as([]const []const u8, &.{"(unclosed"}) });
    try testing.expect(try runEntry(arena.allocator(), &e, evil_text) == null);
}

test "S8.7: runEntry guards: small, structured and diagnostic output pass through" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const e = &table.entries[entryIndex("brew-install")];
    try testing.expect(try runEntry(a, e, "==> Downloading x\n") == null);
    try testing.expect(try runEntry(a, e, "{\"a\": \"" ++ "x" ** 100 ++ "\"}") == null);
    const failing = "==> Downloading https://example.invalid/jq.tar.gz\nError: jq: no bottle available for this macOS version and platform\n" ++ "x" ** 30;
    try testing.expect(try runEntry(a, e, failing) == null);
}

fn entryIndex(name: []const u8) usize {
    for (table.entries, 0..) |e, i| if (std.mem.eql(u8, e.name, name)) return i;
    @panic("no such table entry");
}

test "S8.7: runEntry filters, marks what it did, and is strictly smaller" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const e = &table.entries[entryIndex("brew-install")];
    const input =
        "==> Fetching jq\n" ++
        "==> Downloading https://homebrew.bintray.com/bottles/jq-1.7.1.arm64_sonoma.bottle.tar.gz\n" ++
        "######################################################################## 100.0%\n" ++
        "==> Pouring jq-1.7.1.arm64_sonoma.bottle.tar.gz\n" ++
        "==> Summary\n" ++
        "/opt/homebrew/Cellar/jq/1.7.1: 18 files, 1.2MB\n";
    const out = (try runEntry(a, e, input)).?;
    try testing.expect(out.len < input.len);
    try testing.expect(std.mem.startsWith(u8, out, "==> Summary\n/opt/homebrew/Cellar/jq/1.7.1: 18 files, 1.2MB\n"));
    try testing.expect(std.mem.indexOf(u8, out, "[... zygos long-tail brew-install: 6 lines in, 2 out ...]") != null);
}

test "S8.7: a result that is not smaller is not taken" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    // Nothing to strip: the marker alone would make it bigger.
    const e = &table.entries[entryIndex("brew-install")];
    const input = "Some unrelated line of brew output that nothing strips, comfortably over the floor\n";
    try testing.expect(try runEntry(arena.allocator(), e, input) == null);
}

test "S8.7: truncate counts codepoints and appends an ellipsis" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("abcdefg", try truncateChars(a, "abcdefg", 7));
    try testing.expectEqualStrings("abcd...", try truncateChars(a, "abcdefgh", 7));
    try testing.expectEqualStrings("\xc3\xa9\xc3\xa9\xc3\xa9\xc3\xa9...", try truncateChars(a, "\xc3\xa9" ** 9, 7));
    try testing.expectEqualStrings("...", try truncateChars(a, "abcdef", 2));
}

test "S8.7: splitLines follows str::lines" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqual(@as(usize, 0), (try splitLines(a, "")).items.len);
    try testing.expectEqual(@as(usize, 1), (try splitLines(a, "a\n")).items.len);
    try testing.expectEqual(@as(usize, 2), (try splitLines(a, "a\n\n")).items.len);
    try testing.expectEqual(@as(usize, 2), (try splitLines(a, "a\r\nb")).items.len);
    try testing.expectEqualStrings("a", (try splitLines(a, "a\r\nb")).items[0]);
}

test "S8.7: no leaks through the filter wrapper" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const f = filterFor(entryIndex("df"));
    _ = try f(arena.allocator(), "Filesystem Size Used Avail Capacity Mounted on\n/dev/disk1 100G 50G 50G 50% /\n");
}

test "S8.7: one matching line cannot discard the rest of a multi-package brew install" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const e = &table.entries[entryIndex("brew-install")];
    const input =
        "==> Fetching ripgrep\n" ++
        "==> Downloading https://ghcr.io/v2/homebrew/core/ripgrep/blobs/sha256:abc\n" ++
        "==> Pouring ripgrep--14.1.0.arm64_sonoma.bottle.tar.gz\n" ++
        "==> Caveats\n" ++
        "Bash completion has been installed to:\n" ++
        "  /opt/homebrew/etc/bash_completion.d\n" ++
        "==> Summary\n" ++
        "/opt/homebrew/Cellar/ripgrep/14.1.0: 14 files, 6.2MB\n" ++
        "Warning: jq 1.7.1 is already installed and up-to-date.\n" ++
        "To reinstall 1.7.1, run:\n" ++
        "  brew reinstall jq\n";
    const body = try apply(a, e, input);
    try testing.expect(!std.mem.eql(u8, body, "ok (already installed)"));
    try testing.expect(std.mem.indexOf(u8, body, "Cellar/ripgrep/14.1.0") != null);
    try testing.expect(std.mem.indexOf(u8, body, "==> Caveats") != null);
    try testing.expect(std.mem.indexOf(u8, body, "jq 1.7.1 is already installed") != null);
    // Even two packages with nothing else to show: the install is evidence too.
    const two = "==> Summary\n/opt/homebrew/Cellar/ripgrep/14.1.0: 14 files, 6.2MB\nWarning: jq 1.7.1 is already installed and up-to-date.\nTo reinstall 1.7.1, run:\n  brew reinstall jq\n";
    try testing.expect(!std.mem.eql(u8, try apply(a, e, two), "ok (already installed)"));
}

test "S8.7: the short-circuit rule: it fires only when little else survives the entry's own strip" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const e = &table.entries[entryIndex("brew-install")];
    // Noise the entry strips anyway does not count as content.
    const noisy = "==> Fetching jq\n==> Downloading https://example.invalid/jq\n==> Pouring jq.tar.gz\n###### 100%\n\nWarning: jq 1.7.1 is already installed and up-to-date.\n";
    try testing.expectEqualStrings("ok (already installed)", try apply(a, e, noisy));
    const many = "Warning: jq is already installed\nline 2\nline 3\nline 4\nline 5\n";
    try testing.expect(!std.mem.eql(u8, try apply(a, e, many), "ok (already installed)"));
    try testing.expectEqual(@as(usize, 4), short_circuit_max_lines);
    try testing.expectEqual(@as(usize, 3), brew_short_circuit_max_lines);
    // A lone already-installed package leaves exactly three lines; a second
    // package that installed adds at least one more, so its install survives.
    const multi = "Warning: jq 1.7.1 is already installed and up-to-date.\nTo reinstall 1.7.1, run:\n  brew reinstall jq\n" ++
        "==> Fetching ripgrep\n==> Downloading https://ghcr.io/v2/homebrew/core/ripgrep/blobs/sha256:abc\n######## 100.0%\n" ++
        "==> Pouring ripgrep--14.1.0.arm64_sonoma.bottle.tar.gz\n\xf0\x9f\x8d\xba  /opt/homebrew/Cellar/ripgrep/14.1.0: 14 files, 6.2MB\n";
    const body = try apply(a, e, multi);
    try testing.expect(!std.mem.eql(u8, body, "ok (already installed)"));
    try testing.expect(std.mem.indexOf(u8, body, "Cellar/ripgrep/14.1.0") != null);
    const lone = "Warning: jq 1.7.1 is already installed and up-to-date.\nTo reinstall 1.7.1, run:\n  brew reinstall jq\n";
    try testing.expectEqualStrings("ok (already installed)", try apply(a, e, lone));
}

test "S8.7: the guards judge the text the entry will read, with ANSI stripped" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // An error line wrapped in colour codes is still an error line.
    const brew = &table.entries[entryIndex("brew-install")];
    const colored = "==> Fetching jq\n==> Downloading https://example.invalid/jq.tar.gz\n\x1b[31mError:\x1b[0m post-install hook failed for jq\nWarning: jq 1.7.1 is already installed and up-to-date.\n";
    try testing.expect(try runEntry(a, brew, colored) == null);
    // jq -C colours its JSON; the colour codes do not make it non-JSON.
    const jq = &table.entries[entryIndex("jq")];
    try testing.expect(try runEntry(a, jq, "\x1b[0;32m\"" ++ "x" ** 300 ++ "\"\x1b[0m\n") == null);
}

test "S8.7: a brew install that only warns keeps the action it names" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const e = &table.entries[entryIndex("brew-install")];
    const unlinked = "Warning: jq 1.7.1 is already installed, it's just not linked.\nTo link this version, run:\n  brew link jq\n";
    const body = try apply(a, e, unlinked);
    try testing.expect(!std.mem.eql(u8, body, "ok (already installed)"));
    try testing.expect(std.mem.indexOf(u8, body, "brew link jq") != null);
    const upgrade = "Warning: jq 1.7.1 is already installed\nTo upgrade to 1.8.0, run:\n  brew upgrade jq\n";
    const body2 = try apply(a, e, upgrade);
    try testing.expect(!std.mem.eql(u8, body2, "ok (already installed)"));
    try testing.expect(std.mem.indexOf(u8, body2, "brew upgrade jq") != null);
}

test "S8.7: the guards read ANSI-stripped text even when the entry does not strip" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const make = &table.entries[entryIndex("make")];
    try testing.expect(!make.strip_ansi);
    const text = "\x1b[31mError:\x1b[0m migration skipped\n" ++ "compiling a unit of work\n" ** 55;
    try testing.expect(try runEntry(a, make, text) == null);
}

test "S8.7: ported cases excluded from the short-circuit still never fire it" {
    for (excluded) |x| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const e = &table.entries[entryIndex(x.filter)];
        for (e.tests) |c| {
            if (!std.mem.eql(u8, c.name, x.case)) continue;
            const body = try apply(arena.allocator(), e, c.input);
            for (e.match_output) |r| try testing.expect(!std.mem.eql(u8, body, r.message));
        }
    }
}

test "S8.7: output that parses as JSON passes through, however it is shaped" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const e = &table.entries[entryIndex("jq")];
    // A bare 300-char JSON string: the 120-char line cut would make it invalid.
    const string = "\"" ++ "x" ** 300 ++ "\"\n";
    try testing.expect(try runEntry(a, e, string) == null);
    // A pretty-printed object over the 40-line cap.
    var obj: std.ArrayList(u8) = .empty;
    try obj.appendSlice(a, "{\n");
    for (0..60) |i| try obj.print(a, "  \"key{d}\": \"value number {d} padded out a little\",\n", .{ i, i });
    try obj.appendSlice(a, "  \"end\": 1\n}\n");
    try testing.expect(try runEntry(a, e, obj.items) == null);
    // One value per line (jq -c .[]).
    var nd: std.ArrayList(u8) = .empty;
    for (0..60) |i| try nd.print(a, "{{\"id\":{d},\"name\":\"entry number {d} long enough to count\"}}\n", .{ i, i });
    try testing.expect(try runEntry(a, e, nd.items) == null);
    // Not JSON: the entry still applies.
    var text: std.ArrayList(u8) = .empty;
    for (0..80) |i| try text.print(a, "plain jq error text line number {d} that is not json at all\n", .{i});
    try testing.expect(try runEntry(a, e, text.items) != null);
}

test "S8.7: one budget is shared across every line and pattern of a run" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const e = comptime synthetic(.{ .strip_lines_matching = @as([]const []const u8, &.{ "^abc", "^def", "^ghi" }) });
    var text: std.ArrayList(u8) = .empty;
    for (0..200) |_| try text.appendSlice(a, "an ordinary line of output that matches none of the patterns\n");
    // Plenty for the run...
    var roomy: regex.Budget = .{ .limit = 10_000_000 };
    _ = try applyIn(a, &e, text.items, &roomy);
    try testing.expect(roomy.used > 600);
    // ...but a total smaller than lines x patterns aborts it, though no single match is near its own cap.
    var tight: regex.Budget = .{ .limit = roomy.used / 2 };
    try testing.expectError(error.BudgetExhausted, applyIn(a, &e, text.items, &tight));
}

test "S8.7: the tool word must be exact; scripts named like a tool are not the tool" {
    try testing.expect(select("make all") != null);
    try testing.expect(select("make.sh all") == null);
    try testing.expect(select("stat.py x") == null);
    try testing.expect(select("helm.sh x") == null);
    try testing.expect(select("jq-wrapper .") == null);
    try testing.expect(select("dfx build") == null);
    try testing.expect(select("pnpm nx build") != null);
    try testing.expect(select("pnpm install") == null);
    try testing.expect(select("g++ -o x x.cc") == null); // rtk's own pattern never matched it
    try testing.expect(select("gcc -o x x.c") != null);
}

test "S8.7: an unlinked tap named up-to-date does not collapse" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const e = &table.entries[entryIndex("brew-install")];
    const text = "Warning: acme/up-to-date/widget 1.0 is already installed, it's just not linked.\nTo link this version, run:\n  brew link acme/up-to-date/widget\n";
    const out = try apply(arena, e, text);
    try testing.expect(std.mem.indexOf(u8, out, "brew link") != null);
}

test "S8.7: colon-form SGR is stripped before the guard reads it" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const make = &table.entries[entryIndex("make")];
    var buf: std.ArrayList(u8) = .empty;
    try buf.appendSlice(arena, "\x1b[38:2::255:0:0mError:\x1b[0m code generation skipped\n");
    for (0..55) |i| try buf.print(arena, "plain line {d}\n", .{i});
    try testing.expect((try runEntry(arena, make, buf.items)) == null);
}
