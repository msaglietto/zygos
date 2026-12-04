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
const fdstat = @import("../kernel/fdstat.zig");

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
    /// (`content`, serialized only when a transcript is kept). The assistant
    /// message the turn then keeps is the reply's non-empty text; it is not
    /// written a second time. Content nested past `max_depth` (a half-written
    /// tool input can be) is recorded as a placeholder string.
    pub fn cutOffReply(self: *Writer, arena: std.mem.Allocator, n: usize, content: json.Value, dropped_tool_calls: i64) error{OutOfMemory}!void {
        if (self.path == null) return;
        const too_deep_note = "\"[content nested too deep to record]\"";
        const raw = if (nestsWithin(content, 0))
            jsonx.rawJson(arena, content) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.NestingTooDeep => too_deep_note,
            }
        else
            too_deep_note;
        try self.put(arena, false, try std.fmt.allocPrint(
            arena,
            "\"kind\":\"reply\",\"step\":{d},\"stop_reason\":\"max_tokens\",\"dropped_tool_calls\":{d},\"content\":{s}",
            .{ n, dropped_tool_calls, raw },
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
        if (!self.ready) {
            // A resume appends to the same file: the cap counts what is there,
            // and a file already at the cap keeps its one marker.
            makeDir(path);
            self.written = fileSize(path);
            self.ready = true;
            if (self.written >= self.cap) self.truncated = true;
        }
        if (self.truncated and !closing) return;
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
    const changed = try redactValue(arena, &v, 0);
    if (!changed) return line;
    // The walk above caps depth far under the writer's limit; a value still
    // too deep keeps the line as it came, redacted as plain text.
    return jsonx.rawJson(arena, v) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NestingTooDeep => agui.redact(arena, line),
    };
}

/// Nesting levels redaction follows, counting a string that holds JSON as one
/// more level. A subtree nested deeper is replaced by `too_deep`: no stack to
/// overflow, and a value `rawJson` can still write (it stops at 256).
const max_depth = 64;

const too_deep = "[nested too deep to record]";

const RedactError = error{OutOfMemory};

/// Whether `v` nests no deeper than `max_depth`; the walk stops there.
fn nestsWithin(v: json.Value, depth: usize) bool {
    switch (v) {
        .array => |arr| {
            if (depth >= max_depth) return false;
            for (arr.items) |item| if (!nestsWithin(item, depth + 1)) return false;
        },
        .object => |obj| {
            if (depth >= max_depth) return false;
            var it = obj.iterator();
            while (it.next()) |e| if (!nestsWithin(e.value_ptr.*, depth + 1)) return false;
        },
        else => {},
    }
    return true;
}

fn redactValue(arena: std.mem.Allocator, v: *json.Value, depth: usize) RedactError!bool {
    var changed = false;
    switch (v.*) {
        .string => |str| if (try redactString(arena, str, depth)) |clean| {
            v.* = .{ .string = clean };
            changed = true;
        },
        .array => |*arr| {
            if (depth >= max_depth) {
                v.* = .{ .string = too_deep };
                return true;
            }
            // A non-UTF-8 string is written as an array of byte numbers.
            if (try redactBytes(arena, arr.items, depth)) |clean| {
                v.* = .{ .string = clean };
                return true;
            }
            for (arr.items) |*item| {
                if (try redactValue(arena, item, depth + 1)) changed = true;
            }
        },
        .object => |*obj| {
            if (depth >= max_depth) {
                v.* = .{ .string = too_deep };
                return true;
            }
            var it = obj.iterator();
            var key_changed = false;
            while (it.next()) |e| {
                if (try redactString(arena, e.key_ptr.*, depth + 1)) |_| key_changed = true;
                // A secret-named field loses its string value whole: the
                // name that gives it away is not in the value's text.
                if (e.value_ptr.* == .string and secretKey(e.key_ptr.*) and secretValue(e.value_ptr.string)) {
                    e.value_ptr.* = .{ .string = agui_redacted };
                    changed = true;
                } else if (try redactValue(arena, e.value_ptr, depth + 1)) changed = true;
            }
            if (key_changed) {
                // A secret used as a key: rebuild the map with redacted keys.
                // Two keys that redact alike both stay, the later suffixed.
                // `next` holds, per redacted name, the suffix to try next.
                var out: @TypeOf(obj.*) = .empty;
                var next: std.StringHashMapUnmanaged(usize) = .empty;
                var it2 = obj.iterator();
                while (it2.next()) |e| {
                    const base = (try redactString(arena, e.key_ptr.*, depth + 1)) orelse e.key_ptr.*;
                    var key = base;
                    if (out.contains(base)) {
                        const slot = try next.getOrPutValue(arena, base, 2);
                        while (true) {
                            key = try std.fmt.allocPrint(arena, "{s}#{d}", .{ base, slot.value_ptr.* });
                            slot.value_ptr.* += 1;
                            if (!out.contains(key)) break;
                        }
                    }
                    try out.put(arena, key, e.value_ptr.*);
                }
                obj.* = out;
                changed = true;
            }
        },
        else => {},
    }
    return changed;
}

/// An array of integers in 0..255 is the bytes of a string that is not UTF-8
/// (`std.json` writes such a string that way). The redacted text as a valid
/// UTF-8 string, or null when the bytes are not that or hold nothing to hide.
fn redactBytes(arena: std.mem.Allocator, items: []const json.Value, depth: usize) RedactError!?[]const u8 {
    if (items.len == 0) return null;
    const bytes = try arena.alloc(u8, items.len);
    for (items, bytes) |item, *b| {
        if (item != .integer or item.integer < 0 or item.integer > 255) return null;
        b.* = @intCast(item.integer);
    }
    const clean = (try redactString(arena, bytes, depth)) orelse return null;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < clean.len) {
        const n = std.unicode.utf8ByteSequenceLength(clean[i]) catch 1;
        if (n > 1 and i + n <= clean.len and std.unicode.utf8ValidateSlice(clean[i..][0..n])) {
            try out.appendSlice(arena, clean[i..][0..n]);
            i += n;
        } else {
            if (clean[i] < 0x80) try out.append(arena, clean[i]) else try out.appendSlice(arena, "\u{FFFD}");
            i += 1;
        }
    }
    return out.items;
}

const agui_redacted = "[REDACTED]";

/// The redacted text of `s`, or null when `s` holds nothing to hide.
fn redactString(arena: std.mem.Allocator, s: []const u8, depth: usize) RedactError!?[]const u8 {
    var text = s;
    const lead = std.mem.trimStart(u8, s, " \t\r\n");
    if (lead.len > 0 and (lead[0] == '{' or lead[0] == '[')) nested: {
        var inner = json.parseFromSliceLeaky(json.Value, arena, s, .{}) catch break :nested;
        if (try redactValue(arena, &inner, depth + 1)) text = jsonx.rawJson(arena, inner) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.NestingTooDeep => text,
        };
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
    // NONBLOCK: a FIFO planted here must not hang the open. NOFOLLOW: a link
    // is not a file this writer owns.
    const fd = c.open(path_z, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .NOFOLLOW = true, .CLOEXEC = true });
    if (fd < 0) return 0;
    defer _ = c.close(fd);
    const mode = fdstat.modeOfFd(fd) orelse return 0;
    if (!fdstat.isRegular(mode)) return 0;
    const end = c.lseek(fd, 0, c.SEEK.END);
    return if (end < 0) 0 else @intCast(end);
}

/// One append, closed before returning: the line is on disk when the turn
/// goes on. The file is private to the operator (0600): it holds whole tool
/// output. A symlink at the path is not followed, a FIFO or other non-regular
/// file is not opened for writing (NONBLOCK keeps that open from hanging; a
/// regular file ignores the flag), and an older file with a wider mode is
/// narrowed to its owner bits (at most 0600) or, if that fails, left unwritten.
fn appendLine(path: []const u8, line: []const u8) void {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_z = std.fmt.bufPrintZ(&buf, "{s}", .{path}) catch return;
    const fd = c.open(path_z, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true, .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true }, @as(c.mode_t, 0o600));
    if (fd < 0) return;
    defer _ = c.close(fd);
    const mode = fdstat.modeOfFd(fd) orelse return;
    if (!fdstat.isRegular(mode)) return;
    // Only narrow: a mode with bits beyond owner read/write keeps what the
    // owner had, so a 0200 file does not gain read.
    if (mode & 0o777 & ~@as(u32, 0o600) != 0 and c.fchmod(fd, @intCast(mode & 0o600)) != 0) return;
    var rest = line;
    while (rest.len > 0) {
        const n = c.write(fd, rest.ptr, rest.len);
        if (n <= 0) return;
        rest = rest[@intCast(n)..];
    }
}

/// The planning folder a `trace` target names: the target itself when it is a
/// directory (a folder may be called `review.jsonl`), else the parent of an
/// events file.
pub fn planningDirOf(target: []const u8) []const u8 {
    const trimmed = std.mem.trimEnd(u8, target, "/");
    if (!std.mem.endsWith(u8, trimmed, ".jsonl") or isDirectory(trimmed)) return trimmed;
    return std.fs.path.dirname(trimmed) orelse ".";
}

fn isDirectory(path: []const u8) bool {
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const path_z = std.fmt.bufPrintZ(&buf, "{s}", .{path}) catch return false;
    // NONBLOCK: a FIFO here must not hang the open.
    const fd = c.open(path_z, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true });
    if (fd < 0) return false;
    defer _ = c.close(fd);
    const mode = fdstat.modeOfFd(fd) orelse return false;
    return (mode & 0o170000) == 0o040000;
}

pub const ReadError = error{ BadId, NotFound, NotAFile, OutOfMemory };

/// The transcript `id` of the run whose planning folder is `planning`.
pub fn read(gpa: std.mem.Allocator, planning: []const u8, id: []const u8) ReadError![]u8 {
    if (!validId(id)) return error.BadId;
    const path_z = try std.fmt.allocPrintSentinel(gpa, "{s}/{s}/{s}.jsonl", .{ std.mem.trimEnd(u8, planning, "/"), dir_name, id }, 0);
    defer gpa.free(path_z);
    // NONBLOCK: a FIFO at the path is reported as `NotAFile`, not waited on.
    // NOFOLLOW: a symlink is not a transcript this writer made.
    const fd = c.open(path_z, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .NOFOLLOW = true, .CLOEXEC = true });
    if (fd < 0) return error.NotFound;
    defer _ = c.close(fd);
    const mode = fdstat.modeOfFd(fd) orelse return error.NotFound;
    if (!fdstat.isRegular(mode)) return error.NotAFile;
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
    const mode = fdstat.modeOfFd(fd) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u32, 0o600), mode & 0o777);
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

/// What one `note` of `text` leaves in a fresh transcript.
fn noteOnDisk(arena: std.mem.Allocator, dir: []const u8, id: []const u8, text: []const u8) ![]u8 {
    var w: Writer = .{ .path = try pathFor(arena, dir, id) };
    try w.note(arena, 1, text);
    return read(testing.allocator, dir, id);
}

test "writer: tool output that starts like JSON but is not one value still hides its secrets" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmpDirPath(&tmp, &buf);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const cases = [_][]const u8{
        "{\"a\":1}\n{\"password\":\"twoobjects12345\"}",
        "{\"password\":\"thenprose123456\"} and then some prose",
        "{\"a\":1} {\"to\\u006ben\":\"escapedname12345\"}",
    };
    const secrets = [_][]const u8{ "twoobjects12345", "thenprose123456", "escapedname12345" };
    for (cases, secrets, 0..) |text, secret, n| {
        const on_disk = try noteOnDisk(arena, dir, try std.fmt.allocPrint(arena, "ndjson{d}", .{n}), text);
        defer testing.allocator.free(on_disk);
        try testing.expect(std.mem.indexOf(u8, on_disk, secret) == null);
    }
}

test "writer: truncated pretty-printed JSON with the value on the next line hides it" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmpDirPath(&tmp, &buf);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // Cut after the value, and cut inside it: neither parses as JSON.
    const cases = [_][]const u8{
        "{\n  \"password\":\n    \"hunter2hunter2\"",
        "{\n  \"api_key\":\n    \"abcdefgh1234\",\n  \"user\":\n    \"bo",
        "{\n  \"api_key\":\n    \"abcdefgh1234",
    };
    const secrets = [_][]const u8{ "hunter2hunter2", "abcdefgh1234", "abcdefgh1234" };
    for (cases, secrets, 0..) |text, secret, n| {
        const on_disk = try noteOnDisk(arena, dir, try std.fmt.allocPrint(arena, "cut{d}", .{n}), text);
        defer testing.allocator.free(on_disk);
        try testing.expect(std.mem.indexOf(u8, on_disk, secret) == null);
        try testing.expect(std.mem.indexOf(u8, on_disk, "[REDACTED]") != null);
    }
}

test "writer: a line that is not JSON falls back to rules that see escaped names" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmpDirPath(&tmp, &buf);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A raw message that is not valid JSON makes the whole line unparseable.
    var w: Writer = .{ .path = try pathFor(arena, dir, "badline") };
    try w.message(arena, 1, null, "{\"pass\\u0077ord\":\"escapedbad12345\",\"x\"\n:\n\"y\"} junk");
    const text = try read(testing.allocator, dir, "badline");
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "escapedbad12345") == null);
}

extern "c" fn mkfifo(path: [*:0]const u8, mode: c.mode_t) c_int;

/// Up to the first 4 KiB of the file at `path`.
fn readFileForTest(arena: std.mem.Allocator, path: []const u8) ![]u8 {
    const path_z = try arena.dupeZ(u8, path);
    const fd = c.open(path_z, .{ .ACCMODE = .RDONLY });
    if (fd < 0) return error.NotFound;
    defer _ = c.close(fd);
    var chunk: [4096]u8 = undefined;
    const n = c.read(fd, &chunk, chunk.len);
    if (n < 0) return error.NotFound;
    return arena.dupe(u8, chunk[0..@intCast(n)]);
}

test "writer: a symlink at the transcript path is refused and its target is left alone" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmpDirPath(&tmp, &buf);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const victim = try std.fmt.allocPrint(arena, "{s}/victim.txt", .{dir});
    const victim_z = try arena.dupeZ(u8, victim);
    const vfd = c.open(victim_z, .{ .ACCMODE = .WRONLY, .CREAT = true }, @as(c.mode_t, 0o600));
    try testing.expect(vfd >= 0);
    try testing.expectEqual(@as(isize, 4), c.write(vfd, "KEEP", 4));
    _ = c.close(vfd);

    const path = try pathFor(arena, dir, "linked");
    makeDir(path);
    try testing.expectEqual(@as(c_int, 0), c.symlink(victim_z, try arena.dupeZ(u8, path)));

    var w: Writer = .{ .path = path };
    try w.note(arena, 1, "planted");
    try w.end(arena, "end_turn", 1, null);
    try testing.expectEqualStrings("KEEP", try readFileForTest(arena, victim));
}

test "writer: a FIFO at the transcript path is refused without blocking and gets no bytes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmpDirPath(&tmp, &buf);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // No reader: a blocking open would hang here for good.
    const lone = try pathFor(arena, dir, "lone");
    makeDir(lone);
    try testing.expectEqual(@as(c_int, 0), mkfifo(try arena.dupeZ(u8, lone), 0o600));
    var probe: FifoProbe = .{ .kind = .note, .path = lone };
    try testing.expect(try probe.finishes(try arena.dupeZ(u8, lone)));

    // A reader present: the open would succeed, so only the type check keeps
    // the bytes out of the pipe.
    const held = try pathFor(arena, dir, "held");
    const held_z = try arena.dupeZ(u8, held);
    try testing.expectEqual(@as(c_int, 0), mkfifo(held_z, 0o600));
    const hold = c.open(held_z, .{ .ACCMODE = .RDWR, .NONBLOCK = true });
    try testing.expect(hold >= 0);
    defer _ = c.close(hold);
    var w2: Writer = .{ .path = held };
    try w2.note(arena, 1, "planted");
    var chunk: [64]u8 = undefined;
    try testing.expect(c.read(hold, &chunk, chunk.len) <= 0);
}

/// One call on a thread, so that a call that blocks on a FIFO fails the test
/// instead of hanging the run: if it is still stuck after a second, opening
/// the other end of the FIFO wakes it (a reader for a blocked write open, a
/// writer for a blocked read open) and the test fails.
const FifoProbe = struct {
    kind: enum { is_directory, read_refused, note },
    path: []const u8,
    dir: []const u8 = "",
    id: []const u8 = "",
    done: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
    refused: bool = false,
    read_err: ?ReadError = null,

    fn run(self: *FifoProbe) void {
        switch (self.kind) {
            .is_directory => self.refused = !isDirectory(self.path),
            .read_refused => {
                if (read(testing.allocator, self.dir, self.id)) |text| {
                    testing.allocator.free(text);
                } else |err| {
                    self.refused = true;
                    self.read_err = err;
                }
            },
            .note => {
                var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
                defer arena_state.deinit();
                var w: Writer = .{ .path = self.path };
                w.note(arena_state.allocator(), 1, "planted") catch {};
                self.refused = true;
            },
        }
        self.done.store(true, .release);
    }

    /// True when the call returned in time and refused (or said "not a directory").
    fn finishes(self: *FifoProbe, fifo_z: [*:0]const u8) !bool {
        const thread = try std.Thread.spawn(.{}, run, .{self});
        var waited: usize = 0;
        while (!self.done.load(.acquire) and waited < 100) : (waited += 1) {
            var ts: std.c.timespec = .{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
            _ = std.c.nanosleep(&ts, null);
        }
        const in_time = self.done.load(.acquire);
        // Both ends stay open until the thread is gone, so a woken write
        // lands in the pipe instead of raising SIGPIPE.
        var wake_r: c_int = -1;
        var wake_w: c_int = -1;
        if (!in_time) {
            wake_r = c.open(fifo_z, .{ .ACCMODE = .RDONLY, .NONBLOCK = true });
            wake_w = c.open(fifo_z, .{ .ACCMODE = .WRONLY, .NONBLOCK = true });
        }
        thread.join();
        if (wake_r >= 0) _ = c.close(wake_r);
        if (wake_w >= 0) _ = c.close(wake_w);
        return in_time and self.refused;
    }
};

test "isDirectory: a FIFO with no writer does not block and is not a directory" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmpDirPath(&tmp, &buf);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const fifo = try std.fmt.allocPrint(arena, "{s}/pipe", .{dir});
    const fifo_z = try arena.dupeZ(u8, fifo);
    try testing.expectEqual(@as(c_int, 0), mkfifo(fifo_z, 0o600));
    var probe: FifoProbe = .{ .kind = .is_directory, .path = fifo };
    try testing.expect(try probe.finishes(fifo_z));
}

test "read: a FIFO at the transcript path is refused without blocking" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmpDirPath(&tmp, &buf);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const path = try pathFor(arena, dir, "pipe");
    makeDir(path);
    const fifo_z = try arena.dupeZ(u8, path);
    try testing.expectEqual(@as(c_int, 0), mkfifo(fifo_z, 0o600));
    var probe: FifoProbe = .{ .kind = .read_refused, .path = path, .dir = dir, .id = "pipe" };
    try testing.expect(try probe.finishes(fifo_z));
    try testing.expectEqual(@as(?ReadError, error.NotAFile), probe.read_err);
}

test "read: a symlink at the transcript path is refused" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmpDirPath(&tmp, &buf);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const target = try std.fmt.allocPrint(arena, "{s}/target.txt", .{dir});
    const target_z = try arena.dupeZ(u8, target);
    const tfd = c.open(target_z, .{ .ACCMODE = .WRONLY, .CREAT = true }, @as(c.mode_t, 0o600));
    try testing.expect(tfd >= 0);
    try testing.expectEqual(@as(isize, 6), c.write(tfd, "secret", 6));
    _ = c.close(tfd);

    const path = try pathFor(arena, dir, "viewed");
    makeDir(path);
    try testing.expectEqual(@as(c_int, 0), c.symlink(target_z, try arena.dupeZ(u8, path)));
    try testing.expectError(error.NotFound, read(testing.allocator, dir, "viewed"));
}

test "writer: a permissive file already at the path is tightened to 0600 and appended to" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmpDirPath(&tmp, &buf);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const path = try pathFor(arena, dir, "loose");
    makeDir(path);
    const path_z = try arena.dupeZ(u8, path);
    const pfd = c.open(path_z, .{ .ACCMODE = .WRONLY, .CREAT = true }, @as(c.mode_t, 0o644));
    try testing.expect(pfd >= 0);
    try testing.expectEqual(@as(c_int, 0), c.fchmod(pfd, 0o644));
    _ = c.close(pfd);

    var w: Writer = .{ .path = path };
    try w.note(arena, 1, "added");
    const fd = c.open(path_z, .{ .ACCMODE = .RDONLY });
    try testing.expect(fd >= 0);
    defer _ = c.close(fd);
    const mode = fdstat.modeOfFd(fd) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(u32, 0o600), mode & 0o777);
    try testing.expect(std.mem.indexOf(u8, try readFileForTest(arena, path), "added") != null);
}

test "writer: a write-only file already at the path stays write-only" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmpDirPath(&tmp, &buf);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const path = try pathFor(arena, dir, "wonly");
    makeDir(path);
    const path_z = try arena.dupeZ(u8, path);
    const pfd = c.open(path_z, .{ .ACCMODE = .WRONLY, .CREAT = true }, @as(c.mode_t, 0o200));
    try testing.expect(pfd >= 0);
    try testing.expectEqual(@as(c_int, 0), c.fchmod(pfd, 0o200));
    _ = c.close(pfd);

    var w: Writer = .{ .path = path };
    try w.note(arena, 1, "added");
    const fd = c.open(path_z, .{ .ACCMODE = .WRONLY });
    try testing.expect(fd >= 0);
    defer _ = c.close(fd);
    const mode = fdstat.modeOfFd(fd) orelse return error.TestUnexpectedResult;
    // Owner read was not added; a wider mode is never the result.
    try testing.expectEqual(@as(u32, 0), mode & 0o777 & ~@as(u32, 0o200));
    try testing.expect(c.lseek(fd, 0, c.SEEK.END) > 0);
}

fn clockMs() i64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &ts) != 0) return 0;
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), std.time.ns_per_ms);
}

test "writer: a note with a secret key and a long run of name starts is written in linear time" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmpDirPath(&tmp, &buf);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var w: Writer = .{ .path = try pathFor(arena, dir, "hostile") };
    const start = clockMs();
    try w.note(arena, 1, "Output: {\"password\":\"" ++ "token:" ** 10000 ++ "\"} junk");
    // Linear code takes milliseconds in a debug build; quadratic takes seconds.
    try testing.expect(clockMs() - start < 3000);
    const text = try read(testing.allocator, dir, "hostile");
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "[REDACTED]") != null);
    try testing.expect(std.mem.indexOf(u8, text, "token:token:") == null);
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

test "redaction: a subtree past the depth limit is replaced by a placeholder, never followed" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // A tool result whose text is 300 arrays deep around a secret.
    const deep = "[" ** 300 ++ "{\"password\":\"sample-secret-123\"}" ++ "]" ** 300;
    const msg = try std.fmt.allocPrint(arena, "{{\"role\":\"user\",\"content\":[{{\"type\":\"tool_result\",\"content\":{f}}}]}}", .{json.fmt(deep, .{})});
    const out = try redactLine(arena, try std.fmt.allocPrint(arena, "{{\"message\":{s}}}", .{msg}));
    try testing.expect(std.mem.indexOf(u8, out, "sample-secret-123") == null);
    try testing.expect(std.mem.indexOf(u8, out, too_deep) != null);
    _ = try json.parseFromSliceLeaky(json.Value, arena, out, .{});

    // The line itself too deep: the subtree goes, the line stays JSON.
    const line = try std.fmt.allocPrint(arena, "{s}{{\"token\":\"sk-abcdefghijklmnopqrstuvwxyz0123\"}}{s}", .{ "[" ** 300, "]" ** 300 });
    const cut = try redactLine(arena, line);
    try testing.expect(std.mem.indexOf(u8, cut, "sk-abcdefghijklmnopqrstuvwxyz0123") == null);
    try testing.expect(std.mem.indexOf(u8, cut, too_deep) != null);
    _ = try json.parseFromSliceLeaky(json.Value, arena, cut, .{});

    // A very deep tool output does not overflow the stack.
    const huge = "[" ** 100_000 ++ "]" ** 100_000;
    const big = try std.fmt.allocPrint(arena, "{{\"output\":{f}}}", .{json.fmt(huge, .{})});
    _ = try redactLine(arena, big);
}

test "redaction: objects nested past the depth limit are replaced by a placeholder too" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // The line itself: 300 objects deep around a secret.
    const line = try std.fmt.allocPrint(
        arena,
        "{s}{{\"token\":\"sk-abcdefghijklmnopqrstuvwxyz0123\"}}{s}",
        .{ "{\"a\":" ** 300, "}" ** 300 },
    );
    const cut = try redactLine(arena, line);
    try testing.expect(std.mem.indexOf(u8, cut, "sk-abcdefghijklmnopqrstuvwxyz0123") == null);
    try testing.expect(std.mem.indexOf(u8, cut, too_deep) != null);
    _ = try json.parseFromSliceLeaky(json.Value, arena, cut, .{});

    // A tool result whose text is 300 objects deep: one level per string too.
    const deep = "{\"a\":" ** 300 ++ "{\"password\":\"sample-secret-123\"}" ++ "}" ** 300;
    const msg = try std.fmt.allocPrint(arena, "{{\"role\":\"user\",\"content\":[{{\"type\":\"tool_result\",\"content\":{f}}}]}}", .{json.fmt(deep, .{})});
    const out = try redactLine(arena, try std.fmt.allocPrint(arena, "{{\"message\":{s}}}", .{msg}));
    try testing.expect(std.mem.indexOf(u8, out, "sample-secret-123") == null);
    try testing.expect(std.mem.indexOf(u8, out, too_deep) != null);
    _ = try json.parseFromSliceLeaky(json.Value, arena, out, .{});
}

test "redaction: siblings of a too-deep subtree are still redacted, and the line stays JSON" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const line = try std.fmt.allocPrint(
        arena,
        "{{\"deep\":{s}1{s},\"token_counts\":[12345678,1],\"out\":{f}}}",
        .{ "[" ** 300, "]" ** 300, json.fmt("{\"o\":\"API_KEY=\\\"fixture-secret-12345\\\"\"}", .{}) },
    );
    const out = try redactLine(arena, line);
    const v = try json.parseFromSliceLeaky(json.Value, arena, out, .{});
    try testing.expect(std.mem.indexOf(u8, out, "fixture-secret-12345") == null);
    try testing.expect(std.mem.indexOf(u8, out, too_deep) != null);
    try testing.expect(std.mem.indexOf(u8, out, "\"token_counts\":[12345678,1]") != null);
    try testing.expect(v.object.get("out") != null);
}

test "redaction: a non-UTF-8 tool output, written as byte numbers, is redacted" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmpDirPath(&tmp, &buf);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const output = "API_KEY=\"abcdefgh12345678\"\n{\"password\": \"hunter2hunter2xx\"}\nbin:\xff\xfe";
    const reply = try std.fmt.allocPrint(arena, "{{\"exit_code\":0,\"output\":{f}}}", .{json.fmt(output, .{})});
    const msg = try std.fmt.allocPrint(arena, "{{\"role\":\"user\",\"content\":[{{\"type\":\"tool_result\",\"tool_use_id\":\"t\",\"content\":{f},\"is_error\":false}}]}}", .{json.fmt(reply, .{})});
    var w: Writer = .{ .path = try pathFor(arena, dir, "bytes") };
    try w.results(arena, 1, msg, &.{});

    const text = try read(testing.allocator, dir, "bytes");
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "abcdefgh12345678") == null);
    try testing.expect(std.mem.indexOf(u8, text, "hunter2hunter2xx") == null);
    // Redacted text, not byte numbers.
    try testing.expect(std.mem.indexOf(u8, text, "[REDACTED]") != null);
    try testing.expect(std.mem.indexOf(u8, text, "65,80,73") == null);
}

test "writer: a resumed writer on a full file adds no second marker and no content" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmpDirPath(&tmp, &buf);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const path = try pathFor(arena, dir, "full");

    var first: Writer = .{ .path = path, .cap = 200 };
    try first.note(arena, 1, "a" ** 140);
    try first.note(arena, 2, "b" ** 300); // past the cap; the marker fills the rest
    var second: Writer = .{ .path = path, .cap = 200 };
    try second.note(arena, 3, "later-note");
    try second.end(arena, "end_turn", 3, null);

    const text = try read(testing.allocator, dir, "full");
    defer testing.allocator.free(text);
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, "\"kind\":\"truncated\""));
    try testing.expect(std.mem.indexOf(u8, text, "later-note") == null);
    try testing.expect(std.mem.indexOf(u8, text, "\"kind\":\"end\"") != null);
}

test "cutOffReply: content nested past the depth limit is a placeholder, and no path means no work" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmpDirPath(&tmp, &buf);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const deep_text = "[" ** 300 ++ "]" ** 300;
    const deep = try json.parseFromSliceLeaky(json.Value, arena, deep_text, .{ .max_value_len = null });

    var none: Writer = .{};
    try none.cutOffReply(arena, 1, deep, 1);

    var w: Writer = .{ .path = try pathFor(arena, dir, "co") };
    try w.cutOffReply(arena, 1, deep, 2);
    const shallow = try json.parseFromSliceLeaky(json.Value, arena, "[{\"type\":\"text\",\"text\":\"hi\"}]", .{});
    try w.cutOffReply(arena, 2, shallow, 0);

    const text = try read(testing.allocator, dir, "co");
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "\"content\":\"[content nested too deep to record]\"") != null);
    try testing.expect(std.mem.indexOf(u8, text, "\"content\":[{\"type\":\"text\",\"text\":\"hi\"}]") != null);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\n"), '\n');
    while (lines.next()) |l| _ = try json.parseFromSliceLeaky(json.Value, arena, l, .{});
}

test "redaction: a secret used as an object key is hidden and no value is lost" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const line = "{\"input\":{\"sk-abcdefghijklmnopqrstuvwxyz0123\":true,\"sk-zyxwvutsrqponmlkjihgfedcba9876\":2,\"plain\":1}}";
    const out = try redactLine(arena, line);
    try testing.expect(std.mem.indexOf(u8, out, "sk-abcdefghijklmnopqrstuvwxyz0123") == null);
    try testing.expect(std.mem.indexOf(u8, out, "sk-zyxwvutsrqponmlkjihgfedcba9876") == null);
    const v = try json.parseFromSliceLeaky(json.Value, arena, out, .{});
    const input = v.object.get("input").?.object;
    try testing.expectEqual(@as(usize, 3), input.count());
    try testing.expect(input.get("[REDACTED]").?.bool);
    try testing.expectEqual(@as(i64, 2), input.get("[REDACTED]#2").?.integer);
    try testing.expectEqual(@as(i64, 1), input.get("plain").?.integer);
}

test "redaction: many keys that redact alike all survive, and a literal suffixed key is skipped" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var line: std.ArrayList(u8) = .empty;
    try line.appendSlice(arena, "{\"input\":{\"[REDACTED]#2\":-1");
    for (0..2000) |i| try line.print(arena, ",\"sk-abcdefghijklmnopqrstuv{d:0>6}\":{d}", .{ i, i });
    try line.appendSlice(arena, "}}");
    const out = try redactLine(arena, line.items);
    const v = try json.parseFromSliceLeaky(json.Value, arena, out, .{});
    const input = v.object.get("input").?.object;
    try testing.expectEqual(@as(usize, 2001), input.count());
    try testing.expectEqual(@as(i64, -1), input.get("[REDACTED]#2").?.integer);
}

test "planningDirOf: a directory named like an events file is the planning folder" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = try tmpDirPath(&tmp, &buf);
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const review = try std.fmt.allocPrint(arena, "{s}/review.jsonl", .{dir});
    _ = c.mkdir(try arena.dupeZ(u8, review), 0o700);
    try testing.expectEqualStrings(review, planningDirOf(review));
    try testing.expectEqualStrings(review, planningDirOf(try std.fmt.allocPrint(arena, "{s}/", .{review})));
    // A file (or a path that is not there) resolves to its parent.
    const events = try std.fmt.allocPrint(arena, "{s}/events.jsonl", .{dir});
    try testing.expectEqualStrings(dir, planningDirOf(events));
    try testing.expectEqualStrings(".", planningDirOf("events.jsonl"));
    try testing.expectEqualStrings("plan", planningDirOf("plan/"));
}
