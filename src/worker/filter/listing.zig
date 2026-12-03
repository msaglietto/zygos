//! Directory-listing filter (S8.3, docs/specs/filter.md).
//!
//! `ls -la` spends most of its bytes on permission bits, owner, group, size
//! and timestamp — none of which the agent asked for. It asked *what is in
//! this directory*. ztk's lesson here is the one worth repeating: compress
//! the metadata, never the names. A listing filter that hides paths has
//! destroyed the reason the command was run.

const std = @import("std");
const guard = @import("guard.zig");

/// Cap on names kept before eliding the tail; a 4000-entry `find` is not
/// something the model can act on in one go, but the first slice plus an
/// honest count is.
const max_names: usize = 200;

pub fn run(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]const u8 {
    return filter(arena, text, false);
}

/// `wc` and `du`: a closing `total` line is the answer the command was run
/// for and rides outside the entry cap. Only these two commands print one; in
/// a `find` it would be a file named `123 total`.
pub fn runWithTotal(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]const u8 {
    return filter(arena, text, true);
}

/// A diagnostic from the tool itself: `find: ...`, `/usr/bin/find: ...` (GNU
/// tools print argv[0] as written), `gls: ...`, or tree's inline
/// `[error opening dir]`.
fn isToolDiagnostic(line: []const u8) bool {
    const t = std.mem.trimStart(u8, line, " \t");
    if (std.mem.indexOf(u8, t, "[error opening dir]") != null) return true;
    const colon = std.mem.indexOf(u8, t, ": ") orelse return false;
    const head = t[0..colon];
    if (std.mem.indexOfScalar(u8, head, ' ') != null) return false;
    const name = std.fs.path.basename(head);
    inline for (.{ "find", "ls", "gfind", "gls", "tree" }) |w| {
        if (std.mem.eql(u8, name, w)) return true;
    }
    return false;
}

fn filter(arena: std.mem.Allocator, text: []const u8, promote_total: bool) error{OutOfMemory}!?[]const u8 {
    if (guard.shouldSkipOrErrored(text)) return null;
    // `2>&1` mixes the tool's own diagnostics into the entries; one of them
    // could be counted as a name and dropped past the cap. Show it all.
    {
        var d = guard.lines(text);
        while (d.next()) |line| {
            if (isToolDiagnostic(line)) return null;
        }
    }

    var out: std.ArrayList(u8) = .empty;
    var kept: usize = 0;
    var elided: usize = 0;
    var stripped: usize = 0;
    // A closing `total` line (`wc -l *`, `du -c`) is the answer the command
    // was run for; it rides outside the entry cap, after the marker.
    const tail_total = if (promote_total) trailingTotal(text) else null;
    var held_total: ?[]const u8 = null;
    var it = guard.lines(text);
    while (it.next()) |line| {
        const t = std.mem.trim(u8, line, " \t\r");
        if (t.len == 0) continue;
        // `ls -l` header.
        if (std.mem.startsWith(u8, t, "total ")) {
            stripped += 1;
            continue;
        }
        if (kept >= max_names) {
            if (tail_total) |tt| {
                if (t.ptr == tt.ptr) {
                    held_total = t;
                    continue;
                }
            }
            elided += 1;
            continue;
        }
        const name = if (longFormName(t)) |n| blk: {
            stripped += 1;
            break :blk n;
        } else t;
        try out.appendSlice(arena, name);
        try out.append(arena, '\n');
        kept += 1;
    }
    if (stripped == 0 and elided == 0) return null;

    if (elided > 0) {
        try out.appendSlice(arena, try guard.marker(
            arena,
            "listing: {d} more entries not shown ({d} total)",
            .{ elided, kept + elided },
        ));
    } else {
        try out.appendSlice(arena, try guard.marker(
            arena,
            "listing: {d} entries, metadata columns dropped",
            .{kept},
        ));
    }
    try out.append(arena, '\n');
    if (held_total) |tt| {
        try out.appendSlice(arena, tt);
        try out.append(arena, '\n');
    }
    return guard.keepIfSmaller(text, out.items);
}

/// The last non-blank line (trimmed) when its last whitespace-separated
/// token is `total` and its first is a count or size (`wc`: `123`; `du`:
/// `4.0M`); null otherwise. A `find` path that ends in `total` is an entry.
fn trailingTotal(text: []const u8) ?[]const u8 {
    var last: ?[]const u8 = null;
    var it = guard.lines(text);
    while (it.next()) |line| {
        const t = std.mem.trim(u8, line, " \t\r");
        if (t.len != 0) last = t;
    }
    const t = last orelse return null;
    var toks = std.mem.tokenizeAny(u8, t, " \t");
    const first = toks.next() orelse return null;
    var tok = first;
    while (toks.next()) |x| tok = x;
    if (!std.mem.eql(u8, tok, "total") or !isCountOrSize(first)) return null;
    return t;
}

/// `123`, `4.0`, `4.0M`, `12K`: digits, optional fraction, optional unit.
fn isCountOrSize(tok: []const u8) bool {
    var end = tok.len;
    if (end > 1 and std.mem.indexOfScalar(u8, "KMGTPB", tok[end - 1]) != null) end -= 1;
    const num = tok[0..end];
    if (num.len == 0 or !std.ascii.isDigit(num[0])) return false;
    var dots: usize = 0;
    for (num) |c| {
        if (c == '.') dots += 1 else if (!std.ascii.isDigit(c)) return false;
    }
    return dots <= 1;
}

/// Recognize an `ls -l` row and return just the name column. Conservative:
/// anything that does not match the shape is returned as-is, unmodified.
///
///   -rw-r--r--  1 user  staff   1234 Aug  5 12:00 name.zig
///   drwxr-xr-x  4 user  staff    128 Aug  5 12:00 subdir
fn longFormName(t: []const u8) ?[]const u8 {
    if (t.len < 11) return null;
    switch (t[0]) {
        '-', 'd', 'l', 'c', 'b', 'p', 's' => {},
        else => return null,
    }
    for (t[1..10]) |c| switch (c) {
        'r', 'w', 'x', 's', 'S', 't', 'T', '-' => {},
        else => return null,
    };
    // Columns: perms, links, owner, group, size, month, day, time, name.
    var it = std.mem.tokenizeAny(u8, t, " \t");
    var cols: usize = 0;
    while (it.next()) |_| {
        cols += 1;
        if (cols == 8) break;
    }
    if (cols < 8) return null;
    const rest = std.mem.trim(u8, it.rest(), " \t");
    return if (rest.len == 0) null else rest;
}

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;

const ls_fixture =
    \\total 96
    \\drwxr-xr-x  12 msaglietto  staff    384 Aug  5 12:00 .
    \\drwxr-xr-x   8 msaglietto  staff    256 Aug  1 09:10 ..
    \\-rw-r--r--   1 msaglietto  staff   1024 Aug  5 12:00 actor.zig
    \\-rw-r--r--   1 msaglietto  staff   2048 Aug  5 12:00 catalog.zig
    \\-rw-r--r--   1 msaglietto  staff   4096 Aug  5 12:00 protocol.zig
    \\drwxr-xr-x   3 msaglietto  staff     96 Aug  5 12:00 subdir
    \\
;

test "S8.3 listing: names survive, metadata columns do not" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const got = (try run(arena, ls_fixture)).?;
    // Every name is still there — the whole point of the command.
    try testing.expect(std.mem.indexOf(u8, got, "actor.zig") != null);
    try testing.expect(std.mem.indexOf(u8, got, "catalog.zig") != null);
    try testing.expect(std.mem.indexOf(u8, got, "protocol.zig") != null);
    try testing.expect(std.mem.indexOf(u8, got, "subdir") != null);
    // Metadata is gone.
    try testing.expect(std.mem.indexOf(u8, got, "drwxr-xr-x") == null);
    try testing.expect(std.mem.indexOf(u8, got, "msaglietto") == null);
    try testing.expect(std.mem.indexOf(u8, got, "total 96") == null);
    try testing.expect(std.mem.indexOf(u8, got, "Aug  5") == null);
    try testing.expect(got.len < ls_fixture.len / 2);
}

test "S8.3 listing: plain find output has nothing to strip" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const find_out = "src/kernel/actor.zig\nsrc/kernel/catalog.zig\nsrc/worker/turn.zig\n" ++
        "src/worker/trim.zig\nsrc/net/ws.zig\n";
    try testing.expect(try run(arena, find_out) == null);
}

test "S8.3 listing: huge listing keeps a bounded head and counts the rest" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var buf: std.ArrayList(u8) = .empty;
    for (0..500) |i| {
        const line = try std.fmt.allocPrint(arena, "src/generated/file_{d}.zig\n", .{i});
        try buf.appendSlice(arena, line);
    }
    const got = (try run(arena, buf.items)).?;
    try testing.expect(std.mem.indexOf(u8, got, "file_0.zig") != null);
    try testing.expect(std.mem.indexOf(u8, got, "file_199.zig") != null);
    try testing.expect(std.mem.indexOf(u8, got, "file_400.zig") == null);
    try testing.expect(std.mem.indexOf(u8, got, "300 more entries not shown (500 total)") != null);
}

test "listing: trailing wc total survives the cap" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var buf: std.ArrayList(u8) = .empty;
    for (0..250) |i| {
        try buf.appendSlice(arena, try std.fmt.allocPrint(arena, "{d:>7} src/gen/file_{d}.zig\n", .{ 100 + i, i }));
    }
    try buf.appendSlice(arena, "  12345 total\n");
    const got = (try runWithTotal(arena, buf.items)).?;
    try testing.expect(std.mem.indexOf(u8, got, "file_0.zig") != null);
    try testing.expect(std.mem.indexOf(u8, got, "file_240.zig") == null);
    try testing.expect(std.mem.indexOf(u8, got, "50 more entries not shown (250 total)") != null);
    // Total is kept, after the marker, as the final line.
    const marker_at = std.mem.indexOf(u8, got, "more entries not shown").?;
    const total_at = std.mem.indexOf(u8, got, "12345 total").?;
    try testing.expect(total_at > marker_at);
    try testing.expect(std.mem.endsWith(u8, got, "12345 total\n"));
}

test "listing: du -c total survives the cap" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var buf: std.ArrayList(u8) = .empty;
    for (0..300) |i| {
        try buf.appendSlice(arena, try std.fmt.allocPrint(arena, "4.0K\tsrc/gen/file_{d}.zig\n", .{i}));
    }
    try buf.appendSlice(arena, "4.0M\ttotal\n");
    const got = (try runWithTotal(arena, buf.items)).?;
    try testing.expect(std.mem.indexOf(u8, got, "100 more entries not shown (300 total)") != null);
    try testing.expect(std.mem.endsWith(u8, got, "4.0M\ttotal\n"));
}

test "listing: a total line that is not last gets no special treatment" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var buf: std.ArrayList(u8) = .empty;
    for (0..250) |i| {
        try buf.appendSlice(arena, try std.fmt.allocPrint(arena, "src/gen/file_{d}.zig\n", .{i}));
        if (i == 220) try buf.appendSlice(arena, "  999 total\n");
    }
    const got = (try run(arena, buf.items)).?;
    // Mid-listing "total" is past the cap: elided and counted like any entry.
    try testing.expect(std.mem.indexOf(u8, got, "999 total") == null);
    try testing.expect(std.mem.indexOf(u8, got, "51 more entries not shown (251 total)") != null);
}

test "a find path ending in total is not promoted" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var buf: std.ArrayList(u8) = .empty;
    for (0..249) |i| {
        try buf.appendSlice(arena, try std.fmt.allocPrint(arena, "./src/gen/file_{d}.zig\n", .{i}));
    }
    try buf.appendSlice(arena, "./src/monthly total\n");
    const got = (try run(arena, buf.items)).?;
    // An ordinary entry: counted and elided like any other, not held back.
    try testing.expect(std.mem.indexOf(u8, got, "50 more entries not shown (250 total)") != null);
    try testing.expect(std.mem.indexOf(u8, got, "monthly total") == null);
}

test "S8.3 listing: error output passes through untouched" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const errored = "ls: error: cannot access 'nope'\n" ++
        "total 8\n-rw-r--r--  1 u  g  1 Aug  5 12:00 a\n" ++ ("pad-line-here\n" ** 8);
    try testing.expect(try run(arena, errored) == null);
}

test "S8.3 listing: no leaks over repeated filtering" {
    for (0..50) |_| {
        var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        _ = try run(arena, ls_fixture);
    }
}

test "find path named like a total is not promoted" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var buf: std.ArrayList(u8) = .empty;
    for (0..249) |i| {
        try buf.appendSlice(arena, try std.fmt.allocPrint(arena, "./src/gen/file_{d}.zig\n", .{i}));
    }
    try buf.appendSlice(arena, "123 total\n");
    const got = (try run(arena, buf.items)).?;
    try testing.expect(std.mem.indexOf(u8, got, "50 more entries not shown (250 total)") != null);
    try testing.expect(std.mem.indexOf(u8, got, "123 total") == null);
    // The same bytes through the wc/du variant are the command's total.
    const with = (try runWithTotal(arena, buf.items)).?;
    try testing.expect(std.mem.endsWith(u8, with, "123 total\n"));
}

test "S8.3 listing: a find, ls or tree diagnostic line passes the listing through" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    inline for (.{ "find: /nope: No such file or directory", "ls: cannot access 'x': No such file or directory", "tree: /nope: error opening dir" }) |diag| {
        var b: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < 300) : (i += 1) try b.print(a.allocator(), "./src/file{d}.zig\n", .{i});
        try b.appendSlice(a.allocator(), diag ++ "\n");
        try testing.expect((try run(a.allocator(), b.items)) == null);
        try testing.expect((try runWithTotal(a.allocator(), b.items)) == null);
    }
}

test "S8.3 listing: a path-qualified GNU diagnostic or tree's inline error passes the listing through" {
    var a = std.heap.ArenaAllocator.init(testing.allocator);
    defer a.deinit();
    inline for (.{ "/usr/bin/find: '/nope': No such file or directory", "gls: cannot access 'x'", "./gfind: 'y': Permission denied", "\u{2514}\u{2500}\u{2500} secret [error opening dir]" }) |diag| {
        var b: std.ArrayList(u8) = .empty;
        var i: usize = 0;
        while (i < 300) : (i += 1) try b.print(a.allocator(), "./src/file{d}.zig\n", .{i});
        try b.appendSlice(a.allocator(), diag ++ "\n");
        try testing.expect((try run(a.allocator(), b.items)) == null);
    }
}
