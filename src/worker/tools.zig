//! Agent-tools worker (T5) — bus glue over tools_ops.zig's pure operations.
//! Registers `zygos::tools::{bash,read_file,write_file}` (the bench's) and
//! `zygos::files::{read_file,write_file,edit_file}` (a mission's: numbered,
//! paged reads, symlink-contained, regular files only), all confined to the
//! workspace root. The two sets share model-facing names, not function ids. Operational failures reply as structured payloads
//! (`{"error":"PathEscapesWorkspace"}`) so the model sees them as tool
//! results; only malformed requests fail the bus call.

const std = @import("std");
const jsonx = @import("jsonx.zig");
const json = std.json;
const actor_mod = @import("../kernel/actor.zig");
const inproc = @import("../kernel/inproc.zig");
const sync = @import("../kernel/sync.zig");
const ops = @import("tools_ops.zig");

pub const ToolsWorker = struct {
    gpa: std.mem.Allocator,
    worker: *inproc.Worker,
    root: []const u8, // owned
    ws: ops.Workspace,
    /// Read-file lines only. Bash and every other tool leave this at zero.
    /// Guarded: the bus may deliver concurrent reads.
    mutex: sync.Mutex = .{},
    lines_read: u64 = 0,

    pub fn start(
        gpa: std.mem.Allocator,
        actor: *actor_mod.Actor,
        registry: *inproc.Registry,
        workspace_root: []const u8,
    ) !*ToolsWorker {
        const self = try gpa.create(ToolsWorker);
        errdefer gpa.destroy(self);
        self.* = .{
            .gpa = gpa,
            .worker = try inproc.Worker.spawn(gpa, actor, registry, "agent-tools"),
            .root = try gpa.dupe(u8, workspace_root),
            .ws = undefined,
        };
        self.ws = ops.Workspace.init(self.root);
        errdefer self.worker.stop();
        try self.worker.registerFunction("zygos::tools::bash", self, &bashHandler);
        try self.worker.registerFunction("zygos::tools::read_file", self, &readHandler);
        try self.worker.registerFunction(ops.read_numbered_function, self, &readNumberedHandler);
        try self.worker.registerFunction("zygos::tools::write_file", self, &writeHandler);
        try self.worker.registerFunction(ops.write_contained_function, self, &writeContainedHandler);
        try self.worker.registerFunction(ops.edit_function, self, &editHandler);
        try self.worker.registerFunction(ops.check_function, self, &checkHandler);
        return self;
    }

    pub fn stop(self: *ToolsWorker) void {
        self.worker.stop();
        self.mutex.deinit();
        self.gpa.free(self.root);
        const gpa = self.gpa;
        gpa.destroy(self);
    }

    /// Lines returned by successful `read_file` calls since start.
    pub fn linesRead(self: *ToolsWorker) u64 {
        self.mutex.lock();
        defer self.mutex.unlock();
        return self.lines_read;
    }

    fn addLines(self: *ToolsWorker, content: []const u8) void {
        self.mutex.lock();
        defer self.mutex.unlock();
        self.lines_read += ops.countLines(content);
    }

    fn bashHandler(ctx: ?*anyopaque, arena: std.mem.Allocator, request_json: []const u8) error{ Failed, OutOfMemory }![]const u8 {
        const self: *ToolsWorker = @ptrCast(@alignCast(ctx.?));
        const obj = try parseObject(arena, request_json);
        const command = strField(obj, "command") orelse return error.Failed;
        // A caller-supplied bound only ever shortens the workspace deadline.
        var ws = self.ws;
        if (jsonx.uintField(obj, "timeout_ms")) |bound| {
            if (bound > 0 and bound < ws.shell_timeout_ms) ws.shell_timeout_ms = @intCast(bound);
        }

        const result = ops.bash(self.gpa, ws, command) catch |err| return opError(arena, err);
        defer self.gpa.free(result.output);
        return std.fmt.allocPrint(arena, "{{\"exit_code\":{d},\"output\":{f}}}", .{
            result.exit_code,
            json.fmt(result.output, .{}),
        });
    }

    /// The mission's command step: the same shell as `bash` (workspace cwd,
    /// scrubbed env, output cap), with the operator's time limit instead of
    /// the model's. No `timeout_ms` is a malformed request: a limit is always set.
    fn checkHandler(ctx: ?*anyopaque, arena: std.mem.Allocator, request_json: []const u8) error{ Failed, OutOfMemory }![]const u8 {
        const self: *ToolsWorker = @ptrCast(@alignCast(ctx.?));
        const obj = try parseObject(arena, request_json);
        const command = strField(obj, "command") orelse return error.Failed;
        const limit = jsonx.uintField(obj, "timeout_ms") orelse return error.Failed;
        if (limit == 0 or limit > std.math.maxInt(u32)) return error.Failed;
        var ws = self.ws;
        ws.shell_timeout_ms = @intCast(limit);

        const result = ops.bash(self.gpa, ws, command) catch |err| return opError(arena, err);
        defer self.gpa.free(result.output);
        // Lossy: the JSON writer sends invalid UTF-8 as a number array, and a
        // passing check must not turn into an unreadable reply over one stray byte.
        const text = try lossyUtf8(arena, result.output);
        return std.fmt.allocPrint(arena, "{{\"exit_code\":{d},\"output\":{f}}}", .{
            result.exit_code,
            json.fmt(text, .{}),
        });
    }

    fn readHandler(ctx: ?*anyopaque, arena: std.mem.Allocator, request_json: []const u8) error{ Failed, OutOfMemory }![]const u8 {
        const self: *ToolsWorker = @ptrCast(@alignCast(ctx.?));
        const obj = try parseObject(arena, request_json);
        const path = strField(obj, "path") orelse return error.Failed;

        const content = ops.readFile(self.gpa, self.ws, path) catch |err| return opError(arena, err);
        defer self.gpa.free(content);
        self.addLines(content);
        return std.fmt.allocPrint(arena, "{{\"content\":{f}}}", .{json.fmt(content, .{})});
    }

    /// The mission `read_file`: numbered lines, `offset` (1-based) and `limit`.
    /// Not counted in `lines_read`, which is the bench's source-line record.
    fn readNumberedHandler(ctx: ?*anyopaque, arena: std.mem.Allocator, request_json: []const u8) error{ Failed, OutOfMemory }![]const u8 {
        const self: *ToolsWorker = @ptrCast(@alignCast(ctx.?));
        const obj = try parseObject(arena, request_json);
        const path = strField(obj, "path") orelse return error.Failed;
        const offset = jsonx.uintFieldOr(obj, "offset", 1);
        const limit = jsonx.uintFieldOr(obj, "limit", ops.read_default_limit);

        const content = ops.readNumbered(self.gpa, self.ws, path, offset, limit) catch |err| switch (err) {
            error.NotText => return errorMessage(arena, "{s} is not UTF-8 text, so read_file cannot show it. Use bash (for example `file` or `xxd`).", .{path}),
            else => return fileError(arena, err, path, "read_file"),
        };
        defer self.gpa.free(content);
        return std.fmt.allocPrint(arena, "{{\"content\":{f}}}", .{json.fmt(content, .{})});
    }

    fn editHandler(ctx: ?*anyopaque, arena: std.mem.Allocator, request_json: []const u8) error{ Failed, OutOfMemory }![]const u8 {
        const self: *ToolsWorker = @ptrCast(@alignCast(ctx.?));
        const obj = try parseObject(arena, request_json);
        const path = strField(obj, "path") orelse return error.Failed;
        const old = strField(obj, "old") orelse return error.Failed;
        const new = strField(obj, "new") orelse return error.Failed;
        const replace_all = if (obj.get("replace_all")) |v| (v == .bool and v.bool) else false;

        const outcome = ops.editFile(self.gpa, self.ws, path, old, new, replace_all) catch |err|
            return fileError(arena, err, path, "edit_file");
        switch (outcome) {
            .replaced => |n| return std.fmt.allocPrint(arena, "{{\"ok\":true,\"replacements\":{d}}}", .{n}),
            .rejected => |msg| {
                defer self.gpa.free(msg);
                return errorMessage(arena, "{s}", .{msg});
            },
        }
    }

    fn writeContainedHandler(ctx: ?*anyopaque, arena: std.mem.Allocator, request_json: []const u8) error{ Failed, OutOfMemory }![]const u8 {
        const self: *ToolsWorker = @ptrCast(@alignCast(ctx.?));
        const obj = try parseObject(arena, request_json);
        const path = strField(obj, "path") orelse return error.Failed;
        const content = strField(obj, "content") orelse return error.Failed;

        ops.writeFileContained(self.gpa, self.ws, path, content) catch |err| return fileError(arena, err, path, "write_file");
        return arena.dupe(u8, "{\"ok\":true}");
    }

    fn writeHandler(ctx: ?*anyopaque, arena: std.mem.Allocator, request_json: []const u8) error{ Failed, OutOfMemory }![]const u8 {
        const self: *ToolsWorker = @ptrCast(@alignCast(ctx.?));
        const obj = try parseObject(arena, request_json);
        const path = strField(obj, "path") orelse return error.Failed;
        const content = strField(obj, "content") orelse return error.Failed;

        ops.writeFile(self.gpa, self.ws, path, content) catch |err| return opError(arena, err);
        return arena.dupe(u8, "{\"ok\":true}");
    }
};

fn opError(arena: std.mem.Allocator, err: ops.OpsError) error{ Failed, OutOfMemory }![]const u8 {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    return std.fmt.allocPrint(arena, "{{\"error\":\"{t}\"}}", .{err});
}

/// `s` with every invalid UTF-8 byte replaced by U+FFFD.
fn lossyUtf8(arena: std.mem.Allocator, s: []const u8) error{OutOfMemory}![]const u8 {
    if (std.unicode.utf8ValidateSlice(s)) return s;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 0;
        if (n > 0 and i + n <= s.len and std.unicode.utf8ValidateSlice(s[i .. i + n])) {
            try out.appendSlice(arena, s[i .. i + n]);
            i += n;
        } else {
            try out.appendSlice(arena, "\u{FFFD}");
            i += 1;
        }
    }
    return out.items;
}

/// `{"error":"<message>"}` for a failure the model can act on.
fn errorMessage(arena: std.mem.Allocator, comptime fmt: []const u8, args: anytype) error{OutOfMemory}![]const u8 {
    const msg = try std.fmt.allocPrint(arena, fmt, args);
    return std.fmt.allocPrint(arena, "{{\"error\":{f}}}", .{json.fmt(msg, .{})});
}

/// A mission file tool's failure as a message that says what happened.
/// `PathEscapesWorkspace` keeps its bare name, as for the bench tools.
fn fileError(arena: std.mem.Allocator, err: ops.OpsError, path: []const u8, tool: []const u8) error{ Failed, OutOfMemory }![]const u8 {
    return switch (err) {
        error.NotFound => if (std.mem.eql(u8, tool, "read_file"))
            errorMessage(arena, "{s} does not exist.", .{path})
        else
            errorMessage(arena, "{s} does not exist. Use write_file to create it.", .{path}),
        error.OutsideWorkspace => errorMessage(arena, "{s}: path resolves outside the workspace (through a symbolic link).", .{path}),
        error.NotRegular => errorMessage(arena, "{s} is not a regular file.", .{path}),
        error.AccessDenied => errorMessage(arena, "{s}: permission denied or the write failed; the file was not changed.", .{path}),
        error.OpenFailed => errorMessage(arena, "{s} could not be opened.", .{path}),
        else => opError(arena, err),
    };
}

fn parseObject(arena: std.mem.Allocator, request_json: []const u8) error{Failed}!json.ObjectMap {
    const root = json.parseFromSliceLeaky(json.Value, arena, request_json, .{}) catch
        return error.Failed;
    return if (root == .object) root.object else error.Failed;
}

const strField = jsonx.strField;

// ===========================================================================
// Tests — bus-level round-trips over a real kernel; the op edge cases live
// in tools_ops.zig.
// ===========================================================================

const testing = std.testing;

// libc realpath (io-free); std's Dir.realPath needs an Io instance.
extern "c" fn realpath(path: [*:0]const u8, resolved: [*]u8) ?[*:0]u8;

const Harness = struct {
    registry: inproc.Registry,
    actor: actor_mod.Actor,
    kernel: std.Thread,
    tools: *ToolsWorker,
    caller: *inproc.Worker,
    tmp: std.testing.TmpDir,
    root_buf: [std.fs.max_path_bytes]u8,

    fn init(gpa: std.mem.Allocator) !*Harness {
        const self = try gpa.create(Harness);
        self.tmp = std.testing.tmpDir(.{});
        var rel_buf: [std.fs.max_path_bytes]u8 = undefined;
        const rel = try std.fmt.bufPrintZ(&rel_buf, ".zig-cache/tmp/{s}", .{self.tmp.sub_path});
        const resolved = realpath(rel, &self.root_buf) orelse return error.RealpathFailed;
        const root = std.mem.span(resolved);
        self.registry = inproc.Registry.init(gpa, null);
        self.actor = try actor_mod.Actor.init(gpa, .{}, self.registry.outbound());
        self.kernel = try std.Thread.spawn(.{}, actor_mod.Actor.run, .{&self.actor});
        self.tools = try ToolsWorker.start(gpa, &self.actor, &self.registry, root);
        self.caller = try inproc.Worker.spawn(gpa, &self.actor, &self.registry, "caller");
        return self;
    }

    fn deinit(self: *Harness) void {
        const gpa = self.actor.gpa;
        self.caller.stop();
        self.tools.stop();
        self.actor.post(.shutdown);
        self.kernel.join();
        self.actor.deinit();
        self.registry.deinit();
        self.tmp.cleanup();
        gpa.destroy(self);
    }
};

fn testClockMs() i64 {
    var ts: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &ts) != 0) return 0;
    return @as(i64, @intCast(ts.sec)) * 1000 + @divTrunc(@as(i64, @intCast(ts.nsec)), std.time.ns_per_ms);
}

test "bash tool: a timeout_ms input shortens the deadline and never lengthens it" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const started = testClockMs();
    const res = try h.caller.call("zygos::tools::bash", "{\"command\":\"sleep 2\",\"timeout_ms\":30}");
    defer res.deinit(testing.allocator);
    try testing.expect(testClockMs() - started < 1500);
    try testing.expect(res == .ok);
    try testing.expect(std.mem.indexOf(u8, res.ok, "ExecFailed") != null);

    // Longer than the workspace limit: the limit stands.
    try testing.expectEqual(@as(u32, 120_000), h.tools.ws.shell_timeout_ms);
    const quick = try h.caller.call("zygos::tools::bash", "{\"command\":\"echo bounded\",\"timeout_ms\":999999999}");
    defer quick.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, quick.ok, "bounded") != null);
}

test "bash tool runs over the bus and reports exit code and output" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();

    const res = try h.caller.call("zygos::tools::bash", "{\"command\":\"echo bus-hi\"}");
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);

    var p = try json.parseFromSlice(json.Value, testing.allocator, res.ok, .{});
    defer p.deinit();
    try testing.expectEqual(@as(i64, 0), p.value.object.get("exit_code").?.integer);
    try testing.expectEqualStrings("bus-hi\n", p.value.object.get("output").?.string);
}

test "check function: runs the command with the caller's limit, which is required" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const ok = try h.caller.call(ops.check_function, "{\"command\":\"pwd; echo out; echo err >&2; exit 3\",\"timeout_ms\":5000}");
    defer ok.deinit(testing.allocator);
    try testing.expect(ok == .ok);
    try testing.expect(std.mem.indexOf(u8, ok.ok, "\"exit_code\":3") != null);
    // Workspace cwd, stdout and stderr folded together.
    try testing.expect(std.mem.indexOf(u8, ok.ok, h.tools.ws.root) != null);
    try testing.expect(std.mem.indexOf(u8, ok.ok, "out\\nerr") != null);

    // A short limit ends the command; the worker's own limit is untouched.
    const started = testClockMs();
    const slow = try h.caller.call(ops.check_function, "{\"command\":\"sleep 5\",\"timeout_ms\":50}");
    defer slow.deinit(testing.allocator);
    try testing.expect(testClockMs() - started < 3000);
    try testing.expect(std.mem.indexOf(u8, slow.ok, "ExecFailed") != null);
    try testing.expectEqual(@as(u32, 120_000), h.tools.ws.shell_timeout_ms);

    // No limit, a zero limit and a non-number are malformed, never "no limit".
    for ([_][]const u8{ "{\"command\":\"true\"}", "{\"command\":\"true\",\"timeout_ms\":0}", "{\"command\":\"true\",\"timeout_ms\":\"9\"}" }) |body| {
        const bad = try h.caller.call(ops.check_function, body);
        defer bad.deinit(testing.allocator);
        try testing.expect(bad == .err);
    }
}

test "check function: invalid UTF-8 in the output keeps the exit code readable" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const ok = try h.caller.call(ops.check_function, "{\"command\":\"printf 'ok \\\\377\\\\n'; exit 0\",\"timeout_ms\":5000}");
    defer ok.deinit(testing.allocator);
    try testing.expect(std.mem.indexOf(u8, ok.ok, "\"exit_code\":0") != null);
    try testing.expect(std.mem.indexOf(u8, ok.ok, "\"output\":\"ok \xEF\xBF\xBD") != null);
}

test "write then read round-trips over the bus; escapes are structured errors" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();

    const w = try h.caller.call("zygos::tools::write_file",
        \\{"path":"notes/a.txt","content":"hello tools"}
    );
    defer w.deinit(testing.allocator);
    try testing.expect(w == .ok);

    const r = try h.caller.call("zygos::tools::read_file", "{\"path\":\"notes/a.txt\"}");
    defer r.deinit(testing.allocator);
    var p = try json.parseFromSlice(json.Value, testing.allocator, r.ok, .{});
    defer p.deinit();
    try testing.expectEqualStrings("hello tools", p.value.object.get("content").?.string);
    try testing.expectEqual(@as(u64, 1), h.tools.linesRead());

    const esc = try h.caller.call("zygos::tools::read_file", "{\"path\":\"../../etc/passwd\"}");
    defer esc.deinit(testing.allocator);
    var pe = try json.parseFromSlice(json.Value, testing.allocator, esc.ok, .{});
    defer pe.deinit();
    try testing.expectEqualStrings("PathEscapesWorkspace", pe.value.object.get("error").?.string);
    // A rejected read is not source lines. Bash is not either.
    try testing.expectEqual(@as(u64, 1), h.tools.linesRead());
    const b = try h.caller.call("zygos::tools::bash", "{\"command\":\"echo no-count\"}");
    defer b.deinit(testing.allocator);
    try testing.expect(b == .ok);
    try testing.expectEqual(@as(u64, 1), h.tools.linesRead());
}

/// One bus call; the reply parsed, the caller frees nothing but `deinit`s the result.
fn callParsed(h: *Harness, id: []const u8, request: []const u8) !json.Parsed(json.Value) {
    const res = try h.caller.call(id, request);
    defer res.deinit(testing.allocator);
    try testing.expect(res == .ok);
    return json.parseFromSlice(json.Value, testing.allocator, res.ok, .{});
}

fn writeVia(h: *Harness, path: []const u8, content: []const u8) !void {
    const req = try std.fmt.allocPrint(testing.allocator, "{{\"path\":{f},\"content\":{f}}}", .{ json.fmt(path, .{}), json.fmt(content, .{}) });
    defer testing.allocator.free(req);
    const w = try h.caller.call("zygos::tools::write_file", req);
    defer w.deinit(testing.allocator);
    try testing.expect(w == .ok);
}

test "bench read_file keeps its raw reply, and ignores offset and limit" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    try writeVia(h, "a.txt", "alpha\nbeta\ngamma\n");

    var plain = try callParsed(h, "zygos::tools::read_file", "{\"path\":\"a.txt\"}");
    defer plain.deinit();
    try testing.expectEqual(@as(usize, 1), plain.value.object.count());
    try testing.expectEqualStrings("alpha\nbeta\ngamma\n", plain.value.object.get("content").?.string);

    var paged = try callParsed(h, "zygos::tools::read_file", "{\"path\":\"a.txt\",\"offset\":2,\"limit\":1}");
    defer paged.deinit();
    try testing.expectEqualStrings("alpha\nbeta\ngamma\n", paged.value.object.get("content").?.string);
}

test "mission read_file numbers lines and honours offset and limit" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    try writeVia(h, "a.txt", "alpha\nbeta\ngamma\n");

    var all = try callParsed(h, ops.read_numbered_function, "{\"path\":\"a.txt\"}");
    defer all.deinit();
    try testing.expectEqualStrings("     1\talpha\n     2\tbeta\n     3\tgamma\n", all.value.object.get("content").?.string);

    var window = try callParsed(h, ops.read_numbered_function, "{\"path\":\"a.txt\",\"offset\":2,\"limit\":1}");
    defer window.deinit();
    try testing.expectEqualStrings("     2\tbeta\n[... 1 more lines; continue with offset=3 ...]", window.value.object.get("content").?.string);

    // Zero and a bad type fall back to the defaults rather than failing the call.
    var zero = try callParsed(h, ops.read_numbered_function, "{\"path\":\"a.txt\",\"offset\":0,\"limit\":\"x\"}");
    defer zero.deinit();
    try testing.expectEqualStrings("     1\talpha\n     2\tbeta\n     3\tgamma\n", zero.value.object.get("content").?.string);

    var esc = try callParsed(h, ops.read_numbered_function, "{\"path\":\"../../etc/passwd\"}");
    defer esc.deinit();
    try testing.expectEqualStrings("PathEscapesWorkspace", esc.value.object.get("error").?.string);
    // Not the bench's source-line record.
    try testing.expectEqual(@as(u64, 0), h.tools.linesRead());

    try writeVia(h, "bin.dat", "a\x00b");
    var bin = try callParsed(h, ops.read_numbered_function, "{\"path\":\"bin.dat\"}");
    defer bin.deinit();
    try testing.expect(std.mem.indexOf(u8, bin.value.object.get("error").?.string, "not UTF-8 text") != null);
}

test "edit_file over the bus replaces text and reports a rejection as an error message" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    try writeVia(h, "src/app.py", "timeout = 5\nx\ntimeout = 5\ny = 1\n");

    var amb = try callParsed(h, "zygos::files::edit_file", "{\"path\":\"src/app.py\",\"old\":\"timeout = 5\",\"new\":\"timeout = 30\"}");
    defer amb.deinit();
    try testing.expectEqualStrings(
        "\"timeout = 5\" appears 2 times in src/app.py. Add surrounding lines to \"old\", or set replace_all.",
        amb.value.object.get("error").?.string,
    );

    var one = try callParsed(h, "zygos::files::edit_file", "{\"path\":\"src/app.py\",\"old\":\"y = 1\",\"new\":\"y = 2\"}");
    defer one.deinit();
    try testing.expect(one.value.object.get("ok").?.bool);
    try testing.expectEqual(@as(i64, 1), one.value.object.get("replacements").?.integer);

    var all = try callParsed(h, "zygos::files::edit_file", "{\"path\":\"src/app.py\",\"old\":\"timeout = 5\",\"new\":\"timeout = 30\",\"replace_all\":true}");
    defer all.deinit();
    try testing.expectEqual(@as(i64, 2), all.value.object.get("replacements").?.integer);

    var read = try callParsed(h, "zygos::tools::read_file", "{\"path\":\"src/app.py\"}");
    defer read.deinit();
    try testing.expectEqualStrings("timeout = 30\nx\ntimeout = 30\ny = 2\n", read.value.object.get("content").?.string);

    var gone = try callParsed(h, "zygos::files::edit_file", "{\"path\":\"nope.py\",\"old\":\"a\",\"new\":\"b\"}");
    defer gone.deinit();
    try testing.expectEqualStrings("nope.py does not exist. Use write_file to create it.", gone.value.object.get("error").?.string);

    var esc = try callParsed(h, "zygos::files::edit_file", "{\"path\":\"../x\",\"old\":\"a\",\"new\":\"b\"}");
    defer esc.deinit();
    try testing.expectEqualStrings("PathEscapesWorkspace", esc.value.object.get("error").?.string);
}

test "edit_file without old or new is a malformed request" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const res = try h.caller.call("zygos::files::edit_file", "{\"path\":\"a.txt\",\"old\":\"a\"}");
    defer res.deinit(testing.allocator);
    try testing.expect(res != .ok);
}

extern "c" fn symlink(target: [*:0]const u8, link: [*:0]const u8) c_int;
extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

test "mission file tools over the bus: write creates files, and a symlink out of the workspace is a message" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();

    var made = try callParsed(h, ops.write_contained_function, "{\"path\":\"deep/dir/n.txt\",\"content\":\"hi\\n\"}");
    defer made.deinit();
    try testing.expect(made.value.object.get("ok").?.bool);
    var read = try callParsed(h, ops.read_numbered_function, "{\"path\":\"deep/dir/n.txt\"}");
    defer read.deinit();
    try testing.expectEqualStrings("     1\thi\n", read.value.object.get("content").?.string);

    // link.txt -> a real file outside the workspace (never written: refused first).
    const outside = "/etc/hosts";
    const link = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/link.txt", .{h.tools.root}, 0);
    defer testing.allocator.free(link);
    try testing.expectEqual(@as(c_int, 0), symlink(outside, link));
    inline for (.{
        .{ ops.read_numbered_function, "{\"path\":\"link.txt\"}" },
        .{ ops.write_contained_function, "{\"path\":\"link.txt\",\"content\":\"x\"}" },
        .{ ops.edit_function, "{\"path\":\"link.txt\",\"old\":\"a\",\"new\":\"b\"}" },
    }) |call| {
        var r = try callParsed(h, call[0], call[1]);
        defer r.deinit();
        try testing.expectEqualStrings(
            "link.txt: path resolves outside the workspace (through a symbolic link).",
            r.value.object.get("error").?.string,
        );
    }

    // The bench write_file is untouched: lexical only, as before.
    var bench = try callParsed(h, "zygos::tools::write_file", "{\"path\":\"bench.txt\",\"content\":\"b\"}");
    defer bench.deinit();
    try testing.expect(bench.value.object.get("ok").?.bool);
}

test "mission file tools over the bus: a FIFO is a message, not a hang" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const fifo = try std.fmt.allocPrintSentinel(testing.allocator, "{s}/pipe", .{h.tools.root}, 0);
    defer testing.allocator.free(fifo);
    try testing.expectEqual(@as(c_int, 0), mkfifo(fifo, 0o600));
    var r = try callParsed(h, ops.read_numbered_function, "{\"path\":\"pipe\"}");
    defer r.deinit();
    try testing.expectEqualStrings("pipe is not a regular file.", r.value.object.get("error").?.string);
    var e = try callParsed(h, ops.edit_function, "{\"path\":\"pipe\",\"old\":\"a\",\"new\":\"b\"}");
    defer e.deinit();
    try testing.expectEqualStrings("pipe is not a regular file.", e.value.object.get("error").?.string);
    var missing = try callParsed(h, ops.read_numbered_function, "{\"path\":\"nope.txt\"}");
    defer missing.deinit();
    try testing.expectEqualStrings("nope.txt does not exist.", missing.value.object.get("error").?.string);
}
