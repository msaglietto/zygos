//! History compression for one turn (docs/specs/turn.md). Each model step
//! re-sends the whole transcript, so old tool results are the bulk of the
//! input bill. When the transcript crosses `Config.high_water`, the oldest
//! eligible tool results are replaced by a head+tail preview and a marker
//! naming `output_recall`, until the transcript is under `Config.low_water`.
//! The full text is put in the recall store first (through a `Stasher`), so
//! nothing is lost.
//!
//! Invariants (each has a test): only the *content* of a `tool_result` block
//! changes; no message or block is added, removed or reordered; the task
//! text, assistant messages, tool calls and error results are never touched
//! (they are not parts); the last `keep_steps` steps' results stay whole; a
//! compressed block is stored once and its bytes never change again, so the
//! provider's cached prefix stays valid between jumps. No model is involved.

const std = @import("std");
const req_mod = @import("req.zig");
const jsonx = @import("../jsonx.zig");
const nesting = @import("../../kernel/nesting.zig");

/// Defaults: 400 KiB is about 100k tokens; the jump lands at 200 KiB.
pub const Config = struct {
    high_water: usize = 400 * 1024,
    low_water: usize = 200 * 1024,
    /// The results of this many latest steps stay whole.
    keep_steps: usize = 3,
};

/// A "too long" rejection never keeps more than this many latest steps whole.
pub const hard_keep_steps: usize = 3;
/// Results shorter than this are left alone: a preview would not pay.
pub const min_result_bytes: usize = 2048;
pub const preview_lines: usize = 10;
/// A line longer than this is cut inside the preview.
pub const max_line_bytes: usize = 240;
/// Previews of text with few lines keep this many bytes at each end.
pub const edge_bytes: usize = 1024;

/// One block of a user message (a tool result, or the steering text that may
/// ride beside them).
pub const Part = struct {
    /// The block's JSON, exactly as sent.
    raw: []const u8,
    tool_use_id: []const u8 = "",
    /// The tool result's text. Only read for an eligible part.
    content: []const u8 = "",
    /// False for an error result and for steering text.
    eligible: bool = false,
    /// The recall id the trim seam attached to this very result (the seam
    /// told the turn; it is not read back out of `content`, which may itself
    /// quote one), and the size of the text that id returns.
    recall_id: ?[]const u8 = null,
    full_bytes: usize = 0,
    state: State = .whole,

    pub const State = enum { whole, compressed, skipped };
};

/// The parts of one step's user message, which sits at `msg_index`.
pub const Batch = struct {
    msg_index: usize,
    parts: []Part,
};

/// Where the full text goes: returns the recall id, or null when it cannot
/// be stored (recall off, entry too large, store unreachable).
pub const Stasher = struct {
    ctx: *anyopaque,
    stashFn: *const fn (ctx: *anyopaque, arena: std.mem.Allocator, content: []const u8) ?[]const u8,

    fn stash(self: Stasher, arena: std.mem.Allocator, content: []const u8) ?[]const u8 {
        return self.stashFn(self.ctx, arena, content);
    }
};

pub const History = struct {
    batches: std.ArrayList(Batch) = .empty,
    /// The size past which the next jump may happen. A jump that cannot reach
    /// the low-water mark (bulk the rule never touches: error results, the
    /// kept steps) would otherwise rewrite one more block on every step and
    /// break the provider's cached prefix each time.
    next_at: usize = 0,

    pub fn add(self: *History, arena: std.mem.Allocator, msg_index: usize, parts: []Part) error{OutOfMemory}!void {
        try self.batches.append(arena, .{ .msg_index = msg_index, .parts = parts });
    }

    /// Adds a text block to the user message at `msg_index` when this history
    /// holds its parts, and returns that message re-rendered. Null when the
    /// message is not one of the step messages tracked here.
    pub fn appendText(self: *History, arena: std.mem.Allocator, msg_index: usize, raw: []const u8) error{OutOfMemory}!?[]const u8 {
        for (self.batches.items) |*b| {
            if (b.msg_index != msg_index) continue;
            const grown = try arena.alloc(Part, b.parts.len + 1);
            @memcpy(grown[0..b.parts.len], b.parts);
            grown[b.parts.len] = .{ .raw = raw };
            b.parts = grown;
            return try message(arena, b.parts);
        }
        return null;
    }

    /// The bytes the provider request spends on the transcript.
    pub fn size(transcript: []const []const u8) usize {
        var n: usize = 0;
        for (transcript) |m| n += m.len + 1;
        return n;
    }

    /// The turn's entry point, called before each step: a jump only when the
    /// transcript is over the high-water mark and over the point the last jump
    /// set. After a jump that reached `low_water` the next one waits for the
    /// high-water mark again; after one that could not, it waits for the
    /// transcript to grow by the jump's own distance (`high - low`).
    pub fn maybeShrink(
        self: *History,
        arena: std.mem.Allocator,
        transcript: *std.ArrayList([]const u8),
        stasher: Stasher,
        cfg: Config,
    ) error{OutOfMemory}!usize {
        if (size(transcript.items) <= @max(cfg.high_water, self.next_at)) return 0;
        const saved = try self.shrink(arena, transcript, stasher, cfg.low_water, cfg.keep_steps);
        self.next_at = size(transcript.items) + (cfg.high_water -| cfg.low_water);
        return saved;
    }

    /// The endpoint refused the request as too long: shorten every eligible
    /// old result outside the last `keep` steps, whatever the marks say.
    pub fn shrinkTooLong(
        self: *History,
        arena: std.mem.Allocator,
        transcript: *std.ArrayList([]const u8),
        stasher: Stasher,
        keep: usize,
    ) error{OutOfMemory}!usize {
        const saved = try self.shrink(arena, transcript, stasher, 0, keep);
        // The transcript is far under any earlier jump's wait point now; the
        // normal high-water mark governs again.
        if (saved > 0) self.next_at = 0;
        return saved;
    }

    /// Compress eligible results, oldest first, outside the last `keep`
    /// steps, until the transcript is at most `target` bytes. Returns the
    /// bytes saved (0 when nothing could be shortened). Never called to
    /// "trim a little": the caller only runs it past the high-water mark.
    pub fn shrink(
        self: *History,
        arena: std.mem.Allocator,
        transcript: *std.ArrayList([]const u8),
        stasher: Stasher,
        target: usize,
        keep: usize,
    ) error{OutOfMemory}!usize {
        var total = size(transcript.items);
        const start_total = total;
        if (total <= target) return 0;
        const reach = if (self.batches.items.len > keep) self.batches.items.len - keep else 0;
        for (self.batches.items[0..reach]) |b| {
            for (b.parts) |*p| {
                if (total <= target) return start_total - total;
                if (!p.eligible or p.state != .whole or p.content.len < min_result_bytes) continue;
                // A tool's envelope (`{"exit_code":0,"output":"..."}`) keeps its
                // shape: only the text inside is cut, and that text (decoded,
                // so recall numbers real lines) is what the store keeps.
                const env = envelope(arena, p.content);
                // A structured reply with no text payload (a search's
                // `{"results":[...]}`) is never cut by byte offset: that would
                // hand the model unparseable JSON. It stays whole.
                if (env == null and isStructured(arena, p.content)) {
                    p.state = .skipped;
                    continue;
                }
                const text = if (env) |e| e.text else p.content;
                const reused = p.recall_id;
                const full = if (p.full_bytes > 0) p.full_bytes else text.len;
                // Would a preview pay? Asked before the store is touched.
                const probe = (try shortened(arena, env, text, full, reused orelse "r0")) orelse {
                    p.state = .skipped;
                    continue;
                };
                if (probe.len + 32 >= p.content.len) {
                    p.state = .skipped;
                    continue;
                }
                const id = reused orelse stasher.stash(arena, text) orelse {
                    p.state = .skipped;
                    continue;
                };
                const done = (try shortened(arena, env, text, full, id)) orelse {
                    p.state = .skipped;
                    continue;
                };
                const old_len = transcript.items[b.msg_index].len;
                p.raw = try req_mod.toolResult(arena, p.tool_use_id, done, false);
                p.state = .compressed;
                const msg = try message(arena, b.parts);
                transcript.items[b.msg_index] = msg;
                total = total - old_len + msg.len;
            }
        }
        return start_total - total;
    }
};

pub fn message(arena: std.mem.Allocator, parts: []const Part) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, "{\"role\":\"user\",\"content\":[");
    for (parts, 0..) |p, i| {
        if (i > 0) try out.append(arena, ',');
        try out.appendSlice(arena, p.raw);
    }
    try out.appendSlice(arena, "]}");
    return out.items;
}

/// A tool reply that wraps its text: `{<siblings>,"output":"<text>"}`. Same
/// field names as the trim seam's envelopes.
const Envelope = struct {
    /// Sibling fields, serialized, each with a trailing comma.
    prefix: []const u8,
    key: []const u8,
    text: []const u8,
};

const payload_keys = [_][]const u8{ "output", "text", "content" };

fn envelope(arena: std.mem.Allocator, content: []const u8) ?Envelope {
    const t = std.mem.trim(u8, content, " \t\r\n");
    if (t.len == 0 or t[0] != '{') return null;
    // Numbers stay `.number_string` so sibling fields are written back verbatim.
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, t, .{ .parse_numbers = false }) catch return null;
    if (root != .object) return null;
    const key = blk: {
        for (payload_keys) |k| {
            const v = root.object.get(k) orelse continue;
            if (v == .string) break :blk k;
        }
        return null;
    };
    var prefix: std.ArrayList(u8) = .empty;
    var it = root.object.iterator();
    while (it.next()) |e| {
        if (std.mem.eql(u8, e.key_ptr.*, key)) continue;
        const rendered = jsonx.rawJson(arena, e.value_ptr.*) catch return null;
        prefix.print(arena, "{f}:{s},", .{ std.json.fmt(e.key_ptr.*, .{}), rendered }) catch return null;
    }
    return .{ .prefix = prefix.items, .key = key, .text = root.object.get(key).?.string };
}

/// Whether `content` is a JSON object or array (an envelope is checked first
/// by the caller).
fn isStructured(arena: std.mem.Allocator, content: []const u8) bool {
    const t = std.mem.trim(u8, content, " \t\r\n");
    if (t.len == 0 or (t[0] != '{' and t[0] != '[')) return false;
    _ = std.json.parseFromSliceLeaky(std.json.Value, arena, t, .{}) catch return false;
    return true;
}

/// The preview of `text`, re-wrapped in `env` when the result was one.
fn shortened(arena: std.mem.Allocator, env: ?Envelope, text: []const u8, full: usize, id: []const u8) error{OutOfMemory}!?[]const u8 {
    const cut = (try preview(arena, text, full, id)) orelse return null;
    const e = env orelse return cut;
    return try std.fmt.allocPrint(arena, "{{{s}{f}:{f}}}", .{ e.prefix, std.json.fmt(e.key, .{}), std.json.fmt(cut, .{}) });
}

fn isContinuation(b: u8) bool {
    return b & 0xC0 == 0x80;
}

/// Head, a marker, tail: the first and last `preview_lines` lines (or, for
/// text with few lines, its first and last `edge_bytes`). Null when the text
/// has nothing to cut.
pub fn preview(arena: std.mem.Allocator, content: []const u8, full: usize, id: []const u8) error{OutOfMemory}!?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const body = if (std.mem.endsWith(u8, content, "\n")) content[0 .. content.len - 1] else content;
    const lines = std.mem.count(u8, body, "\n") + 1;
    const marker = try std.fmt.allocPrint(
        arena,
        "[... zygos: older output removed ({d} bytes in all). Use output_recall id={s} to read it again ...]",
        .{ full, id },
    );
    if (lines > 2 * preview_lines) {
        var it = std.mem.splitScalar(u8, body, '\n');
        var n: usize = 0;
        while (it.next()) |line| {
            n += 1;
            if (n > preview_lines) break;
            try appendClipped(arena, &out, line);
            try out.append(arena, '\n');
        }
        try out.appendSlice(arena, marker);
        try out.append(arena, '\n');
        var skip = lines - preview_lines;
        var tail_it = std.mem.splitScalar(u8, body, '\n');
        while (tail_it.next()) |line| {
            if (skip > 0) {
                skip -= 1;
                continue;
            }
            try appendClipped(arena, &out, line);
            try out.append(arena, '\n');
        }
        if (out.items.len > 0) out.items.len -= 1; // the last line's newline
    } else {
        if (content.len <= 2 * edge_bytes + marker.len) return null;
        var head_end: usize = edge_bytes;
        while (head_end > 0 and isContinuation(content[head_end])) head_end -= 1;
        var tail_start: usize = content.len - edge_bytes;
        while (tail_start < content.len and isContinuation(content[tail_start])) tail_start += 1;
        try out.appendSlice(arena, content[0..head_end]);
        try out.append(arena, '\n');
        try out.appendSlice(arena, marker);
        try out.append(arena, '\n');
        try out.appendSlice(arena, content[tail_start..]);
    }
    return out.items;
}

fn appendClipped(arena: std.mem.Allocator, out: *std.ArrayList(u8), line: []const u8) error{OutOfMemory}!void {
    if (line.len <= max_line_bytes) return out.appendSlice(arena, line);
    var end: usize = max_line_bytes;
    while (end > 0 and isContinuation(line[end])) end -= 1;
    try out.appendSlice(arena, line[0..end]);
    try out.appendSlice(arena, " [...]");
}

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;

const FakeStash = struct {
    calls: usize = 0,
    fail: bool = false,
    last: []const u8 = "",

    fn stash(ctx: *anyopaque, arena: std.mem.Allocator, content: []const u8) ?[]const u8 {
        const self: *FakeStash = @ptrCast(@alignCast(ctx));
        self.calls += 1;
        self.last = content;
        if (self.fail) return null;
        return std.fmt.allocPrint(arena, "r{d}", .{self.calls}) catch null;
    }

    fn stasher(self: *FakeStash) Stasher {
        return .{ .ctx = self, .stashFn = &stash };
    }
};

fn bigText(arena: std.mem.Allocator, tag: []const u8, lines: usize) ![]const u8 {
    var b: std.ArrayList(u8) = .empty;
    for (0..lines) |i| try b.print(arena, "{s}-line-{d:0>3} some padding to give the line weight\n", .{ tag, i });
    return b.items;
}

/// Append one step's user message (parts built like the turn does) and
/// register it with the history.
fn addStep(
    arena: std.mem.Allocator,
    h: *History,
    t: *std.ArrayList([]const u8),
    id: []const u8,
    content: []const u8,
    is_error: bool,
) !void {
    return addStepWith(arena, h, t, id, content, is_error, null, 0);
}

fn addStepWith(
    arena: std.mem.Allocator,
    h: *History,
    t: *std.ArrayList([]const u8),
    id: []const u8,
    content: []const u8,
    is_error: bool,
    recall_id: ?[]const u8,
    full_bytes: usize,
) !void {
    const parts = try arena.alloc(Part, 1);
    parts[0] = .{
        .raw = try req_mod.toolResult(arena, id, content, is_error),
        .tool_use_id = id,
        .content = content,
        .eligible = !is_error,
        .recall_id = recall_id,
        .full_bytes = full_bytes,
    };
    try t.append(arena, try message(arena, parts));
    try h.add(arena, t.items.len - 1, parts);
}

test "appendText adds a block to its own step message only, and later renders keep it" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h: History = .{};
    const p1 = try a.dupe(Part, &.{.{ .raw = "{\"type\":\"tool_result\",\"tool_use_id\":\"a\",\"content\":\"x\"}" }});
    const p2 = try a.dupe(Part, &.{.{ .raw = "{\"type\":\"tool_result\",\"tool_use_id\":\"b\",\"content\":\"y\"}" }});
    try h.add(a, 2, p1);
    try h.add(a, 4, p2);
    const out = (try h.appendText(a, 4, "{\"type\":\"text\",\"text\":\"note\"}")).?;
    try testing.expect(std.mem.indexOf(u8, out, "\"tool_use_id\":\"b\"") != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"text\":\"note\"") != null);
    // The other step's message is untouched, and an unknown index is not ours.
    try testing.expectEqual(@as(usize, 1), h.batches.items[0].parts.len);
    try testing.expectEqual(@as(?[]const u8, null), try h.appendText(a, 3, "{}"));
    try testing.expectEqual(@as(usize, 2), h.batches.items[1].parts.len);
}

test "envelope: a sibling field nested past the depth limit is no envelope, not a crash" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const deep = try nesting.testNested(arena, 300);
    const content = try std.fmt.allocPrint(arena, "{{\"output\":\"hello\",\"extra\":{s}}}", .{deep});
    try testing.expect(envelope(arena, content) == null);
}

test "preview: head lines, marker with the id, tail lines" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = try bigText(arena, "x", 100);
    const p = (try preview(arena, text, text.len, "r7")).?;
    try testing.expect(std.mem.startsWith(u8, p, "x-line-000"));
    try testing.expect(std.mem.indexOf(u8, p, "x-line-009") != null);
    try testing.expect(std.mem.indexOf(u8, p, "x-line-010") == null);
    try testing.expect(std.mem.indexOf(u8, p, "output_recall id=r7") != null);
    try testing.expect(std.mem.indexOf(u8, p, "x-line-089") == null);
    try testing.expect(std.mem.indexOf(u8, p, "x-line-090") != null);
    try testing.expect(std.mem.endsWith(u8, p, "x-line-099 some padding to give the line weight"));
    try testing.expect(p.len < text.len / 4);
}

test "preview: few long lines fall back to bytes, on codepoint boundaries" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const text = "é" ** 4000; // one 8000-byte line of 2-byte codepoints
    const p = (try preview(arena, text, text.len, "r1")).?;
    try testing.expect(std.unicode.utf8ValidateSlice(p));
    try testing.expect(p.len < text.len / 2);
    try testing.expect(std.mem.indexOf(u8, p, "output_recall id=r1") != null);
    // Nothing to cut in a short single line.
    try testing.expect((try preview(arena, "short", 5, "r1")) == null);
}

test "shrink: nothing happens under the target" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var h: History = .{};
    var t: std.ArrayList([]const u8) = .empty;
    try t.append(arena, "{\"role\":\"user\",\"content\":\"task\"}");
    try addStep(arena, &h, &t, "a", try bigText(arena, "a", 100), false);
    try addStep(arena, &h, &t, "b", try bigText(arena, "b", 100), false);
    var fs: FakeStash = .{};
    const before = try arena.dupe([]const u8, t.items);
    const saved = try h.shrink(arena, &t, fs.stasher(), 1 << 30, 1);
    try testing.expectEqual(@as(usize, 0), saved);
    try testing.expectEqual(@as(usize, 0), fs.calls);
    for (before, t.items) |x, y| try testing.expectEqualStrings(x, y);
}

test "shrink: old results shortened to the target, last steps whole, task and ids untouched" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var h: History = .{};
    var t: std.ArrayList([]const u8) = .empty;
    const task = "{\"role\":\"user\",\"content\":\"the task text\"}";
    try t.append(arena, task);
    const ids = [_][]const u8{ "a", "b", "c", "d", "e" };
    for (ids) |id| try addStep(arena, &h, &t, id, try bigText(arena, id, 100), false);
    const last_two = .{ t.items[4], t.items[5] };
    var fs: FakeStash = .{};
    const before = History.size(t.items);
    const saved = try h.shrink(arena, &t, fs.stasher(), before / 2, 2);
    try testing.expect(saved > 0);
    try testing.expectEqual(before - saved, History.size(t.items));
    try testing.expectEqualStrings(task, t.items[0]);
    // The messages are still one per step, in order, each still carrying its id.
    try testing.expectEqual(@as(usize, 6), t.items.len);
    for (ids, 1..) |id, i| {
        const needle = try std.fmt.allocPrint(arena, "\"tool_use_id\":\"{s}\"", .{id});
        try testing.expect(std.mem.indexOf(u8, t.items[i], needle) != null);
    }
    // The last two steps are whole; the oldest are shortened.
    try testing.expectEqualStrings(last_two[0], t.items[4]);
    try testing.expectEqualStrings(last_two[1], t.items[5]);
    try testing.expect(std.mem.indexOf(u8, t.items[1], "output_recall id=r1") != null);
    try testing.expect(fs.calls >= 1);
    // The text stored is the original, not the preview.
    try testing.expect(std.mem.indexOf(u8, fs.last, "line-099") != null);
}

test "shrink: an envelope keeps its shape and the store gets the decoded text" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var h: History = .{};
    var t: std.ArrayList([]const u8) = .empty;
    const text = try bigText(arena, "a", 100);
    const env = try std.fmt.allocPrint(arena, "{{\"exit_code\":0,\"output\":{f}}}", .{std.json.fmt(text, .{})});
    try addStep(arena, &h, &t, "a", env, false);
    try addStep(arena, &h, &t, "b", try bigText(arena, "b", 100), false);
    var fs: FakeStash = .{};
    _ = try h.shrink(arena, &t, fs.stasher(), 0, 1);
    try testing.expectEqualStrings(text, fs.last);
    // The result's content is still a JSON object with the same fields.
    const msg = try std.json.parseFromSliceLeaky(std.json.Value, arena, t.items[0], .{});
    const content = msg.object.get("content").?.array.items[0].object.get("content").?.string;
    const inner = try std.json.parseFromSliceLeaky(std.json.Value, arena, content, .{});
    try testing.expectEqual(@as(i64, 0), inner.object.get("exit_code").?.integer);
    try testing.expect(std.mem.indexOf(u8, inner.object.get("output").?.string, "output_recall id=r1") != null);
}

test "shrink: an envelope's sibling numbers are written back byte for byte" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var h: History = .{};
    var t: std.ArrayList([]const u8) = .empty;
    const text = try bigText(arena, "a", 100);
    const env = try std.fmt.allocPrint(
        arena,
        "{{\"amount\":0.123456789012345678901234567890,\"big\":123456789012345678901234567890,\"output\":{f}}}",
        .{std.json.fmt(text, .{})},
    );
    try addStep(arena, &h, &t, "a", env, false);
    try addStep(arena, &h, &t, "b", try bigText(arena, "b", 100), false);
    var fs: FakeStash = .{};
    _ = try h.shrink(arena, &t, fs.stasher(), 0, 1);
    try testing.expect(std.mem.indexOf(u8, t.items[0], "0.123456789012345678901234567890") != null);
    try testing.expect(std.mem.indexOf(u8, t.items[0], "123456789012345678901234567890") != null);
    try testing.expect(std.mem.indexOf(u8, t.items[0], "output_recall id=r1") != null);
}

test "shrink: a structured JSON result with no text payload is left whole" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var h: History = .{};
    var t: std.ArrayList([]const u8) = .empty;
    var b: std.ArrayList(u8) = .empty;
    try b.appendSlice(arena, "{\"results\":[");
    for (0..40) |i| {
        if (i > 0) try b.append(arena, ',');
        try b.print(arena, "{{\"title\":\"result {d}\",\"url\":\"https://example.com/{d}\",\"snippet\":\"some padding to give the entry weight, enough to pass a few KiB in all\"}}", .{ i, i });
    }
    try b.appendSlice(arena, "]}");
    try testing.expect(b.items.len > 4096);
    try addStep(arena, &h, &t, "a", b.items, false);
    try addStep(arena, &h, &t, "b", try bigText(arena, "b", 100), false);
    var fs: FakeStash = .{};
    const first = t.items[0];
    const saved = try h.shrink(arena, &t, fs.stasher(), 0, 1);
    try testing.expectEqual(@as(usize, 0), saved);
    try testing.expectEqual(@as(usize, 0), fs.calls);
    try testing.expectEqualStrings(first, t.items[0]);
    const msg = try std.json.parseFromSliceLeaky(std.json.Value, arena, t.items[0], .{});
    const content = msg.object.get("content").?.array.items[0].object.get("content").?.string;
    _ = try std.json.parseFromSliceLeaky(std.json.Value, arena, content, .{});
}

test "shrink: an error result is never compressed" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var h: History = .{};
    var t: std.ArrayList([]const u8) = .empty;
    try addStep(arena, &h, &t, "err", try bigText(arena, "e", 200), true);
    try addStep(arena, &h, &t, "ok", try bigText(arena, "o", 200), false);
    try addStep(arena, &h, &t, "new", try bigText(arena, "n", 200), false);
    const err_msg = t.items[0];
    var fs: FakeStash = .{};
    _ = try h.shrink(arena, &t, fs.stasher(), 0, 1);
    try testing.expectEqualStrings(err_msg, t.items[0]);
    try testing.expect(std.mem.indexOf(u8, t.items[1], "output_recall id=") != null);
}

test "shrink: a compressed block is byte-identical on every later call" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var h: History = .{};
    var t: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "a", "b", "c", "d" }) |id| try addStep(arena, &h, &t, id, try bigText(arena, id, 100), false);
    var fs: FakeStash = .{};
    _ = try h.shrink(arena, &t, fs.stasher(), 0, 1);
    const first = try arena.dupe([]const u8, t.items);
    const calls = fs.calls;
    // A later, harder pass leaves finished blocks alone and stores nothing again.
    try addStep(arena, &h, &t, "e", try bigText(arena, "e", 100), false);
    _ = try h.shrink(arena, &t, fs.stasher(), 0, 1);
    for (first[0..3], t.items[0..3]) |x, y| try testing.expectEqualStrings(x, y);
    try testing.expectEqual(calls + 1, fs.calls); // only step d's result is new
}

test "shrink: nothing is compressed when the full text cannot be stored" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var h: History = .{};
    var t: std.ArrayList([]const u8) = .empty;
    for ([_][]const u8{ "a", "b", "c" }) |id| try addStep(arena, &h, &t, id, try bigText(arena, id, 100), false);
    const before = try arena.dupe([]const u8, t.items);
    var fs: FakeStash = .{ .fail = true };
    const saved = try h.shrink(arena, &t, fs.stasher(), 0, 1);
    try testing.expectEqual(@as(usize, 0), saved);
    for (before, t.items) |x, y| try testing.expectEqualStrings(x, y);
}

test "shrink: a result the seam stored keeps the seam's id and says the original size" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var h: History = .{};
    var t: std.ArrayList([]const u8) = .empty;
    const body = try bigText(arena, "a", 60);
    const marked = try std.fmt.allocPrint(arena, "{s}[... zygos full output: output_recall id=r41 ...]", .{body});
    try addStepWith(arena, &h, &t, "a", marked, false, "r41", 123456);
    try addStep(arena, &h, &t, "b", try bigText(arena, "b", 100), false);
    var fs: FakeStash = .{};
    _ = try h.shrink(arena, &t, fs.stasher(), 0, 1);
    try testing.expectEqual(@as(usize, 0), fs.calls);
    try testing.expect(std.mem.indexOf(u8, t.items[0], "output_recall id=r41 to read it again") != null);
    try testing.expect(std.mem.indexOf(u8, t.items[0], "123456 bytes in all") != null);
}

test "shrink: a result that merely quotes an id is stored under its own" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var h: History = .{};
    var t: std.ArrayList([]const u8) = .empty;
    const quoting = try std.fmt.allocPrint(arena, "see output_recall id=r12 in the docs\n{s}", .{try bigText(arena, "a", 80)});
    try addStep(arena, &h, &t, "a", quoting, false); // the seam attached nothing
    try addStep(arena, &h, &t, "b", try bigText(arena, "b", 100), false);
    var fs: FakeStash = .{};
    _ = try h.shrink(arena, &t, fs.stasher(), 0, 1);
    try testing.expectEqual(@as(usize, 1), fs.calls);
    try testing.expect(std.mem.indexOf(u8, t.items[0], "to read it again") != null);
    try testing.expect(std.mem.indexOf(u8, t.items[0], "output_recall id=r1 to read it again") != null);
    try testing.expect(std.mem.indexOf(u8, t.items[0], "id=r12 to read") == null);
}

test "maybeShrink: a jump that cannot reach the low mark does not repeat on every step" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var h: History = .{};
    var t: std.ArrayList([]const u8) = .empty;
    var fs: FakeStash = .{};
    const cfg: Config = .{ .high_water = 20_000, .low_water = 10_000, .keep_steps = 1 };
    // Bulk the rule never touches: error results.
    for (0..6) |i| try addStep(arena, &h, &t, try std.fmt.allocPrint(arena, "e{d}", .{i}), try bigText(arena, "e", 100), true);
    // Eligible results arrive one per step on top.
    var rewrites: usize = 0;
    for (0..8) |i| {
        try addStep(arena, &h, &t, try std.fmt.allocPrint(arena, "r{d}", .{i}), try bigText(arena, "r", 70), false);
        const before = try arena.dupe([]const u8, t.items);
        const saved = try h.maybeShrink(arena, &t, fs.stasher(), cfg);
        if (saved > 0) rewrites += 1;
        if (saved == 0) for (before, t.items) |x, y| try testing.expectEqualStrings(x, y);
    }
    // 8 steps over the mark, yet far fewer rewrites than steps.
    try testing.expect(rewrites >= 1);
    try testing.expect(rewrites <= 3);
}

test "shrinkTooLong: the normal jump works again once the transcript is back under the mark" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var h: History = .{};
    var t: std.ArrayList([]const u8) = .empty;
    var fs: FakeStash = .{};
    const cfg: Config = .{ .high_water = 30_000, .low_water = 15_000, .keep_steps = 1 };
    for (0..2) |i| try addStep(arena, &h, &t, try std.fmt.allocPrint(arena, "e{d}", .{i}), try bigText(arena, "e", 100), true);
    for (0..6) |i| try addStep(arena, &h, &t, try std.fmt.allocPrint(arena, "r{d}", .{i}), try bigText(arena, "r", 70), false);
    // An earlier jump could not reach the low mark and set the next one far out.
    h.next_at = 1 << 30;
    try testing.expect((try h.shrinkTooLong(arena, &t, fs.stasher(), 1)) > 0);
    try testing.expect(History.size(t.items) <= cfg.high_water);

    var fired = false;
    for (0..4) |i| {
        try addStep(arena, &h, &t, try std.fmt.allocPrint(arena, "n{d}", .{i}), try bigText(arena, "n", 70), false);
        if ((try h.maybeShrink(arena, &t, fs.stasher(), cfg)) > 0) fired = true;
    }
    try testing.expect(fired);
}

test "shrink: small results are left whole" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var h: History = .{};
    var t: std.ArrayList([]const u8) = .empty;
    try addStep(arena, &h, &t, "a", "tiny", false);
    try addStep(arena, &h, &t, "b", "tiny", false);
    var fs: FakeStash = .{};
    try testing.expectEqual(@as(usize, 0), try h.shrink(arena, &t, fs.stasher(), 0, 1));
}
