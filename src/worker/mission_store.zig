//! Durable `.planning/` substrate (M3 V2, docs/specs/mission.md). The
//! mission record and role artifacts persist under one planning root; every
//! write goes through a tmp-file + rename(2) so a crash mid-write always
//! leaves the previous file intact. No bus code — worker/mission.zig drives
//! this. libc-backed (Zig 0.16 moved std.fs file IO behind std.Io, which
//! stays out of worker modules per Z-02).

const std = @import("std");
const jsonx = @import("jsonx.zig");
const c = std.c;
const json = std.json;
const mission_mod = @import("mission.zig");
const pipeline_mod = @import("mission/pipeline.zig");

pub const StoreError = error{ OutOfMemory, NotFound, Corrupt, BadName, Io };

/// The mission record's filename under the planning root.
pub const state_file = "mission.json";

pub const Store = struct {
    /// Absolute planning root, no trailing slash.
    root: []const u8,

    pub fn init(root: []const u8) Store {
        std.debug.assert(root.len > 1 and root[0] == '/');
        return .{ .root = std.mem.trimEnd(u8, root, "/") };
    }

    /// Persist the full mission record atomically. Creates the root.
    pub fn save(self: Store, gpa: std.mem.Allocator, m: *const mission_mod.Mission) StoreError!void {
        const bytes = try serialize(gpa, m);
        defer gpa.free(bytes);
        try self.writeAtomic(gpa, state_file, bytes);
    }

    /// Load the persisted mission record. The returned Mission owns every
    /// slice; release with `Mission.deinit(gpa)`.
    pub fn load(self: Store, gpa: std.mem.Allocator) StoreError!mission_mod.Mission {
        const bytes = try self.read(gpa, state_file);
        defer gpa.free(bytes);
        return deserialize(gpa, bytes);
    }

    /// Role artifacts are bare filenames (MISSION.md, PLAN.md, VERIFY.md) —
    /// anything path-shaped is BadName, the substrate is flat by design.
    pub fn writeArtifact(self: Store, gpa: std.mem.Allocator, name: []const u8, bytes: []const u8) StoreError!void {
        try checkName(name);
        try self.writeAtomic(gpa, name, bytes);
    }

    /// Append-only artifacts (the DECISIONS.md journal): O_APPEND, no tmp
    /// dance — appends of one write are atomic enough for a journal, and
    /// the file must never be clobbered.
    pub fn appendArtifact(self: Store, gpa: std.mem.Allocator, name: []const u8, bytes: []const u8) StoreError!void {
        try checkName(name);
        try mkdirP(gpa, self.root);
        const path_z = std.fmt.allocPrintSentinel(gpa, "{s}/{s}", .{ self.root, name }, 0) catch
            return error.OutOfMemory;
        defer gpa.free(path_z);
        const fd = c.open(path_z, .{ .ACCMODE = .WRONLY, .CREAT = true, .APPEND = true }, @as(c.mode_t, 0o644));
        if (fd < 0) return error.Io;
        defer _ = c.close(fd);
        var off: usize = 0;
        while (off < bytes.len) {
            const n = c.write(fd, bytes.ptr + off, bytes.len - off);
            if (n <= 0) return error.Io;
            off += @intCast(n);
        }
    }

    /// Remove an artifact. Already absent is success; any other unlink
    /// failure is Io, so callers can refuse rather than read stale bytes.
    pub fn removeArtifact(self: Store, gpa: std.mem.Allocator, name: []const u8) StoreError!void {
        try checkName(name);
        const path_z = std.fmt.allocPrintSentinel(gpa, "{s}/{s}", .{ self.root, name }, 0) catch
            return error.OutOfMemory;
        defer gpa.free(path_z);
        if (c.unlink(path_z) != 0 and c._errno().* != @intFromEnum(c.E.NOENT)) return error.Io;
    }

    /// Returns owned bytes; missing artifact is NotFound.
    pub fn readArtifact(self: Store, gpa: std.mem.Allocator, name: []const u8) StoreError![]u8 {
        try checkName(name);
        return self.read(gpa, name);
    }

    fn checkName(name: []const u8) StoreError!void {
        if (name.len == 0 or name[0] == '.') return error.BadName;
        for (name) |ch| {
            if (ch == '/' or ch == '\\') return error.BadName;
        }
    }

    var write_seq = std.atomic.Value(u64).init(0);

    fn writeAtomic(self: Store, gpa: std.mem.Allocator, name: []const u8, bytes: []const u8) StoreError!void {
        try mkdirP(gpa, self.root);
        // Unique O_EXCL tmp per writer: two processes saving into one root
        // (cron overlap) never interleave into a shared tmp file.
        const tmp_z = std.fmt.allocPrintSentinel(gpa, "{s}/{s}.tmp.{d}.{d}", .{
            self.root,
            name,
            std.c.getpid(),
            write_seq.fetchAdd(1, .monotonic),
        }, 0) catch return error.OutOfMemory;
        defer gpa.free(tmp_z);
        const final_z = std.fmt.allocPrintSentinel(gpa, "{s}/{s}", .{ self.root, name }, 0) catch
            return error.OutOfMemory;
        defer gpa.free(final_z);

        const fd = c.open(tmp_z, .{ .ACCMODE = .WRONLY, .CREAT = true, .EXCL = true }, @as(c.mode_t, 0o644));
        if (fd < 0) return error.Io;
        // No tmp residue survives any path after a successful create.
        defer _ = c.unlink(tmp_z); // no-op after a successful rename
        var off: usize = 0;
        while (off < bytes.len) {
            const n = c.write(fd, bytes.ptr + off, bytes.len - off);
            if (n <= 0) {
                _ = c.close(fd);
                return error.Io;
            }
            off += @intCast(n);
        }
        // Durability: the final name must never resolve to an empty file
        // after a crash — data blocks hit the disk before the rename does.
        if (c.fsync(fd) != 0) {
            _ = c.close(fd);
            return error.Io;
        }
        if (c.close(fd) != 0) return error.Io;
        // rename(2) is the atomicity boundary: readers see the old file or
        // the new one, never a torn write.
        if (c.rename(tmp_z, final_z) != 0) return error.Io;
    }

    fn read(self: Store, gpa: std.mem.Allocator, name: []const u8) StoreError![]u8 {
        const path_z = std.fmt.allocPrintSentinel(gpa, "{s}/{s}", .{ self.root, name }, 0) catch
            return error.OutOfMemory;
        defer gpa.free(path_z);
        const fd = c.open(path_z, .{ .ACCMODE = .RDONLY });
        if (fd < 0) return error.NotFound;
        defer _ = c.close(fd);

        var buf: std.ArrayList(u8) = .empty;
        errdefer buf.deinit(gpa);
        var chunk: [64 * 1024]u8 = undefined;
        while (true) {
            const n = c.read(fd, &chunk, chunk.len);
            if (n < 0) return error.Io;
            if (n == 0) break;
            buf.appendSlice(gpa, chunk[0..@intCast(n)]) catch return error.OutOfMemory;
        }
        return buf.toOwnedSlice(gpa) catch return error.OutOfMemory;
    }
};

/// mkdir -p over every prefix of an absolute path (EEXIST is fine).
fn mkdirP(gpa: std.mem.Allocator, abs: []const u8) StoreError!void {
    var end: usize = 1;
    while (end <= abs.len) : (end += 1) {
        if (end == abs.len or abs[end] == '/') {
            const dir_z = gpa.dupeZ(u8, abs[0..end]) catch return error.OutOfMemory;
            defer gpa.free(dir_z);
            _ = c.mkdir(dir_z, 0o755);
        }
    }
}

fn serialize(gpa: std.mem.Allocator, m: *const mission_mod.Mission) StoreError![]u8 {
    var task_parts: std.ArrayList([]const u8) = .empty;
    defer {
        for (task_parts.items) |p| gpa.free(p);
        task_parts.deinit(gpa);
    }
    for (m.tasks) |t| {
        // `capped` only when set: a mission without loops writes the bytes it
        // always wrote.
        const part = std.fmt.allocPrint(gpa, "{{\"desc\":{f},\"done\":{}{s}}}", .{
            json.fmt(t.desc, .{}), t.done, if (t.capped) ",\"capped\":true" else "",
        }) catch return error.OutOfMemory;
        errdefer gpa.free(part);
        task_parts.append(gpa, part) catch return error.OutOfMemory;
    }
    const tasks_json = std.mem.join(gpa, ",", task_parts.items) catch return error.OutOfMemory;
    defer gpa.free(tasks_json);

    var runs: std.Io.Writer.Allocating = .init(gpa);
    defer runs.deinit();
    for (m.step_runs.items, 0..) |r, i| {
        runs.writer.print("{s}{{\"id\":{f},\"count\":{d}}}", .{
            if (i == 0) "" else ",", json.fmt(r.id, .{}), r.count,
        }) catch return error.OutOfMemory;
    }

    var pins: std.Io.Writer.Allocating = .init(gpa);
    defer pins.deinit();
    for (m.pipeline, 0..) |step, i| {
        // The definition text is not persisted: the CLI re-reads and re-pins
        // it at resume, and only its hash must match.
        pins.writer.print("{s}{{\"id\":{f},\"definition_sha256\":", .{ if (i == 0) "" else ",", json.fmt(step.id, .{}) }) catch
            return error.OutOfMemory;
        if (step.definition_sha256) |sha| {
            pins.writer.print("{f}", .{json.fmt(sha, .{})}) catch return error.OutOfMemory;
        } else {
            pins.writer.writeAll("null") catch return error.OutOfMemory;
        }
        pins.writer.print(",\"tools\":{}", .{step.tools}) catch return error.OutOfMemory;
        // Only a command step carries it, so a file without command steps is
        // byte-identical to what earlier versions wrote. The command text is
        // not persisted: the resume request re-supplies it, and only the hash
        // must match.
        if (step.command_sha256) |sha| {
            pins.writer.print(",\"command_sha256\":{f}", .{json.fmt(sha, .{})}) catch return error.OutOfMemory;
        }
        if (step.artifact) |a| {
            pins.writer.print(",\"artifact\":{{\"path\":{f},\"pred\":", .{json.fmt(a.path, .{})}) catch return error.OutOfMemory;
            (switch (a.pred) {
                .exists => pins.writer.writeAll("\"exists\""),
                .min_lines => |n| pins.writer.print("{{\"min_lines\":{d}}}", .{n}),
                .min_rows => |n| pins.writer.print("{{\"min_rows\":{d}}}", .{n}),
            }) catch return error.OutOfMemory;
            pins.writer.writeByte('}') catch return error.OutOfMemory;
        }
        pins.writer.writeByte('}') catch return error.OutOfMemory;
    }

    var loops: std.Io.Writer.Allocating = .init(gpa);
    defer loops.deinit();
    writeLoops(&loops.writer, m) catch return error.OutOfMemory;

    return std.fmt.allocPrint(gpa, "{{\"mission_id\":{f},\"state\":\"{t}\",\"stop\":\"{t}\"," ++
        "\"detail\":{f},\"objective\":{f},\"acceptance\":{f},\"feedback\":{f}," ++
        "\"tasks\":[{s}],\"task_index\":{d},\"fail_count\":{d},\"exec_fail_count\":{d}," ++
        "\"gate_denials\":{d},\"role_turns_used\":{d},\"step_index\":{d}," ++
        "\"pipeline\":[{s}],\"step_runs\":[{s}],\"mission_versions\":{d},\"plan_versions\":{d}{s}}}", .{
        json.fmt(m.mission_id, .{}), m.state,                    m.stop,
        json.fmt(m.detail, .{}),     json.fmt(m.objective, .{}), json.fmt(m.acceptance, .{}),
        json.fmt(m.feedback, .{}),   tasks_json,                 m.task_index,
        m.fail_count,                m.exec_fail_count,          m.gate_denials,
        m.role_turns_used,           m.step_index,               pins.written(),
        runs.written(),              m.mission_versions,         m.plan_versions,
        loops.written(),
    }) catch return error.OutOfMemory;
}

/// The loop table and its progress; nothing for a mission without loops, whose
/// file keeps the bytes earlier versions wrote.
fn writeLoops(w: *std.Io.Writer, m: *const mission_mod.Mission) std.Io.Writer.Error!void {
    if (m.loops.len == 0) return;
    try w.writeAll(",\"loops\":[");
    for (m.loops, 0..) |l, i| {
        try w.print("{s}{{\"id\":{f},\"over\":\"{t}\",\"start\":{d},\"end\":{d}", .{ if (i == 0) "" else ",", json.fmt(l.id, .{}), l.over, l.start, l.end });
        if (l.parent) |p| try w.print(",\"parent\":{d}", .{p});
        if (l.until) |d| try w.print(",\"until\":{{\"ledger\":{f},\"key\":{f},\"rounds\":{d}}}", .{ json.fmt(d.ledger, .{}), json.fmt(d.key, .{}), d.rounds });
        try w.print(",\"max_iterations\":{d},\"on_cap\":\"{t}\"}}", .{ l.max_iterations, l.on_cap });
    }
    try w.print("],\"loop_state\":{{\"loop_fails\":{d},\"passes\":{d},\"dry_streak\":{d},\"pass_total\":{d},\"plan_empty\":{},\"iter_tokens\":{{\"input\":{d},\"output\":{d}}},\"pass_tokens\":{{\"input\":{d},\"output\":{d}}}}}", .{
        m.loop_fails,        m.passes,             m.dry_streak,        m.pass_total,         m.plan_empty,
        m.iter_tokens.input, m.iter_tokens.output, m.pass_tokens.input, m.pass_tokens.output,
    });
}

const LoopState = struct {
    loop_fails: usize = 0,
    passes: usize = 0,
    dry_streak: usize = 0,
    pass_total: usize = 0,
    plan_empty: bool = false,
    iter_tokens: mission_mod.model.Tokens = .{},
    pass_tokens: mission_mod.model.Tokens = .{},
};

/// Token counts came after the rest of `loop_state` (8.5.0): absent is zero.
fn tokensField(obj: json.ObjectMap, key: []const u8) StoreError!mission_mod.model.Tokens {
    const v = obj.get(key) orelse return .{};
    if (v != .object) return error.Corrupt;
    return .{ .input = try uintField(v.object, "input"), .output = try uintField(v.object, "output") };
}

/// `loop_state` rides with `loops`: a table without its progress is Corrupt,
/// because reading it as zero would restart every count.
fn loadLoopState(obj: json.ObjectMap) StoreError!LoopState {
    if (obj.get("loops") == null) return .{};
    const v = obj.get("loop_state") orelse return error.Corrupt;
    if (v != .object) return error.Corrupt;
    const plan_empty = v.object.get("plan_empty") orelse return error.Corrupt;
    if (plan_empty != .bool) return error.Corrupt;
    return .{
        .loop_fails = try uintField(v.object, "loop_fails"),
        .passes = try uintField(v.object, "passes"),
        .dry_streak = try uintField(v.object, "dry_streak"),
        .pass_total = try uintField(v.object, "pass_total"),
        .plan_empty = plan_empty.bool,
        .iter_tokens = try tokensField(v.object, "iter_tokens"),
        .pass_tokens = try tokensField(v.object, "pass_tokens"),
    };
}

fn count32(obj: json.ObjectMap, key: []const u8) StoreError!u32 {
    return std.math.cast(u32, try uintField(obj, key)) orelse error.Corrupt;
}

/// The loop table, borrowing from the parsed file. Typed and in range here;
/// that it is the request's own table is `sameLoops`'s job.
fn parseLoops(arena: std.mem.Allocator, val: ?json.Value, step_count: usize) StoreError![]pipeline_mod.Loop {
    const v = val orelse return &.{};
    if (v != .array or v.array.items.len == 0) return error.Corrupt;
    const loops = arena.alloc(pipeline_mod.Loop, v.array.items.len) catch return error.OutOfMemory;
    for (v.array.items, loops, 0..) |item, *out, i| {
        if (item != .object) return error.Corrupt;
        const o = item.object;
        const start = try uintField(o, "start");
        const end = try uintField(o, "end");
        if (start >= end or end > step_count) return error.Corrupt;
        const parent: ?usize = if (o.get("parent") == null) null else try uintField(o, "parent");
        // A loop is listed after the loop that holds it.
        if (parent) |p| if (p >= i) return error.Corrupt;
        const until: ?pipeline_mod.Dry = if (o.get("until")) |u| blk: {
            if (u != .object) return error.Corrupt;
            break :blk .{
                .ledger = strField(u.object, "ledger") orelse return error.Corrupt,
                .key = strField(u.object, "key") orelse return error.Corrupt,
                .rounds = try count32(u.object, "rounds"),
            };
        } else null;
        out.* = .{
            .id = strField(o, "id") orelse return error.Corrupt,
            .over = std.meta.stringToEnum(pipeline_mod.Over, strField(o, "over") orelse return error.Corrupt) orelse return error.Corrupt,
            .start = start,
            .end = end,
            .parent = parent,
            .until = until,
            .max_iterations = try count32(o, "max_iterations"),
            .on_cap = std.meta.stringToEnum(pipeline_mod.OnCap, strField(o, "on_cap") orelse return error.Corrupt) orelse return error.Corrupt,
        };
    }
    return loops;
}

fn ownLoops(gpa: std.mem.Allocator, src: []const pipeline_mod.Loop) error{OutOfMemory}![]pipeline_mod.Loop {
    const loops = try gpa.alloc(pipeline_mod.Loop, src.len);
    var built: usize = 0;
    errdefer {
        for (loops[0..built]) |l| freeLoop(gpa, l);
        gpa.free(loops);
    }
    for (src, loops) |l, *out| {
        const id = try gpa.dupe(u8, l.id);
        errdefer gpa.free(id);
        out.* = l;
        out.id = id;
        if (l.until) |d| {
            const ledger = try gpa.dupe(u8, d.ledger);
            errdefer gpa.free(ledger);
            out.until = .{ .ledger = ledger, .key = try gpa.dupe(u8, d.key), .rounds = d.rounds };
        }
        built += 1;
    }
    return loops;
}

fn freeLoop(gpa: std.mem.Allocator, l: pipeline_mod.Loop) void {
    gpa.free(l.id);
    if (l.until) |d| {
        gpa.free(d.ledger);
        gpa.free(d.key);
    }
}

/// An artifact gate's pin: a path and exactly one known predicate.
fn parseArtifact(v: json.Value) StoreError!pipeline_mod.Artifact {
    if (v != .object) return error.Corrupt;
    const path = strField(v.object, "path") orelse return error.Corrupt;
    const pred = v.object.get("pred") orelse return error.Corrupt;
    switch (pred) {
        .string => |name| if (std.mem.eql(u8, name, "exists")) return .{ .path = path, .pred = .exists },
        .object => |o| if (o.count() == 1) {
            if (o.get("min_lines") != null) return .{ .path = path, .pred = .{ .min_lines = try count32(o, "min_lines") } };
            if (o.get("min_rows") != null) return .{ .path = path, .pred = .{ .min_rows = try count32(o, "min_rows") } };
        },
        else => {},
    }
    return error.Corrupt;
}

const StateCursor = struct { state: mission_mod.State, step_index: usize };

/// New state names, or a pre-pipeline state mapped onto the default
/// pipeline's cursor (docs/specs/mission.md "Legacy state files").
fn parseState(name: []const u8) ?StateCursor {
    if (std.meta.stringToEnum(mission_mod.State, name)) |state| return .{ .state = state, .step_index = 0 };
    const legacy = [_]struct { name: []const u8, step_index: usize }{
        .{ .name = "defining", .step_index = 0 },
        .{ .name = "planning", .step_index = 1 },
        .{ .name = "executing", .step_index = 2 },
        .{ .name = "verifying", .step_index = 3 },
    };
    for (legacy) |l| {
        if (std.mem.eql(u8, name, l.name)) return .{ .state = .running, .step_index = l.step_index };
    }
    return null;
}

fn optUintField(obj: json.ObjectMap, key: []const u8) StoreError!usize {
    if (obj.get(key) == null) return 0;
    return uintField(obj, key);
}

/// The pinned pipeline, gpa-owned. No `pipeline` key is a legacy file: the
/// default four. A present list must be non-empty, with valid ids and every
/// field typed; anything else is Corrupt (fail closed — a resume compares
/// this against the request).
fn loadPipeline(gpa: std.mem.Allocator, val: ?json.Value, loops: []const pipeline_mod.Loop) StoreError![]pipeline_mod.Step {
    const pinned = val orelse return ownSteps(gpa, &pipeline_mod.default_pipeline);
    if (pinned != .array or pinned.array.items.len == 0) return error.Corrupt;
    const borrowed = gpa.alloc(pipeline_mod.Step, pinned.array.items.len) catch return error.OutOfMemory;
    defer gpa.free(borrowed);
    for (pinned.array.items, borrowed, 0..) |item, *out, i| {
        if (item != .object) return error.Corrupt;
        const id = strField(item.object, "id") orelse return error.Corrupt;
        if (!pipeline_mod.validId(id)) return error.Corrupt;
        const tools = item.object.get("tools") orelse return error.Corrupt;
        if (tools != .bool) return error.Corrupt;
        const sha = item.object.get("definition_sha256") orelse return error.Corrupt;
        if (sha != .null and (sha != .string or sha.string.len == 0)) return error.Corrupt;
        const command_sha = item.object.get("command_sha256") orelse .null;
        if (command_sha != .null and (command_sha != .string or command_sha.string.len == 0)) return error.Corrupt;
        const artifact: ?pipeline_mod.Artifact = if (item.object.get("artifact")) |a| try parseArtifact(a) else null;
        out.* = .{
            .id = id,
            // `reviewer` is a kind by position, so the loop table decides it.
            .kind = if (command_sha == .string)
                .check
            else if (artifact != null)
                .artifact
            else if (std.mem.eql(u8, id, "reviewer") and pipeline_mod.taskLoopOf(loops, i) != null)
                .reviewer
            else
                pipeline_mod.kindOf(id),
            .system = null,
            .definition_sha256 = if (sha == .string) sha.string else null,
            .tools = tools.bool,
            .command_sha256 = if (command_sha == .string) command_sha.string else null,
            .artifact = artifact,
        };
    }
    return ownSteps(gpa, borrowed);
}

/// Deep copy into gpa-owned steps. `system` stays null: the definition text
/// is never stored.
fn ownSteps(gpa: std.mem.Allocator, src: []const pipeline_mod.Step) StoreError![]pipeline_mod.Step {
    const steps = gpa.alloc(pipeline_mod.Step, src.len) catch return error.OutOfMemory;
    var built: usize = 0;
    errdefer {
        for (steps[0..built]) |st| freeStep(gpa, st);
        gpa.free(steps);
    }
    for (src, steps) |step, *out| {
        const id = gpa.dupe(u8, step.id) catch return error.OutOfMemory;
        errdefer gpa.free(id);
        const sha: ?[]const u8 = if (step.definition_sha256) |h|
            gpa.dupe(u8, h) catch return error.OutOfMemory
        else
            null;
        errdefer if (sha) |h| gpa.free(h);
        const command_sha: ?[]const u8 = if (step.command_sha256) |h|
            gpa.dupe(u8, h) catch return error.OutOfMemory
        else
            null;
        errdefer if (command_sha) |h| gpa.free(h);
        const artifact: ?pipeline_mod.Artifact = if (step.artifact) |a|
            .{ .path = gpa.dupe(u8, a.path) catch return error.OutOfMemory, .pred = a.pred }
        else
            null;
        out.* = .{
            .id = id,
            .kind = step.kind,
            .system = null,
            .definition_sha256 = sha,
            .tools = step.tools,
            .command_sha256 = command_sha,
            .artifact = artifact,
        };
        built += 1;
    }
    return steps;
}

fn freeStep(gpa: std.mem.Allocator, st: pipeline_mod.Step) void {
    gpa.free(st.id);
    if (st.definition_sha256) |h| gpa.free(h);
    if (st.command_sha256) |h| gpa.free(h);
    if (st.artifact) |a| gpa.free(a.path);
}

fn deserialize(gpa: std.mem.Allocator, bytes: []const u8) StoreError!mission_mod.Mission {
    var arena_inst = std.heap.ArenaAllocator.init(gpa);
    defer arena_inst.deinit();
    const arena = arena_inst.allocator();

    const root = json.parseFromSliceLeaky(json.Value, arena, bytes, .{}) catch return error.Corrupt;
    if (root != .object) return error.Corrupt;
    const obj = root.object;

    const cursor = parseState(strField(obj, "state") orelse return error.Corrupt) orelse
        return error.Corrupt;
    const state = cursor.state;
    const is_legacy_state = obj.get("step_index") == null;
    const step_index = if (is_legacy_state) cursor.step_index else try uintField(obj, "step_index");
    const runs_val = obj.get("step_runs");
    if (runs_val) |rv| {
        if (rv != .array) return error.Corrupt;
        for (rv.array.items) |item| {
            if (item != .object) return error.Corrupt;
            if (strField(item.object, "id") == null) return error.Corrupt;
            _ = try uintField(item.object, "count");
        }
    }
    const step_count = if (obj.get("pipeline")) |pv| (if (pv == .array) pv.array.items.len else 0) else 0;
    const table = try parseLoops(arena, obj.get("loops"), step_count);
    const loop_state = try loadLoopState(obj);
    const steps = try loadPipeline(gpa, obj.get("pipeline"), table);
    errdefer {
        for (steps) |st| freeStep(gpa, st);
        gpa.free(steps);
    }
    const loops = try ownLoops(gpa, table);
    errdefer {
        for (loops) |l| freeLoop(gpa, l);
        gpa.free(loops);
    }
    const stop = std.meta.stringToEnum(mission_mod.StopReason, strField(obj, "stop") orelse
        return error.Corrupt) orelse return error.Corrupt;
    const tasks_val = obj.get("tasks") orelse return error.Corrupt;
    if (tasks_val != .array) return error.Corrupt;
    for (tasks_val.array.items) |tv| {
        if (tv != .object) return error.Corrupt;
        if (strField(tv.object, "desc") == null) return error.Corrupt;
        const done = tv.object.get("done") orelse return error.Corrupt;
        if (done != .bool) return error.Corrupt;
        if (tv.object.get("capped")) |cv| if (cv != .bool) return error.Corrupt;
    }

    const mission_id = gpa.dupe(u8, strField(obj, "mission_id") orelse return error.Corrupt) catch
        return error.OutOfMemory;
    errdefer gpa.free(mission_id);
    const detail = gpa.dupe(u8, strField(obj, "detail") orelse return error.Corrupt) catch
        return error.OutOfMemory;
    errdefer gpa.free(detail);
    const objective = gpa.dupe(u8, strField(obj, "objective") orelse return error.Corrupt) catch
        return error.OutOfMemory;
    errdefer gpa.free(objective);
    const acceptance = gpa.dupe(u8, strField(obj, "acceptance") orelse return error.Corrupt) catch
        return error.OutOfMemory;
    errdefer gpa.free(acceptance);
    const feedback = gpa.dupe(u8, strField(obj, "feedback") orelse return error.Corrupt) catch
        return error.OutOfMemory;
    errdefer gpa.free(feedback);

    const tasks = gpa.alloc(mission_mod.Task, tasks_val.array.items.len) catch
        return error.OutOfMemory;
    var built: usize = 0;
    errdefer {
        for (tasks[0..built]) |t| gpa.free(t.desc);
        gpa.free(tasks);
    }
    for (tasks_val.array.items, 0..) |tv, i| {
        tasks[i] = .{
            .desc = gpa.dupe(u8, strField(tv.object, "desc").?) catch return error.OutOfMemory,
            .done = tv.object.get("done").?.bool,
            .capped = if (tv.object.get("capped")) |cv| cv.bool else false,
        };
        built += 1;
    }

    const run_items = gpa.alloc(pipeline_mod.RunCount, if (runs_val) |rv| rv.array.items.len else 0) catch
        return error.OutOfMemory;
    var runs_built: usize = 0;
    errdefer {
        for (run_items[0..runs_built]) |r| gpa.free(r.id);
        gpa.free(run_items);
    }
    if (runs_val) |rv| {
        for (rv.array.items, run_items) |item, *out| {
            out.* = .{
                .id = gpa.dupe(u8, strField(item.object, "id").?) catch return error.OutOfMemory,
                .count = try uintField(item.object, "count"),
            };
            runs_built += 1;
        }
    }

    return .{
        .mission_id = mission_id,
        .state = state,
        .pipeline = steps,
        .loops = loops,
        .loop_fails = loop_state.loop_fails,
        .passes = loop_state.passes,
        .dry_streak = loop_state.dry_streak,
        .pass_total = loop_state.pass_total,
        .plan_empty = loop_state.plan_empty,
        .iter_tokens = loop_state.iter_tokens,
        .pass_tokens = loop_state.pass_tokens,
        .step_index = step_index,
        .step_runs = .{ .items = run_items },
        .mission_versions = try optUintField(obj, "mission_versions"),
        .plan_versions = try optUintField(obj, "plan_versions"),
        .stop = stop,
        .detail = detail,
        .objective = objective,
        .acceptance = acceptance,
        .feedback = feedback,
        .tasks = tasks,
        .task_index = try uintField(obj, "task_index"),
        .fail_count = try uintField(obj, "fail_count"),
        // Absent in substrates written before the executor-retry change —
        // default 0, never Corrupt (resume compatibility).
        .exec_fail_count = uintField(obj, "exec_fail_count") catch 0,
        .gate_denials = try uintField(obj, "gate_denials"),
        .role_turns_used = try uintField(obj, "role_turns_used"),
    };
}

const strField = jsonx.strField;

fn uintField(obj: json.ObjectMap, key: []const u8) StoreError!usize {
    const v = obj.get(key) orelse return error.Corrupt;
    if (v != .integer or v.integer < 0) return error.Corrupt;
    return @intCast(v.integer);
}

// ===========================================================================
// Tests (docs/specs/mission.md contract, RED first)
// ===========================================================================

const testing = std.testing;

extern "c" fn realpath(path: [*:0]const u8, resolved: [*]u8) ?[*:0]u8;

const TestRoot = struct {
    tmp: std.testing.TmpDir,
    root_buf: [std.fs.max_path_bytes]u8 = undefined,

    fn init() TestRoot {
        return .{ .tmp = std.testing.tmpDir(.{}) };
    }

    /// Canonical absolute path of `.zig-cache/tmp/<name>` via libc realpath.
    fn path(self: *TestRoot) ![]const u8 {
        var rel_buf: [std.fs.max_path_bytes]u8 = undefined;
        const rel = try std.fmt.bufPrintZ(&rel_buf, ".zig-cache/tmp/{s}", .{self.tmp.sub_path});
        const resolved = realpath(rel, &self.root_buf) orelse return error.RealpathFailed;
        return std.mem.span(resolved);
    }

    fn deinit(self: *TestRoot) void {
        self.tmp.cleanup();
    }
};

fn sampleMission() mission_mod.Mission {
    return .{
        .mission_id = "m-rt",
        .state = .running,
        .pipeline = &sample_pipeline,
        .step_index = 2,
        .step_runs = .{ .items = @constCast(&sample_runs) },
        .mission_versions = 3,
        .plan_versions = 1,
        .stop = .none,
        .detail = "in flight",
        .objective = "ship the \"gizmo\"",
        .acceptance = "gizmo ships",
        .feedback = "tighten the specs\nline two",
        .tasks = @constCast(&sample_tasks),
        .task_index = 1,
        .fail_count = 2,
        .exec_fail_count = 1,
        .gate_denials = 1,
        .role_turns_used = 5,
    };
}
const sample_pipeline = [_]pipeline_mod.Step{
    .{ .id = "architect", .kind = .custom, .system = null, .definition_sha256 = "ab12" ** 16, .tools = true },
    .{ .id = "executor", .kind = .executor, .system = null, .definition_sha256 = null, .tools = true },
    .{ .id = "verifier", .kind = .verifier, .system = null, .definition_sha256 = null, .tools = false },
};
const sample_runs = [_]pipeline_mod.RunCount{
    .{ .id = "product-owner", .count = 2 },
    .{ .id = "architect", .count = 1 },
};
const sample_tasks = [_]mission_mod.Task{
    .{ .desc = "build it", .done = true },
    .{ .desc = "test it", .done = false },
};

test "save→load round-trips every Mission field including pipeline, step_index, step_runs and version counters" {
    var t = TestRoot.init();
    defer t.deinit();
    const store = Store.init(try t.path());

    const m = sampleMission();
    try store.save(testing.allocator, &m);
    var got = try store.load(testing.allocator);
    defer got.deinit(testing.allocator);

    try testing.expectEqualStrings(m.mission_id, got.mission_id);
    try testing.expectEqual(m.state, got.state);
    try testing.expectEqual(m.stop, got.stop);
    try testing.expectEqualStrings(m.detail, got.detail);
    try testing.expectEqualStrings(m.objective, got.objective);
    try testing.expectEqualStrings(m.acceptance, got.acceptance);
    try testing.expectEqualStrings(m.feedback, got.feedback);
    try testing.expectEqual(m.tasks.len, got.tasks.len);
    for (m.tasks, got.tasks) |want, have| {
        try testing.expectEqualStrings(want.desc, have.desc);
        try testing.expectEqual(want.done, have.done);
    }
    try testing.expectEqual(m.task_index, got.task_index);
    try testing.expectEqual(m.fail_count, got.fail_count);
    try testing.expectEqual(m.exec_fail_count, got.exec_fail_count);
    try testing.expectEqual(m.gate_denials, got.gate_denials);
    try testing.expectEqual(m.role_turns_used, got.role_turns_used);
    try testing.expectEqual(m.step_index, got.step_index);
    try testing.expectEqual(m.mission_versions, got.mission_versions);
    try testing.expectEqual(m.plan_versions, got.plan_versions);
    try testing.expectEqual(m.step_runs.items.len, got.step_runs.items.len);
    for (m.step_runs.items) |want| try testing.expectEqual(want.count, got.step_runs.get(want.id));
    try testing.expectEqual(m.pipeline.len, got.pipeline.len);
    for (m.pipeline, got.pipeline) |want, have| {
        try testing.expectEqualStrings(want.id, have.id);
        try testing.expectEqual(want.kind, have.kind);
        try testing.expectEqual(want.tools, have.tools);
        // The definition text is never persisted: the CLI re-pins it.
        try testing.expect(have.system == null);
        if (want.definition_sha256) |sha| {
            try testing.expectEqualStrings(sha, have.definition_sha256.?);
        } else {
            try testing.expect(have.definition_sha256 == null);
        }
    }
    try testing.expect(pipeline_mod.samePipeline(m.pipeline, got.pipeline));
}

test "an empty or malformed pipeline is Corrupt" {
    var t = TestRoot.init();
    defer t.deinit();
    const store = Store.init(try t.path());
    const head =
        \\{"mission_id":"m","state":"running","stop":"none","detail":"","objective":"x",
        \\ "acceptance":"","feedback":"","tasks":[],"task_index":0,"fail_count":0,
        \\ "gate_denials":0,"role_turns_used":0,"pipeline":
    ;
    const bad = [_][]const u8{
        "[]}",
        "{}}",
        "[{\"definition_sha256\":null,\"tools\":true}]}",
        "[{\"id\":\"BAD ID\",\"definition_sha256\":null,\"tools\":true}]}",
        "[{\"id\":\"a/b\",\"definition_sha256\":null,\"tools\":true}]}",
        "[{\"id\":\"executor\",\"definition_sha256\":null}]}",
        "[{\"id\":\"executor\",\"definition_sha256\":3,\"tools\":true}]}",
        "[{\"id\":\"executor\",\"tools\":true}]}",
    };
    for (bad) |tail| {
        const text = try std.mem.concat(testing.allocator, u8, &.{ head, tail });
        defer testing.allocator.free(text);
        try store.writeArtifact(testing.allocator, state_file, text);
        try testing.expectError(error.Corrupt, store.load(testing.allocator));
    }
}

test "a legacy mission.json loads as the default pipeline with its state mapped onto the cursor" {
    var t = TestRoot.init();
    defer t.deinit();
    const store = Store.init(try t.path());

    const cases = [_]struct { name: []const u8, state: mission_mod.State, step_index: usize }{
        .{ .name = "defining", .state = .running, .step_index = 0 },
        .{ .name = "planning", .state = .running, .step_index = 1 },
        .{ .name = "executing", .state = .running, .step_index = 2 },
        .{ .name = "verifying", .state = .running, .step_index = 3 },
        .{ .name = "gating", .state = .gating, .step_index = 0 },
        .{ .name = "done", .state = .done, .step_index = 0 },
        .{ .name = "failed", .state = .failed, .step_index = 0 },
    };
    for (cases) |case| {
        const text = try std.fmt.allocPrint(testing.allocator,
            \\{{"mission_id":"m-old","state":"{s}","stop":"none","detail":"",
            \\ "objective":"x","acceptance":"","feedback":"","tasks":[],
            \\ "task_index":0,"fail_count":0,"gate_denials":0,"role_turns_used":0}}
        , .{case.name});
        defer testing.allocator.free(text);
        try store.writeArtifact(testing.allocator, state_file, text);
        var got = try store.load(testing.allocator);
        defer got.deinit(testing.allocator);
        try testing.expectEqual(case.state, got.state);
        try testing.expectEqual(case.step_index, got.step_index);
        try testing.expectEqual(@as(usize, 0), got.step_runs.items.len);
        try testing.expectEqual(@as(usize, 0), got.mission_versions);
        try testing.expectEqual(@as(usize, 0), got.plan_versions);
        try testing.expect(pipeline_mod.samePipeline(&pipeline_mod.default_pipeline, got.pipeline));
        try testing.expectEqual(@as(usize, 0), got.exec_fail_count);
    }
}

test "an unknown state name or a malformed step_runs is Corrupt" {
    var t = TestRoot.init();
    defer t.deinit();
    const store = Store.init(try t.path());
    const head =
        \\{"mission_id":"m","state":"running","stop":"none","detail":"","objective":"x",
        \\ "acceptance":"","feedback":"","tasks":[],"task_index":0,"fail_count":0,
        \\ "gate_denials":0,"role_turns_used":0
    ;
    for ([_][]const u8{ ",\"step_runs\":{}}", ",\"step_runs\":[{\"id\":\"a\"}]}", ",\"step_index\":-1}" }) |tail| {
        const text = try std.mem.concat(testing.allocator, u8, &.{ head, tail });
        defer testing.allocator.free(text);
        try store.writeArtifact(testing.allocator, state_file, text);
        try testing.expectError(error.Corrupt, store.load(testing.allocator));
    }
    try store.writeArtifact(testing.allocator, state_file,
        \\{"mission_id":"m","state":"paused","stop":"none","detail":"","objective":"x",
        \\ "acceptance":"","feedback":"","tasks":[],"task_index":0,"fail_count":0,
        \\ "gate_denials":0,"role_turns_used":0}
    );
    try testing.expectError(error.Corrupt, store.load(testing.allocator));
}

test "load defaults exec_fail_count to 0 for pre-retry substrates" {
    var t = TestRoot.init();
    defer t.deinit();
    const store = Store.init(try t.path());

    // A state file written before the executor-retry change: no
    // exec_fail_count key. Loading must default it, never reject.
    const legacy =
        \\{"mission_id":"m-old","state":"executing","stop":"none","detail":"",
        \\ "objective":"x","acceptance":"","feedback":"","tasks":[],
        \\ "task_index":0,"fail_count":1,"gate_denials":0,"role_turns_used":2}
    ;
    try store.writeArtifact(testing.allocator, state_file, legacy);
    var got = try store.load(testing.allocator);
    defer got.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 0), got.exec_fail_count);
    try testing.expectEqual(@as(usize, 1), got.fail_count);
}

test "save is atomic: no .tmp residue, overwrite replaces cleanly" {
    var t = TestRoot.init();
    defer t.deinit();
    const root = try t.path();
    const store = Store.init(root);

    var m = sampleMission();
    try store.save(testing.allocator, &m);
    m.state = .done;
    m.stop = .completed;
    try store.save(testing.allocator, &m);

    var got = try store.load(testing.allocator);
    defer got.deinit(testing.allocator);
    try testing.expectEqual(mission_mod.State.done, got.state);
    try testing.expectEqual(mission_mod.StopReason.completed, got.stop);

    // No tmp residue under ANY writer-unique name (pid.seq suffixes).
    var dbuf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_z = try std.fmt.bufPrintZ(&dbuf, "{s}", .{root});
    const dir = c.opendir(dir_z.ptr) orelse return error.TestUnexpectedResult;
    defer _ = c.closedir(dir);
    while (c.readdir(dir)) |e| {
        const name = std.mem.sliceTo(&e.name, 0);
        try std.testing.expect(!std.mem.startsWith(u8, name, state_file ++ ".tmp"));
    }
}

test "concurrent writeAtomic to one root publish exactly one writer's bytes" {
    var t = TestRoot.init();
    defer t.deinit();
    const root = try t.path();
    const store = Store.init(root);

    const Writer = struct {
        fn run(s: Store, name: []const u8, ch: u8) void {
            var payload: [32 * 1024]u8 = undefined;
            @memset(&payload, ch);
            var i: usize = 0;
            while (i < 40) : (i += 1) {
                s.writeAtomic(std.testing.allocator, name, &payload) catch unreachable;
            }
        }
    };

    var a = try std.Thread.spawn(.{}, Writer.run, .{ store, "mission.json", 'a' });
    var b = try std.Thread.spawn(.{}, Writer.run, .{ store, "mission.json", 'b' });
    a.join();
    b.join();

    const bytes = try store.read(std.testing.allocator, "mission.json");
    defer std.testing.allocator.free(bytes);
    try std.testing.expectEqual(@as(usize, 32 * 1024), bytes.len);
    const first = bytes[0];
    for (bytes) |ch| try std.testing.expectEqual(first, ch);
}

test "artifacts land under the planning root; new artifact names accepted; separators rejected" {
    var t = TestRoot.init();
    defer t.deinit();
    // A planning root that does not exist yet — save/write must create it.
    var nested_buf: [std.fs.max_path_bytes]u8 = undefined;
    const nested = try std.fmt.bufPrint(&nested_buf, "{s}/deep/.planning", .{try t.path()});
    const store = Store.init(nested);

    try store.writeArtifact(testing.allocator, "MISSION.md", "# Mission\n\nship it\n");
    const got = try store.readArtifact(testing.allocator, "MISSION.md");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("# Mission\n\nship it\n", got);

    // The pipeline's artifact names are all bare filenames.
    for ([_][]const u8{ "MISSION-2.md", "PLAN-3.md", "EXEC.md", "step-architect-1.md", "REJECTED-architect.md" }) |name| {
        try store.writeArtifact(testing.allocator, name, name);
        const back = try store.readArtifact(testing.allocator, name);
        defer testing.allocator.free(back);
        try testing.expectEqualStrings(name, back);
    }

    try testing.expectError(error.BadName, store.writeArtifact(testing.allocator, "a/b.md", "x"));
    try testing.expectError(error.BadName, store.writeArtifact(testing.allocator, "a\\b.md", "x"));
    try testing.expectError(error.BadName, store.readArtifact(testing.allocator, "step-a/../b.md"));
    try testing.expectError(error.BadName, store.writeArtifact(testing.allocator, "..", "x"));
    try testing.expectError(error.BadName, store.writeArtifact(testing.allocator, "", "x"));
    try testing.expectError(error.NotFound, store.readArtifact(testing.allocator, "PLAN.md"));
}

test "appendArtifact grows a file append-only; name rules apply" {
    var t = TestRoot.init();
    defer t.deinit();
    const store = Store.init(try t.path());

    try store.appendArtifact(testing.allocator, "DECISIONS.md", "- one\n");
    try store.appendArtifact(testing.allocator, "DECISIONS.md", "- two\n");
    const got = try store.readArtifact(testing.allocator, "DECISIONS.md");
    defer testing.allocator.free(got);
    try testing.expectEqualStrings("- one\n- two\n", got);

    try testing.expectError(error.BadName, store.appendArtifact(testing.allocator, "a/b.md", "x"));
}

test "removeArtifact deletes, treats absent as success, and reports other failures" {
    var t = TestRoot.init();
    defer t.deinit();
    const root = try t.path();
    const store = Store.init(root);

    try store.writeArtifact(testing.allocator, "BRIEF.md", "old\n");
    try store.removeArtifact(testing.allocator, "BRIEF.md");
    try testing.expectError(error.NotFound, store.readArtifact(testing.allocator, "BRIEF.md"));
    try store.removeArtifact(testing.allocator, "BRIEF.md");

    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_z = try std.fmt.bufPrintZ(&buf, "{s}/PLAN.md", .{root});
    try testing.expectEqual(@as(c_int, 0), c.mkdir(dir_z, 0o755));
    try testing.expectError(error.Io, store.removeArtifact(testing.allocator, "PLAN.md"));
    try testing.expectError(error.BadName, store.removeArtifact(testing.allocator, "../BRIEF.md"));
}

test "load without a state file is NotFound; garbage is Corrupt" {
    var t = TestRoot.init();
    defer t.deinit();
    const store = Store.init(try t.path());

    try testing.expectError(error.NotFound, store.load(testing.allocator));

    try store.writeArtifact(testing.allocator, state_file, "not json at all");
    try testing.expectError(error.Corrupt, store.load(testing.allocator));

    // Structurally valid JSON with a bogus enum is Corrupt too.
    try store.writeArtifact(testing.allocator, state_file,
        \\{"mission_id":"m","state":"warp","stop":"none","detail":"","objective":"",
        \\ "acceptance":"","feedback":"","tasks":[],"task_index":0,"fail_count":0,
        \\ "gate_denials":0,"role_turns_used":0}
    );
    try testing.expectError(error.Corrupt, store.load(testing.allocator));
}

test "no leaks under repeated save/load loops" {
    var t = TestRoot.init();
    defer t.deinit();
    const store = Store.init(try t.path());

    var i: usize = 0;
    while (i < 20) : (i += 1) {
        const m = sampleMission();
        try store.save(testing.allocator, &m);
        var got = try store.load(testing.allocator);
        got.deinit(testing.allocator);
    }
}

test "a command step's hash round-trips as a check step; files without command steps never mention it" {
    var t = TestRoot.init();
    defer t.deinit();
    const store = Store.init(try t.path());

    var m = sampleMission();
    const with_check = [_]pipeline_mod.Step{
        .{ .id = "executor", .kind = .executor, .system = null, .definition_sha256 = null, .tools = true },
        .{ .id = "check", .kind = .check, .system = null, .definition_sha256 = null, .tools = false, .command = "zig build test", .command_sha256 = "cd34" ** 16, .timeout_ms = 5 },
        .{ .id = "verifier", .kind = .verifier, .system = null, .definition_sha256 = null, .tools = false },
    };
    m.pipeline = &with_check;
    try store.save(testing.allocator, &m);
    var got = try store.load(testing.allocator);
    defer got.deinit(testing.allocator);
    try testing.expectEqual(pipeline_mod.Kind.check, got.pipeline[1].kind);
    try testing.expectEqualStrings("cd34" ** 16, got.pipeline[1].command_sha256.?);
    // Neither the command text nor its limit is stored.
    try testing.expect(got.pipeline[1].command == null);
    try testing.expectEqual(@as(?u32, null), got.pipeline[1].timeout_ms);
    try testing.expect(got.pipeline[0].command_sha256 == null);
    try testing.expect(pipeline_mod.samePipeline(&with_check, got.pipeline));
    const text = try store.readArtifact(testing.allocator, state_file);
    defer testing.allocator.free(text);
    try testing.expect(std.mem.indexOf(u8, text, "zig build test") == null);

    var plain = sampleMission();
    plain.pipeline = &sample_pipeline;
    try store.save(testing.allocator, &plain);
    const plain_text = try store.readArtifact(testing.allocator, state_file);
    defer testing.allocator.free(plain_text);
    try testing.expect(std.mem.indexOf(u8, plain_text, "command_sha256") == null);
}

test "a malformed command_sha256 pin is Corrupt" {
    var t = TestRoot.init();
    defer t.deinit();
    const store = Store.init(try t.path());
    const head =
        \\{"mission_id":"m","state":"running","stop":"none","detail":"","objective":"x",
        \\ "acceptance":"","feedback":"","tasks":[],"task_index":0,"fail_count":0,
        \\ "gate_denials":0,"role_turns_used":0,"pipeline":[{"id":"check","definition_sha256":null,"tools":false,"command_sha256":
    ;
    for ([_][]const u8{ "3}]}", "\"\"}]}", "true}]}" }) |tail| {
        const text = try std.mem.concat(testing.allocator, u8, &.{ head, tail });
        defer testing.allocator.free(text);
        try store.writeArtifact(testing.allocator, state_file, text);
        try testing.expectError(error.Corrupt, store.load(testing.allocator));
    }
}

test "a capped task round-trips; files without one never mention capped; a non-bool capped is Corrupt" {
    var t = TestRoot.init();
    defer t.deinit();
    const store = Store.init(try t.path());

    var m = sampleMission();
    var tasks = [_]mission_mod.Task{
        .{ .desc = "q one", .done = true },
        .{ .desc = "q two", .capped = true },
    };
    m.tasks = &tasks;
    try store.save(testing.allocator, &m);
    var got = try store.load(testing.allocator);
    defer got.deinit(testing.allocator);
    try testing.expect(got.tasks[1].capped);
    try testing.expect(!got.tasks[1].done);
    try testing.expect(!got.tasks[0].capped);

    var plain = sampleMission();
    try store.save(testing.allocator, &plain);
    const plain_text = try store.readArtifact(testing.allocator, state_file);
    defer testing.allocator.free(plain_text);
    try testing.expect(std.mem.indexOf(u8, plain_text, "capped") == null);

    const bad = try std.mem.replaceOwned(u8, testing.allocator, plain_text, "\"done\":true", "\"done\":true,\"capped\":1");
    defer testing.allocator.free(bad);
    try testing.expect(!std.mem.eql(u8, bad, plain_text));
    try store.writeArtifact(testing.allocator, state_file, bad);
    try testing.expectError(error.Corrupt, store.load(testing.allocator));
}

// -- loops (docs/specs/mission.md "Loop steps", L4) ------------------------------

const loop_pipeline = [_]pipeline_mod.Step{
    .{ .id = "planner", .kind = .planner, .system = null, .definition_sha256 = null, .tools = false },
    .{ .id = "executor", .kind = .executor, .system = null, .definition_sha256 = null, .tools = true },
    .{ .id = "lines", .kind = .artifact, .system = null, .definition_sha256 = null, .tools = false, .artifact = .{ .path = "notes/q{task}.md", .pred = .{ .min_lines = 2 } } },
    .{ .id = "rows", .kind = .artifact, .system = null, .definition_sha256 = null, .tools = false, .artifact = .{ .path = "r.jsonl", .pred = .{ .min_rows = 3 } } },
    .{ .id = "file", .kind = .artifact, .system = null, .definition_sha256 = null, .tools = false, .artifact = .{ .path = "x", .pred = .exists } },
    .{ .id = "reviewer", .kind = .reviewer, .system = null, .definition_sha256 = null, .tools = false },
    // Outside a task loop the same id is an ordinary custom step.
    .{ .id = "reviewer", .kind = .custom, .system = null, .definition_sha256 = "ab", .tools = false },
    .{ .id = "executor", .kind = .executor, .system = null, .definition_sha256 = null, .tools = true },
};
const loop_table = [_]pipeline_mod.Loop{
    .{ .id = "rounds", .over = .pass, .start = 0, .end = 7, .parent = null, .until = .{ .ledger = "memory/claims.jsonl", .key = "id", .rounds = 2 }, .max_iterations = 6, .on_cap = .proceed },
    .{ .id = "answer", .over = .task, .start = 1, .end = 6, .parent = 0, .until = null, .max_iterations = 3, .on_cap = .replan },
};

fn loopMission() mission_mod.Mission {
    var m = sampleMission();
    m.pipeline = &loop_pipeline;
    m.loops = &loop_table;
    m.loop_fails = 2;
    m.passes = 3;
    m.dry_streak = 1;
    m.pass_total = 4;
    m.plan_empty = true;
    m.iter_tokens = .{ .input = 70, .output = 7 };
    m.pass_tokens = .{ .input = 900, .output = 90 };
    return m;
}

test "loops, their progress, artifact pins and position-dependent kinds round-trip; a mission without loops writes the bytes it always wrote" {
    var t = TestRoot.init();
    defer t.deinit();
    const store = Store.init(try t.path());
    const m = loopMission();
    try store.save(testing.allocator, &m);
    var got = try store.load(testing.allocator);
    defer got.deinit(testing.allocator);
    try testing.expect(pipeline_mod.sameLoops(&loop_table, got.loops));
    try testing.expect(pipeline_mod.samePipeline(&loop_pipeline, got.pipeline));
    for (loop_pipeline, got.pipeline) |want, have| try testing.expectEqual(want.kind, have.kind);
    try testing.expectEqual(@as(usize, 2), got.loop_fails);
    try testing.expectEqual(@as(usize, 3), got.passes);
    try testing.expectEqual(@as(usize, 1), got.dry_streak);
    try testing.expectEqual(@as(usize, 4), got.pass_total);
    try testing.expect(got.plan_empty);
    try testing.expectEqual(mission_mod.model.Tokens{ .input = 70, .output = 7 }, got.iter_tokens);
    try testing.expectEqual(mission_mod.model.Tokens{ .input = 900, .output = 90 }, got.pass_tokens);

    const plain = sampleMission();
    const bytes = try serialize(testing.allocator, &plain);
    defer testing.allocator.free(bytes);
    try testing.expectEqualStrings("{\"mission_id\":\"m-rt\",\"state\":\"running\",\"stop\":\"none\",\"detail\":\"in flight\"," ++
        "\"objective\":\"ship the \\\"gizmo\\\"\",\"acceptance\":\"gizmo ships\",\"feedback\":\"tighten the specs\\nline two\"," ++
        "\"tasks\":[{\"desc\":\"build it\",\"done\":true},{\"desc\":\"test it\",\"done\":false}],\"task_index\":1,\"fail_count\":2," ++
        "\"exec_fail_count\":1,\"gate_denials\":1,\"role_turns_used\":5,\"step_index\":2,\"pipeline\":[" ++
        "{\"id\":\"architect\",\"definition_sha256\":\"" ++ "ab12" ** 16 ++ "\",\"tools\":true}," ++
        "{\"id\":\"executor\",\"definition_sha256\":null,\"tools\":true},{\"id\":\"verifier\",\"definition_sha256\":null,\"tools\":false}]," ++
        "\"step_runs\":[{\"id\":\"product-owner\",\"count\":2},{\"id\":\"architect\",\"count\":1}],\"mission_versions\":3,\"plan_versions\":1}", bytes);
}

test "malformed loop state is Corrupt, never a silent restart of the count" {
    var t = TestRoot.init();
    defer t.deinit();
    const store = Store.init(try t.path());
    const m = loopMission();
    const good = try serialize(testing.allocator, &m);
    defer testing.allocator.free(good);
    const cases = [_]struct { from: []const u8, to: []const u8 }{
        .{ .from = "\"over\":\"pass\"", .to = "\"over\":\"sweep\"" },
        .{ .from = "\"on_cap\":\"proceed\"", .to = "\"on_cap\":true" },
        .{ .from = "\"max_iterations\":6", .to = "\"max_iterations\":-1" },
        .{ .from = "\"start\":1,", .to = "" },
        .{ .from = "\"end\":7", .to = "\"end\":70" },
        .{ .from = "\"parent\":0", .to = "\"parent\":5" },
        .{ .from = "\"rounds\":2", .to = "\"rounds\":\"2\"" },
        .{ .from = "\"dry_streak\":1", .to = "\"dry_streak\":\"1\"" },
        .{ .from = "\"pass_total\":4", .to = "\"pass_totals\":4" },
        .{ .from = "\"plan_empty\":true", .to = "\"plan_empty\":1" },
        .{ .from = "\"iter_tokens\":{\"input\":70", .to = "\"iter_tokens\":{\"input\":-1" },
        .{ .from = "\"pass_tokens\":{\"input\":900,\"output\":90}", .to = "\"pass_tokens\":4" },
        .{ .from = "\"min_lines\":2", .to = "\"min_words\":2" },
        .{ .from = "\"pred\":\"exists\"", .to = "\"pred\":\"maybe\"" },
        .{ .from = ",\"loop_state\":", .to = ",\"loop_stats\":" },
    };
    for (cases) |case| {
        if (std.mem.count(u8, good, case.from) != 1) {
            std.debug.print("not once in the file: {s}\n{s}\n", .{ case.from, good });
            return error.TestUnexpectedResult;
        }
        const bad = try std.mem.replaceOwned(u8, testing.allocator, good, case.from, case.to);
        defer testing.allocator.free(bad);
        try store.writeArtifact(testing.allocator, "mission.json", bad);
        if (store.load(testing.allocator)) |loaded| {
            var l = loaded;
            l.deinit(testing.allocator);
            std.debug.print("loaded with {s}\n", .{case.to});
            return error.TestUnexpectedResult;
        } else |err| try testing.expectEqual(error.Corrupt, err);
    }
}

test "loop state saved before the token counts existed loads with zero tokens" {
    var t = TestRoot.init();
    defer t.deinit();
    const store = Store.init(try t.path());
    const m = loopMission();
    const text = try serialize(testing.allocator, &m);
    defer testing.allocator.free(text);
    const counts = ",\"iter_tokens\":{\"input\":70,\"output\":7},\"pass_tokens\":{\"input\":900,\"output\":90}";
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, text, counts));
    const old = try std.mem.replaceOwned(u8, testing.allocator, text, counts, "");
    defer testing.allocator.free(old);
    try store.writeArtifact(testing.allocator, state_file, old);
    var got = try store.load(testing.allocator);
    defer got.deinit(testing.allocator);
    try testing.expectEqual(@as(usize, 3), got.passes);
    try testing.expectEqual(mission_mod.model.Tokens{}, got.iter_tokens);
    try testing.expectEqual(mission_mod.model.Tokens{}, got.pass_tokens);
}
