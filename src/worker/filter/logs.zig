//! Log summary filter (S8.8, docs/specs/filter.md).
//!
//! For `docker logs`, `docker compose logs` and `kubectl logs`. Ported in
//! spirit from rtk's log analyser (https://github.com/rtk-ai/rtk, commit
//! 1c6fe07c82acff1ef703fc9b750a91776583c5e3, `src/cmds/system/log_cmd.rs`,
//! Apache-2.0; see THIRD_PARTY_NOTICES.md): normalise timestamps, UUIDs, hex
//! and long numbers so repeated lines fold, bucket by severity, keep counts.
//!
//! Unlike rtk's, this summary is built so that nothing is dropped silently:
//! every unique error line survives with its count (no top-N cap), warnings
//! beyond the shown ones are counted, every other line is counted, the last
//! lines are kept verbatim, and the marker says the output was summarised and
//! that `raw:true` returns it whole. It is lossy by design, so it applies only
//! to a log long enough to be worth it.

const std = @import("std");
const guard = @import("guard.zig");
const longtail = @import("longtail.zig");

/// Below this many lines the raw log is cheaper to read than the summary.
pub const min_lines: usize = 100;
/// Most distinct warnings shown, by count; the rest are counted.
const max_warnings: usize = 10;
/// Last lines of the log kept verbatim: the state the process ended in.
const tail_lines: usize = 5;
/// Longest line shown, in bytes; the full line is one `raw:true` away.
const max_line: usize = 240;

const Kind = enum { error_line, warn_line, other };

/// Trace lines kept under the first occurrence of an error.
const max_trace: usize = 12;

const Group = struct {
    /// First original line of the group, shown to the reader.
    first: []const u8,
    count: usize,
    /// Continuation lines (stack frames, indented detail) that followed the
    /// first occurrence, up to `max_trace`; `trace_total` counts all of them.
    trace: std.ArrayList([]const u8) = .empty,
    trace_total: usize = 0,
};

const Groups = std.StringArrayHashMapUnmanaged(Group);

pub fn run(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]const u8 {
    if (guard.shouldSkip(text)) return null;
    if (guard.countLines(text) < min_lines) return null;
    // Structured logs (one JSON object per line) are data: folding them would
    // hand back text no parser reads.
    if (try longtail.parsesAsJson(arena, text)) return null;
    if (anyLineIsJsonObject(text)) return null;

    var errors: Groups = .empty;
    var warnings: Groups = .empty;
    var total: usize = 0;
    var n_errors: usize = 0;
    var n_warnings: usize = 0;
    var n_other: usize = 0;
    var n_trace: usize = 0;
    // The error group the previous line belonged to, while continuation lines follow it.
    var in_trace: ?usize = null;
    var trace_is_first = false;
    // Set once a `goroutine N [...]:` line is seen in the current trace: Go
    // frames (`main.f(0x1)`) are unindented and only then continuation lines.
    var go_trace = false;

    var it = guard.lines(text);
    while (it.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (isBlankBody(line)) continue;
        total += 1;
        const kind = classify(line);
        // Inside a Go trace a frame is a continuation even when its text holds an
        // error word (`panic({...})`, `.../panic.go:770 +0x132`, `errors.Wrap(...)`).
        const go_frame = go_trace and isGoFrame(line);
        if ((kind != .error_line or go_frame) and in_trace != null and isContinuation(line, go_trace)) {
            n_trace += 1;
            if (startsWithGoroutine(line)) go_trace = true;
            if (trace_is_first) {
                const g = &errors.values()[in_trace.?];
                g.trace_total += 1;
                if (g.trace.items.len < max_trace) try g.trace.append(arena, line);
            }
            continue;
        }
        in_trace = null;
        go_trace = false;
        switch (kind) {
            .error_line => {
                n_errors += 1;
                const r = try note(arena, &errors, line);
                in_trace = r.index;
                trace_is_first = r.is_new;
            },
            .warn_line => {
                n_warnings += 1;
                _ = try note(arena, &warnings, line);
            },
            .other => n_other += 1,
        }
    }

    // Blank and prefix-only lines were not counted: the minimum is of real lines.
    if (total < min_lines) return null;

    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "Log summary: {d} lines, {d} errors ({d} unique), {d} warnings ({d} unique), {d} other", .{
        total, n_errors, errors.count(), n_warnings, warnings.count(), n_other,
    });
    if (n_trace > 0) try out.print(arena, ", {d} trace lines", .{n_trace});
    try out.append(arena, '\n');

    if (errors.count() > 0) {
        try out.appendSlice(arena, "[errors]\n");
        for (errors.values()) |g| try writeGroup(arena, &out, g);
    }
    if (warnings.count() > 0) {
        try out.appendSlice(arena, "[warnings]\n");
        const order = try arena.alloc(usize, warnings.count());
        for (order, 0..) |*slot, i| slot.* = i;
        std.mem.sort(usize, order, warnings.values(), moreFrequent);
        const shown = @min(order.len, max_warnings);
        for (order[0..shown]) |i| try writeGroup(arena, &out, warnings.values()[i]);
        if (order.len > shown) {
            var hidden: usize = 0;
            for (order[shown..]) |i| hidden += warnings.values()[i].count;
            try out.print(arena, "  ... {d} more distinct warnings ({d} lines) not shown\n", .{ order.len - shown, hidden });
        }
    }

    try out.print(arena, "[last {d} lines]\n", .{@min(tail_lines, total)});
    try writeLastLines(arena, &out, text);

    try out.appendSlice(arena, try guard.marker(
        arena,
        "log summary: {d} lines summarised, repeats folded, {d} other lines left out and trace lines of repeated errors folded; pass raw:true for the full log",
        .{ total, n_other },
    ));
    try out.append(arena, '\n');
    // The seam's line limit elides lines the original would have kept, so a
    // summary with more lines than the log is not worth returning.
    if (guard.countLines(out.items) > guard.countLines(text)) return null;
    return guard.keepIfSmaller(text, out.items);
}

fn moreFrequent(groups: []const Group, a: usize, b: usize) bool {
    if (groups[a].count != groups[b].count) return groups[a].count > groups[b].count;
    return a < b;
}

/// Some line, read through the compose, kubectl and timestamp prefixes, is a
/// JSON object: `worker-1  | {"level":50,...}` is a structured record, even
/// when another service's plain-text lines come first.
fn anyLineIsJsonObject(text: []const u8) bool {
    var it = guard.lines(text);
    while (it.next()) |l| {
        const t = std.mem.trim(u8, stripPrefixes(std.mem.trim(u8, l, " \t\r")), " \t\r");
        if (t.len > 1 and t[0] == '{' and t[t.len - 1] == '}') return true;
    }
    return false;
}

/// Nothing but whitespace, or nothing after the line prefixes: Go prints a
/// blank line between `panic:` and `goroutine 1 [running]:`, and compose and
/// kubectl put their prefix on it.
/// A line that reads as an error as printed (`migration_0042 | FAILED |`) is
/// never blank: its text is its body.
fn isBlankBody(line: []const u8) bool {
    if (std.mem.trim(u8, stripPrefixes(std.mem.trim(u8, line, " \t")), " \t").len != 0) return false;
    return classify(line) != .error_line;
}

/// A line shaped like a Go stack frame: `created by ...`, `pkg.f(args)`, or a
/// `file:line +0x1c` location. Read through the line prefixes.
fn isGoFrame(line: []const u8) bool {
    return goFrameBody(line) or goFrameBody(stripPrefixes(line));
}

fn goFrameBody(line: []const u8) bool {
    if (line.len == 0) return false;
    if (std.mem.startsWith(u8, line, "created by ")) return true;
    if (line[0] == '\t' or line[0] == ' ') {
        // `\t/app/main.go:42 +0x1a`, or `\t/app/errors.go:18` on an inlined frame.
        var t = std.mem.trim(u8, line, " \t");
        if (std.mem.lastIndexOf(u8, t, " +0x")) |at| {
            const hex = t[at + 4 ..];
            if (hex.len > 0) {
                for (hex) |c| if (!std.ascii.isHex(c)) return false;
                t = t[0..at];
            }
        }
        if (std.mem.indexOfScalar(u8, t, ' ') != null) return false;
        var d = t.len;
        while (d > 0 and std.ascii.isDigit(t[d - 1])) d -= 1;
        return d < t.len and d > 1 and t[d - 1] == ':';
    }
    // `main.handler(0xc0)`, `net/http.(*conn).serve.func1()`, `panic({...})`: a
    // Go-qualified symbol (a `.` before the first `(`) or the bare `panic`.
    const open = std.mem.indexOfScalar(u8, line, '(') orelse return false;
    const sym = line[0..open];
    return line[line.len - 1] == ')' and std.mem.indexOfScalar(u8, sym, ' ') == null and
        (std.mem.indexOfScalar(u8, sym, '.') != null or std.mem.eql(u8, sym, "panic"));
}

const Noted = struct { index: usize, is_new: bool };

fn note(arena: std.mem.Allocator, groups: *Groups, line: []const u8) error{OutOfMemory}!Noted {
    const key = try normalise(arena, line);
    const slot = try groups.getOrPut(arena, key);
    if (slot.found_existing) {
        slot.value_ptr.count += 1;
    } else {
        slot.value_ptr.* = .{ .first = line, .count = 1 };
    }
    return .{ .index = slot.index, .is_new = !slot.found_existing };
}

/// An indented line, a stack frame (`at ...`, `File "..."`, `goroutine N`), a
/// `Caused by:` or a `... N more`: the detail that follows an error line. Read
/// through the line prefixes, so `api-1  |     at x` is a frame. `go_trace` is
/// true once the trace has shown a `goroutine N` line: then an unindented Go
/// frame (`main.f(0x1)`) or `created by ...` line continues it too.
fn isContinuation(line: []const u8, go_trace: bool) bool {
    return continuationBody(line, go_trace) or continuationBody(stripPrefixes(line), go_trace);
}

fn continuationBody(line: []const u8, go_trace: bool) bool {
    if (line.len == 0) return false;
    if (line[0] == ' ' or line[0] == '\t') return true;
    inline for (.{ "at ", "File \"", "goroutine ", "Caused by:", "... " }) |p| {
        if (std.mem.startsWith(u8, line, p)) return true;
    }
    if (!go_trace) return false;
    if (std.mem.startsWith(u8, line, "created by ")) return true;
    // `main.handler(0xc000010000)`: no space before the first `(`, ends in `)`.
    const open = std.mem.indexOfScalar(u8, line, '(') orelse return false;
    return line[line.len - 1] == ')' and std.mem.indexOfScalar(u8, line[0..open], ' ') == null;
}

fn startsWithGoroutine(line: []const u8) bool {
    return std.mem.startsWith(u8, line, "goroutine ") or std.mem.startsWith(u8, stripPrefixes(line), "goroutine ");
}

/// The line without the prefixes `docker compose logs` (`name  | `), `kubectl
/// logs --prefix` (`[pod/x/c] `) and `-t` / `--timestamps` (an ISO timestamp
/// and a space) put in front of it, in any combination. For classification
/// only: lines are shown as printed.
fn stripPrefixes(line: []const u8) []const u8 {
    var s = line;
    while (true) {
        const n = prefixLen(s);
        if (n == 0) return s;
        s = s[n..];
    }
}

fn prefixLen(s: []const u8) usize {
    // `[pod/web-7d9f/app] `
    if (std.mem.startsWith(u8, s, "[pod/")) {
        const close = std.mem.indexOfScalar(u8, s, ']') orelse return 0;
        if (std.mem.indexOfScalar(u8, s[0..close], ' ') != null) return 0;
        if (close + 1 == s.len) return close + 1;
        if (s[close + 1] == ' ') return close + 2;
        return 0;
    }
    // `2026-11-30T10:00:01.123456789Z `
    if (s.len > 11 and digitsAt(s, 0, 4) and (s[4] == '-' or s[4] == '/')) {
        const n = timestampLen(s) orelse return 0;
        if (n == s.len) return n;
        if (s[n] == ' ') return n + 1;
        return 0;
    }
    // `api-1  | `: a compose service name, spaces, a bar, a space.
    var i: usize = 0;
    while (i < s.len and (std.ascii.isAlphanumeric(s[i]) or s[i] == '_' or s[i] == '.' or s[i] == '-')) i += 1;
    if (i == 0) return 0;
    var j = i;
    while (j < s.len and s[j] == ' ') j += 1;
    if (j == s.len or s[j] != '|') return 0;
    if (j + 1 == s.len) return j + 1;
    if (s[j + 1] == ' ') return j + 2;
    return 0;
}

/// glog/klog severity prefix: `E1130 10:00:01.000000 ...` (E error, F fatal).
fn isKlogError(line: []const u8) bool {
    const t = std.mem.trimStart(u8, line, " \t");
    return t.len > 6 and (t[0] == 'E' or t[0] == 'F') and digitsAt(t, 1, 4) and t[5] == ' ';
}

fn writeGroup(arena: std.mem.Allocator, out: *std.ArrayList(u8), g: Group) error{OutOfMemory}!void {
    try out.print(arena, "  [\u{d7}{d}] {s}\n", .{ g.count, try shorten(arena, std.mem.trim(u8, g.first, " \t")) });
    for (g.trace.items) |t| try out.print(arena, "      {s}\n", .{try shorten(arena, std.mem.trim(u8, t, " \t"))});
    if (g.trace_total > g.trace.items.len) {
        try out.print(arena, "      ... {d} more trace lines not shown\n", .{g.trace_total - g.trace.items.len});
    }
}

fn writeLastLines(arena: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) error{OutOfMemory}!void {
    var ring: [tail_lines][]const u8 = undefined;
    var n: usize = 0;
    var it = guard.lines(text);
    while (it.next()) |raw_line| {
        const line = std.mem.trimEnd(u8, raw_line, "\r");
        if (isBlankBody(line)) continue;
        ring[n % tail_lines] = line;
        n += 1;
    }
    const count = @min(n, tail_lines);
    var i: usize = 0;
    while (i < count) : (i += 1) {
        const line = ring[(n - count + i) % tail_lines];
        try out.print(arena, "  {s}\n", .{try shorten(arena, std.mem.trim(u8, line, " \t"))});
    }
}

/// A line cut at `max_line` bytes on a UTF-8 boundary, with `...` appended.
fn shorten(arena: std.mem.Allocator, line: []const u8) error{OutOfMemory}![]const u8 {
    if (line.len <= max_line) return line;
    var end = max_line;
    while (end > 0 and (line[end] & 0xC0) == 0x80) end -= 1;
    return std.fmt.allocPrint(arena, "{s}...", .{line[0..end]});
}

/// Severity of a line, read both as printed and without the compose, kubectl
/// and timestamp prefixes; the more severe reading wins. The error bucket is
/// wide on purpose: a line wrongly filed as an error is shown, a line wrongly
/// left out is not.
fn classify(line: []const u8) Kind {
    const raw = classifyBody(line);
    if (raw == .error_line) return raw;
    const stripped = classifyBody(stripPrefixes(line));
    if (stripped == .error_line or raw == .other) return stripped;
    return raw;
}

fn classifyBody(line: []const u8) Kind {
    if (isKlogError(line) or isServerErrorAccess(line)) return .error_line;
    inline for (.{
        "error",                  "fatal",     "panic",         "critical", "alert",              "emerg",     "severe",
        "exception",              "traceback", "fail",          "denied",   "refused",            "unable to", "cannot",
        "killed",                 "oom-kill",  "out of memory", "abort",    "segmentation fault", "segfault",  "core dumped",
        "segmentation violation", "sigsegv",
    }) |w| {
        if (std.ascii.indexOfIgnoreCase(line, w) != null) return .error_line;
    }
    inline for (.{ "warn", "notice", "deprecat" }) |w| {
        if (std.ascii.indexOfIgnoreCase(line, w) != null) return .warn_line;
    }
    return .other;
}

/// An access-log line whose request ended in a 5xx: `"POST /x HTTP/1.1" 500 21`.
fn isServerErrorAccess(line: []const u8) bool {
    const at = std.mem.indexOf(u8, line, "HTTP/") orelse return false;
    const quote = std.mem.indexOfScalarPos(u8, line, at, '"') orelse return false;
    const rest = line[quote + 1 ..];
    return rest.len >= 4 and rest[0] == ' ' and rest[1] == '5' and std.ascii.isDigit(rest[2]) and std.ascii.isDigit(rest[3]) and
        (rest.len == 4 or rest[4] == ' ');
}

/// The folding key: the line with the parts that vary per occurrence (a
/// timestamp, a UUID, a hex value, a number of four or more digits) replaced.
/// Short numbers stay, so `status 500` and `status 502` remain two lines.
fn normalise(arena: std.mem.Allocator, line: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < line.len) {
        const prev_word = i > 0 and isWord(line[i - 1]);
        if (!prev_word) {
            if (timestampLen(line[i..])) |n| {
                try out.appendSlice(arena, "<ts>");
                i += n;
                continue;
            }
            if (uuidLen(line[i..])) |n| {
                try out.appendSlice(arena, "<uuid>");
                i += n;
                continue;
            }
            if (hexLen(line[i..])) |n| {
                try out.appendSlice(arena, "<hex>");
                i += n;
                continue;
            }
            // `file.go:1042]` is a source line, not a varying count.
            if (std.ascii.isDigit(line[i]) and !(i > 0 and line[i - 1] == ':')) {
                var j = i;
                while (j < line.len and std.ascii.isDigit(line[j])) j += 1;
                if (j - i >= 4 and (j == line.len or !isWord(line[j]))) {
                    try out.appendSlice(arena, "<n>");
                    i = j;
                    continue;
                }
            }
        }
        try out.append(arena, line[i]);
        i += 1;
    }
    return std.mem.trim(u8, out.items, " \t");
}

fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn digitsAt(s: []const u8, at: usize, n: usize) bool {
    if (at + n > s.len) return false;
    for (s[at .. at + n]) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

/// `2026-11-30T12:34:56.789Z`, `2026/11/30 12:34:56,789`, `12:34:56.789`.
fn timestampLen(s: []const u8) ?usize {
    var i: usize = 0;
    if (digitsAt(s, 0, 4) and s.len > 10 and (s[4] == '-' or s[4] == '/') and digitsAt(s, 5, 2) and
        s[7] == s[4] and digitsAt(s, 8, 2) and (s[10] == 'T' or s[10] == ' '))
    {
        i = 11;
    }
    if (!(digitsAt(s, i, 2) and s.len > i + 7 and s[i + 2] == ':' and digitsAt(s, i + 3, 2) and s[i + 5] == ':' and digitsAt(s, i + 6, 2))) return null;
    i += 8;
    if (i < s.len and (s[i] == '.' or s[i] == ',')) {
        i += 1;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
    }
    if (i < s.len and s[i] == 'Z') {
        i += 1;
    } else if (i + 6 <= s.len and (s[i] == '+' or s[i] == '-') and digitsAt(s, i + 1, 2) and s[i + 3] == ':' and digitsAt(s, i + 4, 2)) {
        i += 6;
    }
    return i;
}

fn uuidLen(s: []const u8) ?usize {
    if (s.len < 36) return null;
    for (s[0..36], 0..) |c, k| {
        const dash = k == 8 or k == 13 or k == 18 or k == 23;
        if (dash) {
            if (c != '-') return null;
        } else if (!std.ascii.isHex(c)) return null;
    }
    return 36;
}

fn hexLen(s: []const u8) ?usize {
    if (s.len < 3 or s[0] != '0' or s[1] != 'x' or !std.ascii.isHex(s[2])) return null;
    var i: usize = 2;
    while (i < s.len and std.ascii.isHex(s[i])) i += 1;
    return i;
}

// ===========================================================================
// Tests (S8.8)
// ===========================================================================

const testing = std.testing;

fn build(arena: std.mem.Allocator, comptime head: []const u8, comptime n: usize, comptime line_fmt: []const u8) ![]const u8 {
    var b: std.ArrayList(u8) = .empty;
    try b.appendSlice(arena, head);
    var i: usize = 0;
    while (i < n) : (i += 1) try b.print(arena, line_fmt, .{ i, i * 7919 });
    return b.items;
}

test "S8.8 logs: repeated errors fold into one counted line and info lines are counted" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const body = try build(a.allocator(), "", 120, "2026-11-30T10:00:{d:0>2}Z INFO request {d} served in 12ms path=/health\n");
    const text = try std.fmt.allocPrint(a.allocator(), "{s}2026-11-30T10:01:00Z ERROR db: connection refused (attempt 10001)\n2026-11-30T10:01:05Z ERROR db: connection refused (attempt 10002)\n2026-11-30T10:01:09Z WARN slow query 2300ms\n", .{body});
    const got = (try run(a.allocator(), text)).?;
    try testing.expect(std.mem.indexOf(u8, got, "Log summary: 123 lines, 2 errors (1 unique), 1 warnings (1 unique), 120 other") != null);
    try testing.expect(std.mem.indexOf(u8, got, "[\u{d7}2] 2026-11-30T10:01:00Z ERROR db: connection refused (attempt 10001)") != null);
    try testing.expect(std.mem.indexOf(u8, got, "[\u{d7}1] 2026-11-30T10:01:09Z WARN slow query 2300ms") != null);
    try testing.expect(std.mem.indexOf(u8, got, "pass raw:true for the full log") != null);
    try testing.expect(got.len < text.len);
}

test "S8.8 logs: every unique error survives, distinct short numbers stay distinct" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    var b: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < 150) : (i += 1) try b.print(a.allocator(), "2026-11-30T10:00:00Z INFO tick {d} heartbeat ok and quiet for now\n", .{i});
    try b.appendSlice(a.allocator(), "ERROR upstream returned 500\nERROR upstream returned 502\nFATAL out of memory\n");
    const got = (try run(a.allocator(), b.items)).?;
    try testing.expect(std.mem.indexOf(u8, got, "upstream returned 500") != null);
    try testing.expect(std.mem.indexOf(u8, got, "upstream returned 502") != null);
    try testing.expect(std.mem.indexOf(u8, got, "FATAL out of memory") != null);
    try testing.expect(std.mem.indexOf(u8, got, "3 errors (3 unique)") != null);
}

test "S8.8 logs: the last lines are kept verbatim" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const body = try build(a.allocator(), "", 140, "2026-11-30T10:00:{d:0>2}Z INFO job {d} finished without any problem at all\n");
    const text = try std.fmt.allocPrint(a.allocator(), "{s}server listening on :8080\n", .{body});
    const got = (try run(a.allocator(), text)).?;
    try testing.expect(std.mem.indexOf(u8, got, "[last 5 lines]") != null);
    try testing.expect(std.mem.indexOf(u8, got, "  server listening on :8080\n") != null);
}

test "S8.8 logs: warnings beyond the shown ones are counted, not dropped" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    var b: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < 14) : (i += 1) try b.print(a.allocator(), "WARN distinct warning number {c} about thing {c}{c} here\n", .{ @as(u8, 'a') + @as(u8, @intCast(i)), @as(u8, 'a') + @as(u8, @intCast(i)), @as(u8, 'a') + @as(u8, @intCast(i)) });
    i = 0;
    while (i < 120) : (i += 1) try b.print(a.allocator(), "INFO ok {d}\n", .{i});
    const got = (try run(a.allocator(), b.items)).?;
    try testing.expect(std.mem.indexOf(u8, got, "14 warnings (14 unique)") != null);
    try testing.expect(std.mem.indexOf(u8, got, "... 4 more distinct warnings (4 lines) not shown") != null);
}

test "S8.8 logs: a short log, JSON logs and a summary that is not smaller pass through" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    // Below the line threshold.
    const short = try build(a.allocator(), "", 40, "2026-11-30T10:00:{d:0>2}Z INFO job {d} finished without any problem at all\n");
    try testing.expect((try run(a.allocator(), short)) == null);
    // One JSON object per line.
    const jl = try build(a.allocator(), "", 150, "{{\"level\":\"info\",\"n\":{d},\"m\":{d}}}\n");
    try testing.expect((try run(a.allocator(), jl)) == null);
    // One JSON string per line is data too, though it opens with neither `{` nor `[`.
    const strings = try build(a.allocator(), "", 150, "\"heartbeat {d} ok and quiet {d}\"\n");
    try testing.expect((try run(a.allocator(), strings)) == null);
    // Structured logs with a stray plain line still pass through on the first line.
    const mixed = try std.fmt.allocPrint(a.allocator(), "{s}plain line\n", .{jl});
    try testing.expect((try run(a.allocator(), mixed)) == null);
    // A log that is all distinct errors cannot be summarised smaller.
    const errs = try build(a.allocator(), "", 150, "ERROR distinct failure {d} reason {d}x\n");
    try testing.expect((try run(a.allocator(), errs)) == null);
}

test "S8.8 logs: normalise folds timestamps, uuids, hex and long numbers only" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const x = try normalise(a.allocator(), "2026-11-30T10:00:01.123Z req 8a1b2c3d-0000-4000-8000-0123456789ab at 0xdeadbeef took 12345 ms code 502");
    try testing.expectEqualStrings("<ts> req <uuid> at <hex> took <n> ms code 502", x);
    const y = try normalise(a.allocator(), "12:34:56,789 worker7 retry 3");
    try testing.expectEqualStrings("<ts> worker7 retry 3", y);
}

test "S8.8 logs: a crashed container keeps its klog line, stack frames and crash banner" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const body = try build(a.allocator(), "", 120, "2026-11-30T10:00:{d:0>2}Z INFO job {d} finished without any problem at all\n");
    const text = try std.fmt.allocPrint(a.allocator(), "{s}" ++
        "E1130 10:00:01.000000       1 main.go:40] unable to load config: open /etc/app/cfg.yaml: permission denied\n" ++
        "Exception in thread \"main\" java.lang.IllegalStateException: billing down\n" ++
        "\tat com.acme.Billing.charge(Billing.java:88)\n" ++
        "\tat com.acme.Main.main(Main.java:12)\n" ++
        "Segmentation fault (core dumped)\n", .{body});
    const got = (try run(a.allocator(), text)).?;
    try testing.expect(std.mem.indexOf(u8, got, "unable to load config: open /etc/app/cfg.yaml: permission denied") != null);
    try testing.expect(std.mem.indexOf(u8, got, "Exception in thread \"main\"") != null);
    try testing.expect(std.mem.indexOf(u8, got, "at com.acme.Billing.charge(Billing.java:88)") != null);
    try testing.expect(std.mem.indexOf(u8, got, "at com.acme.Main.main(Main.java:12)") != null);
    try testing.expect(std.mem.indexOf(u8, got, "Segmentation fault (core dumped)") != null);
    try testing.expect(std.mem.indexOf(u8, got, "3 errors (3 unique)") != null);
}

test "S8.8 logs: trace lines after an error are kept up to a cap and the rest is counted" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    var b: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < 120) : (i += 1) try b.print(a.allocator(), "INFO tick {d} heartbeat ok and quiet\n", .{i});
    try b.appendSlice(a.allocator(), "Traceback (most recent call last):\n");
    i = 0;
    while (i < 30) : (i += 1) try b.print(a.allocator(), "  File \"/app/m{d}.py\", line {d}, in f\n", .{ i, i });
    try b.appendSlice(a.allocator(), "ValueError: bad\n");
    const got = (try run(a.allocator(), b.items)).?;
    try testing.expect(std.mem.indexOf(u8, got, "File \"/app/m0.py\"") != null);
    try testing.expect(std.mem.indexOf(u8, got, "more trace lines not shown") != null);
    try testing.expect(std.mem.indexOf(u8, got, "ValueError: bad") != null);
}

test "S8.8 logs: the same error at different source lines stays two errors" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const body = try build(a.allocator(), "", 120, "2026-11-30T10:00:{d:0>2}Z INFO job {d} finished without any problem at all\n");
    const text = try std.fmt.allocPrint(a.allocator(), "{s}ERROR handler.go:1042] nil map write\nERROR handler.go:2210] nil map write\n", .{body});
    const got = (try run(a.allocator(), text)).?;
    try testing.expect(std.mem.indexOf(u8, got, "handler.go:1042]") != null);
    try testing.expect(std.mem.indexOf(u8, got, "handler.go:2210]") != null);
    try testing.expect(std.mem.indexOf(u8, got, "2 errors (2 unique)") != null);
}

test "S8.8 logs: access and connection failures without the word error are errors" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const body = try build(a.allocator(), "", 120, "2026-11-30T10:00:{d:0>2}Z INFO job {d} finished without any problem at all\n");
    const text = try std.fmt.allocPrint(a.allocator(), "{s}open /etc/app/cfg.yaml: permission denied\ndial tcp 10.0.0.1:5432: connection refused\n", .{body});
    const got = (try run(a.allocator(), text)).?;
    try testing.expect(std.mem.indexOf(u8, got, "2 errors (2 unique)") != null);
}

test "S8.8 logs: a klog error line is an error without any error keyword" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const body = try build(a.allocator(), "", 120, "2026-11-30T10:00:{d:0>2}Z INFO job {d} finished without any problem at all\n");
    const text = try std.fmt.allocPrint(a.allocator(), "{s}E1130 10:00:01.000000       1 main.go:40] reconcile loop exited\n", .{body});
    const got = (try run(a.allocator(), text)).?;
    try testing.expect(std.mem.indexOf(u8, got, "1 errors (1 unique)") != null);
    try testing.expect(std.mem.indexOf(u8, got, "reconcile loop exited") != null);
}

/// `n_before` INFO lines, `mid`, then `n_after` INFO lines, every line behind `prefix`.
fn prefixedLog(arena: std.mem.Allocator, prefix: []const u8, mid: []const []const u8) ![]const u8 {
    var b: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < 60) : (i += 1) try b.print(arena, "{s}INFO job {d} finished without any problem at all\n", .{ prefix, i });
    for (mid) |m| try b.print(arena, "{s}{s}\n", .{ prefix, m });
    while (i < 120) : (i += 1) try b.print(arena, "{s}INFO job {d} finished without any problem at all\n", .{ prefix, i });
    return b.items;
}

test "S8.8 logs: a klog error line behind a compose, kubectl or timestamp prefix is still an error" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const klog = "E1130 10:00:01.000000       1 main.go:40] reconcile loop exited";
    inline for (.{
        "api-1  | ",
        "web.v2_x-3 | ",
        "[pod/web-7d9f/app] ",
        "2026-11-30T10:00:01.123456789Z ",
        "api-1  | 2026-11-30T10:00:01.123456789Z ",
        "[pod/web-7d9f/app] 2026-11-30T10:00:01Z ",
    }) |prefix| {
        const text = try prefixedLog(a.allocator(), prefix, &.{klog});
        const got = (try run(a.allocator(), text)).?;
        try testing.expect(std.mem.indexOf(u8, got, "1 errors (1 unique)") != null);
        try testing.expect(std.mem.indexOf(u8, got, "reconcile loop exited") != null);
    }
}

test "S8.8 logs: stack frames behind a compose prefix stay under their error" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const text = try prefixedLog(a.allocator(), "api-1  | ", &.{
        "Exception in thread \"main\" java.lang.IllegalStateException: billing down",
        "    at com.acme.Billing.charge(Billing.java:88)",
        "    at com.acme.Main.main(Main.java:12)",
    });
    const got = (try run(a.allocator(), text)).?;
    try testing.expect(std.mem.indexOf(u8, got, "at com.acme.Billing.charge(Billing.java:88)") != null);
    try testing.expect(std.mem.indexOf(u8, got, "at com.acme.Main.main(Main.java:12)") != null);
    try testing.expect(std.mem.indexOf(u8, got, "2 trace lines") != null);
}

test "S8.8 logs: stripPrefixes peels each prefix and leaves other text alone" {
    try testing.expectEqualStrings("E1 x", stripPrefixes("api-1  | [pod/a/b] 2026-11-30T10:00:01Z E1 x"));
    try testing.expectEqualStrings("    at x", stripPrefixes("api-1  |     at x"));
    try testing.expectEqualStrings("ERROR a | b", stripPrefixes("ERROR a | b"));
    try testing.expectEqualStrings("12:00:01 hello", stripPrefixes("12:00:01 hello"));
}

test "S8.8 logs: a Go panic keeps its goroutine frames" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    var b: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < 60) : (i += 1) try b.print(a.allocator(), "INFO tick {d} heartbeat ok and quiet\n", .{i});
    try b.appendSlice(a.allocator(), "panic: runtime error: invalid memory address or nil pointer dereference\n" ++
        "[signal SIGSEGV: segmentation violation code=0x1 addr=0x0 pc=0x4a1b2c]\n" ++
        "\n" ++
        "goroutine 1 [running]:\n" ++
        "main.handler(0xc000010000)\n" ++
        "\t/src/main.go:88 +0x1c\n" ++
        "main.main()\n" ++
        "\t/src/main.go:20 +0x25\n" ++
        "created by main.start in goroutine 1\n" ++
        "\t/src/start.go:7 +0x9\n");
    while (i < 160) : (i += 1) try b.print(a.allocator(), "INFO tock {d} heartbeat ok and quiet\n", .{i});
    const got = (try run(a.allocator(), b.items)).?;
    try testing.expect(std.mem.indexOf(u8, got, "main.go:88") != null);
    try testing.expect(std.mem.indexOf(u8, got, "main.main()") != null);
    try testing.expect(std.mem.indexOf(u8, got, "/src/start.go:7") != null);
    try testing.expect(std.mem.indexOf(u8, got, "segmentation violation") != null);
}

test "S8.8 logs: a call-shaped line outside a Go trace is not a continuation" {
    try testing.expect(!isContinuation("main.main()", false));
    try testing.expect(isContinuation("main.main()", true));
    try testing.expect(isContinuation("created by main.start in goroutine 1", true));
    try testing.expect(!isContinuation("started worker (id 4)", true));
}

test "S8.8 logs: an access-log line with a 5xx status is an error" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    var b: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < 150) : (i += 1) {
        const status: u16 = if (i % 10 == 3) 500 else 200;
        try b.print(a.allocator(), "10.0.0.7 - - [30/Nov/2026:10:00:01 +0000] \"POST /api/pay HTTP/1.1\" {d} {d}\n", .{ status, 20 + i % 3 });
    }
    const got = (try run(a.allocator(), b.items)).?;
    try testing.expect(std.mem.indexOf(u8, got, "15 errors") != null);
    try testing.expect(std.mem.indexOf(u8, got, "HTTP/1.1\" 500 ") != null);
    try testing.expect(classify("\"GET /x HTTP/2.0\" 404 12") == .other);
    try testing.expect(classify("\"GET /x HTTP/1.1\" 503") == .error_line);
}

test "S8.8 logs: a summary with more lines than the log is not returned" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    var b: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < 6) : (i += 1) try b.print(a.allocator(), "INFO {d} {s}\n", .{ i, "x" ** 700 });
    i = 0;
    while (i < 250) : (i += 1) try b.print(a.allocator(), "ERROR e{d}\n", .{i});
    try testing.expect((try run(a.allocator(), b.items)) == null);
}

test "S8.8 logs: a Go panic keeps its frames behind every prefix, blank body line included" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    const prefixes = [_][]const u8{ "api-1  | ", "[pod/x/c] ", "2026-11-30T10:00:01.123456789Z " };
    const lines = [_][]const u8{
        "panic: runtime error: invalid memory address or nil pointer dereference",
        "[signal SIGSEGV: segmentation violation code=0x1 addr=0x0 pc=0x4a1b2c]",
        "",
        "goroutine 1 [running]:",
        "main.handler(0xc000010000)",
        "\t/src/main.go:88 +0x1c",
        "main.main()",
        "\t/src/main.go:20 +0x25",
    };
    for (prefixes) |p| {
        for ([_]bool{ false, true }) |trimmed| {
            var b: std.ArrayList(u8) = .empty;
            var i: usize = 0;
            while (i < 60) : (i += 1) try b.print(a.allocator(), "{s}INFO tick {d} heartbeat ok and quiet\n", .{ p, i });
            for (lines) |l| {
                const one = try std.fmt.allocPrint(a.allocator(), "{s}{s}", .{ p, l });
                try b.print(a.allocator(), "{s}\n", .{if (trimmed) std.mem.trimEnd(u8, one, " ") else one});
            }
            while (i < 160) : (i += 1) try b.print(a.allocator(), "{s}INFO tock {d} heartbeat ok and quiet\n", .{ p, i });
            const got = (try run(a.allocator(), b.items)).?;
            try testing.expect(std.mem.indexOf(u8, got, "main.go:88") != null);
            try testing.expect(std.mem.indexOf(u8, got, "main.main()") != null);
        }
    }
}

test "S8.8 logs: a Go frame with an error word stays in its trace" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    var b: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < 60) : (i += 1) try b.print(a.allocator(), "INFO tick {d} heartbeat ok and quiet\n", .{i});
    try b.appendSlice(a.allocator(), "http: panic serving 10.0.0.7:5123: runtime error: invalid memory address or nil pointer dereference\n" ++
        "goroutine 34 [running]:\n" ++
        "net/http.(*conn).serve.func1()\n" ++
        "\t/usr/local/go/src/net/http/server.go:1898 +0xbe\n" ++
        "panic({0x6b5f40?, 0x9c2b10?})\n" ++
        "\t/usr/local/go/src/runtime/panic.go:770 +0x132\n" ++
        "main.handler({0x7385e0, 0xc00012c000}, 0xc000128000)\n" ++
        "\t/app/main.go:42 +0x1a\n");
    while (i < 160) : (i += 1) try b.print(a.allocator(), "INFO tock {d} heartbeat ok and quiet\n", .{i});
    const got = (try run(a.allocator(), b.items)).?;
    try testing.expect(std.mem.indexOf(u8, got, "main.handler") != null);
    try testing.expect(std.mem.indexOf(u8, got, "/app/main.go:42") != null);
    try testing.expect(std.mem.indexOf(u8, got, "1 errors (1 unique)") != null);
}

test "S8.8 logs: compose-prefixed JSON records are structured logs and pass through" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    var b: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < 120) : (i += 1) try b.print(a.allocator(), "api-1  | {{\"level\":30,\"msg\":\"ok\",\"n\":{d}}}\n", .{i});
    try b.appendSlice(a.allocator(), "api-1  | {\"level\":50,\"msg\":\"connection reset by peer\"}\n");
    try testing.expect((try run(a.allocator(), b.items)) == null);
}

test "S8.8 logs: a JSON record interleaved after a plain first line passes the log through" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    var b: std.ArrayList(u8) = .empty;
    try b.appendSlice(a.allocator(), "api-1  | server started\n");
    var i: usize = 0;
    while (i < 120) : (i += 1) try b.print(a.allocator(), "api-1  | INFO tick {d} heartbeat ok and quiet\n", .{i});
    try b.appendSlice(a.allocator(), "worker-1  | {\"level\":50,\"msg\":\"connection reset by peer\"}\n");
    try testing.expect((try run(a.allocator(), b.items)) == null);
}

test "S8.8 logs: a call-shaped error line after a repeated Go panic is an error, not a frame" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    var b: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < 60) : (i += 1) try b.print(a.allocator(), "INFO tick {d} heartbeat ok and quiet\n", .{i});
    var k: usize = 0;
    while (k < 2) : (k += 1) try b.appendSlice(a.allocator(), "panic: boom\n\ngoroutine 1 [running]:\nmain.handler(0xc000010000)\n\t/app/main.go:42 +0x1a\n");
    try b.appendSlice(a.allocator(), "ERROR(database connection refused)\n");
    while (i < 160) : (i += 1) try b.print(a.allocator(), "INFO tock {d} heartbeat ok and quiet\n", .{i});
    const got = (try run(a.allocator(), b.items)).?;
    try testing.expect(std.mem.indexOf(u8, got, "3 errors (2 unique)") != null);
    try testing.expect(std.mem.indexOf(u8, got, "ERROR(database connection refused)") != null);
    try testing.expect(!goFrameBody("ERROR(database connection refused)"));
    try testing.expect(goFrameBody("net/http.(*conn).serve.func1()"));
    try testing.expect(goFrameBody("panic({0x6b5f40?, 0x9c2b10?})"));
}

test "S8.8 logs: an inlined Go frame without an offset stays in its trace" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    var b: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < 60) : (i += 1) try b.print(a.allocator(), "INFO tick {d} heartbeat ok and quiet\n", .{i});
    try b.appendSlice(a.allocator(), "panic: bad request\n\ngoroutine 1 [running]:\nmain.checkError(...)\n\t/app/errors.go:18\n" ++
        "main.handler(0xc000128000)\n\t/app/main.go:42 +0x1a\nmain.main()\n\t/app/main.go:10 +0x25\n");
    while (i < 160) : (i += 1) try b.print(a.allocator(), "INFO tock {d} heartbeat ok and quiet\n", .{i});
    const got = (try run(a.allocator(), b.items)).?;
    try testing.expect(std.mem.indexOf(u8, got, "1 errors (1 unique)") != null);
    try testing.expect(std.mem.indexOf(u8, got, "/app/main.go:42") != null);
}

test "S8.8 logs: a prefixed line whose body is blank but whose text says FAILED is counted" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    var b: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < 120) : (i += 1) try b.print(a.allocator(), "INFO tick {d} heartbeat ok and quiet\n", .{i});
    try b.appendSlice(a.allocator(), "migration_0042 | FAILED |\n");
    while (i < 125) : (i += 1) try b.print(a.allocator(), "INFO tock {d} heartbeat ok and quiet\n", .{i});
    const got = (try run(a.allocator(), b.items)).?;
    try testing.expect(std.mem.indexOf(u8, got, "1 errors (1 unique)") != null);
    try testing.expect(std.mem.indexOf(u8, got, "migration_0042 | FAILED |") != null);
}

test "S8.8 logs: blank and prefix-only lines do not count toward the 100-line minimum" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    var b: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < 60) : (i += 1) try b.print(a.allocator(), "api-1  | INFO tick {d} heartbeat ok and quiet\napi-1  | \n", .{i});
    try testing.expect((try run(a.allocator(), b.items)) == null);
}
