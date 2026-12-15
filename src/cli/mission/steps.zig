//! Loads the pipeline a `zygos.zon` `.steps` list names (docs/specs/mission.md
//! "Boot refusals" and "Definitions"). Pure rules live in
//! worker/mission/pipeline.zig; this file adds the file checks: each
//! `.definition` resolves against the zon's directory, is read ONCE, and its
//! raw bytes and sha256 are pinned into the step that rides the start request.
//! The worker never reads definition files.

const std = @import("std");
const zygos = @import("zygos");
const pipeline = zygos.mission.pipeline;

extern "c" fn realpath(path: [*:0]const u8, resolved: [*]u8) ?[*:0]u8;

/// A definition larger than this is refused, not truncated.
pub const max_definition_bytes: usize = 64 * 1024;

pub const Resolved = union(enum) {
    /// No `.steps` in the file: the default pipeline (the start request omits `steps`).
    absent,
    /// Validated steps (and the loop table) with every `.definition`
    /// pinned. Allocated from `arena`.
    ok: pipeline.Pipeline,
    /// Boot refusal reason, e.g. `steps[1]: definition unreadable`.
    refused: []const u8,
};

/// Parses `.steps` from `zon_text`, validates it, then pins each
/// `.definition` relative to `zon_path`'s directory. Pure refusals come
/// first, so a bad id is reported before any file is touched. `scratch`
/// holds parser temporaries; everything returned lives in `arena`.
pub fn resolve(
    scratch: std.mem.Allocator,
    arena: std.mem.Allocator,
    zon_path: []const u8,
    zon_text: [:0]const u8,
) error{OutOfMemory}!Resolved {
    const parsed = pipeline.parseZon(scratch, arena, zon_text) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.ParseZon => return .{ .refused = "steps: malformed" },
    };
    const entries = switch (parsed) {
        .absent => return .absent,
        .refused => |reason| return .{ .refused = reason },
        .entries => |e| e,
    };
    const validated = switch (try pipeline.validate(arena, entries)) {
        .ok => |p| p,
        .refused => |reason| return .{ .refused = reason },
    };

    // Loop bodies are flattened in the same order as the steps, so each step
    // meets its own entry and the refusal names the nested path.
    const flat = try pipeline.flatEntries(arena, entries);
    std.debug.assert(flat.len == validated.steps.len);
    var dir: ?[]const u8 = null; // realpath of the zon directory, on first use
    for (flat, validated.steps) |fe, *step| {
        const i = fe.path;
        const rel = fe.entry.definition_path orelse continue;
        pipeline.checkDefinitionPath(rel) catch return refuseAt(arena, i, "definition path");
        if (dir == null) {
            dir = canonical(arena, zonDir(zon_path)) orelse return refuseAt(arena, i, "definition unreadable");
        }
        const joined = try std.fmt.allocPrint(arena, "{s}/{s}", .{ dir.?, rel });
        const real = canonical(arena, joined) orelse return refuseAt(arena, i, "definition unreadable");
        if (!within(dir.?, real)) return refuseAt(arena, i, "definition path");

        const bytes = readCapped(arena, real) orelse return refuseAt(arena, i, "definition unreadable");
        if (bytes.len > max_definition_bytes) return refuseAt(arena, i, "definition unreadable");
        if (std.mem.trim(u8, bytes, &std.ascii.whitespace).len == 0) {
            return refuseAt(arena, i, "definition unreadable");
        }
        step.system = bytes;
        step.definition_sha256 = try arena.dupe(u8, &pipeline.sha256Hex(bytes));
    }
    return .{ .ok = validated };
}

/// The CLI half of the loop refusals: a reviewer whose first route rung is
/// the same provider and model as an executor's in the same task loop
/// reviews its own work (docs/specs/mission.md "Loop steps"). The reason
/// names the reviewer by its config path; null when every reviewer differs.
pub fn reviewerSharesModel(arena: std.mem.Allocator, p: pipeline.Pipeline, routes: *const zygos.router.Config) error{OutOfMemory}!?[]const u8 {
    for (p.loops) |l| {
        if (l.over != .task) continue;
        const body = p.steps[l.start..l.end];
        for (body, l.start..) |reviewer, ri| {
            if (reviewer.kind != .reviewer) continue;
            const r = routes.resolve(reviewer.id, 0);
            for (body) |executor| {
                if (executor.kind != .executor) continue;
                if (sameRung(r, routes.resolve(executor.id, 0))) {
                    return try std.fmt.allocPrint(arena, "{s}: reviewer shares the executor's model", .{try pipeline.stepPath(arena, p.loops, ri)});
                }
            }
        }
    }
    return null;
}

fn sameRung(a: ?zygos.router.Attempt, b: ?zygos.router.Attempt) bool {
    const x = a orelse return b == null;
    const y = b orelse return false;
    return std.mem.eql(u8, x.provider_function, y.provider_function) and std.mem.eql(u8, x.model, y.model);
}

fn refuseAt(arena: std.mem.Allocator, path: []const u8, what: []const u8) error{OutOfMemory}!Resolved {
    return .{ .refused = try std.fmt.allocPrint(arena, "{s}: {s}", .{ path, what }) };
}

fn zonDir(zon_path: []const u8) []const u8 {
    const slash = std.mem.lastIndexOfScalar(u8, zon_path, '/') orelse return ".";
    return if (slash == 0) "/" else zon_path[0..slash];
}

fn canonical(arena: std.mem.Allocator, path: []const u8) ?[]const u8 {
    const z = arena.dupeZ(u8, path) catch return null;
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const resolved = realpath(z.ptr, &buf) orelse return null;
    return arena.dupe(u8, std.mem.span(resolved)) catch null;
}

/// Component-wise prefix test: `/a/cfg-evil` is not inside `/a/cfg`.
fn within(dir: []const u8, path: []const u8) bool {
    if (!std.mem.startsWith(u8, path, dir)) return false;
    if (dir.len > 0 and dir[dir.len - 1] == '/') return true;
    return path.len > dir.len and path[dir.len] == '/';
}

/// At most `max_definition_bytes + 1` bytes, so an oversize file is seen as
/// oversize without being read whole. Null when the file cannot be opened
/// or read.
fn readCapped(arena: std.mem.Allocator, path: []const u8) ?[]const u8 {
    const z = arena.dupeZ(u8, path) catch return null;
    const fd = std.c.open(z.ptr, .{ .ACCMODE = .RDONLY });
    if (fd < 0) return null;
    defer _ = std.c.close(fd);
    var buf: std.ArrayList(u8) = .empty;
    var chunk: [4096]u8 = undefined;
    while (buf.items.len <= max_definition_bytes) {
        const want = @min(chunk.len, max_definition_bytes + 1 - buf.items.len);
        const n = std.c.read(fd, &chunk, want);
        if (n < 0) return null;
        if (n == 0) break;
        buf.appendSlice(arena, chunk[0..@intCast(n)]) catch return null;
    }
    return buf.items;
}

// ===========================================================================
// Tests (real tmp files, offline)
// ===========================================================================

const testing = std.testing;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    root_buf: [std.fs.max_path_bytes]u8 = undefined,
    root_len: usize = 0,

    fn init() !Fixture {
        var f: Fixture = .{ .tmp = std.testing.tmpDir(.{}) };
        var rel_buf: [std.fs.max_path_bytes]u8 = undefined;
        const rel = try std.fmt.bufPrintZ(&rel_buf, ".zig-cache/tmp/{s}", .{f.tmp.sub_path});
        const resolved = realpath(rel, &f.root_buf) orelse return error.RealpathFailed;
        f.root_len = std.mem.span(resolved).len;
        return f;
    }

    fn root(self: *const Fixture) []const u8 {
        return self.root_buf[0..self.root_len];
    }

    fn deinit(self: *Fixture) void {
        self.tmp.cleanup();
    }

    fn path(self: *const Fixture, arena: std.mem.Allocator, rel: []const u8) ![]u8 {
        return std.fmt.allocPrint(arena, "{s}/{s}", .{ self.root(), rel });
    }

    fn write(self: *const Fixture, arena: std.mem.Allocator, rel: []const u8, bytes: []const u8) !void {
        try zygos.fsx.writeAtomic(arena, try self.path(arena, rel), bytes);
    }

    fn symlink(self: *const Fixture, arena: std.mem.Allocator, target: []const u8, rel: []const u8) !void {
        const link_z = try arena.dupeZ(u8, try self.path(arena, rel));
        const target_z = try arena.dupeZ(u8, target);
        if (std.c.symlink(target_z, link_z) != 0) return error.SymlinkFailed;
    }
};

fn zonWith(arena: std.mem.Allocator, definition: []const u8) ![:0]const u8 {
    return std.fmt.allocPrintSentinel(arena,
        \\.{{ .steps = .{{
        \\    .{{ .id = "architect", .definition = "{s}" }},
        \\    .{{ .id = "executor" }},
        \\}} }}
    , .{definition}, 0);
}

fn expectRefused(want: []const u8, got: Resolved) !void {
    switch (got) {
        .refused => |reason| try testing.expectEqualStrings(want, reason),
        .absent => return error.TestExpectedRefusal,
        .ok => return error.TestExpectedRefusal,
    }
}

test "a definition is read once and pinned with its raw bytes and sha256" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx = try Fixture.init();
    defer fx.deinit();

    const raw = "  You are the architect.\n\n";
    try fx.write(arena, "cfg/agents/architect.md", raw);
    const zon_path = try fx.path(arena, "cfg/zygos.zon");

    const got = try resolve(testing.allocator, arena, zon_path, try zonWith(arena, "agents/architect.md"));
    const steps = got.ok.steps;
    try testing.expectEqual(@as(usize, 2), steps.len);
    try testing.expectEqualStrings("architect", steps[0].id);
    try testing.expectEqual(pipeline.Kind.custom, steps[0].kind);
    try testing.expectEqualStrings(raw, steps[0].system.?);
    const want = pipeline.sha256Hex(raw);
    try testing.expectEqualStrings(&want, steps[0].definition_sha256.?);
    try testing.expect(steps[1].system == null);
    try testing.expect(steps[1].definition_sha256 == null);
    try testing.expect(steps[1].tools);
}

test "a definition of exactly 64 KiB is accepted and one byte more is unreadable" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx = try Fixture.init();
    defer fx.deinit();

    const exact = try arena.alloc(u8, max_definition_bytes);
    @memset(exact, 'a');
    try fx.write(arena, "cfg/exact.md", exact);
    try fx.write(arena, "cfg/over.md", try std.fmt.allocPrint(arena, "{s}a", .{exact}));
    const zon_path = try fx.path(arena, "cfg/zygos.zon");

    const ok = try resolve(testing.allocator, arena, zon_path, try zonWith(arena, "exact.md"));
    try testing.expectEqual(max_definition_bytes, ok.ok.steps[0].system.?.len);
    try expectRefused("steps[0]: definition unreadable", try resolve(testing.allocator, arena, zon_path, try zonWith(arena, "over.md")));
}

test "a missing, empty or whitespace-only definition is unreadable" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx = try Fixture.init();
    defer fx.deinit();

    try fx.write(arena, "cfg/empty.md", "");
    try fx.write(arena, "cfg/blank.md", " \t\r\n  \n");
    const zon_path = try fx.path(arena, "cfg/zygos.zon");
    for ([_][]const u8{ "missing.md", "empty.md", "blank.md" }) |name| {
        try expectRefused("steps[0]: definition unreadable", try resolve(testing.allocator, arena, zon_path, try zonWith(arena, name)));
    }
}

test "a directory named as a definition is unreadable" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx = try Fixture.init();
    defer fx.deinit();

    try fx.write(arena, "cfg/agents/x.md", "x");
    const zon_path = try fx.path(arena, "cfg/zygos.zon");
    try expectRefused("steps[0]: definition unreadable", try resolve(testing.allocator, arena, zon_path, try zonWith(arena, "agents")));
}

test "a definition path that is absolute or climbs with .. is refused as a path" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx = try Fixture.init();
    defer fx.deinit();

    try fx.write(arena, "secret.md", "outside");
    try fx.write(arena, "cfg/zygos.zon", ".{}");
    const zon_path = try fx.path(arena, "cfg/zygos.zon");
    const absolute = try fx.path(arena, "secret.md");
    for ([_][]const u8{ absolute, "../secret.md", "agents/../../secret.md" }) |p| {
        try expectRefused("steps[0]: definition path", try resolve(testing.allocator, arena, zon_path, try zonWith(arena, p)));
    }
}

test "a symlink that escapes the zon directory is refused as a path" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx = try Fixture.init();
    defer fx.deinit();

    try fx.write(arena, "outside/secret.md", "outside");
    try fx.write(arena, "cfg/inside.md", "inside");
    try fx.symlink(arena, "../outside/secret.md", "cfg/leak.md");
    try fx.symlink(arena, "inside.md", "cfg/alias.md");
    try fx.symlink(arena, "../outside", "cfg/linkdir");
    const zon_path = try fx.path(arena, "cfg/zygos.zon");

    try expectRefused("steps[0]: definition path", try resolve(testing.allocator, arena, zon_path, try zonWith(arena, "leak.md")));
    try expectRefused("steps[0]: definition path", try resolve(testing.allocator, arena, zon_path, try zonWith(arena, "linkdir/secret.md")));
    // A symlink that stays inside the directory is fine.
    const ok = try resolve(testing.allocator, arena, zon_path, try zonWith(arena, "alias.md"));
    try testing.expectEqualStrings("inside", ok.ok.steps[0].system.?);
}

test "a sibling directory sharing the zon directory's name prefix is outside" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx = try Fixture.init();
    defer fx.deinit();

    try fx.write(arena, "cfg-evil/secret.md", "outside");
    try fx.write(arena, "cfg/zygos.zon", ".{}");
    try fx.symlink(arena, "../cfg-evil/secret.md", "cfg/leak.md");
    const zon_path = try fx.path(arena, "cfg/zygos.zon");
    try expectRefused("steps[0]: definition path", try resolve(testing.allocator, arena, zon_path, try zonWith(arena, "leak.md")));
}

test "no .steps is absent, and the pure refusals come before any file is read" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx = try Fixture.init();
    defer fx.deinit();
    const zon_path = try fx.path(arena, "cfg/zygos.zon");

    const absent = try resolve(testing.allocator, arena, zon_path, ".{ .default = .{} }");
    try testing.expect(absent == .absent);

    try expectRefused("steps: no executor", try resolve(testing.allocator, arena, zon_path,
        \\.{ .steps = .{ .{ .id = "planner" } } }
    ));
    // Entry 0's unreadable file does not mask entry 1's bad id.
    try expectRefused("steps[1]: bad id", try resolve(testing.allocator, arena, zon_path,
        \\.{ .steps = .{ .{ .id = "executor", .definition = "nope.md" }, .{ .id = "BAD" } } }
    ));
    try expectRefused("steps: malformed", try resolve(testing.allocator, arena, zon_path, ".{ .steps = 3 }"));
    try expectRefused("steps: malformed", try resolve(testing.allocator, arena, zon_path, ".{ .steps = .{ "));
}

test "steps parse ignores .policy" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx = try Fixture.init();
    defer fx.deinit();
    const zon_path = try fx.path(arena, "cfg/zygos.zon");

    const got = try resolve(testing.allocator, arena, zon_path,
        \\.{
        \\    .steps = .{ .{ .id = "planner" }, .{ .id = "executor" } },
        \\    .policy = .{ .{ .tool = "bash", .verdict = .deny }, .{ .tool = "*", .verdict = .allow } },
        \\}
    );
    try testing.expect(got == .ok);
    try testing.expectEqual(@as(usize, 2), got.ok.steps.len);
    try testing.expectEqualStrings("planner", got.ok.steps[0].id);
    try testing.expectEqualStrings("executor", got.ok.steps[1].id);

    // A malformed .policy is not this parser's business either.
    const odd = try resolve(testing.allocator, arena, zon_path,
        \\.{ .steps = .{ .{ .id = "executor" } }, .policy = 3 }
    );
    try testing.expect(odd == .ok);
    try testing.expectEqual(@as(usize, 1), odd.ok.steps.len);
}

test "a zon path without a directory resolves against the current directory" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    // build.zig is in the test cwd (the repo root).
    const got = try resolve(testing.allocator, arena, "zygos.zon", try zonWith(arena, "build.zig"));
    try testing.expect(got.ok.steps[0].system.?.len > 0);
}

test "resolving again after the definition file changed pins the new hash (what a resume compares)" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx = try Fixture.init();
    defer fx.deinit();
    const zon_path = try fx.path(arena, "cfg/zygos.zon");
    const zon = try zonWith(arena, "agents/architect.md");

    try fx.write(arena, "cfg/agents/architect.md", "You are the architect.");
    const first = (try resolve(testing.allocator, arena, zon_path, zon)).ok.steps;
    try fx.write(arena, "cfg/agents/architect.md", "You are a stricter architect.");
    const second = (try resolve(testing.allocator, arena, zon_path, zon)).ok.steps;

    try testing.expect(pipeline.samePipeline(first, first));
    try testing.expect(!pipeline.samePipeline(first, second));
}

test "a .command step resolves without touching a file, and its command is pinned by hash" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const got = try resolve(testing.allocator, arena, "/nowhere/zygos.zon",
        \\.{ .steps = .{
        \\    .{ .id = "executor" },
        \\    .{ .id = "check", .command = "zig build test", .timeout_ms = 120000 },
        \\    .{ .id = "verifier" },
        \\} }
    );
    const steps = got.ok.steps;
    try testing.expectEqual(pipeline.Kind.check, steps[1].kind);
    try testing.expectEqualStrings("zig build test", steps[1].command.?);
    try testing.expectEqual(@as(?u32, 120_000), steps[1].timeout_ms);
    const want = pipeline.sha256Hex("zig build test");
    try testing.expectEqualStrings(&want, steps[1].command_sha256.?);
    try testing.expect(steps[1].system == null);

    // Changing the command changes the pin a resume compares.
    const other = try resolve(testing.allocator, arena, "/nowhere/zygos.zon",
        \\.{ .steps = .{ .{ .id = "executor" }, .{ .id = "check", .command = "zig build" }, .{ .id = "verifier" } } }
    );
    try testing.expect(!pipeline.samePipeline(steps, other.ok.steps));
}

test "a misspelled or mixed-up key in a step refuses boot instead of skipping the check" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_]struct { entry: []const u8, want: []const u8 }{
        .{ .entry = ".{ .id = \"check\", .comand = \"zig build test\" }", .want = "steps[1]: unknown key \"comand\"" },
        .{ .entry = ".{ .id = \"check\", .command = \"x\", .definition = \"a.md\" }", .want = "steps[1]: command with definition" },
        .{ .entry = ".{ .id = \"check\", .command = \"x\", .tools = false }", .want = "steps[1]: command with tools" },
        .{ .entry = ".{ .id = \"check\", .command = 5 }", .want = "steps[1]: bad command" },
        .{ .entry = ".{ .id = \"check\", .command = \"x\", .timeout_ms = 0 }", .want = "steps[1]: bad timeout" },
        .{ .entry = ".{ .id = \"check\", .command = \"x\", .timeout_ms = \"9\" }", .want = "steps[1]: bad timeout" },
        .{ .entry = ".{ .id = \"check\", .timeout_ms = 9 }", .want = "steps[1]: timeout without command" },
    };
    for (cases) |c| {
        const zon = try std.fmt.allocPrintSentinel(arena, ".{{ .steps = .{{ .{{ .id = \"executor\" }}, {s} }} }}", .{c.entry}, 0);
        try expectRefused(c.want, try resolve(testing.allocator, arena, "/nowhere/zygos.zon", zon));
    }
}

test "a definition inside a nested loop body is pinned, and a bad one refuses at its nested path" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var fx = try Fixture.init();
    defer fx.deinit();

    try fx.write(arena, "cfg/agents/researcher.md", "Research one question.\n");
    try fx.write(arena, "cfg/agents/skeptic.md", "Doubt every claim.\n");
    const zon_path = try fx.path(arena, "cfg/zygos.zon");
    const zon =
        \\.{ .steps = .{
        \\    .{ .id = "planner" },
        \\    .{ .loop = .{
        \\        .id = "rounds", .over = .pass, .max_iterations = 4, .on_cap = .proceed,
        \\        .until = .{ .dry = .{ .ledger = "claims.jsonl", .key = "id", .rounds = 2 } },
        \\        .steps = .{
        \\            .{ .id = "planner" },
        \\            .{ .loop = .{ .id = "answer", .over = .task, .max_iterations = 2, .on_cap = .proceed, .steps = .{
        \\                .{ .id = "executor", .definition = "agents/researcher.md" },
        \\                .{ .id = "check", .command = "true" },
        \\                .{ .id = "reviewer", .definition = "agents/skeptic.md" },
        \\            } } },
        \\        },
        \\    } },
        \\    .{ .id = "executor" },
        \\    .{ .id = "verifier" },
        \\} }
    ;
    const got = (try resolve(testing.allocator, arena, zon_path, zon)).ok;
    try testing.expectEqual(@as(usize, 7), got.steps.len);
    try testing.expectEqual(@as(usize, 2), got.loops.len);
    try testing.expectEqualStrings("Research one question.\n", got.steps[2].system.?);
    try testing.expectEqualStrings(&pipeline.sha256Hex("Doubt every claim.\n"), got.steps[4].definition_sha256.?);
    try testing.expectEqual(pipeline.Kind.reviewer, got.steps[4].kind);

    const missing = try std.mem.replaceOwned(u8, arena, zon, "agents/skeptic.md", "agents/missing.md");
    try expectRefused("steps[1].steps[1].steps[2]: definition unreadable", try resolve(testing.allocator, arena, zon_path, try arena.dupeZ(u8, missing)));
    const escape = try std.mem.replaceOwned(u8, arena, zon, "agents/researcher.md", "../researcher.md");
    try expectRefused("steps[1].steps[1].steps[0]: definition path", try resolve(testing.allocator, arena, zon_path, try arena.dupeZ(u8, escape)));
}

test "a reviewer on the executor's first rung refuses; a different first rung passes" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const steps_zon =
        \\.steps = .{ .{ .loop = .{ .id = "answer", .over = .task, .max_iterations = 2, .on_cap = .proceed, .steps = .{
        \\    .{ .id = "executor" }, .{ .id = "check", .command = "true" }, .{ .id = "reviewer" },
        \\} } } },
    ;
    const cases = [_]struct { routes: []const u8, want: ?[]const u8 }{
        // Both fall back to the default ladder: the same model reviews its own work.
        .{ .routes = "", .want = "steps[0].steps[2]: reviewer shares the executor's model" },
        // Same provider and model through two routes.
        .{ .routes = ".routes = .{ .{ .step_id = \"reviewer\", .attempts = .{ .{ .provider_function = \"p::a\", .model = \"m1\" } } } },", .want = "steps[0].steps[2]: reviewer shares the executor's model" },
        // A different model on the reviewer's first rung.
        .{ .routes = ".routes = .{ .{ .step_id = \"reviewer\", .attempts = .{ .{ .provider_function = \"p::a\", .model = \"m2\" } } } },", .want = null },
        // A different provider, same model name.
        .{ .routes = ".routes = .{ .{ .step_id = \"reviewer\", .attempts = .{ .{ .provider_function = \"p::b\", .model = \"m1\" } } } },", .want = null },
    };
    for (cases) |c| {
        const zon = try std.fmt.allocPrintSentinel(arena, ".{{ .default = .{{ .{{ .provider_function = \"p::a\", .model = \"m1\" }} }}, {s} {s} }}", .{ c.routes, steps_zon }, 0);
        var routes = try zygos.router.Config.parse(testing.allocator, zon);
        defer routes.deinit();
        const p = (try resolve(testing.allocator, arena, "zygos.zon", zon)).ok;
        const got = try reviewerSharesModel(arena, p, &routes);
        if (c.want) |want| {
            try testing.expectEqualStrings(want, got orelse return error.TestExpectedRefusal);
        } else try testing.expect(got == null);
    }
    // Without loops there is nothing to check.
    var routes = try zygos.router.Config.parse(testing.allocator, ".{}");
    defer routes.deinit();
    try testing.expect(try reviewerSharesModel(arena, .{ .steps = try pipeline.defaultSteps(arena) }, &routes) == null);
}
