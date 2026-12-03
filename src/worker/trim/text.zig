//! Pure lossy-but-honest text trimming (U6, docs/specs/trim.md): strip
//! ANSI, collapse blank-line runs, keep head+tail with a marker saying what
//! was dropped. No bus, no cache, no stats -- TrimWorker composes this.

const std = @import("std");

pub const Limits = struct {
    max_bytes: usize = 16 * 1024,
    max_lines: usize = 256,
    head_lines: usize = 96,
    tail_lines: usize = 96,
};

/// Pure trim pass, applied in order: ANSI strip → blank-run collapse →
/// head/tail elision when over max_lines or max_bytes. Under the limits the
/// clean text passes through byte-identical.
pub fn trim(arena: std.mem.Allocator, text: []const u8, limits: Limits) error{OutOfMemory}![]const u8 {
    const stripped = try stripAnsi(arena, text);
    const collapsed = try collapseBlankRuns(arena, stripped);
    return elide(arena, collapsed, limits, .plain);
}

/// File-read variant of `trim`: same limits and head/tail shape, but the
/// marker names the exact dropped range and warns that the result is not the
/// whole file (write_file overwrites, so the model must re-read with
/// `"raw":true` first). Kept bytes are exact slices of the input: no ANSI
/// strip and no blank-run collapse, so the reported line numbers and byte
/// offsets refer to the real file.
pub fn trimRead(arena: std.mem.Allocator, text: []const u8, limits: Limits) error{OutOfMemory}![]const u8 {
    return elide(arena, text, limits, .read);
}

/// A mission `read_file` reply (numbered, paged lines): same exact-slice
/// elision as `trimRead`. The marker names the file line numbers it elided
/// (read from the `cat -n` prefixes, since the reply may start at an `offset`)
/// and points at `offset`/`limit`; when the lines carry no numbers it falls
/// back to counting reply lines. A numbered read is never the input of `write_file`
/// (`edit_file` needs only the text it changes), so it does not warn about that.
pub fn trimReadNumbered(arena: std.mem.Allocator, text: []const u8, limits: Limits) error{OutOfMemory}![]const u8 {
    return elide(arena, text, limits, .read_numbered);
}

const Mode = enum { plain, read, read_numbered };

const read_warning = "this is not the whole file: re-read with \"raw\":true before write_file";
const read_numbered_warning = "read the missing lines with offset and limit, or \"raw\":true for the whole reply";

/// Drop CSI (ESC [ … final in 0x40-0x7e) and OSC (ESC ] … BEL | ESC \)
/// sequences; a lone ESC is dropped too.
fn stripAnsi(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    if (std.mem.indexOfScalar(u8, text, 0x1b) == null) return text;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) {
        if (text[i] != 0x1b) {
            try out.append(arena, text[i]);
            i += 1;
            continue;
        }
        if (i + 1 < text.len and text[i + 1] == '[') {
            i += 2;
            while (i < text.len and !(text[i] >= 0x40 and text[i] <= 0x7e)) i += 1;
            if (i < text.len) i += 1; // the final byte
        } else if (i + 1 < text.len and text[i + 1] == ']') {
            i += 2;
            while (i < text.len) {
                if (text[i] == 0x07) {
                    i += 1;
                    break;
                }
                if (text[i] == 0x1b and i + 1 < text.len and text[i + 1] == '\\') {
                    i += 2;
                    break;
                }
                i += 1;
            }
        } else {
            i += 1;
        }
    }
    return out.items;
}

/// Runs of 3+ blank lines become one; runs of 1-2 stay as they are.
fn collapseBlankRuns(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    if (std.mem.indexOf(u8, text, "\n\n\n\n") == null) return text;
    var out: std.ArrayList(u8) = .empty;
    var blanks: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const nl = std.mem.indexOfScalarPos(u8, text, i, '\n');
        const end = nl orelse text.len;
        const line = text[i..end];
        const has_nl = nl != null;
        if (line.len == 0 and has_nl) {
            blanks += 1;
        } else {
            if (blanks > 0) {
                try out.appendNTimes(arena, '\n', if (blanks >= 3) 1 else blanks);
                blanks = 0;
            }
            try out.appendSlice(arena, line);
            if (has_nl) try out.append(arena, '\n');
        }
        i = end + @intFromBool(has_nl);
    }
    if (blanks > 0) try out.appendNTimes(arena, '\n', if (blanks >= 3) 1 else blanks);
    return out.items;
}

fn marker(arena: std.mem.Allocator, lines: usize, bytes: usize) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "[... zygos trimmed {d} lines ({d} bytes) ...]\n", .{ lines, bytes });
}

fn elide(arena: std.mem.Allocator, text: []const u8, limits: Limits, mode: Mode) error{OutOfMemory}![]const u8 {
    const line_count = std.mem.count(u8, text, "\n") + @intFromBool(text.len > 0 and text[text.len - 1] != '\n');
    if (text.len <= limits.max_bytes and line_count <= limits.max_lines) return text;

    // Line-based head/tail elision first.
    if (line_count > limits.head_lines + limits.tail_lines) {
        var starts: std.ArrayList(usize) = .empty; // start offset of every line
        try starts.append(arena, 0);
        for (text, 0..) |b, off| {
            if (b == '\n' and off + 1 < text.len) try starts.append(arena, off + 1);
        }
        const head_end = starts.items[limits.head_lines];
        const tail_start = starts.items[starts.items.len - limits.tail_lines];
        if (head_end < tail_start) {
            const dropped_lines = starts.items.len - limits.head_lines - limits.tail_lines;
            var out: std.ArrayList(u8) = .empty;
            try out.appendSlice(arena, text[0..head_end]);
            const mk = switch (mode) {
                .plain => try marker(arena, dropped_lines, tail_start - head_end),
                .read => try std.fmt.allocPrint(
                    arena,
                    "[... zygos elided lines {d}-{d} of {d} ({d} bytes); " ++ read_warning ++ " ...]\n",
                    .{ limits.head_lines + 1, starts.items.len - limits.tail_lines, starts.items.len, tail_start - head_end },
                ),
                .read_numbered => if (numberedRange(text, starts.items, limits)) |r| try std.fmt.allocPrint(
                    arena,
                    "[... zygos elided lines {d}-{d} ({d} lines, {d} bytes); read them with offset={d} limit={d}, or \"raw\":true for the whole reply ...]\n",
                    .{ r.first, r.last, dropped_lines, tail_start - head_end, r.first, r.limit },
                ) else try std.fmt.allocPrint(
                    arena,
                    "[... zygos elided {d} of {d} lines ({d} bytes); " ++ read_numbered_warning ++ " ...]\n",
                    .{ dropped_lines, starts.items.len, tail_start - head_end },
                ),
            };
            try out.appendSlice(arena, mk);
            try out.appendSlice(arena, text[tail_start..]);
            if (out.items.len <= limits.max_bytes) return out.items;
            // Read mode cuts the original so reported offsets stay true.
            return byteFallback(arena, if (mode != .plain) text else out.items, limits, mode);
        }
    }
    return byteFallback(arena, text, limits, mode);
}

/// The `cat -n` number at the start of a line: spaces, digits, a tab.
fn leadingNumber(line: []const u8) ?usize {
    var i: usize = 0;
    while (i < line.len and line[i] == ' ') i += 1;
    const start = i;
    while (i < line.len and line[i] >= '0' and line[i] <= '9') i += 1;
    if (i == start or i >= line.len or line[i] != '\t') return null;
    return std.fmt.parseInt(usize, line[start..i], 10) catch null;
}

/// The file line numbers of the first and last elided line of a numbered read,
/// and a `limit` that keeps a re-read of the gap inside the line budget.
fn numberedRange(text: []const u8, starts: []const usize, limits: Limits) ?struct { first: usize, last: usize, limit: usize } {
    const first_idx = limits.head_lines;
    if (starts.len < limits.tail_lines + 1 or starts.len - limits.tail_lines <= first_idx) return null;
    const last_idx = starts.len - limits.tail_lines - 1;
    const first = leadingNumber(text[starts[first_idx]..]) orelse return null;
    const last = leadingNumber(text[starts[last_idx]..]) orelse return null;
    if (last < first) return null;
    return .{ .first = first, .last = last, .limit = @min(last - first + 1, @max(1, limits.max_lines / 2)) };
}

/// Middle-out byte cut for line-poor oversized text (one giant line, or
/// head+tail still over the cap). Cuts land on UTF-8 boundaries.
fn byteFallback(arena: std.mem.Allocator, text: []const u8, limits: Limits, mode: Mode) error{OutOfMemory}![]const u8 {
    if (text.len <= limits.max_bytes) return text;
    const keep = limits.max_bytes / 2;
    var front_end = @min(keep, text.len);
    while (front_end > 0 and (text[front_end] & 0xC0) == 0x80) front_end -= 1;
    var back_start = text.len - @min(keep, text.len);
    while (back_start < text.len and (text[back_start] & 0xC0) == 0x80) back_start += 1;
    if (back_start <= front_end) return text;

    const middle = text[front_end..back_start];
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, text[0..front_end]);
    // Plain mode breaks the line before its marker. Read mode must not: the
    // cut is mid-line and a line break here would not be in the file, so the
    // marker sits inline and kept bytes stay exact slices of the input.
    if (mode == .plain) try out.append(arena, '\n');
    switch (mode) {
        .plain => try out.appendSlice(arena, try marker(arena, std.mem.count(u8, middle, "\n"), middle.len)),
        // Offsets are 0-based, half-open [front_end, back_start).
        .read => try out.appendSlice(arena, try std.fmt.allocPrint(
            arena,
            "[... zygos elided bytes {d}-{d} of {d} ({d} bytes); " ++ read_warning ++ " ...]",
            .{ front_end, back_start, text.len, middle.len },
        )),
        .read_numbered => try out.appendSlice(arena, try std.fmt.allocPrint(
            arena,
            "[... zygos elided bytes {d}-{d} of {d} ({d} bytes); " ++ read_numbered_warning ++ " ...]",
            .{ front_end, back_start, text.len, middle.len },
        )),
    }
    try out.appendSlice(arena, text[back_start..]);
    return out.items;
}

const testing = std.testing;

const tiny: Limits = .{ .max_bytes = 200, .max_lines = 10, .head_lines = 3, .tail_lines = 2 };

test "short clean text passes through byte-identical" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const text = "line one\nline two\nline three\n";
    try testing.expectEqualStrings(text, try trim(arena.allocator(), text, .{}));
}

test "ANSI escapes are stripped (CSI colors + OSC title)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const text = "\x1b[31mred\x1b[0m plain \x1b]0;title\x07tail";
    try testing.expectEqualStrings("red plain tail", try trim(arena.allocator(), text, .{}));
}

test "blank-line runs of 3+ collapse to one" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const text = "a\n\n\n\n\nb\n\nc\n";
    // 4 blank lines between a and b collapse to one; the single blank
    // between b and c stays.
    try testing.expectEqualStrings("a\n\nb\n\nc\n", try trim(arena.allocator(), text, .{}));
}

test "over max_lines keeps head+tail with a counting marker" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    var lb: [32]u8 = undefined;
    var i: usize = 0;
    while (i < 20) : (i += 1) {
        try buf.appendSlice(testing.allocator, std.fmt.bufPrint(&lb, "line-{d}\n", .{i}) catch unreachable);
    }

    const out = try trim(arena.allocator(), buf.items, tiny);
    try testing.expect(std.mem.indexOf(u8, out, "line-0\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "line-2\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "line-18\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "line-19\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "line-9\n") == null); // middle dropped
    try testing.expect(std.mem.indexOf(u8, out, "zygos trimmed 15 lines") != null);
}

test "over max_bytes with few lines still trims" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const long = "x" ** 500; // one line, 500 bytes against max_bytes=200
    const out = try trim(arena.allocator(), long, tiny);
    try testing.expect(out.len < long.len);
    try testing.expect(std.mem.indexOf(u8, out, "zygos trimmed") != null);
}

test "trimmed output respects the byte limit (with marker slack)" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    var lb: [40]u8 = undefined;
    var i: usize = 0;
    while (i < 200) : (i += 1) {
        try buf.appendSlice(testing.allocator, std.fmt.bufPrint(&lb, "padding-line-{d}\n", .{i}) catch unreachable);
    }

    const out = try trim(arena.allocator(), buf.items, tiny);
    // head 3 + tail 2 short lines + marker sit well under 2x the byte cap.
    try testing.expect(out.len <= tiny.max_bytes * 2);
    try testing.expect(std.mem.indexOf(u8, out, "zygos trimmed") != null);
}

test "trim never splits a UTF-8 sequence on byte fallback" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    // One giant line of 3-byte runes — every byte boundary is a hazard.
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    var i: usize = 0;
    while (i < 300) : (i += 1) try buf.appendSlice(testing.allocator, "€");

    const out = try trim(arena.allocator(), buf.items, tiny);
    try testing.expect(out.len < buf.items.len);
    try testing.expect(std.unicode.utf8ValidateSlice(out));
}

fn numbered(alloc: std.mem.Allocator, n: usize, trailing_nl: bool) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    var lb: [32]u8 = undefined;
    var i: usize = 1;
    while (i <= n) : (i += 1) {
        try buf.appendSlice(alloc, std.fmt.bufPrint(&lb, "L{d}", .{i}) catch unreachable);
        if (i < n or trailing_nl) try buf.append(alloc, '\n');
    }
    return buf.toOwnedSlice(alloc);
}

const read_lim: Limits = .{ .max_bytes = 100_000, .max_lines = 20, .head_lines = 5, .tail_lines = 4 };

test "trimRead marker names the exact dropped line range" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const input = try numbered(a, 1000, true);
    const out = try trimRead(a, input, read_lim);
    try testing.expectStringStartsWith(out, "L1\nL2\nL3\nL4\nL5\n[... zygos elided lines 6-996 of 1000 (");
    try testing.expect(std.mem.indexOf(u8, out, "); this is not the whole file: re-read with \"raw\":true before write_file ...]\n") != null);
    try testing.expect(std.mem.endsWith(u8, out, "...]\nL997\nL998\nL999\nL1000\n"));
    try testing.expect(std.mem.indexOf(u8, out, "L6\n") == null);
    try testing.expect(std.mem.indexOf(u8, out, "L996\n") == null);
    // The byte count is exactly the dropped span.
    const dropped = input.len - (std.mem.indexOf(u8, input, "L6\n").?) - (input.len - std.mem.indexOf(u8, input, "L997\n").?);
    const want = try std.fmt.allocPrint(a, "of 1000 ({d} bytes)", .{dropped});
    try testing.expect(std.mem.indexOf(u8, out, want) != null);
}

fn numberedFile(alloc: std.mem.Allocator, n: usize) ![]u8 {
    var buf: std.ArrayList(u8) = .empty;
    for (1..n + 1) |i| try buf.print(alloc, "{d: >6}\tL{d}\n", .{ i, i });
    return buf.toOwnedSlice(alloc);
}

test "trimReadNumbered keeps the kept lines exact and names the first elided line and a limit that fits" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Mission limits: 400 lines, 120 head, 80 tail, 2000 numbered lines.
    const mission: Limits = .{ .max_bytes = 65536, .max_lines = 400, .head_lines = 120, .tail_lines = 80 };
    const input = try numberedFile(a, 2000);
    const out = try trimReadNumbered(a, input, mission);
    try testing.expect(std.mem.startsWith(u8, out, "     1\tL1\n"));
    try testing.expect(std.mem.indexOf(u8, out, "   120\tL120\n[... zygos elided lines 121-1920 (1800 lines, ") != null);
    try testing.expect(std.mem.indexOf(u8, out, "read them with offset=121 limit=200, or \"raw\":true for the whole reply ...]\n  1921\tL1921\n") != null);
    try testing.expect(std.mem.endsWith(u8, out, "  2000\tL2000\n"));
    try testing.expect(std.mem.indexOf(u8, out, "write_file") == null);
    // The advertised window fits the line budget it is meant for.
    try testing.expect(200 <= mission.max_lines);
}

test "trimReadNumbered names the line when exactly one line is elided" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const lim: Limits = .{ .max_bytes = 65536, .max_lines = 200, .head_lines = 120, .tail_lines = 80 };
    const input = try numberedFile(a, 201);
    const out = try trimReadNumbered(a, input, lim);
    try testing.expect(std.mem.indexOf(u8, out, "[... zygos elided lines 121-121 (1 lines, ") != null);
    try testing.expect(std.mem.indexOf(u8, out, "read them with offset=121 limit=1, or") != null);
}

test "trimReadNumbered falls back to a plain marker when the lines carry no numbers" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const input = try numbered(a, 1000, true);
    const out = try trimReadNumbered(a, input, read_lim);
    try testing.expectStringStartsWith(out, "L1\nL2\nL3\nL4\nL5\n[... zygos elided 991 of 1000 lines (");
    try testing.expect(std.mem.indexOf(u8, out, "read the missing lines with offset and limit") != null);
    const fb = try trimReadNumbered(a, "x" ** 500, tiny);
    try testing.expect(std.mem.indexOf(u8, fb, "[... zygos elided bytes 100-400 of 500 (300 bytes); read the missing lines with offset and limit") != null);
    try testing.expectEqualStrings(input[0..20], (try trimReadNumbered(a, input[0..20], .{}))[0..20]);
}

test "trimRead byte fallback names the cut offsets" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const long = "x" ** 500;
    const out = try trimRead(a, long, tiny);
    // keep = 100 each side: bytes 100-400 of 500 dropped (300 bytes).
    try testing.expect(std.mem.indexOf(u8, out, "[... zygos elided bytes 100-400 of 500 (300 bytes); this is not the whole file: re-read with \"raw\":true before write_file ...]") != null);
    try testing.expect(std.mem.startsWith(u8, out, "x" ** 100 ++ "[..."));
}

test "trimRead leaves text within limits untouched" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();

    const text = "a\nb\n\n\n\n\nc\n";
    try testing.expectEqualStrings(text, try trimRead(arena.allocator(), text, .{}));
}

test "trimRead line range is correct when the file lacks a trailing newline" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const out = try trimRead(a, try numbered(a, 50, false), read_lim);
    try testing.expect(std.mem.indexOf(u8, out, "elided lines 6-46 of 50 (") != null);
    try testing.expect(std.mem.endsWith(u8, out, "...]\nL47\nL48\nL49\nL50"));
}

test "default trim marker is unchanged" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const out = try trim(a, try numbered(a, 1000, true), read_lim);
    try testing.expect(std.mem.indexOf(u8, out, "L5\n[... zygos trimmed 991 lines (") != null);
    try testing.expect(std.mem.indexOf(u8, out, "bytes) ...]\nL997\n") != null);
    try testing.expect(std.mem.indexOf(u8, out, "elided") == null);
    const bf = try trim(a, "x" ** 500, tiny);
    try testing.expectEqualStrings("x" ** 100 ++ "\n[... zygos trimmed 0 lines (300 bytes) ...]\n" ++ "x" ** 100, bf);
}

test "trimRead keeps UTF-8 intact at cut boundaries" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const euro = "\u{20ac}" ** 300; // 900 bytes, one line
    const out = try trimRead(a, euro, tiny);
    try testing.expect(std.unicode.utf8ValidateSlice(out));
    try testing.expect(std.mem.indexOf(u8, out, "elided bytes ") != null);
    // Many-line input whose head+tail still overflows the byte cap.
    const wide = ("\u{20ac}" ** 80 ++ "\n") ** 30;
    const out2 = try trimRead(a, wide, .{ .max_bytes = 200, .max_lines = 10, .head_lines = 3, .tail_lines = 2 });
    try testing.expect(std.unicode.utf8ValidateSlice(out2));
    try testing.expect(std.mem.indexOf(u8, out2, "elided bytes ") != null);
}

test "trimRead does not leak" {
    const a = testing.allocator;
    const input = try numbered(a, 1000, true);
    defer a.free(input);
    var arena = std.heap.ArenaAllocator.init(a);
    _ = try trimRead(arena.allocator(), input, read_lim);
    _ = try trimRead(arena.allocator(), "x" ** 500, tiny);
    arena.deinit();
}

test "trimRead keeps ANSI escapes byte-for-byte" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const body = try numbered(a, 100, true);
    const input = try std.mem.concat(a, u8, &.{ "\x1b[31mred\x1b[0m\n", body, "tail \x1b[32mgreen\x1b[0m\n" });
    const out = try trimRead(a, input, read_lim);
    try testing.expect(std.mem.startsWith(u8, out, "\x1b[31mred\x1b[0m\n"));
    try testing.expect(std.mem.endsWith(u8, out, "tail \x1b[32mgreen\x1b[0m\n"));
    try testing.expect(std.mem.indexOf(u8, out, "elided lines 6-98 of 102 (") != null);
}

test "trimRead kept bytes are exact slices of the input" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const input = try std.mem.concat(a, u8, &.{ "\x1b[1mh\x1b[0m\n\n\n\n\n", try numbered(a, 200, true), "\x1b]0;t\x07end\n" });
    const out = try trimRead(a, input, read_lim);
    const mk = std.mem.indexOf(u8, out, "[... zygos elided").?;
    const mk_end = std.mem.indexOfPos(u8, out, mk, "...]\n").? + 5;
    try testing.expect(std.mem.startsWith(u8, input, out[0..mk]));
    try testing.expect(std.mem.endsWith(u8, input, out[mk_end..]));
}

test "trimRead byte fallback inserts no bytes the file lacks" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // One long line, cut mid-line: a line break at the cut would not be in the file.
    const input = "0123456789abcdef" ** 40;
    const out = try trimRead(a, input, tiny);
    const mk = std.mem.indexOf(u8, out, "[... zygos elided bytes ").?;
    const mk_end = std.mem.indexOfPos(u8, out, mk, " ...]").? + " ...]".len;
    try testing.expect(std.mem.startsWith(u8, input, out[0..mk]));
    try testing.expect(std.mem.endsWith(u8, input, out[mk_end..]));
    try testing.expect(std.mem.indexOfScalar(u8, out[mk..mk_end], '\n') == null);
    // The many-line path whose head+tail still overflows falls back to bytes too.
    const wide = ("0123456789" ** 12 ++ "\n") ** 30;
    const out2 = try trimRead(a, wide, tiny);
    const mk2 = std.mem.indexOf(u8, out2, "[... zygos elided bytes ").?;
    const mk2_end = std.mem.indexOfPos(u8, out2, mk2, " ...]").? + " ...]".len;
    try testing.expect(std.mem.startsWith(u8, wide, out2[0..mk2]));
    try testing.expect(std.mem.endsWith(u8, wide, out2[mk2_end..]));
}
