//! Full transcript of one turn: `<planning>/transcripts/<turn_id>.jsonl`, one
//! JSON object per line, written as the turn goes. `events.jsonl` is the
//! clipped view of a run; this is the archive of what the model was sent and
//! what it said, so a run can be read after the fact (docs/specs/trace.md
//! "Transcripts").
//!
//! Like the trace, emission is fail-open: an unwritable file never changes a
//! turn's outcome; only OutOfMemory propagates. Every line goes through
//! `agui.redact` before it is written. Each line is one append that is
//! closed (flushed) before the turn goes on, so a killed run leaves every
//! line written so far. libc-backed for the same reason as `trace.zig`.

const std = @import("std");
const c = std.c;
const json = std.json;
const agui = @import("agui.zig");
const compact = @import("turn/compact.zig");
const scrub = @import("../tui/scrub.zig");
const trace = @import("trace.zig");

pub const dir_name = "transcripts";

/// Largest transcript on disk. The line that would cross it is dropped, a
/// `truncated` marker is written in its place, and only the closing `end`
/// line is written after that.
pub const max_bytes: usize = 8 * 1024 * 1024;

/// A turn id is a file name: letters, digits, `_`, `-` and inner dots only,
/// so it can never name a path outside the transcripts folder.
pub fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > 128 or id[0] == '.') return false;
    for (id) |ch| {
        if (!std.ascii.isAlphanumeric(ch) and ch != '_' and ch != '-' and ch != '.') return false;
    }
    return std.mem.indexOf(u8, id, "..") == null;
}

/// `<planning>/transcripts/<id>.jsonl`.
pub fn pathFor(arena: std.mem.Allocator, planning: []const u8, id: []const u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/{s}/{s}.jsonl", .{ std.mem.trimEnd(u8, planning, "/"), dir_name, id });
}

/// The id a transcript file is named for: its basename without `.jsonl`.
/// A mission role turn carries no `turn_id` (it is not abortable over the
/// bus), so the start line takes the id from the file name.
pub fn idFromPath(path: []const u8) []const u8 {
    const base = std.fs.path.basename(path);
    return if (std.mem.endsWith(u8, base, ".jsonl")) base[0 .. base.len - ".jsonl".len] else base;
}

/// A mission role turn's id: `t<role_turn, 3 digits>-<step id>`, the step id
/// cut down to file-name bytes. Unique per mission (the role-turn count is
/// persisted), and the same number `role_start` carries in the trace.
pub fn roleTurnId(arena: std.mem.Allocator, role_turn: usize, step_id: []const u8) error{OutOfMemory}![]const u8 {
    const clean = try arena.dupe(u8, step_id);
    for (clean) |*ch| {
        if (!std.ascii.isAlphanumeric(ch.*) and ch.* != '_' and ch.* != '-') ch.* = '_';
    }
    return std.fmt.allocPrint(arena, "t{d:0>3}-{s}", .{ role_turn, clean });
}

pub const Writer = struct {
    /// Null: the turn keeps no transcript and every call is a no-op.
    path: ?[]const u8 = null,
    cap: usize = max_bytes,
    written: usize = 0,
    truncated: bool = false,

    /// First line: what the model is told besides the messages. `tools` is the
    /// request's raw tools array. Then the messages the turn starts with.
    pub fn start(
        self: *Writer,
        arena: std.mem.Allocator,
        turn_id: []const u8,
        model: []const u8,
        system: []const u8,
        tools: []const u8,
        max_steps: usize,
        seed: []const []const u8,
    ) error{OutOfMemory}!void {
        if (self.path == null) return;
        try self.put(arena, false, try std.fmt.allocPrint(
            arena,
            "\"kind\":\"start\",\"turn_id\":{f},\"model\":{f},\"max_steps\":{d},\"system\":{f},\"tools\":{s}",
            .{ json.fmt(turn_id, .{}), json.fmt(model, .{}), max_steps, json.fmt(system, .{}), tools },
        ));
        for (seed) |m| try self.message(arena, 0, null, m);
    }

    /// A provider call is about to be made. `retry` is why this step is a resend.
    pub fn step(
        self: *Writer,
        arena: std.mem.Allocator,
        n: usize,
        provider: []const u8,
        model: []const u8,
        attempt: usize,
        retry: ?[]const u8,
    ) error{OutOfMemory}!void {
        if (self.path == null) return;
        try self.put(arena, false, try std.fmt.allocPrint(
            arena,
            "\"kind\":\"step\",\"step\":{d},\"provider\":{f},\"model\":{f},\"attempt\":{d},\"retry\":{f}",
            .{ n, json.fmt(provider, .{}), json.fmt(model, .{}), attempt, json.fmt(retry, .{}) },
        ));
    }

    /// One message of the transcript, `raw` being the JSON text appended to
    /// it: exactly what every later request carries, until history
    /// compression rewrites an old result in the request (the line is not
    /// rewritten). `stop_reason` rides on an assistant message.
    pub fn message(self: *Writer, arena: std.mem.Allocator, n: usize, stop_reason: ?[]const u8, raw: []const u8) error{OutOfMemory}!void {
        if (self.path == null) return;
        try self.put(arena, false, try std.fmt.allocPrint(
            arena,
            "\"kind\":\"message\",\"step\":{d},\"stop_reason\":{f},\"message\":{s}",
            .{ n, json.fmt(stop_reason, .{}), raw },
        ));
    }

    /// The user message holding a step's tool results. `parts` are the
    /// blocks; a result the trim seam shortened names its recall id and the
    /// size of the full text, which only `output_recall` holds (in memory).
    pub fn results(self: *Writer, arena: std.mem.Allocator, n: usize, raw: []const u8, parts: []const compact.Part) error{OutOfMemory}!void {
        if (self.path == null) return;
        var recalls: std.ArrayList(u8) = .empty;
        for (parts) |p| {
            const id = p.recall_id orelse continue;
            if (recalls.items.len > 0) try recalls.append(arena, ',');
            try recalls.print(arena, "{{\"tool_use_id\":{f},\"recall_id\":{f},\"full_bytes\":{d}}}", .{
                json.fmt(p.tool_use_id, .{}), json.fmt(id, .{}), p.full_bytes,
            });
        }
        try self.put(arena, false, try std.fmt.allocPrint(
            arena,
            "\"kind\":\"message\",\"step\":{d},\"stop_reason\":null,\"message\":{s},\"recalls\":[{s}]",
            .{ n, raw, recalls.items },
        ));
    }

    /// A reply cut off at the output limit, as the provider returned it
    /// (`content` raw). The assistant message the turn then keeps is the
    /// reply's non-empty text; it is not written a second time.
    pub fn cutOffReply(self: *Writer, arena: std.mem.Allocator, n: usize, content: []const u8, dropped_tool_calls: i64) error{OutOfMemory}!void {
        if (self.path == null) return;
        try self.put(arena, false, try std.fmt.allocPrint(
            arena,
            "\"kind\":\"reply\",\"step\":{d},\"stop_reason\":\"max_tokens\",\"dropped_tool_calls\":{d},\"content\":{s}",
            .{ n, dropped_tool_calls, content },
        ));
    }

    /// The note the model gets after a cut-off; it joins the request as a
    /// new message or as the last user message's tail.
    pub fn note(self: *Writer, arena: std.mem.Allocator, n: usize, text: []const u8) error{OutOfMemory}!void {
        if (self.path == null) return;
        try self.put(arena, false, try std.fmt.allocPrint(
            arena,
            "\"kind\":\"note\",\"step\":{d},\"text\":{f}",
            .{ n, json.fmt(text, .{}) },
        ));
    }

    /// History compression ran: from here on requests carry shortened old
    /// results, which the earlier `message` lines do not show.
    pub fn compressed(self: *Writer, arena: std.mem.Allocator, n: usize, saved_bytes: usize, reason: []const u8) error{OutOfMemory}!void {
        if (self.path == null) return;
        try self.put(arena, false, try std.fmt.allocPrint(
            arena,
            "\"kind\":\"compressed\",\"step\":{d},\"saved_bytes\":{d},\"reason\":{f}",
            .{ n, saved_bytes, json.fmt(reason, .{}) },
        ));
    }

    /// Last line, written even past the size cap.
    pub fn end(self: *Writer, arena: std.mem.Allocator, stop: []const u8, steps: usize, err: ?[]const u8) error{OutOfMemory}!void {
        if (self.path == null) return;
        try self.put(arena, true, try std.fmt.allocPrint(
            arena,
            "\"kind\":\"end\",\"stop\":{f},\"steps\":{d},\"error\":{f}",
            .{ json.fmt(stop, .{}), steps, json.fmt(err, .{}) },
        ));
    }

    /// `body` is the JSON fields of one object, no braces.
    fn put(self: *Writer, arena: std.mem.Allocator, closing: bool, body: []const u8) error{OutOfMemory}!void {
        const path = self.path orelse return;
        if (self.truncated and !closing) return;
        const line = try agui.redact(arena, try std.fmt.allocPrint(arena, "{{{s}}}\n", .{body}));
        if (!closing and self.written + line.len > self.cap) {
            self.truncated = true;
            const marker = try std.fmt.allocPrint(arena, "{{\"kind\":\"truncated\",\"cap_bytes\":{d}}}\n", .{self.cap});
            appendLine(path, marker);
            return;
        }
        if (self.written == 0) makeDir(path);
        appendLine(path, line);
        self.written += line.len;
    }
};

fn makeDir(path: []const u8) void {
    const dir = std.fs.path.dirname(path) orelse return;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_z = std.fmt.bufPrintZ(&buf, "{s}", .{dir}) catch return;
    _ = c.mkdir(dir_z, 0o700); // EEXIST is the normal case
}

/// One fwrite in append mode, closed before returning: the line is on disk
/// when the turn goes on.
fn appendLine(path: []const u8, line: []const u8) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_z = std.fmt.bufPrintZ(&buf, "{s}", .{path}) catch return;
    const f = c.fopen(path_z, "a") orelse return;
    defer _ = c.fclose(f);
    _ = c.fwrite(line.ptr, 1, line.len, f);
}

pub const ReadError = error{ BadId, NotFound };

/// The transcript `id` of the run whose planning folder is `planning`.
pub fn read(gpa: std.mem.Allocator, planning: []const u8, id: []const u8) ReadError![]u8 {
    if (!validId(id)) return error.BadId;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path = std.fmt.bufPrint(&buf, "{s}/{s}/{s}.jsonl", .{ std.mem.trimEnd(u8, planning, "/"), dir_name, id }) catch return error.NotFound;
    return trace.readFile(gpa, path) orelse error.NotFound;
}

/// `read`, with terminal controls removed: the text goes to an operator's
/// terminal, and the file holds model- and tool-chosen bytes.
pub fn readScrubbed(gpa: std.mem.Allocator, planning: []const u8, id: []const u8) (ReadError || error{OutOfMemory})![]u8 {
    const raw = try read(gpa, planning, id);
    defer gpa.free(raw);
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try scrub.appendScrubbed(gpa, &out, raw);
    return out.toOwnedSlice(gpa);
}

// ===========================================================================
// Tests
// ===========================================================================

const testing = std.testing;

extern "c" fn realpath(path: [*:0]const u8, resolved: [*]u8) ?[*:0]u8;

fn tmpDirPath(tmp: *std.testing.TmpDir, buf: []u8) ![]const u8 {
    var rel_buf: [std.fs.max_path_bytes]u8 = undefined;
    const rel = try std.fmt.bufPrintZ(&rel_buf, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    var real_buf: [std.fs.max_path_bytes]u8 = undefined;
    const real = std.mem.span(realpath(rel, &real_buf) orelse return error.RealpathFailed);
    return std.fmt.bufPrint(buf, "{s}", .{real});
}

test "validId: file-name bytes only, nothing that climbs out of the folder" {
    try testing.expect(validId("t003-executor"));
    try testing.expect(validId("task"));
    try testing.expect(validId("a.b_c-1"));
    try testing.expect(!validId(""));
    try testing.expect(!validId("../x"));
    try testing.expect(!validId("a/b"));
    try testing.expect(!validId(".hidden"));
    try testing.expect(!validId("a..b"));
    try testing.expect(!validId("a b"));
    try testing.expect(!validId("x\x00y"));
}

test "idFromPath: the file's stem" {
    try testing.expectEqualStrings("t003-executor", idFromPath("/p/transcripts/t003-executor.jsonl"));
    try testing.expectEqualStrings("odd", idFromPath("odd"));
}

test "roleTurnId: numbered and cleaned" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    try testing.expectEqualStrings("t003-executor", try roleTurnId(arena, 3, "executor"));
    try testing.expectEqualStrings("t012-my_step", try roleTurnId(arena, 12, "my/step"));
    try testing.expect(validId(try roleTurnId(arena, 1, "../../etc")));
}

test "writer: lines land in order, redacted, in a folder it creates" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmpDirPath(&tmp, &buf);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try pathFor(arena, dir, "t-1");

    var w: Writer = .{ .path = path };
    try w.start(arena, "t-1", "m", "key sk-abcdefghijklmnopqrstuvwxyz0123", "[]", 4, &.{"{\"role\":\"user\",\"content\":\"go\"}"});
    try w.step(arena, 1, "p", "m", 0, null);
    try w.note(arena, 1, "PASSWORD=hunter2hunter2");
    try w.end(arena, "end_turn", 1, null);

    const text = try read(testing.allocator, dir, "t-1");
    defer testing.allocator.free(text);
    try testing.expectEqual(@as(usize, 5), std.mem.count(u8, text, "\n"));
    try testing.expect(std.mem.indexOf(u8, text, "sk-abcdefghijklmnopqrstuvwxyz0123") == null);
    try testing.expect(std.mem.indexOf(u8, text, "hunter2hunter2") == null);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
    while (lines.next()) |l| _ = try json.parseFromSliceLeaky(json.Value, arena, l, .{});
}

test "writer: past the cap the line is dropped, a marker says so, and the end line still lands" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmpDirPath(&tmp, &buf);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var w: Writer = .{ .path = try pathFor(arena, dir, "cap"), .cap = 300 };
    try w.note(arena, 1, "short");
    try w.note(arena, 2, "x" ** 400); // crosses the cap
    try w.note(arena, 3, "short again"); // after the marker: dropped too
    try w.end(arena, "end_turn", 3, null);

    const text = try read(testing.allocator, dir, "cap");
    defer testing.allocator.free(text);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "\"kind\":\"truncated\",\"cap_bytes\":300"));
    try testing.expect(std.mem.indexOf(u8, text, "xxxx") == null);
    try testing.expect(std.mem.indexOf(u8, text, "short again") == null);
    try testing.expect(std.mem.indexOf(u8, text, "\"kind\":\"end\"") != null);
}

test "writer: no path is a no-op; an unwritable path is swallowed" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var none: Writer = .{};
    try none.note(arena, 1, "x");
    var bad: Writer = .{ .path = "/nonexistent-zygos-dir/sub/t.jsonl" };
    try bad.note(arena, 1, "x");
    try bad.end(arena, "end_turn", 1, null);
}

test "readScrubbed: an escape sequence in the file never reaches the terminal" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmpDirPath(&tmp, &buf);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try pathFor(arena, dir, "esc");
    makeDir(path);
    appendLine(path, "{\"kind\":\"x\",\"t\":\"a\x1b[31mred\x07\"}\n");

    const text = try readScrubbed(testing.allocator, dir, "esc");
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("{\"kind\":\"x\",\"t\":\"ared\"}\n", text);
}

test "read: a bad id and a missing id are different errors" {
    try testing.expectError(error.BadId, read(testing.allocator, "/tmp", "../etc/passwd"));
    try testing.expectError(error.NotFound, read(testing.allocator, "/nonexistent-zygos-dir", "t-1"));
}
