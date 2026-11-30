//! Agent-tools worker (T5) — bus glue over tools_ops.zig's pure operations.
//! Registers `zygos::tools::{bash,read_file,read_file_numbered,write_file,
//! edit_file}`, all confined to the workspace root. `read_file` is the bench
//! tool (raw content); a mission is offered the numbered, paged variant under
//! the same model-facing name. Operational failures reply as structured payloads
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
        try self.worker.registerFunction("zygos::tools::edit_file", self, &editHandler);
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
            else => return opError(arena, err),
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

        const outcome = ops.editFile(self.gpa, self.ws, path, old, new, replace_all) catch |err| switch (err) {
            error.NotFound => return errorMessage(arena, "{s} does not exist. Use write_file to create it.", .{path}),
            else => return opError(arena, err),
        };
        switch (outcome) {
            .replaced => |n| return std.fmt.allocPrint(arena, "{{\"ok\":true,\"replacements\":{d}}}", .{n}),
            .rejected => |msg| {
                defer self.gpa.free(msg);
                return errorMessage(arena, "{s}", .{msg});
            },
        }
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

/// `{"error":"<message>"}` for a failure the model can act on.
fn errorMessage(arena: std.mem.Allocator, comptime fmt: []const u8, args: anytype) error{OutOfMemory}![]const u8 {
    const msg = try std.fmt.allocPrint(arena, fmt, args);
    return std.fmt.allocPrint(arena, "{{\"error\":{f}}}", .{json.fmt(msg, .{})});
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

    var amb = try callParsed(h, "zygos::tools::edit_file", "{\"path\":\"src/app.py\",\"old\":\"timeout = 5\",\"new\":\"timeout = 30\"}");
    defer amb.deinit();
    try testing.expectEqualStrings(
        "\"timeout = 5\" appears 2 times in src/app.py. Add surrounding lines to \"old\", or set replace_all.",
        amb.value.object.get("error").?.string,
    );

    var one = try callParsed(h, "zygos::tools::edit_file", "{\"path\":\"src/app.py\",\"old\":\"y = 1\",\"new\":\"y = 2\"}");
    defer one.deinit();
    try testing.expect(one.value.object.get("ok").?.bool);
    try testing.expectEqual(@as(i64, 1), one.value.object.get("replacements").?.integer);

    var all = try callParsed(h, "zygos::tools::edit_file", "{\"path\":\"src/app.py\",\"old\":\"timeout = 5\",\"new\":\"timeout = 30\",\"replace_all\":true}");
    defer all.deinit();
    try testing.expectEqual(@as(i64, 2), all.value.object.get("replacements").?.integer);

    var read = try callParsed(h, "zygos::tools::read_file", "{\"path\":\"src/app.py\"}");
    defer read.deinit();
    try testing.expectEqualStrings("timeout = 30\nx\ntimeout = 30\ny = 2\n", read.value.object.get("content").?.string);

    var gone = try callParsed(h, "zygos::tools::edit_file", "{\"path\":\"nope.py\",\"old\":\"a\",\"new\":\"b\"}");
    defer gone.deinit();
    try testing.expectEqualStrings("nope.py does not exist. Use write_file to create it.", gone.value.object.get("error").?.string);

    var esc = try callParsed(h, "zygos::tools::edit_file", "{\"path\":\"../x\",\"old\":\"a\",\"new\":\"b\"}");
    defer esc.deinit();
    try testing.expectEqualStrings("PathEscapesWorkspace", esc.value.object.get("error").?.string);
}

test "edit_file without old or new is a malformed request" {
    var h = try Harness.init(testing.allocator);
    defer h.deinit();
    const res = try h.caller.call("zygos::tools::edit_file", "{\"path\":\"a.txt\",\"old\":\"a\"}");
    defer res.deinit(testing.allocator);
    try testing.expect(res != .ok);
}
