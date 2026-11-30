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
const jsonx = @import("jsonx.zig");

pub const dir_name = "transcripts";
pub const max_id_bytes: usize = 128;

/// Largest transcript on disk. The line that would cross it is dropped, a
/// `truncated` marker is written in its place, and only the closing `end`
/// line is written after that.
pub const max_bytes: usize = 8 * 1024 * 1024;

/// A turn id is a file name: letters, digits, `_`, `-` and inner dots only,
/// so it can never name a path outside the transcripts folder.
pub fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > max_id_bytes or id[0] == '.') return false;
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
    const prefix = try std.fmt.allocPrint(arena, "t{d:0>3}-", .{role_turn});
    // Never longer than `validId` accepts, so every file written can be read.
    const clean = try arena.dupe(u8, step_id[0..@min(step_id.len, max_id_bytes -| prefix.len)]);
    for (clean) |*ch| {
        if (!std.ascii.isAlphanumeric(ch.*) and ch.* != '_' and ch.* != '-') ch.* = '_';
    }
    return std.fmt.allocPrint(arena, "{s}{s}", .{ prefix, clean });
}

pub const Writer = struct {
    /// Null: the turn keeps no transcript and every call is a no-op.
    path: ?[]const u8 = null,
    cap: usize = max_bytes,
    written: usize = 0,
    truncated: bool = false,
    /// The folder exists and `written` counts what an earlier run left.
    ready: bool = false,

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

    /// A provider error that moved the turn to the next router rung (or a
    /// too-long refusal that nothing could shorten): no message was added,
    /// the next `step` line shows the rung.
    pub fn failure(self: *Writer, arena: std.mem.Allocator, n: usize, err: []const u8) error{OutOfMemory}!void {
        if (self.path == null) return;
        try self.put(arena, false, try std.fmt.allocPrint(
            arena,
            "\"kind\":\"error\",\"step\":{d},\"error\":{f},\"action\":\"next_rung\"",
            .{ n, json.fmt(err, .{}) },
        ));
    }

    /// `body` is the JSON fields of one object, no braces.
    fn put(self: *Writer, arena: std.mem.Allocator, closing: bool, body: []const u8) error{OutOfMemory}!void {
        const path = self.path orelse return;
        if (self.truncated and !closing) return;
        if (!self.ready) {
            // A resume appends to the same file: the cap counts what is there.
            makeDir(path);
            self.written = fileSize(path);
            self.ready = true;
        }
        const line = try std.fmt.allocPrint(arena, "{s}\n", .{try redactLine(arena, try std.fmt.allocPrint(arena, "{{{s}}}", .{body}))});
        if (!closing and self.written + line.len > self.cap) {
            self.truncated = true;
            const marker = try std.fmt.allocPrint(arena, "{{\"kind\":\"truncated\",\"cap_bytes\":{d}}}\n", .{self.cap});
            appendLine(path, marker);
            return;
        }
        appendLine(path, line);
        self.written += line.len;
    }
};

// ---------------------------------------------------------------------------
// redaction
// ---------------------------------------------------------------------------

/// A line is JSON whose strings hold more JSON (a tool result's content is
/// the tool's reply, itself JSON), so quotes arrive escaped once per level
/// and `agui.redact` on the serialized line would not see them. Redaction
/// therefore runs on each string's decoded text, and on the decoded text of
/// a string that is itself JSON, level by level. The line is rewritten only
/// when something changed, so an untouched line stays byte-identical.
fn redactLine(arena: std.mem.Allocator, line: []const u8) error{OutOfMemory}![]const u8 {
    var v = json.parseFromSliceLeaky(json.Value, arena, line, .{}) catch return agui.redact(arena, line);
    if (!try redactValue(arena, &v)) return line;
    return jsonx.rawJson(arena, v);
}

fn redactValue(arena: std.mem.Allocator, v: *json.Value) error{OutOfMemory}!bool {
    var changed = false;
    switch (v.*) {
        .string => |str| if (try redactString(arena, str)) |clean| {
            v.* = .{ .string = clean };
            changed = true;
        },
        .array => |*arr| for (arr.items) |*item| {
            if (try redactValue(arena, item)) changed = true;
        },
        .object => |*obj| {
            var it = obj.iterator();
            while (it.next()) |e| {
                // A secret-named field loses its string value whole: the
                // name that gives it away is not in the value's text.
                if (e.value_ptr.* == .string and secretKey(e.key_ptr.*) and secretValue(e.value_ptr.string)) {
                    e.value_ptr.* = .{ .string = agui_redacted };
                    changed = true;
                } else if (try redactValue(arena, e.value_ptr)) changed = true;
            }
        },
        else => {},
    }
    return changed;
}

const agui_redacted = "[REDACTED]";

/// The redacted text of `s`, or null when `s` holds nothing to hide.
fn redactString(arena: std.mem.Allocator, s: []const u8) error{OutOfMemory}!?[]const u8 {
    var text = s;
    const lead = std.mem.trimStart(u8, s, " \t\r\n");
    if (lead.len > 0 and (lead[0] == '{' or lead[0] == '[')) nested: {
        var inner = json.parseFromSliceLeaky(json.Value, arena, s, .{}) catch break :nested;
        if (try redactValue(arena, &inner)) text = try jsonx.rawJson(arena, inner);
    }
    const clean = try agui.redact(arena, text);
    return if (std.mem.eql(u8, clean, s)) null else clean;
}

const secret_key_words = [_][]const u8{ "KEY", "SECRET", "TOKEN", "PASSWORD", "PASSWD", "CREDENTIAL" };

fn secretKey(name: []const u8) bool {
    for (secret_key_words) |w| if (std.ascii.indexOfIgnoreCase(name, w) != null) return true;
    return false;
}

/// Long enough to be a secret and not a count (the AG-UI rule's bounds).
fn secretValue(value: []const u8) bool {
    if (value.len < 8) return false;
    for (value) |ch| if (!std.ascii.isDigit(ch)) return true;
    return false;
}

fn makeDir(path: []const u8) void {
    const dir = std.fs.path.dirname(path) orelse return;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_z = std.fmt.bufPrintZ(&buf, "{s}", .{dir}) catch return;
    _ = c.mkdir(dir_z, 0o700); // EEXIST is the normal case
}

/// Bytes already in the file; 0 when there is none.
fn fileSize(path: []const u8) usize {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_z = std.fmt.bufPrintZ(&buf, "{s}", .{path}) catch return 0;
    const fd = c.open(path_z, .{ .ACCMODE = .RDONLY });
    if (fd < 0) return 0;
    defer _ = c.close(fd);
    const end = c.lseek(fd, 0, c.SEEK.END);
    return if (end < 0) 0 else @intCast(end);
}

/// One append, closed before returning: the line is on disk when the turn
/// goes on. The file is private to the operator (0600): it holds whole tool
/// output.
fn appendLine(path: []const u8, line: []const u8) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_z = std.fmt.bufPrintZ(&buf, "{s}", .{path}) catch return;
    const fd = c.open(path_z, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true }, @as(c.mode_t, 0o600));
    if (fd < 0) return;
    defer _ = c.close(fd);
    var rest = line;
    while (rest.len > 0) {
        const n = c.write(fd, rest.ptr, rest.len);
        if (n <= 0) return;
        rest = rest[@intCast(n)..];
    }
}

pub const ReadError = error{ BadId, NotFound, NotAFile, OutOfMemory };

/// The transcript `id` of the run whose planning folder is `planning`.
pub fn read(gpa: std.mem.Allocator, planning: []const u8, id: []const u8) ReadError![]u8 {
    if (!validId(id)) return error.BadId;
    const path_z = try std.fmt.allocPrintSentinel(gpa, "{s}/{s}/{s}.jsonl", .{ std.mem.trimEnd(u8, planning, "/"), dir_name, id }, 0);
    defer gpa.free(path_z);
    const fd = c.open(path_z, .{ .ACCMODE = .RDONLY });
    if (fd < 0) return error.NotFound;
    defer _ = c.close(fd);
    var st: c.Stat = undefined;
    if (c.fstat(fd, &st) != 0) return error.NotFound;
    if (!c.S.ISREG(st.mode)) return error.NotAFile;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var chunk: [16384]u8 = undefined;
    while (true) {
        const n = c.read(fd, &chunk, chunk.len);
        if (n < 0) return error.NotFound;
        if (n == 0) break;
        try out.appendSlice(gpa, chunk[0..@intCast(n)]);
    }
    return out.toOwnedSlice(gpa);
}

/// `read`, with terminal controls removed: the text goes to an operator's
/// terminal, and the file holds model- and tool-chosen bytes.
pub fn readScrubbed(gpa: std.mem.Allocator, planning: []const u8, id: []const u8) ReadError![]u8 {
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

test "writer: the cap counts what an earlier run left in the file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmpDirPath(&tmp, &buf);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try pathFor(arena, dir, "resume");

    var first: Writer = .{ .path = path, .cap = 200 };
    try first.note(arena, 1, "a" ** 60);
    try first.note(arena, 2, "b" ** 60);
    // A resumed turn gets a fresh writer over the same file.
    var again: Writer = .{ .path = path, .cap = 200 };
    try again.note(arena, 3, "c" ** 60);
    try again.end(arena, "end_turn", 3, null);

    const text = try read(testing.allocator, dir, "resume");
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "ccc") == null);
    try testing.expect(std.mem.indexOf(u8, text, "\"kind\":\"truncated\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"kind\":\"end\"") != null);
}

test "writer: the first line past the cap still finds its folder, and the file is private" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmpDirPath(&tmp, &buf);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try pathFor(arena, dir, "tiny");

    var w: Writer = .{ .path = path, .cap = 10 };
    try w.note(arena, 1, "x" ** 100);
    const text = try read(testing.allocator, dir, "tiny");
    defer testing.allocator.free(text);
    try testing.expect(std.mem.startsWith(u8, text, "{\"kind\":\"truncated\""));

    const path_z = try arena.dupeZ(u8, path);
    const fd = c.open(path_z, .{ .ACCMODE = .RDONLY });
    try testing.expect(fd >= 0);
    defer _ = c.close(fd);
    var st: c.Stat = undefined;
    try testing.expectEqual(@as(c_int, 0), c.fstat(fd, &st));
    try testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(st.mode)) & 0o777);
}

test "writer: secrets in quotes, in nested JSON and under secret-named keys are hidden" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmpDirPath(&tmp, &buf);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try pathFor(arena, dir, "q");

    var w: Writer = .{ .path = path };
    // The tool's reply is JSON inside a JSON string: quotes escaped twice.
    const reply = "{\"output\":\"API_KEY=\\\"abcdefgh12345678\\\"\\n{\\\"password\\\": \\\"hunter2hunter2xx\\\"}\\nTOKEN='single-quoted-1'\"}";
    const result = try std.fmt.allocPrint(arena, "{{\"role\":\"user\",\"content\":[{{\"type\":\"tool_result\",\"tool_use_id\":\"t\",\"content\":{f},\"is_error\":false}}]}}", .{json.fmt(reply, .{})});
    try w.message(arena, 1, null, result);
    try w.message(arena, 2, "tool_use", "{\"role\":\"assistant\",\"content\":[{\"type\":\"tool_use\",\"id\":\"t\",\"name\":\"x\",\"input\":{\"api_key\":\"inputsecretvalue99\",\"command\":\"export DB_PASSWORD=\\\"cmdquoted123456\\\"\"}}]}");
    try w.start(arena, "q", "m", "PASSWORD=\"systemsecret1234\" is the login", "[]", 1, &.{});
    // Three levels of JSON in strings: no escaped quote the text rule knows.
    const deep_inner = "{\"password\":\"deepsecret12345\"}";
    const deep_mid = try std.fmt.allocPrint(arena, "{{\"log\":{f}}}", .{json.fmt(deep_inner, .{})});
    const deep_outer = try std.fmt.allocPrint(arena, "{{\"out\":{f}}}", .{json.fmt(deep_mid, .{})});
    try w.note(arena, 3, deep_outer);

    const text = try read(testing.allocator, dir, "q");
    defer testing.allocator.free(text);
    for ([_][]const u8{ "abcdefgh12345678", "hunter2hunter2xx", "single-quoted-1", "inputsecretvalue99", "cmdquoted123456", "systemsecret1234", "deepsecret12345" }) |secret| {
        try testing.expect(std.mem.indexOf(u8, text, secret) == null);
    }
    try testing.expect(std.mem.indexOf(u8, text, "\"command\"") != null);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
    while (lines.next()) |l| _ = try json.parseFromSliceLeaky(json.Value, arena, l, .{});
}

test "writer: a line with nothing to hide stays byte-identical" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmpDirPath(&tmp, &buf);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var w: Writer = .{ .path = try pathFor(arena, dir, "same") };
    const msg = "{\"role\":\"user\",\"content\":\"{\\\"output\\\": \\\"ran   fine\\\"}\"}";
    try w.message(arena, 1, null, msg);
    const text = try read(testing.allocator, dir, "same");
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, msg) != null);
}

test "read: a directory where the file should be is an error, not an empty transcript" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmpDirPath(&tmp, &buf);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try pathFor(arena, dir, "isdir");
    makeDir(path);
    _ = c.mkdir(try arena.dupeZ(u8, path), 0o700);
    try testing.expectError(error.NotAFile, read(testing.allocator, dir, "isdir"));
}

test "roleTurnId: a long step id is cut so the file stays readable" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const id = try roleTurnId(arena, 7, "s" ** 300);
    try testing.expectEqual(max_id_bytes, id.len);
    try testing.expect(validId(id));
}
