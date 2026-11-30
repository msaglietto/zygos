//! Raw-output recall store (docs/specs/output-recall.md). The trim worker
//! keeps the text the seam shortened, in memory, so the model can ask for it
//! back by id instead of re-running the command. Pure data: no bus, no
//! locking (the owner serializes access), allocator passed in.

const std = @import("std");

/// Total bytes held, entries held, and the largest single entry. Past any of
/// them the oldest entries go first (FIFO); an entry over `max_entry_bytes`
/// is not stored at all, so the model is never handed an id that cannot be
/// recalled.
pub const max_total_bytes: usize = 32 * 1024 * 1024;
pub const max_entries: usize = 256;
pub const max_entry_bytes: usize = 8 * 1024 * 1024;

/// A recall reply stops adding lines past this many bytes and says where to
/// resume, so one recall cannot flood the context it was meant to serve.
pub const reply_cap_bytes: usize = 256 * 1024;
pub const default_limit: usize = 2000;

pub const Store = struct {
    entries: std.ArrayList(Entry) = .empty,
    total_bytes: usize = 0,
    /// The next id's number. Ids are never reused within a run.
    next_seq: u64 = 1,

    const Entry = struct { seq: u64, text: []u8 };

    pub fn deinit(self: *Store, gpa: std.mem.Allocator) void {
        for (self.entries.items) |e| gpa.free(e.text);
        self.entries.deinit(gpa);
        self.* = .{};
    }

    /// Copy `text` in and return its sequence number; null when it is over
    /// the per-entry cap. Evicts the oldest entries to stay inside the caps.
    pub fn put(self: *Store, gpa: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?u64 {
        if (text.len > max_entry_bytes) return null;
        const copy = try gpa.dupe(u8, text);
        errdefer gpa.free(copy);
        try self.entries.ensureUnusedCapacity(gpa, 1);
        while (self.entries.items.len > 0 and
            (self.entries.items.len >= max_entries or self.total_bytes + copy.len > max_total_bytes))
        {
            const old = self.entries.orderedRemove(0);
            self.total_bytes -= old.text.len;
            gpa.free(old.text);
        }
        const seq = self.next_seq;
        self.next_seq += 1;
        self.entries.appendAssumeCapacity(.{ .seq = seq, .text = copy });
        self.total_bytes += copy.len;
        return seq;
    }

    /// Drop an entry whose id never reached the model.
    pub fn remove(self: *Store, gpa: std.mem.Allocator, seq: u64) void {
        for (self.entries.items, 0..) |e, i| {
            if (e.seq != seq) continue;
            _ = self.entries.orderedRemove(i);
            self.total_bytes -= e.text.len;
            gpa.free(e.text);
            return;
        }
    }

    pub fn get(self: *const Store, seq: u64) ?[]const u8 {
        for (self.entries.items) |e| if (e.seq == seq) return e.text;
        return null;
    }
};

/// The id the model sees: `r<seq>`.
pub fn formatId(arena: std.mem.Allocator, seq: u64) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "r{d}", .{seq});
}

/// The sequence number behind an id, or null when it is not one of ours.
pub fn parseId(id: []const u8) ?u64 {
    if (id.len < 2 or id[0] != 'r') return null;
    return std.fmt.parseInt(u64, id[1..], 10) catch null;
}

pub const Window = struct {
    /// 1-based line to start from.
    offset: usize = 1,
    limit: usize = default_limit,
    /// Plain substring: only lines containing it are returned.
    grep: ?[]const u8 = null,
};

/// Numbered lines of `text` (`<n>\t<line>`, the original line numbers, also
/// under `grep`), at most `win.limit` of them and `reply_cap_bytes`, with a
/// trailing note naming the offset to continue from when more remain.
pub fn render(arena: std.mem.Allocator, id: []const u8, text: []const u8, win: Window) error{OutOfMemory}![]const u8 {
    const body = std.mem.trimEnd(u8, text, "\n");
    var total: usize = 0;
    if (text.len > 0) total = std.mem.count(u8, body, "\n") + 1;
    if (win.offset > total) {
        return std.fmt.allocPrint(arena, "output_recall {s}: {d} lines stored; offset {d} is past the end", .{ id, total, win.offset });
    }

    var out: std.ArrayList(u8) = .empty;
    var shown: usize = 0;
    var next: ?usize = null; // line number to resume from
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |line| {
        n += 1;
        if (n < win.offset) continue;
        if (win.grep) |g| if (std.mem.indexOf(u8, line, g) == null) continue;
        if (shown >= win.limit or (shown > 0 and out.items.len + line.len + 16 > reply_cap_bytes)) {
            next = n;
            break;
        }
        // One line alone can exceed the cap (minified output): cut it, say so.
        const room = reply_cap_bytes -| 16;
        const cut = line.len > room and shown == 0;
        try out.print(arena, "{d}\t{s}{s}\n", .{ n, if (cut) line[0..room] else line, if (cut) " [line cut]" else "" });
        shown += 1;
    }
    if (shown == 0) {
        return std.fmt.allocPrint(arena, "output_recall {s}: no line matches {f} from line {d} ({d} lines stored)", .{
            id, std.json.fmt(win.grep orelse "", .{}), win.offset, total,
        });
    }
    if (next) |nx| {
        try out.print(arena, "[... output_recall {s}: more lines remain; continue with offset={d} ...]", .{ id, nx });
    }
    return out.items;
}

// ===========================================================================
// Tests (docs/specs/output-recall.md)
// ===========================================================================

const testing = std.testing;

test "store: put assigns increasing ids and get returns a copy" {
    var s: Store = .{};
    defer s.deinit(testing.allocator);
    const a = (try s.put(testing.allocator, "alpha")).?;
    const b = (try s.put(testing.allocator, "beta")).?;
    try testing.expect(b > a);
    try testing.expectEqualStrings("alpha", s.get(a).?);
    try testing.expectEqualStrings("beta", s.get(b).?);
    try testing.expect(s.get(b + 1) == null);
}

test "store: the 257th entry evicts the oldest, FIFO" {
    var s: Store = .{};
    defer s.deinit(testing.allocator);
    const first = (try s.put(testing.allocator, "first")).?;
    for (1..max_entries) |_| _ = try s.put(testing.allocator, "x");
    try testing.expectEqual(max_entries, s.entries.items.len);
    try testing.expect(s.get(first) != null);
    const last = (try s.put(testing.allocator, "newest")).?;
    try testing.expectEqual(max_entries, s.entries.items.len);
    try testing.expect(s.get(first) == null);
    try testing.expectEqualStrings("newest", s.get(last).?);
}

test "store: the byte cap evicts oldest entries until the new one fits" {
    var s: Store = .{};
    defer s.deinit(testing.allocator);
    const chunk = try testing.allocator.alloc(u8, max_entry_bytes);
    defer testing.allocator.free(chunk);
    @memset(chunk, 'a');
    var ids: [5]u64 = undefined;
    for (&ids) |*id| id.* = (try s.put(testing.allocator, chunk)).?;
    // Four 8 MiB entries fill the 32 MiB cap; the fifth pushes the first out.
    try testing.expect(s.get(ids[0]) == null);
    try testing.expect(s.get(ids[1]) != null);
    try testing.expect(s.get(ids[4]) != null);
    try testing.expect(s.total_bytes <= max_total_bytes);
}

test "store: an entry over the per-entry cap is not stored" {
    var s: Store = .{};
    defer s.deinit(testing.allocator);
    const big = try testing.allocator.alloc(u8, max_entry_bytes + 1);
    defer testing.allocator.free(big);
    @memset(big, 'a');
    try testing.expect((try s.put(testing.allocator, big)) == null);
    try testing.expectEqual(@as(usize, 0), s.entries.items.len);
    try testing.expectEqual(@as(u64, 1), s.next_seq);
}

test "store: remove drops one entry and its bytes" {
    var s: Store = .{};
    defer s.deinit(testing.allocator);
    const a = (try s.put(testing.allocator, "abc")).?;
    const b = (try s.put(testing.allocator, "de")).?;
    s.remove(testing.allocator, a);
    try testing.expect(s.get(a) == null);
    try testing.expectEqualStrings("de", s.get(b).?);
    try testing.expectEqual(@as(usize, 2), s.total_bytes);
}

test "ids: format and parse round-trip; foreign strings do not parse" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const id = try formatId(arena_state.allocator(), 42);
    try testing.expectEqualStrings("r42", id);
    try testing.expectEqual(@as(?u64, 42), parseId(id));
    for ([_][]const u8{ "", "r", "42", "x42", "r-1", "r4x", "r 4" }) |bad| try testing.expect(parseId(bad) == null);
}

test "render: numbered lines, default window covers a short output with no note" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const out = try render(arena_state.allocator(), "r1", "one\ntwo\nthree\n", .{});
    try testing.expectEqualStrings("1\tone\n2\ttwo\n3\tthree\n", out);
}

test "render: offset and limit window the lines and the note names where to resume" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const out = try render(arena_state.allocator(), "r1", "a\nb\nc\nd\ne\n", .{ .offset = 2, .limit = 2 });
    try testing.expectEqualStrings(
        "2\tb\n3\tc\n[... output_recall r1: more lines remain; continue with offset=4 ...]",
        out,
    );
}

test "render: grep keeps original line numbers and plain-substring semantics" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const out = try render(arena, "r1", "ok\nfoo.*bar\nok\nfoo.*bar again\n", .{ .grep = "foo.*bar" });
    try testing.expectEqualStrings("2\tfoo.*bar\n4\tfoo.*bar again\n", out);
    const none = try render(arena, "r1", "ok\nok\n", .{ .grep = "zzz" });
    try testing.expect(std.mem.indexOf(u8, none, "no line matches") != null);
}

test "render: offset past the end says so" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const out = try render(arena_state.allocator(), "r1", "a\nb\n", .{ .offset = 3 });
    try testing.expect(std.mem.indexOf(u8, out, "2 lines stored; offset 3 is past the end") != null);
}

test "render: the byte cap stops before the limit and says where to resume" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var text: std.ArrayList(u8) = .empty;
    for (0..1000) |_| try text.appendSlice(arena, "x" ** 999 ++ "\n");
    const out = try render(arena, "r1", text.items, .{});
    try testing.expect(out.len <= reply_cap_bytes + 128);
    try testing.expect(std.mem.indexOf(u8, out, "more lines remain; continue with offset=") != null);
}

test "render: one line over the cap is cut, not dropped" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const huge = try arena.alloc(u8, reply_cap_bytes * 2);
    @memset(huge, 'y');
    const out = try render(arena, "r1", huge, .{});
    try testing.expect(out.len <= reply_cap_bytes + 64);
    try testing.expect(std.mem.indexOf(u8, out, "[line cut]") != null);
}
