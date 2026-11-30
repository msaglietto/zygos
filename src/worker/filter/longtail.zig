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
fn anyMatches(arena: std.mem.Allocator, res: []const regex.Regex, line: []const u8) ApplyError!bool {
    for (res) |re| if (try re.isMatch(arena, line)) return true;
    return false;
}

fn compileAll(arena: std.mem.Allocator, patterns: []const []const u8) ApplyError![]const regex.Regex {
    const out = try arena.alloc(regex.Regex, patterns.len);
    for (patterns, out) |p, *slot| slot.* = try compile(arena, p);
    return out;
}

/// rtk's pipeline over `text`. Returns the filtered text with no trailing
/// newline, exactly what rtk's `apply_filter` returns.
pub fn apply(arena: std.mem.Allocator, entry: *const Entry, text: []const u8) ApplyError![]const u8 {
    var lines = try splitLines(arena, text);

    if (entry.strip_ansi) {
        for (lines.items) |*l| l.* = try stripAnsi(arena, l.*);
    }

    if (entry.match_output.len > 0) {
        const blob = try std.mem.join(arena, "\n", lines.items);
        for (entry.match_output) |rule| {
            const pat = try compile(arena, rule.pattern);
            if (!try pat.isMatch(arena, blob)) continue;
            if (rule.unless) |u| {
                const unless_re = try compile(arena, u);
                if (try unless_re.isMatch(arena, blob)) continue;
            }
            return rule.message;
        }
    }

    if (entry.strip_lines_matching.len > 0) {
        const set = try compileAll(arena, entry.strip_lines_matching);
        var kept: std.ArrayList([]const u8) = .empty;
        for (lines.items) |l| if (!try anyMatches(arena, set, l)) try kept.append(arena, l);
        lines = kept;
    } else if (entry.keep_lines_matching.len > 0) {
        const set = try compileAll(arena, entry.keep_lines_matching);
        var kept: std.ArrayList([]const u8) = .empty;
        for (lines.items) |l| if (try anyMatches(arena, set, l)) try kept.append(arena, l);
        lines = kept;
    }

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

/// Rust's `str::lines`: split on `\n`, no final empty line, `\r` dropped.
fn splitLines(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!std.ArrayList([]const u8) {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| try out.append(arena, std.mem.trimEnd(u8, l, "\r"));
    if (out.items.len > 0 and out.items[out.items.len - 1].len == 0 and
        (text.len == 0 or text[text.len - 1] == '\n')) _ = out.pop();
    return out;
}

/// rtk's `strip_ansi`: removes `ESC [ [0-9;]* [A-Za-z]` sequences.
fn stripAnsi(arena: std.mem.Allocator, line: []const u8) error{OutOfMemory}![]const u8 {
    if (std.mem.indexOfScalar(u8, line, 0x1b) == null) return line;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < line.len) {
        if (line[i] == 0x1b and i + 1 < line.len and line[i + 1] == '[') {
            var j = i + 2;
            while (j < line.len and (std.ascii.isDigit(line[j]) or line[j] == ';')) j += 1;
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
    if (guard.shouldSkipOrErrored(text)) return null;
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
    inline for (&table.entries, 0..) |e, i| {
        if (commandMatches(&e, command)) return filterFor(i);
    }
    return null;
}

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;

/// Ported rtk cases that cannot pass because of a deliberate Zygos difference.
/// Each carries its reason; the spec (S8.7) lists them too. Never silent.
const excluded = [_]struct { filter: []const u8, case: []const u8, reason: []const u8 }{};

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

/// A haystack on which `^(a*)*b$` exhausts any budget, padded past 80 bytes.
const evil_line = "a" ** 64 ++ "!";
const evil_text = evil_line ++ "\n" ++ "second line of ordinary output, long enough to clear the size floor\n";
const evil_pat = "^(a*)*b$";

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
